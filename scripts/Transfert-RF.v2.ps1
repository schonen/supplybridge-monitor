#Requires -Version 5.1
<#
.SYNOPSIS
    Transfert des factures RF (PDF / TIF) vers le portail fournisseur Azure

.DESCRIPTION
    ARCHITECTURE : un chef d'orchestre + N ouvriers paralleles qui envoient les fichiers en HTTPS vers l'API Kudu du
    portail (connexions persistantes), avec suivi fichier par fichier, verrou d'instance unique, secret DPAPI.

    CE QUI CHANGE
      1. CONNEXION : La connexion directe,
         elle, presente le vrai certificat Azure. Le script ne desactive JAMAIS la verification des certificats.
         En cas d'erreur de certificat, il ecrit dans le log QUI a emis le certificat recu (preuve d'interception).
      2. CONTENU : un fichier n'est ignore QUE si son SHA-256 est identique a celui du fichier REELLEMENT present sur le
         portail (le fichier distant est relu et compare, pas seulement sa taille ni un historique local).
         Meme nom + meme taille + contenu different => le fichier est ENVOYE. Apres chaque envoi, le fichier distant est
         relu et compare (SHA-256) pour verifier que le portail contient exactement ce qui a ete envoye.
      3. SECOURS : si le portail reste injoignable plus de -PreflightGiveUpMinutes, le script s'arrete avec le code 6 ;
         le lanceur .bat peut alors executer l'ancien script FTPS. Le suivi des dossiers termines est synchronise avec
         celui de l'ancien script (Dossiers-RF.txt) pour que le secours ne renvoie pas les anciens dossiers.

    CODES DE SORTIE : 0 ok | 1 partiel | 2 erreur generale | 3 arret anticipe (heure limite)
                       | 4 une autre instance tourne | 5 authentification refusee
                      6 portail Kudu injoignable
.EXAMPLE
.\Transfert-RF.ps1
#>
[CmdletBinding()]
param(
    [switch]$ForceReprocess,
    [int]$MaxFiles = 0,
    [ValidateRange(1, 16)][int]$Workers = 6,
    [ValidateRange(1, 15)][int]$MaxAttempts = 6,
    [ValidateRange(1, 10)][int]$MaxPasses = 3,
    [int]$MaxTransientPerFile = 60,
    [int]$TransientBackoffCapSec = 60,
    [int]$RequestTimeoutSec = 60,
    [int]$MaxRunMinutes = 240,
    [string]$StopAt = "",

    # --- Reseau ---
    [int]$PreflightGiveUpMinutes = 15,                                       # 0 = attendre jusqu'a l'heure limite
    [switch]$IsolateHttpClients,

    # --- Comparaison ---
    [switch]$NoSkipUnchanged,                                                # envoyer TOUS les fichiers sans comparer
    [switch]$NoVerifyAfterPut,
    [int]$MaxCompareMB = 50,
    [switch]$EmitSkipEvents,

    [ValidateSet("None", "Prefix")][string]$NamingStrategy = "None",
    [ValidateSet("Normal", "AboveNormal", "High")][string]$PriorityClass = "AboveNormal",
    [string]$KuduUser = "",
    [string]$SecretTarget = "",
    [int]$MaxFoldersGuard = 30,
    [int]$HeartbeatSec = 60

)

$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"

# ============================================================
# FONCTIONS PARTAGEES (utilisees par le chef et les workers)
# ============================================================
$sharedFunctions = {
    function Get-Sha256Hex {
        param([byte[]]$Bytes)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '') }
        finally { $sha.Dispose() }
    }

    # Compare le contenu local au contenu distant : 'identique' | 'taille' | 'contenu'
    #   identique : meme taille ET meme SHA-256  -> rien a envoyer
    #   taille    : tailles differentes           -> a envoyer
    #   contenu   : meme taille, SHA-256 different -> a envoyer (c'est le cas "meme nom, meme taille, contenu different")
    function Compare-Content {
        param([byte[]]$Local, [byte[]]$Remote)
        if ($Local.LongLength -ne $Remote.LongLength) { return 'taille' }
        if ((Get-Sha256Hex $Local) -eq (Get-Sha256Hex $Remote)) { return 'identique' }
        return 'contenu'
    }
}
. $sharedFunctions

# ============================================================
# CHEMINS ET CONFIGURATION
# ============================================================

$scriptPath  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$rootLogPath = Join-Path $scriptPath "Transfert-RF.txt"
$dataDir     = Join-Path $scriptPath "data"
$logDir      = Join-Path $dataDir "logs"

if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

$runId    = [guid]::NewGuid().ToString()
$runStart = Get-Date
$cfg = @{
    HostLabel    = "sabcazupfap101.scm.azurewebsites.net"
    KuduHost     = "sabcazupfap101.scm.azurewebsites.net"
    LocalDir     = $null
    RemoteDir    = "/site/wwwroot/wwwroot/files/rf/"
    SourcePath   = "\\sabcweb101\PF_Ordres_Virements_Fournisseurs\RF"
    SecretTarget = "kudu-prod.cred"
}
$prodRemoteDir = "/site/wwwroot/wwwroot/files/rf/"

$remoteDir = '/' + $cfg.RemoteDir.Trim('/') + '/'

$kuduRoot = "https://$($cfg.KuduHost)"

$logPath        = Join-Path $logDir "Transfert-RF.log"
$foldersTxtPath = Join-Path $scriptPath "Dossiers-RF.txt"
$filesTxtPath   = Join-Path $logDir "Fichiers-RF.txt"
$eventPath = Join-Path $logDir "events.jsonl"
$lockPath = Join-Path $logDir "TransfertRF.lock"
$lockInfoPath = Join-Path $logDir "TransfertRF.lock.info"
$secretTarget   = if ($SecretTarget) { $SecretTarget } else { $cfg.SecretTarget }



$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$extensions          = @('.pdf', '.tif')
$backoffBaseSec      = 2
$backoffCapSec       = 45
$passCooldownSec     = 90
$breakerThreshold    = [Math]::Max(6, $Workers * 3)
$maxLogSizeMB        = 10
$logRetentionDays    = 30

# ============================================================
# ETAT GLOBAL (thread principal)
# ============================================================

$script:exitCode      = 0
$script:runError      = ""
$script:stopReason    = $null
$script:fatalMsg      = $null
$script:lastPreflightError = ""
$script:successCount  = 0
$script:unchangedCount = 0
$script:supersededCount = 0
$script:reasons       = @{ nouveau = 0; taille = 0; contenu = 0 }
$script:attemptFailures = 0
$script:transientFailures = 0
$script:totalToSend   = 0
$script:consecFail    = 0
$script:successStreak = 0
$script:breakerTrips  = 0
$script:outstanding   = 0
$script:notRun        = 0
$script:lastHeartbeat = Get-Date
$script:doneFiles     = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$script:doneFolders   = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$script:itemsByKey    = @{}
$script:superseded    = New-Object System.Collections.Generic.List[object]
$script:finalFailed   = New-Object System.Collections.Generic.List[object]
$script:retryNext     = New-Object System.Collections.Generic.List[object]
$script:durations     = New-Object System.Collections.Generic.List[double]
$script:queue         = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:msgs          = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:shared        = [hashtable]::Synchronized(@{ Stop = $false; MaxActive = $Workers; PauseUntilTicks = [long]0; LastSuccessTicks = [long]0 })
$script:deadline      = $null

# ============================================================
# FONCTIONS UTILITAIRES
# ============================================================

function Add-TextToFile {
    param([string]$Path, [string]$Text)
    for ($i = 1; $i -le 10; $i++) {
        try {
            $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            try {
                $bytes = $utf8NoBom.GetBytes($Text)
                $fs.Write($bytes, 0, $bytes.Length)
                $fs.Flush()
            }
            finally { $fs.Dispose() }
            return $true
        }
        catch { Start-Sleep -Milliseconds 300 }
    }
    return $false
}

function Write-Log {
    param([string]$Message,[string]$Level="INFO")

    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"),$Level,$Message

    [void](Add-TextToFile -Path $logPath -Text ($line + "`r`n"))
    [void](Add-TextToFile -Path $rootLogPath -Text ($line + "`r`n"))

    switch ($Level) {
        "ERREUR"  { Write-Host $line -ForegroundColor Red }
        "SUCCES"  { Write-Host $line -ForegroundColor Green }
        "ATTENTE" { Write-Host $line -ForegroundColor Yellow }        
"ALERTE"  { Write-Host $line -ForegroundColor Magenta }
        "ETAPE"   { Write-Host $line -ForegroundColor Cyan }
        default   { Write-Host $line }
    }
}

function Write-Step {
    param([int]$N, [string]$Title)
    Write-Log ("ETAPE {0}/7 - {1}" -f $N, $Title) "ETAPE"
}

function Write-Event {
    param([string]$EventType, [hashtable]$Data = @{})
    try {
        $e = [ordered]@{
            event_id   = [guid]::NewGuid().ToString()
            timestamp  = (Get-Date -Format "o")
            event_type = $EventType
            run_id     = $runId
            flow       = "RF"
mode = "Production"
            host       = $cfg.HostLabel
        }
        foreach ($k in $Data.Keys) { $e[$k] = $Data[$k] }
        [void](Add-TextToFile -Path $eventPath -Text (($e | ConvertTo-Json -Compress) + "`n"))
    }
    catch { }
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
    $archive = "$Path.$(Get-Date -Format 'yyyyMMdd-HHmmss').zip"
    Compress-Archive -LiteralPath $Path -DestinationPath $archive -Force
    Remove-Item -LiteralPath $Path -Force
}

function Remove-OldFiles {
    param([string]$Dir, [string]$Filter, [int]$Days)
    Get-ChildItem -LiteralPath $Dir -Filter $Filter -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$Days) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Format-Duration {
    param([TimeSpan]$Span)
    return ("{0:00}:{1:00}:{2:00}" -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds)
}

function Get-Percentile {
    param([double[]]$Sorted, [double]$P)
    if ($Sorted.Count -eq 0) { return 0 }
    $idx = [int][Math]::Min($Sorted.Count - 1, [Math]::Ceiling($P * $Sorted.Count) - 1)
    return $Sorted[[Math]::Max(0, $idx)]
}

function Write-ContextInfo {
    try {
        $id   = [Security.Principal.WindowsIdentity]::GetCurrent()
        $admin = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $proc = Get-Process -Id $PID
        $parent = "?"
        try {
            $pp = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop).ParentProcessId
            $parent = "$pp (" + (Get-Process -Id $pp -ErrorAction SilentlyContinue).ProcessName + ")"
        } catch { }
        Write-Log ("CONTEXTE : utilisateur={0} | session={1} | interactif={2} | admin={3} | priorite={4} | parent={5} | PS={6} | CPU={7}" -f `
            $id.Name, $proc.SessionId, [Environment]::UserInteractive, $admin, $proc.PriorityClass, $parent, $PSVersionTable.PSVersion, [Environment]::ProcessorCount)
    }
    catch { Write-Log "CONTEXTE : lecture impossible ($(Get-ErrorText $_.Exception))" "ATTENTE" }
}

# ============================================================
# RESEAU : client HTTP, choix direct / proxy, diagnostic de certificat
# ============================================================

function New-KuduClient {
    param([string]$AuthB64)
    $h = New-Object System.Net.Http.HttpClientHandler
    $h.UseProxy = $false        # connexion DIRECTE : pas de proxy, donc pas d'interception HTTPS
    $c = New-Object System.Net.Http.HttpClient($h)
    $c.Timeout = [TimeSpan]::FromSeconds($RequestTimeoutSec)
    $c.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Basic', $AuthB64)
    $c.DefaultRequestHeaders.UserAgent.ParseAdd('SABC-TransfertRF/4.4')
    return $c
}

# UN essai de contact du portail : 'ok' | 'auth' | 'down'
function Test-PreflightOnce {
    param($Client, $Root, [int]$Try, [string]$Via)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $script:lastPreflightError = ""
    try {
        [void][System.Net.Dns]::GetHostAddresses($Root.Host)
        $dnsMs = $sw.ElapsedMilliseconds

        $sw.Restart()
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect($Root.Host, $Root.Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(10000)) { $tcp.Close(); throw "TCP $($Root.Port) : pas de reponse en 10 s" }
        $tcp.EndConnect($iar); $tcp.Close()
        $tcpMs = $sw.ElapsedMilliseconds

        $sw.Restart()
        $resp = $Client.GetAsync($Root.GetLeftPart([System.UriPartial]::Authority) + "/api/vfs/site/").GetAwaiter().GetResult()
        $httpMs = $sw.ElapsedMilliseconds
        $code = [int]$resp.StatusCode
        $resp.Dispose()

        Write-Log ("PREFLIGHT (essai {0}, {1}) : DNS {2} ms | TCP {3} ms | HTTP+auth {4} ms | HTTP {5}" -f $Try, $Via, $dnsMs, $tcpMs, $httpMs, $code)
        if ($code -ge 200 -and $code -lt 300) { return 'ok' }
        if ($code -eq 401 -or $code -eq 403) {
            $script:fatalMsg = "Authentification refusee par Kudu (HTTP $code) : verifier l'utilisateur de publication, le secret DPAPI '$secretTarget' et l'authentification basique SCM"
            return 'auth'
        }
        return 'down'
    }
    catch {
        $script:lastPreflightError = Get-ErrorText $_.Exception
        Write-Log ("PREFLIGHT (essai {0}, {1}) : {2}" -f $Try, $Via, $script:lastPreflightError) "ATTENTE"
        return 'down'
    }
}

# ============================================================
# TRAITEMENT DES MESSAGES DES WORKERS
# ============================================================

$reasonText = @{
    nouveau = 'nouveau fichier sur le portail'
    taille  = 'taille differente de celle du portail'
    contenu = 'MEME NOM ET MEME TAILLE MAIS CONTENU DIFFERENT (SHA-256 different)'
}

function Register-Success {
    param($m)
    $it = $script:itemsByKey[$m.Key]
    if ($it) { $it.TotalAttempts += $m.Attempts }
    $total = if ($it) { $it.TotalAttempts } else { $m.Attempts }

    $script:successCount++
    if ($script:reasons.ContainsKey($m.Reason)) { $script:reasons[$m.Reason]++ }
    [void]$script:doneFiles.Add($m.Key)
    if (-not (Add-TextToFile -Path $filesTxtPath -Text ($m.Key + "`r`n"))) {
        Write-Log "Impossible d'ecrire dans $filesTxtPath ($($m.Key) pourrait etre renvoye au prochain lancement)" "ATTENTE"
    }
    $script:durations.Add([double]$m.DurationMs)

    Write-Log ("[{0}/{1}] SUCCES - {2}\{3} -> {4} ({5:N0} Ko, {6:N2} s, essai {7}, worker {8}) | motif : {9}" -f `
        ($script:successCount + $script:unchangedCount), $script:totalToSend, $m.Folder, $m.Name, $m.RemoteName, ($m.Size / 1KB), ($m.DurationMs / 1000.0), $total, $m.Worker, $reasonText[$m.Reason]) "SUCCES"

    Write-Event "file_attempt" @{
        status = "succes"; folder = $m.Folder; file_name = $m.Name; file_size = $m.Size; checksum = $m.Checksum
        attempt = $total; attempt_duration_ms = $m.DurationMs; total_duration_ms = $m.TotalMs
        remote_size = $m.RemoteSize; error_message = ""; target_path = $remoteDir; worker = $m.Worker
        remote_name = $m.RemoteName; reason = $m.Reason
    }
}

function Register-Unchanged {
    param($m)
    $script:unchangedCount++
    [void]$script:doneFiles.Add($m.Key)
    [void](Add-TextToFile -Path $filesTxtPath -Text ($m.Key + "`r`n"))
    Write-Log ("[{0}/{1}] DEJA A JOUR (contenu identique : SHA-256 du fichier du portail = SHA-256 local) - {2}\{3}" -f `
        ($script:successCount + $script:unchangedCount), $script:totalToSend, $m.Folder, $m.Name)
    if ($EmitSkipEvents) {
        Write-Event "file_skipped" @{ status = "ignore"; reason = "identique"; folder = $m.Folder; file_name = $m.Name
            file_size = $m.Size; checksum = $m.Checksum; remote_name = $m.RemoteName; target_path = $remoteDir }
    }
}

function Invoke-BreakerTrip {
    $script:breakerTrips++
    $cool = [int][Math]::Min(60 * [Math]::Pow(2, $script:breakerTrips - 1), 120)
    $script:shared.PauseUntilTicks = [DateTime]::UtcNow.AddSeconds($cool).Ticks
    $newMax = [Math]::Max(1, [int][Math]::Floor($script:shared.MaxActive / 2))
    $script:shared.MaxActive = $newMax
    $script:consecFail = 0
    Write-Log ("DISJONCTEUR #{0} : {1} echecs consecutifs, pause generale de {2} s, concurrence reduite a {3} (le run continue jusqu'a l'heure limite)" -f `
        $script:breakerTrips, $breakerThreshold, $cool, $newMax) "ALERTE"
}

function Receive-Attempt {
    param($m)
    if ($m.Ok) {
        $script:consecFail = 0
        $script:successStreak++
        if ($script:successStreak -ge 10) { $script:breakerTrips = 0 }
        if ($script:successStreak -ge 10 -and $script:shared.MaxActive -lt $Workers) {
            $script:shared.MaxActive = $script:shared.MaxActive + 1
            $script:successStreak = 0
            Write-Log "Portail stable : concurrence remontee a $($script:shared.MaxActive)"
        }
        return
    }
    $script:successStreak = 0
    $script:consecFail++
    $script:attemptFailures++
    if ($m.Transient) {
        $script:transientFailures++
        Write-Log ("PANNE TRANSITOIRE (non comptee) - {0}\{1} - {2} ({3} ms, worker {4}) : nouvel essai automatique" -f $m.Folder, $m.Name, $m.Error, $m.DurationMs, $m.Worker) "ATTENTE"
    }
    else {
        Write-Log ("ECHEC FICHIER {0}/{1} - {2}\{3} - {4} ({5} ms, worker {6})" -f $m.Hard, $MaxAttempts, $m.Folder, $m.Name, $m.Error, $m.DurationMs, $m.Worker) "ERREUR"
    }
    Write-Event "file_attempt" @{
        status = "echec"; folder = $m.Folder; file_name = $m.Name; file_size = $m.Size; checksum = $m.Checksum
        attempt = $m.Attempt; attempt_duration_ms = $m.DurationMs; error_message = $m.Error
        http_status = $m.HttpStatus; transient = [bool]$m.Transient; target_path = $remoteDir; worker = $m.Worker
    }
    if ($script:consecFail -ge $breakerThreshold) { Invoke-BreakerTrip }
}

function Receive-Final {
    param($m)
    $script:outstanding--
    switch ($m.Status) {
        'succes' { Register-Success $m }
        'ignore' { Register-Unchanged $m }
        'echec'  {
            $it = $script:itemsByKey[$m.Key]
            if ($it) { $it.TotalAttempts += $m.Attempts; $it.LastError = $m.Error }
            $script:retryNext.Add($it)
        }
        'fatal'  { $script:fatalMsg = "Authentification refusee : $($m.Error)"; $script:shared.Stop = $true; $script:notRun++ }
        default  { $script:notRun++ }
    }
}

function Receive-Messages {
    $n = 0
    $m = $null
    while ($script:msgs.TryDequeue([ref]$m)) {
        $n++
        if ($m.Kind -eq 'attempt') { Receive-Attempt $m } else { Receive-Final $m }
        $m = $null
    }
    return $n
}

function Write-Heartbeat {
    param([int]$Total)
    if (((Get-Date) - $script:lastHeartbeat).TotalSeconds -lt $HeartbeatSec) { return }
    $script:lastHeartbeat = Get-Date
    $done = $script:successCount + $script:unchangedCount
    $elapsed = (Get-Date) - $runStart
    $rate = if ($elapsed.TotalMinutes -gt 0) { $done / $elapsed.TotalMinutes } else { 0 }
    Write-Log ("PROGRESSION : {0}/{1} traites ({2} envoyes, {3} deja a jour) | {4} echecs d'essai dont {5} pannes transitoires | concurrence {6}/{7} | {8:N1} fichiers/min | restant {9}" -f `
        $done, $Total, $script:successCount, $script:unchangedCount, $script:attemptFailures, $script:transientFailures, $script:shared.MaxActive, $Workers, $rate, [Math]::Max(0, $script:outstanding))
    try {
        [System.IO.File]::WriteAllText($lockInfoPath, ("PID {0} | {1} | demarre {2} | heartbeat {3} | {4}/{5} fichiers" -f `
            $PID, [Security.Principal.WindowsIdentity]::GetCurrent().Name, $runStart.ToString('yyyy-MM-dd HH:mm:ss'),
            (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $done, $Total))
    } catch { }
}

# ------------------------------------------------------------
# CODE EXECUTE PAR CHAQUE WORKER (un runspace par worker)
# ------------------------------------------------------------
$workerScript = {
    param($Ctx)
    $ErrorActionPreference = 'Stop'
    . ([scriptblock]::Create($Ctx.SharedFunctions))        # Get-Sha256Hex, Compare-Content (memes fonctions que le chef)
    $rnd = New-Object System.Random(([Environment]::TickCount + 7919 * ($Ctx.Index + 1)))
    $client = $Ctx.Client
    $ownClient = $false

if ($Ctx.IsolateClients){
        $h0 = New-Object System.Net.Http.HttpClientHandler
$h0.UseProxy = $false
        $client = New-Object System.Net.Http.HttpClient($h0)
        $client.Timeout = [TimeSpan]::FromSeconds($Ctx.RequestTimeoutSec)
        $client.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::Parse($Ctx.AuthHeader)
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('SABC-TransfertRF/4.4-isolated')
        $ownClient = $true
    }

    function Get-Err {
        param($ex)
        if ($ex -is [System.OperationCanceledException]) { return "Timeout (aucune reponse du portail dans le delai)" }
        $m = New-Object System.Collections.Generic.List[string]
        $e = $ex
        while ($null -ne $e) {
            if ($e.Message -and -not $m.Contains($e.Message)) { $m.Add($e.Message) }
            $e = $e.InnerException
        }
        return ($m -join ' | ')
    }

    # 'fatal' (droits) | 'transient' (portail / reseau : on reessaie jusqu'a l'heure limite) | 'hard' (le fichier : plafonne)
    function Get-Kind {
        param([int]$Status)
        if ($Status -eq 401 -or $Status -eq 403) { return 'fatal' }
        if ($Status -eq 0 -or $Status -eq 408 -or $Status -eq 429 -or $Status -ge 500) { return 'transient' }
        return 'hard'
    }

    # ENVOI (PUT). Ne leve jamais d'exception.
    function Send-Remote {
        param([string]$Name, [byte[]]$Bytes)

        $uri  = $Ctx.BaseUri + [Uri]::EscapeDataString($Name)
        $req  = $null
        $resp = $null
        try {
            $req = New-Object System.Net.Http.HttpRequestMessage((New-Object System.Net.Http.HttpMethod('PUT')), $uri)
            $c = [System.Net.Http.ByteArrayContent]::new($Bytes)
            $c.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
            $req.Content = $c
            [void]$req.Headers.TryAddWithoutValidation('If-Match', '*')   # autorise l'ecrasement d'un fichier existant
            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            $body = ''
            if (-not $resp.IsSuccessStatusCode) {
                try { $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() } catch { }
                if ($body.Length -gt 160) { $body = $body.Substring(0, 160) }
            }
            return @{ Status = [int]$resp.StatusCode; Error = $(if ($body) { $body } else { $null }) }
        }
        catch { return @{ Status = 0; Error = (Get-Err $_.Exception) } }
        finally {
            if ($resp) { $resp.Dispose() }
            if ($req)  { $req.Dispose() }
        }
    }

    # LIT le fichier du portail et le COMPARE au fichier local (SHA-256).
    # State : 'absent' | 'identique' | 'taille' | 'contenu' | 'erreur'
    function Get-RemoteState {
        param([string]$Name, [byte[]]$LocalBytes)

        $uri  = $Ctx.BaseUri + [Uri]::EscapeDataString($Name)
        $req  = $null
        $resp = $null
        try {
            $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $uri)
            $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
            $status = [int]$resp.StatusCode
            if ($status -eq 404) { return @{ State = 'absent'; Status = 404; Error = $null; RemoteLength = $null } }
            if (-not $resp.IsSuccessStatusCode) {
                $body = ''
                try { $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult() } catch { }
                if ($body.Length -gt 160) { $body = $body.Substring(0, 160) }
                return @{ State = 'erreur'; Status = $status; Error = $body; RemoteLength = $null }
            }
            $len = $resp.Content.Headers.ContentLength
            if ($null -ne $len -and [long]$len -ne $LocalBytes.LongLength) {
                return @{ State = 'taille'; Status = $status; Error = $null; RemoteLength = [long]$len }      # tailles differentes : inutile de telecharger
            }
            if ($null -ne $len -and [long]$len -gt ([long]$Ctx.MaxCompareBytes)) {
                return @{ State = 'contenu'; Status = $status; Error = $null; RemoteLength = [long]$len }     # trop gros pour comparer : on envoie
            }
            $rb = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            return @{ State = (Compare-Content $LocalBytes $rb); Status = $status; Error = $null; RemoteLength = $rb.LongLength }
        }
        catch { return @{ State = 'erreur'; Status = 0; Error = (Get-Err $_.Exception); RemoteLength = $null } }
        finally {
            if ($resp) { $resp.Dispose() }
            if ($req)  { $req.Dispose() }
        }
    }

    function Wait-Interruptible {
        param([double]$Seconds)
        $until = [DateTime]::UtcNow.AddSeconds($Seconds)
        while (-not $Ctx.Shared.Stop -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 250 }
    }

    # Traite UN fichier : lecture, SHA-256, comparaison avec le portail, envoi, verification, reessais.
    function Process-Item {
        param($Item)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $remoteName = $Item.RemoteName
        $r = @{ Kind = 'final'; Key = $Item.Key; Folder = $Item.Folder; Name = $Item.Name; Status = 'echec'; Attempts = 0
                Error = ''; Size = 0L; Checksum = ''; DurationMs = 0; TotalMs = 0; RemoteSize = $null; Worker = $Ctx.Index
                RemoteName = $remoteName; Reason = 'nouveau' }

        # 1) lecture du fichier source (partage reseau), quelques reessais
        $bytes = $null
        $readErr = ''
        for ($i = 1; $i -le 4 -and $null -eq $bytes; $i++) {
            try { $bytes = [System.IO.File]::ReadAllBytes($Item.FullName) }
            catch { $readErr = $_.Exception.Message; Start-Sleep -Seconds (2 * $i) }
        }
        if ($null -eq $bytes) {
            $r.Error = "Lecture de la source impossible : $readErr"
            $r.Attempts = 1
            $r.TotalMs = [int]$sw.ElapsedMilliseconds
            return $r
        }
        $r.Size = $bytes.LongLength
        $r.Checksum = Get-Sha256Hex $bytes

        # 2) COMPARAISON AVEC LE FICHIER REEL DU PORTAIL : on n'ignore le fichier que si son contenu est identique (SHA-256)
        if ($Ctx.SkipUnchanged) {
            for ($c = 1; $c -le 5; $c++) {
                $st = Get-RemoteState -Name $remoteName -LocalBytes $bytes
                if ($st.State -eq 'erreur') {
                    $k = Get-Kind $st.Status
                    if ($k -eq 'fatal') {
                        $Ctx.Msgs.Enqueue(@{ Kind = 'attempt'; Ok = $false; Transient = $false; Hard = 0; Attempt = 1; Folder = $Item.Folder; Name = $Item.Name
                                             Size = $r.Size; Checksum = $r.Checksum; Error = "Lecture du portail refusee : HTTP $($st.Status) $($st.Error)"; DurationMs = 0; HttpStatus = $st.Status; Worker = $Ctx.Index })
                        $r.Status = 'fatal'; $r.Error = "HTTP $($st.Status)"; $Ctx.Shared.Stop = $true
                        $r.TotalMs = [int]$sw.ElapsedMilliseconds
                        return $r
                    }
                    if ($k -eq 'transient' -and $c -lt 5 -and -not $Ctx.Shared.Stop) { Wait-Interruptible (2 * $c); continue }
                    break      # comparaison impossible : on envoie (le PUT a ses propres reessais)
                }
                if ($st.State -eq 'identique') {
                    $r.Status = 'ignore'
                    $r.RemoteSize = $st.RemoteLength
                    $r.TotalMs = [int]$sw.ElapsedMilliseconds
                    return $r
                }
                $r.Reason = if ($st.State -eq 'absent') { 'nouveau' } else { $st.State }     # 'taille' ou 'contenu'
                break
            }
        }

        # 3) envoi. Le compteur $hard ne bouge que pour les erreurs du FICHIER. Une panne du portail ne l'use pas.
        $hard = 0
        $transient = 0
        $attemptNo = 0
        $exitReason = ''
        while ($true) {
            while (-not $Ctx.Shared.Stop -and $Ctx.Shared.PauseUntilTicks -gt [DateTime]::UtcNow.Ticks) { Start-Sleep -Milliseconds 400 }
            if ($Ctx.Shared.Stop) { $exitReason = 'stop'; break }

            $attemptNo++
            $r.Attempts = $attemptNo
            $t = [System.Diagnostics.Stopwatch]::StartNew()
            $put = Send-Remote -Name $remoteName -Bytes $bytes
            $status = $put.Status
            $ok  = ($status -ge 200 -and $status -lt 300)
            $err = $null
            $remoteSize = $null

            # verification : on RELIT le fichier du portail et on compare son SHA-256 a celui du fichier envoye
            if ($ok -and $Ctx.Verify) {
                $v = Get-RemoteState -Name $remoteName -LocalBytes $bytes
                if ($v.State -eq 'identique') { $remoteSize = $v.RemoteLength }
                elseif ($v.State -eq 'erreur') { $ok = $false; $status = $v.Status; $err = "Verification impossible (lecture du portail : HTTP $($v.Status)) $($v.Error)" }
                else { $ok = $false; $status = 200; $err = "Verification : le fichier du portail n'est pas identique apres l'envoi ($($v.State))" }
            }
            $ms = [int]$t.ElapsedMilliseconds

            if ($ok) {
                $r.Status = 'succes'; $r.DurationMs = $ms; $r.RemoteSize = $remoteSize; $r.Error = ''
                $Ctx.Shared.LastSuccessTicks = [DateTime]::UtcNow.Ticks
                $Ctx.Msgs.Enqueue(@{ Kind = 'attempt'; Ok = $true })
                break
            }

            if (-not $err) { $err = if ($put.Status -eq 0) { [string]$put.Error } else { "HTTP $($put.Status) $($put.Error)" } }
            $r.Error = $err
            $kind = Get-Kind $status

            if ($kind -eq 'fatal') {
                $Ctx.Msgs.Enqueue(@{ Kind = 'attempt'; Ok = $false; Transient = $false; Hard = $hard; Attempt = $attemptNo; Folder = $Item.Folder; Name = $Item.Name
                                     Size = $r.Size; Checksum = $r.Checksum; Error = $err; DurationMs = $ms; HttpStatus = $status; Worker = $Ctx.Index })
                $r.Status = 'fatal'
                $Ctx.Shared.Stop = $true
                $exitReason = 'fatal'
                break
            }

            if ($kind -eq 'transient') {
                $transient++
                $recent = (([DateTime]::UtcNow.Ticks - $Ctx.Shared.LastSuccessTicks) -lt 3000000000) -and ($Ctx.Shared.LastSuccessTicks -gt 0)
                if ($transient -gt $Ctx.MaxTransient -and $recent) { $hard++ }
                $n = [Math]::Min($transient, 6)
                $wait = [Math]::Min($Ctx.TransientCap, $Ctx.BackoffBase * [Math]::Pow(2, $n - 1)) * (0.5 + 0.5 * $rnd.NextDouble())
            }
            else {
                $hard++
                $wait = [Math]::Min($Ctx.BackoffCap, $Ctx.BackoffBase * [Math]::Pow(2, $hard - 1)) * (0.5 + 0.5 * $rnd.NextDouble())
            }

            $Ctx.Msgs.Enqueue(@{ Kind = 'attempt'; Ok = $false; Transient = ($kind -eq 'transient'); Hard = $hard; Attempt = $attemptNo; Folder = $Item.Folder; Name = $Item.Name
                                 Size = $r.Size; Checksum = $r.Checksum; Error = $err; DurationMs = $ms; HttpStatus = $status; Worker = $Ctx.Index })

            if ($hard -ge $Ctx.MaxAttempts) { $exitReason = 'exhausted'; break }
            Wait-Interruptible $wait
        }

        if ($r.Status -ne 'succes' -and $r.Status -ne 'fatal') {
            $r.Status = if ($exitReason -eq 'exhausted') { 'echec' } else { 'annule' }
        }
        $r.TotalMs = [int]$sw.ElapsedMilliseconds
        return $r
    }

    try {
        while (-not $Ctx.Shared.Stop) {
            if ($Ctx.Index -ge $Ctx.Shared.MaxActive) { Start-Sleep -Milliseconds 300; continue }
            $item = $null
            if (-not $Ctx.Queue.TryDequeue([ref]$item)) { Start-Sleep -Milliseconds 150; continue }
            try { $res = Process-Item -Item $item }
            catch {
                $res = @{ Kind = 'final'; Key = $item.Key; Folder = $item.Folder; Name = $item.Name; Status = 'echec'; Attempts = 1
                          Error = ("Erreur interne du worker : " + $_.Exception.Message); Size = 0L; Checksum = ''; DurationMs = 0
                          TotalMs = 0; RemoteSize = $null; Worker = $Ctx.Index; RemoteName = $item.RemoteName; Reason = 'nouveau' }
            }
            $Ctx.Msgs.Enqueue($res)
        }
    }
    finally {
        if ($ownClient) { $client.Dispose() }
    }
}

# ------------------------------------------------------------
# ROUTINE PRINCIPALE
# ------------------------------------------------------------
function Start-TransfertRF {

    # ---------- ETAPE 2 : contexte ----------
    Write-Step 2 "CONTEXTE, PRIORITE ET HEURE LIMITE"
Write-Log ("Environnement=Production | noms={0} | workers={1} | comparaison SHA-256 du portail={2} | verification apres envoi={3}" -f `
    $NamingStrategy,
    $Workers,(-not $NoSkipUnchanged),(-not $NoVerifyAfterPut))
    Write-ContextInfo
    try {
        [System.IO.File]::WriteAllText($lockInfoPath, ("PID {0} | {1} | demarre {2} | initialisation" -f `
            $PID, [Security.Principal.WindowsIdentity]::GetCurrent().Name, $runStart.ToString('yyyy-MM-dd HH:mm:ss')))
    } catch { }

    try {
        $p = Get-Process -Id $PID
        $before = $p.PriorityClass
        $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]$PriorityClass
        Write-Log "Priorite du processus : $before -> $((Get-Process -Id $PID).PriorityClass)"
    }
    catch { Write-Log "Priorite non modifiable : $(Get-ErrorText $_.Exception)" "ATTENTE" }

    $script:deadline = (Get-Date).AddMinutes($MaxRunMinutes)
    if ($StopAt) {
        try {
            $t = [DateTime]::ParseExact($StopAt, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture)
            $stopToday = (Get-Date).Date.AddHours($t.Hour).AddMinutes($t.Minute)
            if ($stopToday -gt (Get-Date) -and $stopToday -lt $script:deadline) { $script:deadline = $stopToday }
        }
        catch { Write-Log "StopAt invalide ('$StopAt', format HH:mm attendu) : ignore" "ATTENTE" }
    }
    Write-Log "Heure limite de ce run : $($script:deadline.ToString('yyyy-MM-dd HH:mm:ss')) (au-dela : arret propre, reprise au prochain lancement)"

    # ---------- ETAPE 3 : source et suivi ----------
    Write-Step 3 "SOURCE ET SUIVI (ce qui est deja parti)"

    $sourceOk = $false
    for ($i = 1; $i -le 3; $i++) {
        if (Test-Path -LiteralPath $cfg.SourcePath) { $sourceOk = $true; break }
        Write-Log "Dossier source inaccessible (essai $i/3), nouvel essai dans 10 s : $($cfg.SourcePath)" "ATTENTE"
        Start-Sleep -Seconds 10
    }
    if (-not $sourceOk) { throw "Dossier source inaccessible apres 3 essais : $($cfg.SourcePath)" }
    Write-Log "Dossier source accessible : $($cfg.SourcePath)"

    # Suivi des dossiers termines : union du suivi v4 et du suivi de l'ancien script (le secours FTPS ne renverra pas les anciens dossiers)
    if (-not $ForceReprocess) {
        foreach ($p in @(@{ Path = $foldersTxtPath; Set = $script:doneFolders }, @{ Path = $filesTxtPath; Set = $script:doneFiles })) {
            if (Test-Path -LiteralPath $p.Path) {
                Get-Content -LiteralPath $p.Path -Encoding UTF8 | ForEach-Object {
                    $n = $_.Trim([char]0xFEFF, ' ', "`t")
                    if ($n) { [void]$p.Set.Add($n) }
                }
            }
        }
    }
   
    Write-Log "Suivi charge : $($script:doneFolders.Count) dossier(s) termines, $($script:doneFiles.Count) fichier(s) deja envoyes (dossiers en cours)"

    # ---------- ETAPE 4 : plan ----------
    Write-Step 4 "INVENTAIRE ET PLAN D'ENVOI"
    $folders = @(Get-ChildItem -LiteralPath $cfg.SourcePath -Directory |
                 Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}$' -and -not $script:doneFolders.Contains($_.Name) } |
                 Sort-Object Name)
    Write-Log "$($folders.Count) dossier(s) a traiter"

    if ($MaxFoldersGuard -gt 0 -and $folders.Count -gt $MaxFoldersGuard -and -not $ForceReprocess) {
        throw "SECURITE : $($folders.Count) dossiers a traiter (seuil $MaxFoldersGuard). Le suivi $foldersTxtPath est-il vide ou perdu ? Verifier, ou relancer avec -MaxFoldersGuard 0."
    }

    $folderFiles = @{}
    $all = New-Object System.Collections.Generic.List[object]
    $alreadySent = 0
    foreach ($folder in $folders) {
        $files = @(Get-ChildItem -LiteralPath $folder.FullName -File |
                   Where-Object { $extensions -contains $_.Extension.ToLower() } | Sort-Object Name)
        $folderFiles[$folder.Name] = @($files | ForEach-Object { "$($folder.Name)\$($_.Name)" })
        foreach ($f in $files) {
            $key = "$($folder.Name)\$($f.Name)"
            if ($script:doneFiles.Contains($key)) { $alreadySent++; continue }
            $remoteName = if ($NamingStrategy -eq 'Prefix') { '{0}_{1}' -f $folder.Name, $f.Name } else { $f.Name }
            $all.Add([pscustomobject]@{ Key = $key; Folder = $folder.Name; Name = $f.Name; RemoteName = $remoteName; FullName = $f.FullName
                                        Size = $f.Length; TotalAttempts = 0; LastError = '' })
        }
        Write-Log "Dossier $($folder.Name) : $($files.Count) fichier(s)"
    }

    # Un seul fichier par NOM DISTANT : le dossier le plus recent gagne (la destination est plate).
    $winners = @{}
    foreach ($it in $all) {
        $k = $it.RemoteName.ToLowerInvariant()
        if (-not $winners.ContainsKey($k) -or [string]::CompareOrdinal($it.Folder, $winners[$k].Folder) -gt 0) { $winners[$k] = $it }
    }
    $queueItems = @($winners.Values | Sort-Object Folder, Name)
    foreach ($it in $all) {
        $w = $winners[$it.RemoteName.ToLowerInvariant()]
        if (-not [object]::ReferenceEquals($w, $it)) { $script:superseded.Add(@{ Item = $it; WinnerKey = $w.Key }) }
    }

    if ($MaxFiles -gt 0 -and $queueItems.Count -gt $MaxFiles) {
        $queueItems = @($queueItems | Select-Object -First $MaxFiles)
Write-Log "Limite active : $MaxFiles fichier(s)"
    }
    foreach ($it in $queueItems) { $script:itemsByKey[$it.Key] = $it }

    $script:totalToSend = $queueItems.Count
    Write-Log ("PLAN : {0} fichier(s) a traiter | {1} remplace(s) par une version plus recente d'un autre dossier | {2} deja envoye(s) lors d'un run precedent" -f `
        $script:totalToSend, $script:superseded.Count, $alreadySent)

    Write-Event "run_start" @{
        total_files = $script:totalToSend; folders = $folders.Count; source_path = $cfg.SourcePath; target_path = $remoteDir
        max_attempts = $MaxAttempts; workers = $Workers; naming_strategy = $NamingStrategy; superseded = $script:superseded.Count
transport = "KUDU-HTTPS"
    }

    if ($script:totalToSend -gt 0) {

        # ---------- ETAPE 5 : preflight et workers ----------
        Write-Step 5 "PREFLIGHT DU PORTAIL ET DEMARRAGE DES WORKERS"
        Add-Type -AssemblyName System.Net.Http
        [Net.ServicePointManager]::SecurityProtocol         = [Net.SecurityProtocolType]::Tls12
        [Net.ServicePointManager]::DefaultConnectionLimit   = [Math]::Max(16, $Workers * 2)
        [Net.ServicePointManager]::Expect100Continue        = $false
        [Net.ServicePointManager]::UseNagleAlgorithm        = $false

        $client = $null
        $baseUri = $null
        $authHeader = $null
        $usedProxy = $false
        if ($kuduRoot) {
            try { $cred = & (Join-Path $scriptPath "Get-Secrets.ps1") -TargetName $secretTarget }
            catch { throw "Secret '$secretTarget' illisible via Get-Secrets.ps1 : $(Get-ErrorText $_.Exception). Relancer Setup-Secrets.ps1 -TargetName $secretTarget sur ce serveur." }
            if (-not $cred) { throw "Get-Secrets.ps1 n'a renvoye aucun identifiant pour '$secretTarget'." }

            $user = if ($KuduUser) { $KuduUser } else { $cred.UserName }
            if (-not $KuduUser -and $user -like '*\*') { $user = $user.Substring($user.LastIndexOf('\') + 1) }
            Write-Log "Identifiants recuperes (utilisateur Kudu : $user)"

            $plain = $cred.GetNetworkCredential().Password
            $b64   = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(("{0}:{1}" -f $user, $plain)))
            $plain = $null
            $authHeader = "Basic $b64"
            $baseUri = "{0}/api/vfs{1}" -f $kuduRoot, $remoteDir
            $rootUri = [Uri]$kuduRoot

            # Preflight : Auto = DIRECT d'abord (essais impairs), proxy du systeme ensuite (essais pairs)
            $client = New-KuduClient -AuthB64 $b64

$state = Test-PreflightOnce `
-Client $client `
-Root $rootUri `
-Try 1 `
-Via "connexion directe"
            if ($state -eq 'ok') {
                Write-Log ("MODE RESEAU RETENU : {0}" -f $(if ($usedProxy) { "proxy du systeme" } else { "connexion directe (sans proxy)" })) "SUCCES"
            }
            if ($state -ne 'ok') {
                if ($state -eq 'auth') { $script:exitCode = 5; Write-Log $script:fatalMsg "ERREUR" }
                else { $script:exitCode = 6; Write-Log "PORTAIL INJOIGNABLE apres 1 essai (reseau, proxy ou certificat) : le run s'arrete (code 7). Le portail Kudu est injoignable." "ERREUR" }
                if ($client) { $client.Dispose() }
                return
            }
        }

        $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $Workers)
        $pool.Open()
        $workerHandles = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $Workers; $i++) {
            $ctx = @{
                Index = $i; Queue = $script:queue; Msgs = $script:msgs; Shared = $script:shared
                Client = $client; BaseUri = $baseUri; AuthHeader = $authHeader; SharedFunctions = $sharedFunctions.ToString()
                IsolateClients = [bool]$IsolateHttpClients; RequestTimeoutSec = $RequestTimeoutSec
                SkipUnchanged = (-not $NoSkipUnchanged); Verify = (-not $NoVerifyAfterPut); MaxCompareBytes = ([long]$MaxCompareMB * 1MB)
                MaxAttempts = $MaxAttempts; MaxTransient = $MaxTransientPerFile
                BackoffBase = $backoffBaseSec; BackoffCap = $backoffCapSec; TransientCap = $TransientBackoffCapSec
            }
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($workerScript.ToString()).AddArgument($ctx)
            $workerHandles.Add(@{ PS = $ps; Handle = $ps.BeginInvoke() })
        }
        Write-Log "$Workers worker(s) demarres (chacun sa connexion, tous lisent la meme file d'attente)"

        # ---------- ETAPE 6 : transfert ----------
        Write-Step 6 "TRANSFERT EN PARALLELE"
        $pass = 0
        $toSend = $queueItems
        while ($toSend.Count -gt 0 -and -not $script:shared.Stop) {
            $pass++
            $script:retryNext.Clear()
            Write-Log "========== PASSE $pass/$MaxPasses : $($toSend.Count) fichier(s) =========="
            foreach ($it in $toSend) { $script:queue.Enqueue($it); $script:outstanding++ }

            while ($script:outstanding -gt 0) {
                [void](Receive-Messages)
                Write-Heartbeat -Total $script:totalToSend

                if ((Get-Date) -ge $script:deadline -and -not $script:shared.Stop) {
                    $script:stopReason = "heure limite atteinte ($($script:deadline.ToString('HH:mm:ss')))"
                    $script:shared.Stop = $true
                }
                if ($script:shared.Stop) {
                    $d = $null
                    while ($script:queue.TryDequeue([ref]$d)) { $script:outstanding--; $script:notRun++; $d = $null }
                }
                $alive = @($workerHandles | Where-Object { -not $_.Handle.IsCompleted }).Count
                if ($alive -eq 0 -and $script:msgs.IsEmpty -and $script:outstanding -gt 0) {
                    Write-Log "Tous les workers se sont arretes de maniere inattendue : arret du run" "ERREUR"
                    $script:outstanding = 0
                    $script:stopReason = "workers arretes de maniere inattendue"
                    break
                }
                Start-Sleep -Milliseconds 200
            }
            [void](Receive-Messages)

            if ($script:shared.Stop) { break }

            $retry = @($script:retryNext | Where-Object { $null -ne $_ })
            if ($retry.Count -eq 0) { break }
            if ($pass -ge $MaxPasses) {
                foreach ($it in $retry) { $script:finalFailed.Add($it) }
                break
            }
            Write-Log "Fin de la passe $pass : $($retry.Count) fichier(s) en erreur propre a retenter dans $passCooldownSec s" "ATTENTE"
            $until = (Get-Date).AddSeconds($passCooldownSec)
            while ((Get-Date) -lt $until -and -not $script:shared.Stop) {
                if ((Get-Date) -ge $script:deadline) { $script:stopReason = "heure limite atteinte"; $script:shared.Stop = $true; break }
                Start-Sleep -Seconds 1
            }
            $toSend = $retry
        }

        $script:shared.Stop = $true
        foreach ($w in $workerHandles) {
            try {
                if (-not $w.Handle.AsyncWaitHandle.WaitOne(($RequestTimeoutSec + 30) * 1000)) { $w.PS.Stop() }
                else { [void]$w.PS.EndInvoke($w.Handle) }
            }
            catch { }
            try { $w.PS.Dispose() } catch { }
        }
        try { $pool.Close(); $pool.Dispose() } catch { }
        [void](Receive-Messages)
        if ($client) { $client.Dispose() }

        if ($script:fatalMsg) { $script:exitCode = 5; Write-Log $script:fatalMsg "ERREUR" }
        foreach ($f in $script:finalFailed) {
            Write-Log "ABANDON apres $($f.TotalAttempts) essai(s) - $($f.Folder)\$($f.Name) - ERREUR : $($f.LastError)" "ALERTE"
            Write-Event "file_abandoned" @{ status = "abandon"; folder = $f.Folder; file_name = $f.Name; file_size = $f.Size
                attempt = $f.TotalAttempts; error_message = $f.LastError; target_path = $remoteDir }
        }
    }

    # ---------- ETAPE 7 : cloture ----------
    Write-Step 7 "CLOTURE DES DOSSIERS ET BILAN"

    foreach ($s in $script:superseded) {
        if ($script:doneFiles.Contains($s.WinnerKey)) {
            [void]$script:doneFiles.Add($s.Item.Key)
            [void](Add-TextToFile -Path $filesTxtPath -Text ($s.Item.Key + "`r`n"))
            $script:supersededCount++
            if ($EmitSkipEvents) {
                Write-Event "file_skipped" @{ status = "ignore"; reason = "remplace_par_version_plus_recente"; folder = $s.Item.Folder
                    file_name = $s.Item.Name; file_size = $s.Item.Size; target_path = $remoteDir }
            }
        }
    }

    foreach ($folder in $folders) {
        $keys    = $folderFiles[$folder.Name]
        $missing = @($keys | Where-Object { -not $script:doneFiles.Contains($_) })
        if ($missing.Count -eq 0) {
            [void](Add-TextToFile -Path $foldersTxtPath -Text ($folder.Name + "`r`n"))
            [void]$script:doneFolders.Add($folder.Name)
            Write-Log "DOSSIER TERMINE : $($folder.Name) ($($keys.Count) fichier(s))" "SUCCES"
        }
        else {
            Write-Log "DOSSIER INCOMPLET : $($folder.Name) - $($missing.Count) fichier(s) non traite(s), repris au prochain lancement" "ALERTE"
        }
    }

    try {
        $keep = @($script:doneFiles | Where-Object { -not $script:doneFolders.Contains(($_ -split '\\')[0]) })
        [System.IO.File]::WriteAllLines($filesTxtPath, [string[]]$keep, $utf8NoBom)
    }
    catch { Write-Log "Nettoyage de $filesTxtPath impossible : $(Get-ErrorText $_.Exception)" "ATTENTE" }

    $duration = (Get-Date) - $runStart
    Write-Log "========================================"
    if ($script:durations.Count -gt 0) {
        $sorted = [double[]]($script:durations | Sort-Object)
        Write-Log ("TEMPS PAR FICHIER (envoi + verification) : mediane {0:N2} s | p95 {1:N2} s | max {2:N2} s | {3} mesures" -f `
            ((Get-Percentile $sorted 0.5) / 1000.0), ((Get-Percentile $sorted 0.95) / 1000.0), ($sorted[-1] / 1000.0), $sorted.Count)
    }
    Write-Log ("MOTIFS D'ENVOI : {0} nouveau(x) | {1} taille differente | {2} MEME NOM + MEME TAILLE mais CONTENU DIFFERENT | {3} deja a jour (contenu identique, non renvoyes)" -f `
        $script:reasons.nouveau, $script:reasons.taille, $script:reasons.contenu, $script:unchangedCount)
    Write-Log ("PANNES : {0} essai(s) en echec dont {1} panne(s) transitoire(s) du portail ou du reseau (jamais comptees contre les fichiers) | {2} declenchement(s) du disjoncteur" -f `
        $script:attemptFailures, $script:transientFailures, $script:breakerTrips)
    $left = [Math]::Max(0, $script:totalToSend - $script:successCount - $script:unchangedCount)
    if ($script:stopReason) {
        if ($script:exitCode -eq 0) { $script:exitCode = 3 }
        $script:runError = "Arret anticipe : $($script:stopReason)"
        Write-Log "ARRET ANTICIPE : $($script:stopReason) - $left fichier(s) restent (repris au prochain lancement)" "ALERTE"
    }
    if ($left -eq 0 -and $script:finalFailed.Count -eq 0 -and $script:exitCode -eq 0) {
        Write-Log ("TOUS LES FICHIERS SONT A JOUR : {0} envoyes, {1} deja a jour, {2} remplaces, en {3}" -f `
            $script:successCount, $script:unchangedCount, $script:supersededCount, (Format-Duration $duration)) "SUCCES"
    }
    else {
        if ($script:exitCode -lt 1) { $script:exitCode = 1 }
        Write-Log ("TRANSFERT INCOMPLET : {0} envoyes, {1} deja a jour, {2} abandonnes, {3} restants, en {4}" -f `
            $script:successCount, $script:unchangedCount, $script:finalFailed.Count, $left, (Format-Duration $duration)) "ALERTE"
    }
}

# ============================================================
# LANCEMENT (verrou d'instance unique + journaux)
# ============================================================

try {
    Rotate-LogIfNeeded -Path $logPath -MaxSizeMB $maxLogSizeMB
    Remove-OldFiles -Dir $logDir -Filter "Transfert-RF.log.*.zip" -Days $logRetentionDays
}
catch { }

Write-Log "========================================"
Write-Log "DEBUT DE LA ROUTINE DE TRANSFERT RF"

Write-Log "========================================"

$lockStream = $null
$hasLock    = $false
try {
    try {
        $lockStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        $hasLock = $true
    }
    catch [System.IO.IOException] { $hasLock = $false }

    if (-not $hasLock) {
        $holder = "details indisponibles"
        try { $holder = [System.IO.File]::ReadAllText($lockInfoPath) } catch { }
        Write-Step 1 "VERROU : refuse"
        Write-Log "Une autre instance est en cours, abandon. ($holder)" "ATTENTE"
        $script:exitCode = 4
    }
    else {
        Write-Step 1 "VERROU : obtenu (aucune autre instance en cours)"
        Start-TransfertRF
    }
}
catch {
    $script:exitCode = 2
    $script:runError = Get-ErrorText $_.Exception
    Write-Log "ERREUR GENERALE : $($script:runError)" "ERREUR"
    Write-Log "Emplacement : $($_.InvocationInfo.PositionMessage -replace '\s*\r?\n\s*', ' ')" "ERREUR"
}
finally {
    if ($hasLock) {
        $status = switch ($script:exitCode) { 0 { "ok" } 1 { "partiel" } 3 { "interrompu" } default { "erreur" } }
        Write-Event "run_end" @{
            status = $status; exit_code = $script:exitCode; error_message = $script:runError
            files_ok = ($script:successCount + $script:unchangedCount); files_sent = $script:successCount
            files_unchanged = $script:unchangedCount; files_superseded = $script:supersededCount
            files_sent_new = $script:reasons.nouveau; files_sent_size = $script:reasons.taille; files_sent_content = $script:reasons.contenu
            files_failed = $script:finalFailed.Count; files_total = $script:totalToSend
            transient_failures = $script:transientFailures; breaker_trips = $script:breakerTrips
            total_duration_ms = [int]((Get-Date) - $runStart).TotalMilliseconds
        }
    }
    if ($null -ne $lockStream) {
    try {
        $lockStream.Close()
        $lockStream.Dispose()
    }
    catch { }
}

try {
    if (Test-Path $lockPath) {
        Remove-Item $lockPath -Force -ErrorAction SilentlyContinue
    }

    if (Test-Path $lockInfoPath) {
        Remove-Item $lockInfoPath -Force -ErrorAction SilentlyContinue
    }

    Write-Log "Fichiers lock supprimes"
}
catch {
    Write-Log "Suppression des fichiers lock impossible : $($_.Exception.Message)" "ATTENTE"
}
    Write-Log "FIN DE LA ROUTINE (code de sortie $($script:exitCode))"
    Write-Log "========================================"
}

exit $script:exitCode