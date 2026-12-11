<#
.SYNOPSIS
    Decouverte en LECTURE SEULE de l'orchestrateur (a lancer SUR le serveur d'execution, SABCBPC601).

.DESCRIPTION
    Repond aux questions encore ouvertes sur les flux, sans rien modifier :
      1. Que lance reellement la tache planifiee "Automatisation_PF" (actions, declencheurs, dernier resultat) ?
      2. Que contient run_all.bat (appels RF, package SSIS...) ? Les mots de passe eventuels sont toujours caches.
      3. A quelles heures le script RF demarre-t-il vraiment, et combien de temps dure chaque creneau ?
         (calcule sur le vrai journal Transfert-RF.log)
      4. Que contiennent les dossiers Export, Export\archive et Gap (volumes, dates, fichiers vides, fichiers bloques) ?
      5. A quelle heure les dossiers sources RF apparaissent-ils sur le partage ?
    Le rapport est ecrit dans -OutDir. Les noms de fichiers sont masques par defaut (lettres A/a, chiffres 9,
    horodatages conserves) ; les mots de passe ne sont jamais affiches.

.EXAMPLE
    .\Discover-Orchestrateur.ps1
    .\Discover-Orchestrateur.ps1 -RfLog "E:\SSIS_DEV\TransfertRF\Transfert-RF.log" -NoMask
#>
param(
    [string]$TaskName      = "Automatisation_PF",
    [string]$Orchestrator  = "E:\SSIS_DEV\run_All.bat",
    [string]$RfLog         = "E:\SSIS_DEV\TransfertRF\Transfert-RF.log",
    [string]$ExportDir     = "E:\data-workspace\projectSSIS\Export",
    [string]$GapDir        = "E:\data-workspace\projectSSIS\Gap",
    [string]$SourceShare   = "\\sabcweb101\PF_Ordres_Virements_Fournisseurs\RF",
    [string]$OutDir        = "",
    [int]$LogDays          = 90,
    [int]$HeadLines        = 12,
    [switch]$NoMask
)

$ErrorActionPreference = "Continue"
if (-not $OutDir) { $OutDir = Join-Path ([System.IO.Path]::GetTempPath()) "supervision-discovery" }
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$reportPath = Join-Path $OutDir "orchestrateur-$stamp.txt"

# ---------- utilitaires ----------
function Mask-Shape {
    param([string]$Text)
    if ($NoMask) { return $Text }
    $parts = [regex]::Split($Text, '(\d{4}-\d{2}-\d{2}(?:[ T]\d{2}:\d{2}(?::\d{2})?)?|\b\d{2}:\d{2}:\d{2}\b)')
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $parts.Count; $i++) {
        if ($i % 2 -eq 1) { [void]$sb.Append($parts[$i]); continue }
        $t = $parts[$i] -creplace '[A-Z]', 'A'
        $t = $t         -creplace '[a-z]', 'a'
        [void]$sb.Append(($t -creplace '[0-9]', '9'))
    }
    return $sb.ToString()
}
function Hide-Secrets {
    param([string]$Line)
    # Prudence maximale : toute ligne evoquant un secret est remplacee par sa seule commande.
    if ($Line -match '(?i)pass|pwd|secret|token|mdp') {
        $first = ($Line.Trim() -split '\s+')[0]
        return "$first ... [ligne contenant un secret : masquee]"
    }
    return ($Line -replace '(?i)(://[^:/\s"]+:)[^@\s"]+(@)', '$1***$2')
}
$rep = New-Object System.Text.StringBuilder
function Say { param([string]$Line = ""); [void]$rep.AppendLine($Line); Write-Host $Line }
function Median { param([double[]]$v); if ($v.Count -eq 0) { return $null }; $s = $v | Sort-Object; $s[[int][math]::Floor(($s.Count - 1) / 2)] }

Say "=== DECOUVERTE ORCHESTRATEUR (lecture seule) ==="
Say "Serveur : $env:COMPUTERNAME | Date : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | Fuseau : $([System.TimeZoneInfo]::Local.Id) | Masquage : $(if ($NoMask) { 'DESACTIVE' } else { 'actif' })"

# ---------- 1. Tache planifiee ----------
Say ""; Say "--- 1. TACHE PLANIFIEE : $TaskName ---"
try {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Select-Object -First 1
    $info = Get-ScheduledTaskInfo -TaskName $task.TaskName -TaskPath $task.TaskPath
    Say "Chemin      : $($task.TaskPath)$($task.TaskName)"
    Say "Etat        : $($task.State) | Compte : $($task.Principal.UserId) | Niveau : $($task.Principal.RunLevel)"
    Say "Dernier run : $($info.LastRunTime) | Resultat : $($info.LastTaskResult) | Prochain : $($info.NextRunTime) | Manques : $($info.NumberOfMissedRuns)"
    Say "Declencheurs ($(@($task.Triggers).Count)) :"
    foreach ($t in $task.Triggers) { Say ("   {0,-28} debut {1}  actif={2}" -f $t.CimClass.CimClassName.Replace('MSFT_Task',''), $t.StartBoundary, $t.Enabled) }
    Say "Actions :"
    foreach ($a in $task.Actions) { Say ("   {0} {1}   (dossier : {2})" -f (Hide-Secrets $a.Execute), (Hide-Secrets $a.Arguments), $a.WorkingDirectory) }
    Say "Parametres : MultipleInstances=$($task.Settings.MultipleInstances) ; ExecutionTimeLimit=$($task.Settings.ExecutionTimeLimit) ; StartWhenAvailable=$($task.Settings.StartWhenAvailable)"
} catch { Say "   (indisponible) $($_.Exception.Message)" }

Say ""; Say "--- 1b. HISTORIQUE DU PLANIFICATEUR (journal Windows) ---"
try {
    $lg = Get-WinEvent -ListLog "Microsoft-Windows-TaskScheduler/Operational" -ErrorAction Stop
    Say "Journal active : $($lg.IsEnabled) | Taille max : $([math]::Round($lg.MaximumSizeInBytes / 1MB)) Mo | Enregistrements : $($lg.RecordCount)"
    if ($lg.IsEnabled) {
        $ev = Get-WinEvent -FilterHashtable @{ LogName = "Microsoft-Windows-TaskScheduler/Operational"; Id = 100, 102, 200, 201 } -MaxEvents 600 -ErrorAction Stop |
              Where-Object { $_.Message -like "*$TaskName*" } | Select-Object -First 24
        Say "Derniers evenements de la tache (100 demarre, 102 termine, 200 action lancee, 201 action terminee) :"
        foreach ($e in $ev) { Say ("   {0}  id={1}  {2}" -f $e.TimeCreated.ToString("yyyy-MM-dd HH:mm:ss"), $e.Id, (($e.Message -split "`n")[0]).Trim()) }
    } else { Say "   Historique DESACTIVE : a activer (Planificateur > Activer l'historique de toutes les taches) pour superviser sans modifier la tache." }
} catch { Say "   (indisponible) $($_.Exception.Message)" }

# ---------- 2. run_all.bat ----------
Say ""; Say "--- 2. CONTENU DE $Orchestrator (secrets caches) ---"
if (Test-Path $Orchestrator) {
    $fi = Get-Item $Orchestrator; Say "Modifie le $($fi.LastWriteTime) | $($fi.Length) octets"
    Get-Content $Orchestrator -TotalCount 80 | ForEach-Object { Say ("   | " + (Hide-Secrets $_)) }
} else { Say "   introuvable" }

# ---------- 3. Journal RF : heures reelles de demarrage et durees ----------
Say ""; Say "--- 3. JOURNAL RF : creneaux reels (derniers $LogDays jours) ---"
$log = $RfLog
if (-not (Test-Path $log)) { $alt = [System.IO.Path]::ChangeExtension($RfLog, ".txt"); if (Test-Path $alt) { $log = $alt } }
if (Test-Path $log) {
    $fi = Get-Item $log
    Say "Fichier : $([math]::Round($fi.Length / 1MB, 1)) Mo, modifie le $($fi.LastWriteTime)"
    $since = (Get-Date).AddDays(-$LogDays)
    $runs = New-Object System.Collections.Generic.List[object]
    $cur = $null
    foreach ($line in [System.IO.File]::ReadLines($log)) {
        if ($line.Length -lt 20) { continue }
        $isStart = $line.Contains("DEBUT DE LA ROUTINE")
        $isEnd   = $line.Contains("FIN DE LA ROUTINE")
        if (-not ($isStart -or $isEnd)) { continue }
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($line.Substring(0, 19), "yyyy-MM-dd HH:mm:ss", $null, [System.Globalization.DateTimeStyles]::None, [ref]$d)) { continue }
        if ($isStart) { $cur = [pscustomobject]@{ Start = $d; End = $null }; if ($d -ge $since) { $runs.Add($cur) } }
        elseif ($cur -and -not $cur.End) { $cur.End = $d }
    }
    Say "Executions trouvees : $($runs.Count)"
    if ($runs.Count -gt 0) {
        Say "Premiere : $($runs[0].Start) | Derniere : $($runs[$runs.Count - 1].Start)"
        Say "Creneaux de demarrage (arrondis a 15 min) : nombre d'executions, duree mediane (min), duree max (min) :"
        $runs | Group-Object { $m = [int][math]::Floor($_.Start.Minute / 15) * 15; "{0:00}:{1:00}" -f $_.Start.Hour, $m } | Sort-Object Name | ForEach-Object {
            $dur = @($_.Group | Where-Object { $_.End } | ForEach-Object { ($_.End - $_.Start).TotalMinutes })
            Say ("   {0}   x{1,-4} mediane {2,6}   max {3,6}" -f $_.Name, $_.Count, $(if ($dur.Count) { [math]::Round((Median $dur), 1) } else { "n/a" }), $(if ($dur.Count) { [math]::Round(($dur | Measure-Object -Maximum).Maximum, 1) } else { "n/a" }))
        }
        $noEnd = @($runs | Where-Object { -not $_.End }).Count
        Say "Executions sans ligne de fin (interrompues ou en cours) : $noEnd"
        Say "Executions par jour (7 derniers jours avec activite) :"
        $runs | Group-Object { $_.Start.ToString("yyyy-MM-dd") } | Sort-Object Name -Descending | Select-Object -First 7 | ForEach-Object { Say ("   {0}  {1}" -f $_.Name, $_.Count) }
    }
} else { Say "   journal introuvable : $RfLog" }

# ---------- 4. Export / archive / Gap ----------
function Show-Folder {
    param([string]$Path, [string]$Title)
    Say ""; Say "--- $Title : $Path ---"
    if (-not (Test-Path $Path)) { Say "   introuvable"; return }
    $files = @(Get-ChildItem -Path $Path -File -ErrorAction SilentlyContinue)
    Say "Fichiers : $($files.Count) | Sous-dossiers : $(@(Get-ChildItem -Path $Path -Directory -ErrorAction SilentlyContinue).Count)"
    if ($files.Count -eq 0) { return }
    Say "Plus ancien : $(($files | Sort-Object LastWriteTime | Select-Object -First 1).LastWriteTime) | Plus recent : $(($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime)"
    Say "Fichiers vides (0 octet) : $(@($files | Where-Object { $_.Length -eq 0 }).Count)"
    Say "Formes de noms (les plus frequentes) :"
    $files | Group-Object { Mask-Shape $_.Name } | Sort-Object Count -Descending | Select-Object -First 6 | ForEach-Object { Say ("   x{0,-5} {1}" -f $_.Count, $_.Name) }
    Say "Par mois :"
    $files | Group-Object { $_.LastWriteTime.ToString("yyyy-MM") } | Sort-Object Name -Descending | Select-Object -First 8 | ForEach-Object { Say ("   {0}  {1}" -f $_.Name, $_.Count) }
}
Show-Folder -Path $ExportDir -Title "4a. EXPORT (racine : fichiers non encore archives)"
Show-Folder -Path (Join-Path $ExportDir "archive") -Title "4b. EXPORT\archive"
Show-Folder -Path $GapDir -Title "4c. GAP"
if (Test-Path $GapDir) {
    foreach ($pf in @(Get-ChildItem -Path $GapDir -File -Filter "*processed_files*" -ErrorAction SilentlyContinue)) {
        Say ""; Say "  >> $(Mask-Shape $pf.Name) ($($pf.Length) octets, modifie le $($pf.LastWriteTime))"
        $lines = @(Get-Content $pf.FullName -TotalCount $HeadLines -ErrorAction SilentlyContinue)
        if ($lines.Count -eq 0) { Say "     (vide)" } else { $lines | ForEach-Object { Say ("     | " + (Mask-Shape $_)) } }
    }
}

# ---------- 5. Partage source RF ----------
Say ""; Say "--- 5. PARTAGE SOURCE RF : $SourceShare ---"
if (Test-Path $SourceShare) {
    $dirs = @(Get-ChildItem -Path $SourceShare -Directory | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' })
    Say "Dossiers dates : $($dirs.Count)"
    Say "Heure de creation des dossiers (repartition) :"
    $dirs | Group-Object { "{0:00}h" -f $_.CreationTime.Hour } | Sort-Object Name | ForEach-Object { Say ("   {0}  x{1}" -f $_.Name, $_.Count) }
    Say "10 derniers dossiers (creation | modification | nb fichiers) :"
    $dirs | Sort-Object Name -Descending | Select-Object -First 10 | ForEach-Object {
        $n = @(Get-ChildItem -Path $_.FullName -File -ErrorAction SilentlyContinue).Count
        Say ("   {0}  {1} | {2} | {3}" -f $_.Name, $_.CreationTime.ToString("yyyy-MM-dd HH:mm"), $_.LastWriteTime.ToString("yyyy-MM-dd HH:mm"), $n)
    }
} else { Say "   partage inaccessible depuis ce compte" }

[System.IO.File]::WriteAllText($reportPath, $rep.ToString(), (New-Object System.Text.UTF8Encoding($false)))
Write-Host ""; Write-Host "Rapport ecrit : $reportPath" -ForegroundColor Green
