#Requires -Version 5.1
<#
.SYNOPSIS
  Transport des exports SSIS (CSV) vers le portail Azure via Kudu VFS - v1.4.2
  Flux : OA_HEADS, OA_LINES, FACTURES, FOURNISSEURS, OPERATEURS

.DESCRIPTION
  outbox -> SHA-256 -> PUT Kudu /import (workers) -> HEAD strict -> JSONL -> archive
  - Fichiers incomplets ignores (taille 0 ou LastWriteTime trop recent)
  - HEAD obligatoire (sauf -NoVerifyAfterPut)
  - HTTP 401/403/413 non rejouables (Fatal)
  - Uniquement .csv
  - Rotation log ~20 Mo
  - Pull : Get-PortalProcessedLists.ps1 (script separe)

.CODES
  0 ok | 1 partiel | 2 erreur | 3 arret | 4 autre instance

.EXAMPLE
.\Transfert-SSIS.ps1 -AllFlows

#>
[CmdletBinding()]
param(
    [string[]]$Flow = @(),
    [switch]$AllFlows,
    [switch]$ForceReprocess,
    [int]$MaxFiles = 0,
    [ValidateRange(1, 12)][int]$Workers = 4,
    [ValidateRange(1, 10)][int]$MaxAttempts = 6,
    [int]$RequestTimeoutSec = 90,
    [int]$MaxRunMinutes = 120,
    [switch]$NoSkipUnchanged,
    [switch]$NoVerifyAfterPut,
    [switch]$NoArchive,
    [switch]$FlatArchive,
    [string]$SecretTarget = "kudu-prod.cred",
    [string]$KuduUser = "",
    [string]$KuduHost = "sabcazupfap101.scm.azurewebsites.net",
    [string]$OutboxRoot = "",
    [string]$ArchiveRoot = "",
    [string]$RemoteImportDir = "/site/wwwroot/wwwroot/import/"
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$AllFlowNames = @("OA_HEADS", "OA_LINES", "FACTURES", "FOURNISSEURS", "OPERATEURS")

$scriptPath  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$projectRoot = Split-Path -Parent $scriptPath
$dataDir     = Join-Path $projectRoot "data"
$logDir      = Join-Path $dataDir "logs"
$stateDir    = Join-Path $dataDir "state"
foreach ($d in @($logDir, $stateDir)) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

if (-not $OutboxRoot) {
    $OutboxRoot = "E:\data-workspace\projectSSIS\Export"
}

if (-not $ArchiveRoot) {
    $ArchiveRoot = "E:\data-workspace\projectSSIS\Export\archive"
}
$flows = if ($AllFlows -or $Flow.Count -eq 0) { $AllFlowNames } else { @($Flow) }
foreach ($f in $flows) {
    if ($AllFlowNames -notcontains $f) {
        throw ("Flux inconnu : {0}. Valides : {1}" -f $f, ($AllFlowNames -join ", "))
    }
}

$runId    = [guid]::NewGuid().ToString()
$runStart = Get-Date
$logPath      = Join-Path $logDir "Transfert-SSIS.log"
$eventPath    = Join-Path $logDir "events-ssis.jsonl"
$manifestPath = Join-Path $stateDir "Manifest-SSIS.tsv"
$lockPath = Join-Path $logDir "TransfertSSIS.lock"
$lockInfoPath = Join-Path $logDir "TransfertSSIS.lock.info"
$utf8NoBom    = New-Object System.Text.UTF8Encoding($false)
$remoteDir    = "/" + ($RemoteImportDir.Trim("/") + "/")

$script:exitCode = 0
$script:success  = 0
$script:failed   = 0
$script:skipped  = 0
$script:archived = 0
$script:queue    = New-Object "System.Collections.Concurrent.ConcurrentQueue[object]"
$script:msgs     = New-Object "System.Collections.Concurrent.ConcurrentQueue[object]"
$script:shared   = [hashtable]::Synchronized(@{ Stop = $false })

function Rotate-LogIfNeeded {
    param([string]$Path, [int]$MaxSizeMB = 20)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        if (((Get-Item -LiteralPath $Path).Length / 1MB) -lt $MaxSizeMB) { return }
        $arch = "$Path.$(Get-Date -Format 'yyyyMMdd-HHmmss').zip"
        Compress-Archive -LiteralPath $Path -DestinationPath $arch -Force
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    } catch {}
}

function Write-Log {
    param([string]$Msg, [string]$Level = "INFO")
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Msg
    try {
        $fs = [IO.File]::Open($logPath, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
        try {
            $b = $utf8NoBom.GetBytes($line + "`r`n")
            $fs.Write($b, 0, $b.Length)
        } finally { $fs.Dispose() }
    } catch {}
    $c = switch ($Level) {
        "ERREUR"  { "Red" }
        "SUCCES"  { "Green" }
        "ATTENTE" { "Yellow" }
        "ALERTE"  { "Magenta" }
        default   { "White" }
    }
    Write-Host $line -ForegroundColor $c
}

function Write-Event {
    param([string]$Type, [hashtable]$Data)
    try {
$e = [ordered]@{
event_id   = [guid]::NewGuid().ToString()
timestamp  = (Get-Date -Format "o")
event_type = $Type
run_id     = $runId
mode       = "Production"
host       = $KuduHost
}

        foreach ($k in $Data.Keys) { $e[$k] = $Data[$k] }
        $line = ($e | ConvertTo-Json -Compress) + "`n"
        $fs = [IO.File]::Open($eventPath, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
        try {
            $b = $utf8NoBom.GetBytes($line)
            $fs.Write($b, 0, $b.Length)
        } finally { $fs.Dispose() }
    } catch {}
}

function Get-PendingFiles {
    param([string]$Root, [string[]]$FlowList)
    $list  = New-Object System.Collections.Generic.List[object]
    $extOk = @(".csv")
    $structured = $false

    foreach ($fl in $FlowList) {
        $flowRoot = Join-Path $Root $fl
        if (-not (Test-Path -LiteralPath $flowRoot)) { continue }
        $structured = $true
        Get-ChildItem -LiteralPath $flowRoot -File -ErrorAction SilentlyContinue |
            Where-Object { $extOk -contains $_.Extension.ToLower() } |
            ForEach-Object {
                $key = "{0}|{1}" -f $fl, $_.Name
                $list.Add([pscustomobject]@{
                    Flow = $fl; Key = $key; Name = $_.Name
                    FullName = $_.FullName; Size = $_.Length
                })
            }
    }

    if (-not $structured -and (Test-Path -LiteralPath $Root)) {
        Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue |
            Where-Object { $extOk -contains $_.Extension.ToLower() } |
            ForEach-Object {
                $fl = "FACTURES"
                $n  = $_.Name.ToUpperInvariant()
                if ($n -match "OA_HEAD|OAHEAD") { $fl = "OA_HEADS" }
                elseif ($n -match "OA_LINE|OALINE") { $fl = "OA_LINES" }
                elseif ($n -match "FOURNISSEUR") { $fl = "FOURNISSEURS" }
                elseif ($n -match "OPERATEUR") { $fl = "OPERATEURS" }
                elseif ($n -match "FACTURE") { $fl = "FACTURES" }
                if ($FlowList -notcontains $fl) { return }
                $key = "{0}|{1}" -f $fl, $_.Name
                $list.Add([pscustomobject]@{
                    Flow = $fl; Key = $key; Name = $_.Name
                    FullName = $_.FullName; Size = $_.Length
                })
            }
        if ($list.Count -gt 0) {
            Write-Log ("Outbox plat detecte : {0} fichier(s)" -f $list.Count) "ATTENTE"
        }
    }
    return $list
}

function Test-FileStable {
    param([string]$Path)
    try {
        $f = Get-Item -LiteralPath $Path -ErrorAction Stop
        if ($f.Length -le 0) { return $false }
# aucune attente basée sur l'âge du fichier
        Start-Sleep -Milliseconds 200
        $f2 = Get-Item -LiteralPath $Path -ErrorAction Stop
        if ($f2.Length -ne $f.Length) { return $false }
        return $true
    } catch {
        return $false
    }
}

function Add-Done {
    param(
        [string]$Flow,
        [string]$Key
    )

    $doneFile = Join-Path $logDir ("Fichiers-{0}.txt" -f $Flow)

    Add-Content -Path $doneFile -Value $Key -Encoding UTF8
}
function Move-ToArchive {
    param($Item)
    if ($NoArchive) { return }
    if (-not (Test-Path -LiteralPath $Item.FullName)) { return }
    $destDir = if ($FlatArchive) { $ArchiveRoot } else { Join-Path $ArchiveRoot $Item.Flow }
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }
    $dest = Join-Path $destDir $Item.Name
    if (Test-Path -LiteralPath $dest) {
        $dest = Join-Path $destDir ("{0}_{1}{2}" -f `
            [IO.Path]::GetFileNameWithoutExtension($Item.Name),
            (Get-Date -Format "yyyyMMddHHmmss"),
            [IO.Path]::GetExtension($Item.Name))
    }
    Move-Item -LiteralPath $Item.FullName -Destination $dest -Force
    $script:archived++
}

function Get-KuduClient {
    $getSecrets = Join-Path $scriptPath "Get-Secrets.ps1"
    if (-not (Test-Path -LiteralPath $getSecrets)) {
        throw ("Get-Secrets.ps1 introuvable : {0}" -f $getSecrets)
    }
    $cred = & $getSecrets -TargetName $SecretTarget
    if (-not $cred) { throw ("Aucun secret pour {0}" -f $SecretTarget) }
    $user = if ($KuduUser) { $KuduUser } else { $cred.UserName }
    if ($user -like '*\*') {
        $user = $user.Substring($user.LastIndexOf('\') + 1)
    }
    # ============================================================
# CONNEXION KUDU DIRECTE
# ============================================================

$plain = $cred.GetNetworkCredential().Password
$b64 = [Convert]::ToBase64String(
    [Text.Encoding]::UTF8.GetBytes("${user}:${plain}")
)
$plain = $null

function New-KuduClient {
    param(
        [bool]$UseProxy,
        [string]$AuthB64
    )

    $handler = New-Object System.Net.Http.HttpClientHandler

    if (-not $UseProxy) {
        $handler.UseProxy = $false
    }

    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($RequestTimeoutSec)

    $client.DefaultRequestHeaders.Authorization =
        [Net.Http.Headers.AuthenticationHeaderValue]::new(
            "Basic",
            $AuthB64
        )

    $client.DefaultRequestHeaders.UserAgent.ParseAdd(
        "SABC-TransfertSSIS/1.4.2"
    )

    return $client
}

$client = $null

# Mode forcé par paramètre
Write-Log "MODE RESEAU : connexion directe"

$client = New-KuduClient `
    -UseProxy $false `
    -AuthB64 $b64

return $client
}

function Receive-Message {
    param($m, [int]$Index, [int]$Total)
    if ($m.Fatal) {
        $script:shared.Stop = $true
        $script:failed++
        if ($script:exitCode -eq 0) { $script:exitCode = 2 }
        Write-Log ("[{0}/{1}] FATAL {2} {3} : {4}" -f $Index, $Total, $m.Flow, $m.Name, $m.Error) "ERREUR"
        Write-Event "file_attempt" @{
            flow = $m.Flow; file_name = $m.Name; status = "echec"; file_size = $m.Size
            error_message = $m.Error; fatal = $true; worker = $m.Worker
        }
        return
    }
    if ($m.Status -eq "succes" -and -not $m.Skip) {
        $script:success++
        Add-Done -Flow $m.Flow -Key $m.Key
        $utc = (Get-Date).ToUniversalTime().ToString("o")
        $mline = "{0}`t{1}`t{2}`t{3}`n" -f $m.Name, $m.Checksum, $m.Size, $utc
        $fs = [IO.File]::Open($manifestPath, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
        try {
            $b = $utf8NoBom.GetBytes($mline)
            $fs.Write($b, 0, $b.Length)
        } finally { $fs.Dispose() }
        Write-Log ("[{0}/{1}] SUCCES {2} {3} ({4} Ko, {5} ms, w{6})" -f `
            $Index, $Total, $m.Flow, $m.Name, [math]::Round($m.Size / 1KB, 1), $m.DurationMs, $m.Worker) "SUCCES"
        Write-Event "file_attempt" @{
            flow = $m.Flow; file_name = $m.Name; status = "succes"; file_size = $m.Size
            checksum = $m.Checksum; attempt_duration_ms = $m.DurationMs
            target_path = $remoteDir; worker = $m.Worker
        }
        Move-ToArchive -Item ([pscustomobject]@{ Flow = $m.Flow; Name = $m.Name; FullName = $m.FullName })
    }
    elseif ($m.Status -eq "ignore") {
        $script:skipped++
        Add-Done -Flow $m.Flow -Key $m.Key
        Write-Log ("[{0}/{1}] SKIP {2} {3} (inchange)" -f $Index, $Total, $m.Flow, $m.Name)
        Write-Event "file_attempt" @{
            flow = $m.Flow; file_name = $m.Name; status = "ignore"
            file_size = $m.Size; checksum = $m.Checksum
        }
        Move-ToArchive -Item ([pscustomobject]@{ Flow = $m.Flow; Name = $m.Name; FullName = $m.FullName })
    }
    else {
        $script:failed++
        if ($script:exitCode -eq 0) { $script:exitCode = 1 }
        Write-Log ("[{0}/{1}] ECHEC {2} {3} : {4}" -f $Index, $Total, $m.Flow, $m.Name, $m.Error) "ERREUR"
        Write-Event "file_attempt" @{
            flow = $m.Flow; file_name = $m.Name; status = "echec"; file_size = $m.Size
            error_message = $m.Error; target_path = $remoteDir; worker = $m.Worker
        }
    }
}

$workerScript = {
    param($Ctx)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        while (-not $Ctx.Shared.Stop) {
            $item = $null
            if (-not $Ctx.Queue.TryDequeue([ref]$item)) {
                Start-Sleep -Milliseconds 100
                continue
            }

            $sw = [Diagnostics.Stopwatch]::StartNew()
            $r = @{
                Kind = "final"; Flow = $item.Flow; Key = $item.Key; Name = $item.Name
                FullName = $item.FullName; Size = $item.Size
                Status = "echec"; Error = ""; Checksum = ""; DurationMs = 0
                RemoteSize = $null; Worker = $Ctx.Index; Skip = $false; Fatal = $false
            }

            try {
                try {
                    $fi = Get-Item -LiteralPath $item.FullName -ErrorAction Stop
                    if ($fi.Length -le 0) { throw "Fichier vide" }
                } catch {
                    $r.Error = "Fichier non lisible / incomplet : $($_.Exception.Message)"
                    $r.DurationMs = [int]$sw.ElapsedMilliseconds
                    $Ctx.Msgs.Enqueue($r)
                    continue
                }

                $bytes = [IO.File]::ReadAllBytes($item.FullName)
                $r.Size = $bytes.Length
                if ($r.Size -le 0) {
                    $r.Error = "Fichier vide apres lecture"
                    $r.DurationMs = [int]$sw.ElapsedMilliseconds
                    $Ctx.Msgs.Enqueue($r)
                    continue
                }
                $r.Checksum = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace("-", "")
                $fp = "{0}|{1}" -f $r.Checksum, $r.Size

                if (-not $Ctx.NoSkipUnchanged -and $Ctx.Manifest.ContainsKey($item.Name) -and $Ctx.Manifest[$item.Name] -eq $fp) {
                    $r.Status = "ignore"; $r.Skip = $true
                    $r.DurationMs = [int]$sw.ElapsedMilliseconds
                    $Ctx.Msgs.Enqueue($r)
                    continue
                }

                $uri = "https://{0}/api/vfs{1}{2}" -f $Ctx.KuduHost, $Ctx.RemoteDir, [Uri]::EscapeDataString($item.Name)
                $ok = $false
                for ($a = 1; $a -le $Ctx.MaxAttempts; $a++) {
                    try {
                        $req = New-Object System.Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Put, $uri)
                        $content = New-Object System.Net.Http.ByteArrayContent(,$bytes)
                        $content.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::new("application/octet-stream")
                        $req.Content = $content
                        [void]$req.Headers.TryAddWithoutValidation("If-Match", "*")
                        $resp = $Ctx.Client.SendAsync($req).GetAwaiter().GetResult()
                        $code = [int]$resp.StatusCode
                        $resp.Dispose(); $req.Dispose()

                        if ($code -in 401, 403, 413) {
                            $r.Error = "HTTP PUT $code (non rejouable)"
                            $r.Fatal = $true
                            break
                        }
                        if ($code -lt 200 -or $code -ge 300) { throw "HTTP PUT $code" }

                        if (-not $Ctx.NoVerifyAfterPut) {
                            $hreq = New-Object System.Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Head, $uri)
                            $hresp = $Ctx.Client.SendAsync($hreq).GetAwaiter().GetResult()
                            $hcode = [int]$hresp.StatusCode
                            if (-not $hresp.IsSuccessStatusCode) {
                                $hresp.Dispose(); $hreq.Dispose()
                                throw "HEAD HTTP $hcode"
                            }
                            $remoteSize = $hresp.Content.Headers.ContentLength
                            $hresp.Dispose(); $hreq.Dispose()
                            if ($null -eq $remoteSize -or [long]$remoteSize -ne $bytes.Length) {
                                throw ("Taille distante {0} != {1}" -f $remoteSize, $bytes.Length)
                            }
                            $r.RemoteSize = [long]$remoteSize
                        }
                        $ok = $true
                        break
                    } catch {
                        $r.Error = $_.Exception.Message
                        if ($r.Fatal) { break }
                        if ($a -lt $Ctx.MaxAttempts) {
                            $wait = [Math]::Min(45, 2 * $a)
                            $until = [DateTime]::UtcNow.AddSeconds($wait)
                            while (-not $Ctx.Shared.Stop -and [DateTime]::UtcNow -lt $until) {
                                Start-Sleep -Milliseconds 250
                            }
                            if ($Ctx.Shared.Stop) { break }
                        }
                    }
                }
                if ($ok) { $r.Status = "succes"; $r.Error = "" }
            } catch {
                $r.Error = $_.Exception.Message
            }
            $r.DurationMs = [int]$sw.ElapsedMilliseconds
            $Ctx.Msgs.Enqueue($r)
        }
    } finally { $sha.Dispose() }
}

try { Rotate-LogIfNeeded -Path $logPath -MaxSizeMB 20 } catch {}

$lockStream = $null
$hasLock = $false
try {
    $lockStream = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $hasLock = $true
} catch [IO.IOException] {
    $holder = ""
    try { $holder = [IO.File]::ReadAllText($lockInfoPath) } catch {}
    Write-Log ("Autre instance en cours, abandon. {0}" -f $holder) "ATTENTE"
    exit 4
}

$client = $null
$pool = $null
$workerHandles = $null

try {
    [IO.File]::WriteAllText($lockInfoPath, ("PID {0} | {1} | {2}" -f `
        $PID, [Security.Principal.WindowsIdentity]::GetCurrent().Name, (Get-Date -Format "o")))

    Write-Log "========================================"
Write-Log ("DEBUT Transfert-SSIS  Production flows={0} run={1} workers={2}" -f `
        ($flows -join ","), $runId, $Workers)
Write-Log ("Outbox={0} | Archive={1} | Remote={2}" -f `
    $OutboxRoot, $ArchiveRoot, $remoteDir)

   

    $done = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $manifest = @{}
    if (-not $ForceReprocess) {
        Get-ChildItem $logDir -Filter "Fichiers-*.txt" |
ForEach-Object {
    Get-Content $_.FullName |
    ForEach-Object {
        $n = $_.Trim()
        if ($n) {
            [void]$done.Add($n)
        }
    }
}
        if (Test-Path -LiteralPath $manifestPath) {
            Get-Content -LiteralPath $manifestPath -Encoding UTF8 | ForEach-Object {
                $p = $_.Split("`t")
                if ($p.Count -ge 3) { $manifest[$p[0]] = "{0}|{1}" -f $p[1], $p[2] }
            }
        }
    }

    $manifestSnap = @{}
    foreach ($k in @($manifest.Keys)) { $manifestSnap[$k] = $manifest[$k] }

    $raw = @(Get-PendingFiles -Root $OutboxRoot -FlowList $flows |
        Where-Object { -not $done.Contains($_.Key) })

    $items = @($raw | Where-Object { Test-FileStable -Path $_.FullName })
    $heldBack = $raw.Count - $items.Count
    if ($heldBack -gt 0) {
        Write-Log ("{0} fichier(s) ignores (vides ou trop recents) - report prochain run" -f $heldBack) "ATTENTE"
    }

    if ($MaxFiles -gt 0 -and $items.Count -gt $MaxFiles) {
        $items = $items | Select-Object -First $MaxFiles
    }

    Write-Log ("PLAN : {0} fichier(s)" -f $items.Count)
    Write-Event "run_start" @{
        flow = ($flows -join ",")
        total_files = $items.Count
        held_back = $heldBack
        source_path = $OutboxRoot
        target_path = $remoteDir
        workers = $Workers
    }

    if ($items.Count -eq 0) {
        Write-Log "Rien a envoyer." "SUCCES"
        exit 0
    }

    $deadline = (Get-Date).AddMinutes($MaxRunMinutes)

    Add-Type -AssemblyName System.Net.Http

[Net.ServicePointManager]::SecurityProtocol =
    [Net.SecurityProtocolType]::Tls12

[Net.ServicePointManager]::DefaultConnectionLimit =
    [Math]::Max(16, $Workers * 2)

[Net.ServicePointManager]::Expect100Continue = $false

$client = Get-KuduClient

$pre = $client.GetAsync(
    "https://$KuduHost/api/vfs/site/"
).GetAwaiter().GetResult()

$pc = [int]$pre.StatusCode
$pre.Dispose()

if ($pc -eq 401 -or $pc -eq 403) {
    throw "Auth Kudu refusee HTTP $pc"
}

if ($pc -lt 200 -or $pc -ge 300) {
    throw "Preflight Kudu HTTP $pc"
}

Write-Log "Preflight Kudu OK"

    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $Workers)
    $pool.Open()
    $workerHandles = New-Object System.Collections.Generic.List[object]

    for ($wi = 0; $wi -lt $Workers; $wi++) {
        $ctx = @{
            Index            = $wi
            Queue            = $script:queue
            Msgs             = $script:msgs
            Shared           = $script:shared
            Client           = $client
            KuduHost         = $KuduHost
            RemoteDir        = $remoteDir
            Manifest         = $manifestSnap
            NoSkipUnchanged  = [bool]$NoSkipUnchanged
            NoVerifyAfterPut = [bool]$NoVerifyAfterPut
            MaxAttempts      = $MaxAttempts
        }
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($workerScript.ToString()).AddArgument($ctx)
        $workerHandles.Add(@{ PS = $ps; Handle = $ps.BeginInvoke() })
    }
    Write-Log ("{0} worker(s) demarres" -f $Workers)

    foreach ($it in $items) { $script:queue.Enqueue($it) }

    $outstanding = $items.Count
    $i = 0
    while ($outstanding -gt 0) {
        if ((Get-Date) -ge $deadline) {
            Write-Log "Heure limite : arret propre" "ALERTE"
            $script:exitCode = 3
            $script:shared.Stop = $true
            break
        }

        $allWorkersDone = $true
        foreach ($w in $workerHandles) {
            if (-not $w.Handle.IsCompleted) { $allWorkersDone = $false; break }
        }
        if ($allWorkersDone -and $script:queue.Count -eq 0 -and $script:msgs.IsEmpty) {
            if ($outstanding -gt 0) {
                Write-Log ("Workers termines avec {0} msg manquant(s)" -f $outstanding) "ALERTE"
                if ($script:exitCode -eq 0) { $script:exitCode = 1 }
            }
            break
        }

        $m = $null
        while ($script:msgs.TryDequeue([ref]$m)) {
            $outstanding--
            $i++
            Receive-Message -m $m -Index $i -Total $items.Count
            if ($script:shared.Stop) { break }
        }
        if ($script:shared.Stop) { break }
        Start-Sleep -Milliseconds 150
    }

    $script:shared.Stop = $true
    if ($workerHandles) {
        foreach ($w in $workerHandles) {
            try {
                if (-not $w.Handle.AsyncWaitHandle.WaitOne(30000)) { $w.PS.Stop() }
                else { [void]$w.PS.EndInvoke($w.Handle) }
            } catch {}
            try { $w.PS.Dispose() } catch {}
        }
    }
    if ($pool) { try { $pool.Close(); $pool.Dispose() } catch {} }

    $m = $null
    while ($script:msgs.TryDequeue([ref]$m)) {
        $i++
        Receive-Message -m $m -Index $i -Total $items.Count
    }
}
catch {
    $script:exitCode = 2
    Write-Log ("ERREUR GENERALE : {0}" -f $_.Exception.Message) "ERREUR"
    Write-Log ("Emplacement : {0}" -f ($_.InvocationInfo.PositionMessage -replace "\s*\r?\n\s*", " ")) "ERREUR"
}
finally {
    if ($client) { try { $client.Dispose() } catch {} }
    if ($hasLock) {
        Write-Event "run_end" @{
            status = $(switch ($script:exitCode) { 0 { "ok" } 3 { "interrompu" } default { "partiel" } })
            exit_code = $script:exitCode
            files_ok = $script:success
            files_failed = $script:failed
            files_unchanged = $script:skipped
            files_archived = $script:archived
            total_duration_ms = [int]((Get-Date) - $runStart).TotalMilliseconds
        }
    }
    Write-Log ("BILAN ok={0} skip={1} fail={2} archive={3} code={4}" -f `
        $script:success, $script:skipped, $script:failed, $script:archived, $script:exitCode)
    Write-Log "FIN Transfert-SSIS"
    if ($null -ne $lockStream) {
    try { $lockStream.Dispose() } catch {}
}

try {
    Remove-Item $lockPath -Force -ErrorAction SilentlyContinue
    Remove-Item $lockInfoPath -Force -ErrorAction SilentlyContinue
    Write-Log "Fichiers lock supprimes"
}
catch {}
}

exit $script:exitCode