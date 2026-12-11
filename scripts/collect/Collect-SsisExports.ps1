<#
.SYNOPSIS
    Reconstitue les executions des flux SSIS (FOURNISSEURS, OPERATEURS, FACTURES, OA_HEADS, OA_LINES)
    a partir des fichiers exportes, SANS toucher au package SSIS. LECTURE SEULE.

.DESCRIPTION
    Principe (hypothese a valider avec Discover-Orchestrator.ps1) : le package exporte un fichier CSV par flux dans
    <Export>, l'envoie par FTP, puis le deplace dans <Export>\archive. Donc :
      - un fichier dans archive      = export envoye (succes presume)  -> run ok
      - un fichier reste dans Export = export non envoye / bloque      -> run en erreur (apres -StaleMinutes)
    Chaque fichier devient un petit "run" (run_start, file_attempt, run_end) au meme contrat JSONL que les autres flux,
    avec des identifiants DETERMINISTES (UUID v5) : on peut relancer le script autant de fois qu'on veut, l'import ne
    cree jamais de doublon. Le nombre de lignes du CSV est ajoute dans le champ "rows" (conserve dans la colonne raw).

    Les fichiers dont le nom ne contient aucun nom de flux connu sont listes (formes masquees) et ignores.

.PARAMETER ExportDir
    Dossier d'export du package (contient le sous-dossier archive).

.PARAMETER Mode
    Historique pour le rattrapage de l'existant ; Production pour la collecte continue. Ne pas melanger pour un meme fichier.

.PARAMETER ListOnly
    Affiche le resume sans ecrire de fichier d'evenements (a lancer en premier).

.EXAMPLE
    .\Collect-SsisExports.ps1 -ExportDir "E:\data-workspace\projectSSIS\Export" -ListOnly
    .\Collect-SsisExports.ps1 -ExportDir "E:\data-workspace\projectSSIS\Export" -Mode Historique -OutFile data\logs\events-ssis.jsonl
#>
param(
    [string]$ExportDir = "E:\data-workspace\projectSSIS\Export",
    [string]$ArchiveSubDir = "archive",
    [ValidateSet("Test", "Production", "Historique", "Synthetique")]
    [string]$Mode = "Historique",
    [string]$OutFile = "",
    [string]$HostLabel = $env:COMPUTERNAME,
    [int]$StaleMinutes = 60,
    [int]$SinceDays = 0,
    [int]$MaxRowCountMB = 50,
    [switch]$ListOnly
)

$ErrorActionPreference = "Stop"
$Namespace = "6ba7b810-9dad-11d1-80b4-00c04fd430c8"     # meme espace de noms que export_historique.py

function New-Uuid5 {
    param([string]$Ns, [string]$Name)
    $b = ([guid]$Ns).ToByteArray()
    # .NET stocke les 3 premiers champs en little-endian : on revient a l'ordre RFC 4122
    [Array]::Reverse($b, 0, 4); [Array]::Reverse($b, 4, 2); [Array]::Reverse($b, 6, 2)
    $data = $b + [System.Text.Encoding]::UTF8.GetBytes($Name)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $h = $sha.ComputeHash($data)
    $r = New-Object byte[] 16
    [Array]::Copy($h, 0, $r, 0, 16)
    $r[6] = ($r[6] -band 0x0F) -bor 0x50
    $r[8] = ($r[8] -band 0x3F) -bor 0x80
    $x = ($r | ForEach-Object { $_.ToString("x2") }) -join ""
    return "$($x.Substring(0,8))-$($x.Substring(8,4))-$($x.Substring(12,4))-$($x.Substring(16,4))-$($x.Substring(20,12))"
}

function Get-FlowFromName {
    param([string]$Name)
    $n = $Name.ToUpperInvariant()
    if ($n -match 'OA_?HEAD')      { return "OA_HEADS" }
    if ($n -match 'OA_?LINE')      { return "OA_LINES" }
    if ($n -match 'FOURNISSEUR')   { return "FOURNISSEURS" }
    if ($n -match 'OPERATEUR')     { return "OPERATEURS" }
    if ($n -match 'FACTURE')       { return "FACTURES" }
    return $null
}

function Get-StampFromName {
    param([string]$Name, [datetime]$Fallback)
    if ($Name -match '(\d{8})[_-]?(\d{6})') {
        try { return [datetime]::ParseExact($Matches[1] + $Matches[2], "yyyyMMddHHmmss", $null) } catch { }
    }
    return $Fallback
}

function Mask-Shape {
    param([string]$Text)
    $t = $Text -creplace '[A-Z]', 'A'
    $t = $t    -creplace '[a-z]', 'a'
    return ($t -creplace '[0-9]', '9')
}

function Get-RowCount {
    param([System.IO.FileInfo]$File)
    if ($File.Length -eq 0) { return 0 }
    if ($File.Length / 1MB -gt $MaxRowCountMB) { return $null }
    $n = 0
    foreach ($l in [System.IO.File]::ReadLines($File.FullName)) { $n++ }
    return [math]::Max($n - 1, 0)          # moins la ligne d'en-tete
}

$archiveDir = Join-Path $ExportDir $ArchiveSubDir
if (-not (Test-Path $ExportDir))  { throw "Dossier d'export introuvable : $ExportDir" }
$limit = if ($SinceDays -gt 0) { (Get-Date).AddDays(-$SinceDays) } else { [datetime]::MinValue }

$archived = @()
if (Test-Path $archiveDir) { $archived = @(Get-ChildItem -Path $archiveDir -File | Where-Object { $_.LastWriteTime -ge $limit }) }
$pending  = @(Get-ChildItem -Path $ExportDir -File | Where-Object { $_.LastWriteTime -ge $limit })

$events   = New-Object System.Collections.Generic.List[string]
$unknown  = New-Object System.Collections.Generic.List[string]
$stats    = @{}      # "flux|aaaa-mm" -> nombre
$staleCnt = 0

function Add-Run {
    param([System.IO.FileInfo]$File, [string]$Flow, [bool]$Ok, [datetime]$Stamp, [string]$ErrMsg)
    $ts      = ([DateTimeOffset]$Stamp).ToString("o")      # avec decalage horaire (ex. +01:00)
    $runId   = New-Uuid5 $Namespace ("run|" + $Flow + "|" + $File.Name + "|" + $Mode)
    $rows    = Get-RowCount -File $File
    $folder  = if ($Ok) { $ArchiveSubDir } else { "." }

    $start = [ordered]@{
        event_id = (New-Uuid5 $Namespace ("event|run_start|" + $Flow + "|" + $File.Name + "|" + $Mode))
        timestamp = $ts; event_type = "run_start"; run_id = $runId; flow = $Flow; mode = $Mode; host = $HostLabel
        source_path = $null; target_path = $null; total_files = 1; folders = 0; max_attempts = $null
    }
    $att = [ordered]@{
        event_id = (New-Uuid5 $Namespace ("event|file_attempt|" + $Flow + "|" + $File.Name + "|" + $Mode))
        timestamp = $ts; event_type = "file_attempt"; run_id = $runId; flow = $Flow; mode = $Mode; host = $HostLabel
        folder = $folder; file_name = $File.Name; file_size = $File.Length; checksum = $null; attempt = 1
        attempt_duration_ms = $null; remote_size = $null
        status = $(if ($Ok) { "succes" } else { "echec" }); error_message = $ErrMsg; target_path = $null
        rows = $rows
    }
    $end = [ordered]@{
        event_id = (New-Uuid5 $Namespace ("event|run_end|" + $Flow + "|" + $File.Name + "|" + $Mode))
        timestamp = $ts; event_type = "run_end"; run_id = $runId; flow = $Flow; mode = $Mode; host = $HostLabel
        files_total = 1; files_ok = $(if ($Ok) { 1 } else { 0 }); files_failed = $(if ($Ok) { 0 } else { 1 })
        total_duration_ms = $null; exit_code = $(if ($Ok) { 0 } else { 2 })
        status = $(if ($Ok) { "ok" } else { "erreur" }); error_message = $ErrMsg
    }
    foreach ($e in @($start, $att, $end)) { $events.Add(($e | ConvertTo-Json -Compress)) }
}

foreach ($f in $archived) {
    $flow = Get-FlowFromName $f.Name
    if (-not $flow) { $unknown.Add($f.Name); continue }
    $stamp = Get-StampFromName -Name $f.Name -Fallback $f.LastWriteTime
    $k = "$flow|$($stamp.ToString('yyyy-MM'))"; $stats[$k] = 1 + [int]$stats[$k]
    Add-Run -File $f -Flow $flow -Ok $true -Stamp $stamp -ErrMsg ""
}
foreach ($f in $pending) {
    $flow = Get-FlowFromName $f.Name
    if (-not $flow) { $unknown.Add($f.Name); continue }
    if (((Get-Date) - $f.LastWriteTime).TotalMinutes -lt $StaleMinutes) { continue }   # export en cours : normal
    $staleCnt++
    Add-Run -File $f -Flow $flow -Ok $false -Stamp $f.LastWriteTime -ErrMsg "Fichier exporte mais non archive : envoi non confirme"
}

Write-Host "=== Resume ==="
Write-Host "Archive      : $($archived.Count) fichier(s)  ($archiveDir)"
Write-Host "Export (racine) : $($pending.Count) fichier(s), dont $staleCnt bloque(s) depuis plus de $StaleMinutes min"
Write-Host "Evenements   : $($events.Count)"
Write-Host "Par flux et par mois (archive) :"
$stats.GetEnumerator() | Sort-Object Name | ForEach-Object { Write-Host ("   {0,-28} {1}" -f $_.Name, $_.Value) }
if ($unknown.Count -gt 0) {
    Write-Host "Fichiers sans nom de flux reconnu : $($unknown.Count) (ignores). Formes les plus frequentes :"
    $unknown | Group-Object { Mask-Shape $_ } | Sort-Object Count -Descending | Select-Object -First 5 |
        ForEach-Object { Write-Host ("   x{0,-5} {1}" -f $_.Count, $_.Name) }
}

if ($ListOnly) { Write-Host "ListOnly : aucun fichier ecrit."; return }
if (-not $OutFile) { throw "Indiquer -OutFile (ou utiliser -ListOnly)." }
$dir = Split-Path -Parent ([System.IO.Path]::GetFullPath($OutFile))
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText([System.IO.Path]::GetFullPath($OutFile), (($events -join "`n") + "`n"), $utf8NoBom)
Write-Host "Ecrit : $OutFile" -ForegroundColor Green
