#Requires -Version 5.1
<#
.SYNOPSIS
    Archive mensuelle des fichiers RF - Mode Azure OU Mode local.
.DESCRIPTION
    - Mode distant (defaut) : /site/wwwroot/wwwroot/files/rf/ -> /site/archive-rf/
    - Mode local (-LocalPath) : dossier local -> archive-rf/YYYY-MM/ cote a cote
    - Aucune suppression, idempotent, JSONL, verrou unique.

.PARAMETER LocalPath
    Dossier local a archiver (ex: data\fake-portal\rf). Si specifie,
    ignore Kudu et les secrets DPAPI.

.PARAMETER ForceLocal
    En mode -LocalPath, force le deplacement reel (sinon DryRun).

.EXAMPLE
    # Test DryRun sur les fichiers locaux (aucun deplacement)
    .\Archive-RF.ps1 -LocalPath "C:\Projets\supervision-m3-portail\data\fake-portal\rf" -RetentionDays 0

.EXAMPLE
    # Deplacement reel local (test complet)
    .\Archive-RF.ps1 -LocalPath "C:\Projets\supervision-m3-portail\data\fake-portal\rf" -RetentionDays 0 -ForceLocal

.EXAMPLE
    # Mode Azure (production)
    .\Archive-RF.ps1 -Mode Production -ConfirmProduction -RetentionDays 90
#>
[CmdletBinding()]
param(
    [ValidateSet("Test","Production")][string]$Mode = "Test",
    [switch]$ConfirmProduction,
    [ValidateRange(0, 3650)][int]$RetentionDays = 90,
    [string]$ArchiveDir = "archive-rf",
    [switch]$DryRun,
    [switch]$NoProxy,
    [int]$RequestTimeoutSec = 120,
    [string]$SecretTarget = "kudu-prod.cred",
    # --- MODE LOCAL ---
    [string]$LocalPath = "",
    [switch]$ForceLocal
)

$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"

# --- Mode local : force Test, DryRun sauf si -ForceLocal ---
$isLocalMode = [bool]$LocalPath
if ($isLocalMode) {
    $Mode = "Test"
    if (-not $ForceLocal) { $DryRun = $true }
    Write-Host "Mode LOCAL : path=$LocalPath | DryRun=$DryRun" -ForegroundColor Cyan
}

if ($Mode -eq "Production" -and -not $ConfirmProduction) {
    Write-Host "Mode Production : ajoute -ConfirmProduction." -ForegroundColor Red
    exit 4
}
if ($Mode -eq "Test" -and -not $DryRun -and -not $isLocalMode) { $DryRun = $true }

# ============================================================
# CHEMINS ET CONFIG
# ============================================================
$scriptPath  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$projectRoot = Split-Path -Parent $scriptPath
$logDir      = Join-Path $projectRoot "data\logs"
$secretDir   = Join-Path $projectRoot "data\secrets"

if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

# --- Mode distant : verifier secret AVANT toute connexion ---
if (-not $isLocalMode) {
    $secretFile = Join-Path $secretDir "$SecretTarget.cred"
    if (-not (Test-Path -LiteralPath $secretFile)) {
        Write-Host ""
        Write-Host "ERREUR : secret introuvable : $secretFile" -ForegroundColor Red
        Write-Host ""
        Write-Host "Deux solutions :" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  1) Creer avec les vraies credentials publish :" -ForegroundColor Cyan
        Write-Host "     .\Setup-Secrets.ps1 -TargetName `"$SecretTarget`"" -ForegroundColor White
        Write-Host ""
        Write-Host "  2) Tester en local (sans Azure) :" -ForegroundColor Cyan
        Write-Host "     .\Archive-RF.ps1 -LocalPath `"$projectRoot\data\fake-portal\rf`" -RetentionDays 0" -ForegroundColor White
        Write-Host ""
        exit 3
    }
}

$runId    = [guid]::NewGuid().ToString()
$runStart = Get-Date
$logPath  = Join-Path $logDir "Archive-RF.log"
$eventPath = Join-Path $logDir "archive-events.jsonl"
$lockPath = Join-Path $logDir ("Archive-RF_{0}.lock" -f $Mode)
$lockInfoPath = Join-Path $logDir ("Archive-RF_{0}.lock.info" -f $Mode)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$kuduHost    = "sabcazupfap101.scm.azurewebsites.net"
$rfPath      = "/site/wwwroot/wwwroot/files/rf"
$archiveRoot = "/site/$ArchiveDir"
$cutoff      = (Get-Date).AddDays(-$RetentionDays).Date
$maxLogSizeMB = 10
$logRetentionDays = 180

$script:exitCode = 0; $script:runError = ""
$script:scanned = 0; $script:eligible = 0; $script:archived = 0; $script:failed = 0
$script:method = if ($isLocalMode) { "local" } else { "?" }

# ============================================================
# UTILITAIRES
# ============================================================
function Add-TextToFile {
    param([string]$Path, [string]$Text)
    for ($i = 1; $i -le 10; $i++) {
        try {
            $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            try { $b = $utf8NoBom.GetBytes($Text); $fs.Write($b, 0, $b.Length); $fs.Flush() }
            finally { $fs.Dispose() }
            return $true
        } catch { Start-Sleep -Milliseconds 300 }
    }
    return $false
}

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    [void](Add-TextToFile -Path $logPath -Text ($line + "`r`n"))
    switch ($Level) {
        "ERREUR"  { Write-Host $line -ForegroundColor Red }
        "SUCCES"  { Write-Host $line -ForegroundColor Green }
        "ATTENTE" { Write-Host $line -ForegroundColor Yellow }
        "ALERTE"  { Write-Host $line -ForegroundColor Magenta }
        default   { Write-Host $line }
    }
}

function Write-Event {
    param([string]$EventType, [hashtable]$Data = @{})
    try {
        $e = [ordered]@{
            event_id = [guid]::NewGuid().ToString(); timestamp = (Get-Date -Format "o")
            event_type = $EventType; run_id = $runId; flow = "RF-ARCHIVE"; mode = $Mode
            host = $(if ($isLocalMode) { "local" } else { $kuduHost })
        }
        foreach ($k in $Data.Keys) { $e[$k] = $Data[$k] }
        [void](Add-TextToFile -Path $eventPath -Text (($e | ConvertTo-Json -Compress) + "`n"))
    } catch { }
}

function Get-ErrorText {
    param($Exception)
    $m = New-Object System.Collections.Generic.List[string]
    $e = $Exception
    while ($null -ne $e) {
        if ($e.Message -and -not $m.Contains($e.Message)) { $m.Add($e.Message) }
        $e = $e.InnerException
    }
    if ($m.Count -eq 0) { return "Erreur inconnue" }
    return (($m -join ' | ') -replace '\s*\r?\n\s*', ' | ')
}

function Rotate-LogIfNeeded {
    param([string]$Path, [int]$MaxSizeMB = 10)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if (((Get-Item -LiteralPath $Path).Length / 1MB) -lt $MaxSizeMB) { return }
    $arch = "$Path.$(Get-Date -Format 'yyyyMMdd-HHmmss').zip"
    Compress-Archive -LiteralPath $Path -DestinationPath $arch -Force
    Remove-Item -LiteralPath $Path -Force
}

function Remove-OldFiles {
    param([string]$Dir, [string]$Filter, [int]$Days)
    Get-ChildItem -LiteralPath $Dir -Filter $Filter -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$Days) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Test-Eligible {
    param([string]$Name)
    if ($Name -notmatch '^(?<d>\d{4}-\d{2}-\d{2})_.+\.(pdf|tif)$') { return $false }
    try { $dt = [datetime]::ParseExact($Matches['d'], 'yyyy-MM-dd', $null) } catch { return $false }
    return ($dt -lt $cutoff)
}

function Get-MonthFromName {
    param([string]$Name)
    if ($Name -match '^(\d{4}-\d{2})-\d{2}_.*$') { return $Matches[1] }
    return "inconnu"
}

# ============================================================
# MODE LOCAL
# ============================================================
function Start-ArchiveLocal {
    Write-Log ("MODE LOCAL | Path={0} | Retention={1}j | Cutoff={2:yyyy-MM-dd} | DryRun={3}" -f `
        $LocalPath, $RetentionDays, $cutoff, $DryRun)

    if (-not (Test-Path -LiteralPath $LocalPath)) {
        throw "Dossier introuvable : $LocalPath"
    }

    $localArchiveRoot = Join-Path (Split-Path -Parent $LocalPath) $ArchiveDir
    Write-Log "Destination archive : $localArchiveRoot"

    # Listing
    $files = @(Get-ChildItem -LiteralPath $LocalPath -File -ErrorAction SilentlyContinue)
    $script:scanned = $files.Count
    Write-Log "$($script:scanned) fichier(s) dans $LocalPath"

    # Filtrer eligible
    $eligible = @()
    foreach ($f in $files) {
        if (Test-Eligible -Name $f.Name) {
            $eligible += [pscustomobject]@{
                Name = $f.Name; Month = (Get-MonthFromName -Name $f.Name)
                FullName = $f.FullName; Size = $f.Length
                Date = [datetime]::ParseExact(($f.Name -replace '^(\d{4}-\d{2}-\d{2})_.*$', '$1'), 'yyyy-MM-dd', $null)
            }
        }
    }
    $script:eligible = $eligible.Count
    Write-Log "$($script:eligible) fichier(s) eligible(s) (> $RetentionDays jours)"

    Write-Event "archive_start" @{
        retention_days = $RetentionDays; cutoff_date = $cutoff.ToString('yyyy-MM-dd')
        scanned = $script:scanned; eligible = $script:eligible; method = "local"; dry_run = [bool]$DryRun
        local_path = $LocalPath; local_archive = $localArchiveRoot
    }

    if ($DryRun) {
        foreach ($e in $eligible) {
            Write-Log ("[DRY-RUN] deplacerait {0} -> {1}\{2}\{0}" -f $e.Name, $localArchiveRoot, $e.Month) "ATTENTE"
        }
        Write-Log "DRY-RUN : aucun deplacement effectue." "ATTENTE"
        return
    }

    # Deplacement reel
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($e in $eligible) {
        $fileSw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $dstDir = Join-Path $localArchiveRoot $e.Month
            if (-not (Test-Path -LiteralPath $dstDir)) {
                New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
            }
            $dstFile = Join-Path $dstDir $e.Name
            Move-Item -LiteralPath $e.FullName -Destination $dstFile -Force
            $script:archived++
            $ms = [int]$fileSw.ElapsedMilliseconds
            Write-Log ("[{0}/{1}] ARCHIVE {2} -> {3}\{2} ({4:N0} Ko, {5} ms)" -f `
                $script:archived, $script:eligible, $e.Name, $e.Month, ($e.Size/1KB), $ms) "SUCCES"
            Write-Event "file_archived" @{
                status = "succes"; file_name = $e.Name; folder_month = $e.Month
                file_size = $e.Size; duration_ms = $ms; method = "local"
                archive_path = "$localArchiveRoot\$($e.Month)\$($e.Name)"
            }
        } catch {
            $script:failed++
            $err = Get-ErrorText $_.Exception
            Write-Log ("ECHEC {0} : {1}" -f $e.Name, $err) "ERREUR"
            Write-Event "file_archived" @{
                status = "echec"; file_name = $e.Name; folder_month = $e.Month
                file_size = $e.Size; error_message = $err; method = "local"
            }
            if ($script:exitCode -eq 0) { $script:exitCode = 1 }
        }
    }

    $totalMs = [int]$sw.ElapsedMilliseconds
    Write-Log "========================================"
    if ($script:failed -eq 0) {
        Write-Log ("ARCHIVAGE LOCAL TERMINE : {0}/{1} fichiers en {2:N1} s" -f `
            $script:archived, $script:eligible, ($totalMs/1000.0)) "SUCCES"
    } else {
        Write-Log ("ARCHIVAGE LOCAL PARTIEL : {0} deplaces, {1} echoue(s)" -f `
            $script:archived, $script:failed) "ALERTE"
    }
}

# ============================================================
# MODE AZURE (Kudu)
# ============================================================
function Get-KuduClient {
    $cred = & (Join-Path $scriptPath "Get-Secrets.ps1") -TargetName $SecretTarget
    $user = $cred.UserName
    if ($user -like '*\*') { $user = $user.Substring($user.LastIndexOf('\') + 1) }
    $handler = New-Object System.Net.Http.HttpClientHandler
    if ($NoProxy) { $handler.UseProxy = $false }
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($RequestTimeoutSec)
    $plain = $cred.GetNetworkCredential().Password
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(("{0}:{1}" -f $user, $plain)))
    $plain = $null
    $client.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Basic', $b64)
    $client.DefaultRequestHeaders.UserAgent.ParseAdd('SABC-ArchiveRF/1.2')
    return $client
}

function Test-Preflight {
    param($Client)
    for ($try = 1; $try -le 3; $try++) {
        try {
            $resp = $Client.GetAsync("https://$kuduHost/api/vfs/site/").GetAwaiter().GetResult()
            $code = [int]$resp.StatusCode; $resp.Dispose()
            Write-Log ("PREFLIGHT (essai {0}) : HTTP {1}" -f $try, $code)
            if ($code -ge 200 -and $code -lt 300) { return $true }
            if ($code -eq 401 -or $code -eq 403) {
                $script:runError = "Auth refusee (HTTP $code)"
                return $false
            }
        } catch { Write-Log ("PREFLIGHT (essai {0}) : {1}" -f $try, (Get-ErrorText $_.Exception)) "ERREUR" }
        if ($try -lt 3) { Start-Sleep -Seconds (5 * $try) }
    }
    return $false
}

function Test-CommandApi {
    param($Client)
    try {
        $body = @{ command = "cmd /c echo ok"; dir = "site" } | ConvertTo-Json -Compress
        $content = New-Object System.Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json')
        $resp = $Client.PostAsync("https://$kuduHost/api/command", $content).GetAwaiter().GetResult()
        $code = [int]$resp.StatusCode; $resp.Dispose()
        Write-Log "API Command Kudu : HTTP $code"
        return ($code -ge 200 -and $code -lt 300)
    } catch {
        Write-Log "API Command indisponible : $(Get-ErrorText $_.Exception)" "ATTENTE"
        return $false
    }
}

function Get-RfListing {
    param($Client)
    $resp = $Client.GetAsync("https://$kuduHost/api/vfs$rfPath/").GetAwaiter().GetResult()
    if (-not $resp.IsSuccessStatusCode) { throw "Listing /rf/ HTTP $([int]$resp.StatusCode)" }
    $json = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult(); $resp.Dispose()
    return ($json | ConvertFrom-Json)
}

function Move-ViaCommand {
    param($Client, [string]$Name, [string]$Month)
    $src = "D:\home\site\wwwroot\wwwroot\files\rf\$Name"
    $dstDir = "D:\home\site\$ArchiveDir\$Month"
    $dst = "$dstDir\$Name"
    $cmd = @"
`$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath '$dstDir')) { New-Item -ItemType Directory -Force -Path '$dstDir' | Out-Null }
Move-Item -LiteralPath '$src' -Destination '$dst' -Force
"@
    $body = @{ command = "powershell -NoProfile -Command `"$cmd`""; dir = "site" } | ConvertTo-Json -Compress
    $content = New-Object System.Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json')
    $resp = $Client.PostAsync("https://$kuduHost/api/command", $content).GetAwaiter().GetResult()
    $respBody = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    $code = [int]$resp.StatusCode; $resp.Dispose()
    if ($code -lt 200 -or $code -ge 300) { throw "Command API HTTP $code : $respBody" }
    try {
        $r = $respBody | ConvertFrom-Json
        if ($r.ExitCode -and [int]$r.ExitCode -ne 0) { throw "Command ExitCode $($r.ExitCode) : $($r.Error)" }
    } catch { }
}

function Move-ViaVfs {
    param($Client, [string]$Name, [string]$Month)
    $srcUri = "https://$kuduHost/api/vfs$rfPath/$([Uri]::EscapeDataString($Name))"
    $dstUri = "https://$kuduHost/api/vfs/site/$ArchiveDir/$Month/$([Uri]::EscapeDataString($Name))"

    $get = $Client.GetAsync($srcUri).GetAwaiter().GetResult()
    if (-not $get.IsSuccessStatusCode) {
        $c = [int]$get.StatusCode; $get.Dispose(); throw "GET source HTTP $c"
    }
    $bytes = $get.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult(); $get.Dispose()

    $content = New-Object System.Net.Http.ByteArrayContent(,$bytes)
    $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
    $putReq = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Put, $dstUri)
    $putReq.Content = $content
    [void]$putReq.Headers.TryAddWithoutValidation('If-Match', '*')
    $put = $Client.SendAsync($putReq).GetAwaiter().GetResult()
    $pc = [int]$put.StatusCode; $put.Dispose(); $putReq.Dispose()
    if ($pc -lt 200 -or $pc -ge 300) { throw "PUT archive HTTP $pc" }

    $del = $Client.DeleteAsync($srcUri).GetAwaiter().GetResult()
    $dc = [int]$del.StatusCode; $del.Dispose()
    if ($dc -lt 200 -or $dc -ge 300) { throw "DELETE source HTTP $dc" }
}

function Start-ArchiveRemote {
    Write-Log ("MODE AZURE | Retention={0}j | Cutoff={1:yyyy-MM-dd} | DryRun={2} | Archive=/{3}/" -f `
        $RetentionDays, $cutoff, $DryRun, $ArchiveDir)

    $client = Get-KuduClient
    if (-not (Test-Preflight -Client $client)) {
        $script:exitCode = 6; Write-Log $script:runError "ERREUR"; $client.Dispose(); return
    }

    if (Test-CommandApi -Client $client) {
        $script:method = "command"
        Write-Log "Strategie : API Command Kudu" "SUCCES"
    } else {
        $script:method = "vfs"
        Write-Log "Strategie : API VFS (fallback)" "ATTENTE"
    }

    Write-Log "Listing de $rfPath ..."
    $listing = Get-RfListing -Client $client
    $files = @($listing | Where-Object { $_.name -and -not $_.isDirectory })
    $script:scanned = $files.Count
    Write-Log "$($script:scanned) fichier(s)"

    $eligible = @()
    foreach ($f in $files) {
        if (Test-Eligible -Name $f.name) {
            $eligible += [pscustomobject]@{
                Name = $f.name; Month = (Get-MonthFromName -Name $f.name)
                Date = [datetime]::ParseExact(($f.name -replace '^(\d{4}-\d{2}-\d{2})_.*$', '$1'), 'yyyy-MM-dd', $null)
                Size = $f.size
            }
        }
    }
    $script:eligible = $eligible.Count
    Write-Log "$($script:eligible) eligible(s)"

    Write-Event "archive_start" @{
        retention_days = $RetentionDays; cutoff_date = $cutoff.ToString('yyyy-MM-dd')
        scanned = $script:scanned; eligible = $script:eligible; method = $script:method; dry_run = [bool]$DryRun
    }

    if ($DryRun) {
        foreach ($e in $eligible) {
            Write-Log ("[DRY-RUN] archiverait {0} -> /{1}/{2}/{0}" -f $e.Name, $ArchiveDir, $e.Month) "ATTENTE"
        }
        Write-Log "DRY-RUN termine." "ATTENTE"
        $client.Dispose(); return
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($e in $eligible) {
        $fileSw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            if ($script:method -eq "command") {
                Move-ViaCommand -Client $client -Name $e.Name -Month $e.Month
            } else {
                Move-ViaVfs -Client $client -Name $e.Name -Month $e.Month
            }
            $script:archived++
            $ms = [int]$fileSw.ElapsedMilliseconds
            Write-Log ("[{0}/{1}] ARCHIVE {2} -> /{3}/{4}/ ({5:N0} Ko, {6} ms)" -f `
                $script:archived, $script:eligible, $e.Name, $ArchiveDir, $e.Month, ($e.Size/1KB), $ms) "SUCCES"
            Write-Event "file_archived" @{
                status = "succes"; file_name = $e.Name; folder_month = $e.Month
                file_size = $e.Size; duration_ms = $ms; method = $script:method
                archive_path = "/site/$ArchiveDir/$($e.Month)/$($e.Name)"
            }
        } catch {
            $script:failed++
            $err = Get-ErrorText $_.Exception
            Write-Log ("ECHEC {0} : {1}" -f $e.Name, $err) "ERREUR"
            Write-Event "file_archived" @{
                status = "echec"; file_name = $e.Name; folder_month = $e.Month
                file_size = $e.Size; error_message = $err; method = $script:method
            }
            if ($script:exitCode -eq 0) { $script:exitCode = 1 }
        }
    }

    $totalMs = [int]$sw.ElapsedMilliseconds
    Write-Log "========================================"
    if ($script:failed -eq 0) {
        Write-Log ("ARCHIVAGE AZURE TERMINE : {0}/{1} en {2:N1} s (methode : {3})" -f `
            $script:archived, $script:eligible, ($totalMs/1000.0), $script:method) "SUCCES"
    } else {
        Write-Log ("ARCHIVAGE AZURE PARTIEL : {0} deplaces, {1} echoue(s)" -f `
            $script:archived, $script:failed) "ALERTE"
    }
    $client.Dispose()
}

# ============================================================
# LANCEMENT
# ============================================================
try {
    Rotate-LogIfNeeded -Path $logPath -MaxSizeMB $maxLogSizeMB
    Remove-OldFiles -Dir $logDir -Filter "Archive-RF.log.*.zip" -Days $logRetentionDays
} catch { }

Write-Log "========================================"
Write-Log "DEBUT ARCHIVAGE RF (mode $Mode, run $runId, PID $PID, local=$isLocalMode)"
Write-Log "========================================"

$lockStream = $null; $hasLock = $false
try {
    try {
        $lockStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $hasLock = $true
    } catch [System.IO.IOException] { $hasLock = $false }

    if (-not $hasLock) {
        $holder = "?"
        try { $holder = [System.IO.File]::ReadAllText($lockInfoPath) } catch { }
        Write-Log "Autre instance en cours, abandon. ($holder)" "ATTENTE"
        $script:exitCode = 5
    } else {
        [System.IO.File]::WriteAllText($lockInfoPath, ("PID {0} | {1} | {2} | local={3}" -f `
            $PID, [Security.Principal.WindowsIdentity]::GetCurrent().Name, $runStart.ToString('yyyy-MM-dd HH:mm:ss'), $isLocalMode))
        if ($isLocalMode) { Start-ArchiveLocal } else { Start-ArchiveRemote }
    }
}
catch {
    $script:exitCode = 2; $script:runError = Get-ErrorText $_.Exception
    Write-Log "ERREUR GENERALE : $($script:runError)" "ERREUR"
    Write-Log "Emplacement : $($_.InvocationInfo.PositionMessage -replace '\s*\r?\n\s*', ' ')" "ERREUR"
}
finally {
    if ($hasLock) {
        $status = switch ($script:exitCode) { 0 { "ok" } 1 { "partiel" } default { "erreur" } }
        Write-Event "archive_end" @{
            status = $status; exit_code = $script:exitCode; scanned = $script:scanned
            eligible = $script:eligible; archived = $script:archived; failed = $script:failed
            method = $script:method; total_duration_ms = [int]((Get-Date) - $runStart).TotalMilliseconds
        }
    }
    if ($null -ne $lockStream) { try { $lockStream.Dispose() } catch { } }
    Write-Log "FIN ARCHIVAGE (code $($script:exitCode))"
    Write-Log "========================================"
}

exit $script:exitCode