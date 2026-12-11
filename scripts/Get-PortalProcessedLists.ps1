#Requires -Version 5.1
<#
.SYNOPSIS
  Rapatrie les listes processed du portail (Kudu GET) vers le dossier local
  utilise par le Script Task DATE_EXTRACTION des packages SSIS.

.DESCRIPTION
  - Chemins distants : /site/wwwroot/wwwroot/import/*_processed_files.txt
  - Destination prod par defaut (Connection Manager .dtsx) :
      E:\data-workspace\projectSSIS\Export\historique-files-transfered
  - Ecriture atomique : .tmp puis Move-Item -Force
  - Refuse un fichier vide (0 octet)
  - Mode Test : lignes realistes SABC_PF_* sans appeler Kudu

.CODES
  0 = OK | 1 = au moins un echec | 4 = Production sans -ConfirmProduction

.EXAMPLE
  .\Get-PortalProcessedLists.ps1 -Mode Test
.EXAMPLE
  .\Get-PortalProcessedLists.ps1 -Mode Production -ConfirmProduction -NoProxy
#>
[CmdletBinding()]
param(
    [ValidateSet("Test", "Production")][string]$Mode = "Test",
    [switch]$ConfirmProduction,
    [switch]$NoProxy,
    [string]$SecretTarget = "kudu-prod.cred",
    [string]$KuduUser = "",
    [string]$KuduHost = "sabcazupfap101.scm.azurewebsites.net",
    [string]$LocalDir = "",
    [string]$RemoteImportDir = "/site/wwwroot/wwwroot/import/",
    [string[]]$PullFiles = @(),
    [int]$RequestTimeoutSec = 60
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

if ($Mode -eq "Production" -and -not $ConfirmProduction) {
    Write-Host "Production : -ConfirmProduction requis." -ForegroundColor Red
    exit 4
}

$scriptPath  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$projectRoot = Split-Path -Parent $scriptPath
$utf8NoBom   = New-Object System.Text.UTF8Encoding($false)

if (-not $LocalDir) {
    if ($Mode -eq "Test") {
        $LocalDir = Join-Path $projectRoot "data\fake-historique-files-transfered"
    } else {
        $LocalDir = "E:\data-workspace\projectSSIS\Export\historique-files-transfered"
    }
}

if (-not (Test-Path -LiteralPath $LocalDir)) {
    New-Item -ItemType Directory -Path $LocalDir -Force | Out-Null
}

$defaultNames = @(
    "oa_line_processed_files.txt",
    "fa_processed_files.txt",
    "oa_head_processed_files.txt"
)
$names = if ($PullFiles.Count -gt 0) { $PullFiles } else { $defaultNames }
$remoteBase = "/" + ($RemoteImportDir.Trim("/") + "/")

function Write-HostLog {
    param([string]$Message, [string]$Color = "White")
    $lvl = switch ($Color) {
        "Red"    { "ERREUR" }
        "Green"  { "SUCCES" }
        "Yellow" { "ATTENTE" }
        default  { "INFO" }
    }
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $lvl, $Message
    Write-Host $line -ForegroundColor $Color
}

function Save-Atomic {
    param([string]$DestPath, [byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) {
        throw "Contenu vide (0 octet) - refuse"
    }
    $tmp = "$DestPath.tmp"
    if (Test-Path -LiteralPath $tmp) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    [IO.File]::WriteAllBytes($tmp, $Bytes)
    $tmpLen = (Get-Item -LiteralPath $tmp).Length
    if ($tmpLen -le 0) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Fichier temporaire vide apres ecriture"
    }
    Move-Item -LiteralPath $tmp -Destination $DestPath -Force
}

Write-HostLog "========================================"
Write-HostLog ("Get-PortalProcessedLists Mode={0}" -f $Mode)
Write-HostLog ("LocalDir={0}" -f $LocalDir)
Write-HostLog ("Fichiers={0}" -f ($names -join ", "))

$ok = 0
$fail = 0

# ---------- MODE TEST ----------
if ($Mode -eq "Test") {
    foreach ($name in $names) {
        $path = Join-Path $LocalDir $name
        try {
            if ($name -match "fa_processed") {
                $content = @(
                    "SABC_PF_FACTURES_20251102_070352.csv",
                    "SABC_PF_FACTURES_20251101_063011.csv"
                )
            } elseif ($name -match "oa_line") {
                $content = @(
                    "SABC_PF_OA_LINES_20251102_071015.csv",
                    "SABC_PF_OA_LINES_20251030_065500.csv"
                )
            } elseif ($name -match "oa_head") {
                $content = @(
                    "SABC_PF_OA_HEADS_20251102_070800.csv",
                    "SABC_PF_OA_HEADS_20251029_061200.csv"
                )
            } else {
                $content = @(
                    "SABC_PF_FACTURES_20251102_070352.csv",
                    "SABC_PF_OA_LINES_20251102_071015.csv"
                )
            }
            $text = ($content -join "`r`n") + "`r`n"
            $bytes = $utf8NoBom.GetBytes($text)
            Save-Atomic -DestPath $path -Bytes $bytes
            Write-HostLog ("TEST OK : {0} ({1} octets) -> {2}" -f $name, $bytes.Length, $path) "Green"
            $ok++
        } catch {
            Write-HostLog ("TEST ECHEC {0} : {1}" -f $name, $_.Exception.Message) "Red"
            $fail++
        }
    }
    Write-HostLog ("Rapatriement TEST : ok={0} fail={1}" -f $ok, $fail)
    exit $(if ($fail -gt 0) { 1 } else { 0 })
}

# ---------- MODE PRODUCTION ----------
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$getSecrets = Join-Path $scriptPath "Get-Secrets.ps1"
if (-not (Test-Path -LiteralPath $getSecrets)) {
    Write-HostLog ("Get-Secrets.ps1 introuvable : {0}" -f $getSecrets) "Red"
    exit 1
}

$cred = & $getSecrets -TargetName $SecretTarget
if (-not $cred) {
    Write-HostLog ("Aucun secret pour {0}" -f $SecretTarget) "Red"
    exit 1
}

$user = if ($KuduUser) { $KuduUser } else { $cred.UserName }
if ($user -like '*\*') {
    $user = $user.Substring($user.LastIndexOf('\') + 1)
}

$handler = New-Object System.Net.Http.HttpClientHandler
if ($NoProxy) { $handler.UseProxy = $false }
$client = New-Object System.Net.Http.HttpClient($handler)
$client.Timeout = [TimeSpan]::FromSeconds($RequestTimeoutSec)

$plain = $cred.GetNetworkCredential().Password
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${user}:${plain}"))
$plain = $null
$client.DefaultRequestHeaders.Authorization =
    [Net.Http.Headers.AuthenticationHeaderValue]::new("Basic", $b64)
$client.DefaultRequestHeaders.UserAgent.ParseAdd("SABC-GetPortalLists/1.1")

try {
    $pre = $client.GetAsync("https://$KuduHost/api/vfs/site/").GetAwaiter().GetResult()
    $pc = [int]$pre.StatusCode
    $pre.Dispose()
    if ($pc -eq 401 -or $pc -eq 403) { throw "Auth Kudu refusee HTTP $pc" }
    if ($pc -lt 200 -or $pc -ge 300) { throw "Preflight Kudu HTTP $pc" }
    Write-HostLog "Preflight Kudu OK"

    foreach ($name in $names) {
        $remotePath = $remoteBase + $name
        $uri = "https://$KuduHost/api/vfs$remotePath"
        $dest = Join-Path $LocalDir $name
        try {
            Write-HostLog ("GET {0}" -f $uri)
            $resp = $client.GetAsync($uri).GetAwaiter().GetResult()
            if (-not $resp.IsSuccessStatusCode) {
                $code = [int]$resp.StatusCode
                $resp.Dispose()
                throw "HTTP $code"
            }
            $bytes = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            $resp.Dispose()

            if ($null -eq $bytes -or $bytes.Length -eq 0) {
                throw "Contenu vide (0 octet) - refuse"
            }

            Save-Atomic -DestPath $dest -Bytes $bytes
            Write-HostLog ("OK GET {0} ({1} octets) -> {2}" -f $name, $bytes.Length, $dest) "Green"
            $ok++
        } catch {
            Write-HostLog ("ECHEC GET {0} : {1}" -f $name, $_.Exception.Message) "Red"
            $fail++
            $tmp = "$dest.tmp"
            if (Test-Path -LiteralPath $tmp) {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
        }
    }
}
catch {
    Write-HostLog ("ERREUR GENERALE : {0}" -f $_.Exception.Message) "Red"
    $fail++
}
finally {
    if ($client) { try { $client.Dispose() } catch {} }
}

Write-HostLog ("Rapatriement : ok={0} fail={1}" -f $ok, $fail)
exit $(if ($fail -gt 0) { 1 } else { 0 })