#Requires -Version 5.1
<#
.SYNOPSIS
    Transfert des fichiers OA (PDF generes par M3) vers le portail fournisseur Azure - v1.1
    (architecture Transfert-RF v4.4 : orchestrateur + workers paralleles, Kudu HTTPS, SHA-256, lock, circuit breaker).

.DESCRIPTION
    SOURCE      : \\sabcweb101\_OA_Locales  (fichiers deposes DIRECTEMENT dans le dossier, pas de sous-dossiers dates)
    SELECTION   : (v1.1) UNIQUEMENT les fichiers dont le nom respecte
                  -NamePattern, et dont le nom n'existe PAS deja dans <source>\archive (deja envoye lors d'un run precedent :
                  c'est ce qui evite de renvoyer d'anciens fichiers, ex. de mars, dont la date a ete rafraichie).
                  -IncludeAlreadyArchived pour les inclure quand meme.
    DESTINATION : /site/wwwroot/wwwroot/files/oa/
    ARCHIVAGE   : apres transfert VERIFIE (ou fichier deja identique sur le portail) le fichier est DEPLACE vers
                  <source>\archive (jamais supprime). Nom deja pris dans archive => suffixe horodate.

    ARCHITECTURE
      - Thread principal (chef d'orchestre) : inventaire, file d'attente, logs, suivi, circuit breaker, bilan.
      - N workers (RunspacePool) : chacun lit un fichier, calcule le SHA-256, COMPARE avec le fichier REEL du portail
        (relu par HTTPS), envoie si besoin, RELIT le fichier distant et verifie le SHA-256, puis archive.
      - Connexions HTTPS persistantes (un HttpClient partage, pool de connexions), connexion DIRECTE (sans proxy). La validation du certificat n'est JAMAIS desactivee.

    ANTI-DOUBLON
      Un fichier n'est ignore QUE si sa taille ET son SHA-256 sont identiques a ceux du fichier present sur le portail.
      Meme nom + meme taille + SHA-256 different => le fichier est ENVOYE. L'historique local (Fichiers-OA.txt) ne sert
      qu'a la reprise : sa cle contient nom|taille|date de modification, donc un fichier regenere est retraite.

    RETRY
      Erreurs transitoires (timeout, coupure, HTTP 408/429/5xx) : jamais comptees contre le fichier, attente exponentielle
      avec jitter (2 s -> 60 s) jusqu'a l'heure limite. Erreurs de fichier (HTTP 4xx autres que 401/403, verification SHA-256
      en echec) : plafonnees par -MaxAttempts, puis reprises en passe suivante (-MaxPasses). 401/403 : arret (code 6).
      Fichier invalide (vide) : jamais envoye, deplace dans <source>\error.

    CODES DE SORTIE
      0 succes total | 1 partiel | 2 erreur generale | 3 arret anticipe (heure limite)
      4 autre instance active | 5 authentification refusee | 6 portail inaccessible

.EXAMPLE
    .\Transfert-OA.ps1 -Mode Production -ConfirmProduction

#>
[CmdletBinding()]
param(
    [switch]$ForceReprocess,
    [int]$MaxFiles = 0,
    [ValidateRange(1, 16)][int]$Workers = 6,
    [ValidateRange(1, 15)][int]$MaxAttempts = 6,           # tentatives pour les erreurs PROPRES AU FICHIER
    [ValidateRange(1, 10)][int]$MaxPasses = 3,
    [int]$MaxTransientPerFile = 60,                        # garde-fou "fichier empoisonne"
    [int]$TransientBackoffCapSec = 60,
    [int]$RequestTimeoutSec = 120,
    [int]$MaxRunMinutes = 240,
    [string]$StopAt = "",

    # --- Reseau ---
    [int]$PreflightGiveUpMinutes = 15,                     # 0 = attendre jusqu'a l'heure limite
    [switch]$IsolateHttpClients,                           # plan B : un client HTTP par worker

    # --- Comparaison / verification ---
    [switch]$NoSkipUnchanged,                              # envoyer TOUS les fichiers sans comparer
    [switch]$NoVerifyAfterPut,
    [int]$MaxCompareMB = 50,
    [switch]$EmitSkipEvents,
    [switch]$NoValidateSignature,
    [int]$MinFileAgeSec = 30,                              # ignore les fichiers modifies il y a moins de N s (M3 ecrit encore)

    # --- Chemins ---
    [string[]]$Extensions = @('.pdf'),
[string]$NamePattern = '^OA_[A-Z]{2}[0-9]+_36[0-9]+\.pdf$', # ex. OA_FT00009_3654978.pdf (insensible a la casse)
    [switch]$IncludeAlreadyArchived,                       # inclure les fichiers dont le nom existe deja dans archive
    [string]$SourcePath = "\\sabcweb101\_OA_Locales",
    [string]$ArchiveDir = "",                              # defaut : <source>\archive
    [string]$ErrorDir = "",                                # defaut : <source>\error
    [string]$TargetDir = "/site/wwwroot/wwwroot/files/oa/",
    [string]$KuduHost = "sabcazupfap101.scm.azurewebsites.net",
    [string]$KuduUser = "",
    [string]$SecretTarget = "kudu-prod.cred",

    [ValidateSet("Normal", "AboveNormal", "High")][string]$PriorityClass = "AboveNormal",
    [int]$HeartbeatSec = 60
)

$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"

# ============================================================
# FONCTIONS PARTAGEES (definies une fois, recopiees dans chaque worker)
# ============================================================
$sharedFunctions = {
    function Get-Sha256Hex {
        param([byte[]]$Bytes)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '') }
        finally { $sha.Dispose() }
    }

    # Compare le contenu local au contenu distant : 'identique' | 'taille' | 'contenu'
    function Compare-Content {
        param([byte[]]$Local, [byte[]]$Remote)
        if ($Local.LongLength -ne $Remote.LongLength) { return 'taille' }
        if ((Get-Sha256Hex $Local) -eq (Get-Sha256Hex $Remote)) { return 'identique' }
        return 'contenu'
    }

    # Validation minimale : retourne $null si OK, sinon le motif d'invalidite (erreur DEFINITIVE, pas de retry)
    function Test-FileValid {
        param([string]$Name, [byte[]]$Bytes, [bool]$CheckSignature)
        if ($Bytes.LongLength -eq 0) { return "Fichier vide (0 octet)" }
        if (-not $CheckSignature) { return $null }
        $ext = [System.IO.Path]::GetExtension($Name).ToLowerInvariant()
        if ($ext -eq '.pdf') {
            $n = [Math]::Min(1024, $Bytes.Length)
            if ([System.Text.Encoding]::ASCII.GetString($Bytes, 0, $n).IndexOf('%PDF-') -lt 0) { return "En-tete PDF (%PDF-) introuvable : fichier invalide ou corrompu" }
        }
        elseif ($ext -eq '.tif' -or $ext -eq '.tiff') {
            if ($Bytes.Length -lt 4) { return "Fichier TIFF trop court" }
            $ii = ($Bytes[0] -eq 0x49 -and $Bytes[1] -eq 0x49 -and $Bytes[2] -eq 0x2A -and $Bytes[3] -eq 0x00)
            $mm = ($Bytes[0] -eq 0x4D -and $Bytes[1] -eq 0x4D -and $Bytes[2] -eq 0x00 -and $Bytes[3] -eq 0x2A)
            if (-not ($ii -or $mm)) { return "Signature TIFF invalide : fichier invalide ou corrompu" }
        }
        return $null
    }

    # DEPLACE un fichier (jamais de suppression). Nom deja pris => suffixe horodate. Retourne @{ Ok; Dest; Error }
    function Move-FileSafe {
        param([string]$Src, [string]$DestDir)
        try {
            if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
            $name = [System.IO.Path]::GetFileName($Src)
            $dest = Join-Path $DestDir $name
            if (Test-Path -LiteralPath $dest) {
                $base = [System.IO.Path]::GetFileNameWithoutExtension($name)
                $ext  = [System.IO.Path]::GetExtension($name)
                $dest = Join-Path $DestDir ("{0}_{1}{2}" -f $base, (Get-Date -Format 'yyyyMMdd-HHmmssfff'), $ext)
            }
            $last = ''
            for ($i = 1; $i -le 4; $i++) {
                try { [System.IO.File]::Move($Src, $dest); return @{ Ok = $true; Dest = $dest; Error = $null } }
                catch { $last = $_.Exception.Message; Start-Sleep -Milliseconds (500 * $i) }
            }
            return @{ Ok = $false; Dest = $dest; Error = $last }
        }
        catch { return @{ Ok = $false; Dest = $null; Error = $_.Exception.Message } }
    }
}
. $sharedFunctions

# ============================================================
# CHEMINS ET CONFIGURATION
# ============================================================
$scriptPath = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$dataDir    = Join-Path $scriptPath "data"
$logDir     = Join-Path $dataDir "logs"
if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

$runId    = [guid]::NewGuid().ToString()
$runStart = Get-Date

$extList    = @($Extensions | ForEach-Object { $_.ToLowerInvariant() })
$remoteDir  = '/' + $TargetDir.Trim('/') + '/'
$kuduRoot   = "https://$KuduHost"
if (-not $ArchiveDir) { $ArchiveDir = Join-Path $SourcePath "archive" }
if (-not $ErrorDir)   { $ErrorDir   = Join-Path $SourcePath "error" }

$logPath      = Join-Path $logDir "Transfert-OA.log"
$eventPath    = Join-Path $logDir "events.jsonl"
$filesTxtPath = Join-Path $logDir "Fichiers-OA.txt"
$lockPath     = Join-Path $logDir "TransfertOA_Production.lock"
$lockInfoPath = Join-Path $logDir "TransfertOA_Production.lock.info"

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$backoffBaseSec   = 2
$backoffCapSec    = 45                        # erreurs propres au fichier
$passCooldownSec  = 90
$breakerThreshold = [Math]::Max(6, $Workers * 3)
$maxLogSizeMB     = 10
$logRetentionDays = 30

# ============================================================
# ETAT GLOBAL (thread principal uniquement : seul ecrivain des fichiers de suivi et de log)
# ============================================================
$script:exitCode        = 0
$script:runError        = ""
$script:stopReason      = $null
$script:fatalMsg        = $null
$script:lastPreflightError = ""
$script:certDiagDone    = $false
$script:successCount    = 0
$script:unchangedCount  = 0
$script:invalidCount    = 0
$script:archivedCount   = 0
$script:archiveFailures = 0
$script:reasons         = @{ nouveau = 0; taille = 0; contenu = 0 }
$script:attemptFailures = 0
$script:transientFailures = 0
$script:totalToSend     = 0
$script:consecFail      = 0
$script:successStreak   = 0
$script:breakerTrips    = 0
$script:outstanding     = 0
$script:notRun          = 0
$script:lastHeartbeat   = Get-Date
$script:doneFiles       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$script:itemsByKey      = @{}
$script:finalFailed     = New-Object System.Collections.Generic.List[object]
$script:retryNext       = New-Object System.Collections.Generic.List[object]
$script:durations       = New-Object System.Collections.Generic.List[double]
$script:queue           = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:msgs            = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$script:shared          = [hashtable]::Synchronized(@{ Stop = $false; MaxActive = $Workers; PauseUntilTicks = [long]0; LastSuccessTicks = [long]0 })
$script:deadline        = $null

# ============================================================
# FONCTIONS UTILITAIRES
# ============================================================

# Ajoute du texte a un fichier, meme s'il est ouvert ailleurs (Notepad++, lecteur...). 10 essais.
function Get-ErrorText {
    param($Exception)

    $m = New-Object System.Collections.Generic.List[string]
    $e = $Exception

    while ($null -ne $e) {
        if ($e.Message -and -not $m.Contains($e.Message)) {
            $m.Add($e.Message)
        }
        $e = $e.InnerException
    }

    if ($m.Count -eq 0) {
        return "Erreur inconnue"
    }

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
    param([string]$Message, [string]$Level = "INFO")
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    [void](Add-TextToFile -Path $logPath -Text ($line + "`r`n"))      # une erreur de log n'arrete JAMAIS le transfert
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

# Evenement JSON (une ligne par evenement) pour la supervision
function Write-Event {
    param([string]$EventType, [hashtable]$Data = @{})
    try {
        $e = [ordered]@{
            event_id   = [guid]::NewGuid().ToString()
            timestamp  = (Get-Date -Format "o")
            event_type = $EventType
            run_id     = $runId
            flow       = "OA"
mode = "Production"
            host       = $KuduHost
        }
        foreach ($k in $Data.Keys) { $e[$k] = $Data[$k] }
        [void](Add-TextToFile -Path $eventPath -Text (($e | ConvertTo-Json -Compress) + "`n"))
    }
    catch { }
}

# Message d'erreur complet (exception + exceptions internes) sur une seule ligne
# Cle de suivi d'un fichier : nom|taille|date de modification (un fichier regenere a une cle differente)
function Get-FileKey {
    param($F)
    return ('{0}|{1}|{2}' -f $F.Name, $F.Length, $F.LastWriteTimeUtc.Ticks)
}

function Write-ContextInfo {
    try {
        $id    = [Security.Principal.WindowsIdentity]::GetCurrent()
        $admin = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $proc  = Get-Process -Id $PID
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
# RESEAU : client HTTP, preflight, diagnostic de certificat
# ============================================================

# Client HTTPS persistant. La validation du certificat reste ACTIVE (aucun callback permissif).
function New-KuduClient {
    param([string]$AuthB64)
    $h = New-Object System.Net.Http.HttpClientHandler
$h.UseProxy = $false
    $c = New-Object System.Net.Http.HttpClient($h)
    $c.Timeout = [TimeSpan]::FromSeconds($RequestTimeoutSec)
    $c.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Basic', $AuthB64)
    $c.DefaultRequestHeaders.UserAgent.ParseAdd('SABC-TransfertOA/1.1')
    return $c
}

# Diagnostic (sans rien envoyer, SANS accepter le certificat) : relit le certificat presente par le serveur pour
# prouver une interception TLS. Le callback REFUSE toujours la connexion, il ne fait que memoriser le certificat.
function Get-CertificateDiagnostic {
    param([string]$HostName, [int]$Port)
    $tcp = $null
    $ssl = $null
    try {
        $script:diagCert = $null
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect($HostName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(10000)) { return "diagnostic certificat : TCP $Port sans reponse en 10 s" }
        $tcp.EndConnect($iar)
        $cb = [System.Net.Security.RemoteCertificateValidationCallback]{ param($s, $c, $ch, $e) $script:diagCert = $c; return $false }
        $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, $cb)
        try { $ssl.AuthenticateAsClient($HostName) } catch { }
        if ($script:diagCert) {
            $c2 = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($script:diagCert)
            return ("certificat recu du serveur : emetteur=[{0}] sujet=[{1}] expire={2} empreinte={3}" -f $c2.Issuer, $c2.Subject, $c2.NotAfter.ToString('yyyy-MM-dd'), $c2.Thumbprint)
        }
        return "diagnostic certificat : aucun certificat recu"
    }
    catch { return "diagnostic certificat impossible : $(Get-ErrorText $_.Exception)" }
    finally {
        if ($ssl) { try { $ssl.Dispose() } catch { } }
        if ($tcp) { try { $tcp.Close() } catch { } }
    }
}

# UN essai de contact du portail : 'ok' | 'auth' | 'down'
function Test-PreflightOnce {
    param($Client, $Root, [int]$Try)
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

        Write-Log ("PREFLIGHT (essai {0}) : DNS {1} ms | TCP {2} ms | HTTP+auth {3} ms | HTTP {4}" -f $Try, $dnsMs, $tcpMs, $httpMs, $code)
        if ($code -ge 200 -and $code -lt 300) { return 'ok' }
        if ($code -eq 401 -or $code -eq 403) {
            $script:fatalMsg = "Authentification refusee par Kudu (HTTP $code) : verifier l'utilisateur de publication, le secret DPAPI '$SecretTarget' et l'authentification basique SCM"
            return 'auth'
        }
        return 'down'
    }
    catch {
        $script:lastPreflightError = Get-ErrorText $_.Exception
        Write-Log ("PREFLIGHT (essai {0}) : {1}" -f $Try, $script:lastPreflightError) "ATTENTE"
        # Erreur de certificat / TLS : on journalise UNE fois QUI a emis le certificat recu (preuve d'interception)
        if (-not $script:certDiagDone -and $script:lastPreflightError -match '(?i)certificat|certificate|trust|SSL|TLS') {
            $script:certDiagDone = $true
            Write-Log ("DIAGNOSTIC CERTIFICAT : " + (Get-CertificateDiagnostic -HostName $Root.Host -Port $Root.Port)) "ALERTE"
        }
        return 'down'
    }
}

# Verifie que le dossier distant existe, le cree sinon.
# v1.1 : on NE liste PLUS le dossier oa/ lui-meme (des milliers de fichiers : 35 a 120 s, timeouts). On liste son
# dossier PARENT (quelques entrees) et on y cherche "oa" de type dossier. Creation : PUT sur une URL terminee par "/".
function Initialize-RemoteDir {
    param(
        $Client,
        [string]$DirUri,
        [int]$MaxAttempts = 6
    )

    $trimmed   = $DirUri.TrimEnd('/')
    $cut       = $trimmed.LastIndexOf('/')
    $dirName   = [Uri]::UnescapeDataString($trimmed.Substring($cut + 1))
    $parentUri = $trimmed.Substring(0, $cut + 1)
    $lastError = ""

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            Write-Log "VFS : verification du dossier distant '$dirName' via le dossier parent (essai $attempt/$MaxAttempts)"
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = $Client.GetAsync($parentUri).GetAwaiter().GetResult()
            try {
                $code = [int]$r.StatusCode
                $body = if ($r.IsSuccessStatusCode) { $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() } else { '' }
            }
            finally { $r.Dispose() }

            if ($code -eq 401 -or $code -eq 403) {
                Write-Log "VFS : erreur definitive (HTTP $code)" "ERREUR"
                return $false
            }

            if ($code -ge 200 -and $code -lt 300) {
                $entries = @($body | ConvertFrom-Json)
                $found = @($entries | Where-Object { $_.name -ieq $dirName -and $_.mime -eq 'inode/directory' })
                if ($found.Count -gt 0) {
                    Write-Log ("VFS : dossier distant present ({0} ms)" -f $sw.ElapsedMilliseconds)
                    return $true
                }

                Write-Log "VFS : dossier '$dirName' absent, tentative de creation"
                $req = New-Object System.Net.Http.HttpRequestMessage((New-Object System.Net.Http.HttpMethod('PUT')), $DirUri)
                try {
                    [void]$req.Headers.TryAddWithoutValidation('If-Match', '*')
                    $resp = $Client.SendAsync($req).GetAwaiter().GetResult()
                    try { $createCode = [int]$resp.StatusCode } finally { $resp.Dispose() }
                }
                finally { $req.Dispose() }

                if ($createCode -ge 200 -and $createCode -lt 300) {
                    Write-Log "VFS : dossier cree (HTTP $createCode)"
                    return $true
                }
                $lastError = "Creation du dossier : HTTP $createCode"
            }
            else {
                $lastError = "Lecture du dossier parent : HTTP $code"
            }
        }
        catch {
            $lastError = Get-ErrorText $_.Exception
            Write-Log "VFS : erreur transitoire (essai $attempt/$MaxAttempts) : $lastError" "ATTENTE"
        }

        if ($attempt -lt $MaxAttempts) {
            $wait = [Math]::Min(60, [Math]::Pow(2, $attempt))
            Write-Log "VFS : nouvel essai dans $wait seconde(s)" "ATTENTE"
            Start-Sleep -Seconds $wait
        }
    }

    Write-Log "VFS : abandon apres $MaxAttempts essais. Derniere erreur : $lastError" "ERREUR"
    return $false
}

# ============================================================
# TRAITEMENT DES MESSAGES DES WORKERS (thread principal)
# ============================================================
$reasonText = @{
    nouveau = 'nouveau fichier sur le portail'
    taille  = 'taille differente de celle du portail'
    contenu = 'MEME NOM ET MEME TAILLE MAIS CONTENU DIFFERENT (SHA-256 different)'
}

# Journalise le resultat de l'archivage fait par le worker
function Write-ArchiveResult {
    param($m)
    if ($m.Archived) {
        $script:archivedCount++
        Write-Log ("      archive -> {0}" -f $m.ArchiveDest)
    }
    else {
        $script:archiveFailures++
        Write-Log ("ARCHIVAGE ECHEC - {0}\{1} : {2} (fichier laisse dans la source, archive au prochain lancement)" -f $m.Folder, $m.Name, $m.ArchiveError) "ALERTE"
    }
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
        Write-Log "Impossible d'ecrire dans $filesTxtPath ($($m.Key) pourrait etre revu au prochain lancement)" "ATTENTE"
    }
    $script:durations.Add([double]$m.DurationMs)

    Write-Log ("[{0}/{1}] SUCCES - {2}\{3} -> {4} ({5:N0} Ko, {6:N2} s, essai {7}, worker {8}, SHA-256 verifie) | motif : {9}" -f `
        ($script:successCount + $script:unchangedCount), $script:totalToSend, $m.Folder, $m.Name, $m.RemoteName, ($m.Size / 1KB), ($m.DurationMs / 1000.0), $total, $m.Worker, $reasonText[$m.Reason]) "SUCCES"
    Write-ArchiveResult $m

    Write-Event "file_attempt" @{
        status = "succes"; folder = $m.Folder; file_name = $m.Name; file_size = $m.Size; checksum = $m.Checksum
        attempt = $total; attempt_duration_ms = $m.DurationMs; total_duration_ms = $m.TotalMs
        remote_size = $m.RemoteSize; error_message = ""; target_path = $remoteDir; worker = $m.Worker
        remote_name = $m.RemoteName; reason = $m.Reason; archived = [bool]$m.Archived; archive_path = $m.ArchiveDest
    }
}

function Register-Unchanged {
    param($m)
    $script:unchangedCount++
    [void]$script:doneFiles.Add($m.Key)
    [void](Add-TextToFile -Path $filesTxtPath -Text ($m.Key + "`r`n"))
    Write-Log ("[{0}/{1}] DEJA A JOUR (taille + SHA-256 identiques a ceux du portail) - {2}\{3}" -f `
        ($script:successCount + $script:unchangedCount), $script:totalToSend, $m.Folder, $m.Name)
    Write-ArchiveResult $m
    if ($EmitSkipEvents) {
        Write-Event "file_skipped" @{ status = "ignore"; reason = "identique"; folder = $m.Folder; file_name = $m.Name
            file_size = $m.Size; checksum = $m.Checksum; remote_name = $m.RemoteName; target_path = $remoteDir; archived = [bool]$m.Archived }
    }
}

# Fichier invalide (vide...) : jamais envoye, DEPLACE dans le dossier error (jamais supprime)
function Register-Invalid {
    param($m)
    $it = $script:itemsByKey[$m.Key]
    $script:invalidCount++
    Write-Log ("FICHIER INVALIDE - {0}\{1} : {2}" -f $m.Folder, $m.Name, $m.Error) "ERREUR"
    Write-Event "file_invalid" @{ status = "invalide"; folder = $m.Folder; file_name = $m.Name; file_size = $m.Size; error_message = $m.Error }
    if ($it) {
        $mv = Move-FileSafe -Src $it.FullName -DestDir $ErrorDir
        if ($mv.Ok) {
            Write-Log "QUARANTAINE : $($m.Name) deplace vers $($mv.Dest)" "ALERTE"
            Write-Event "file_quarantined" @{ status = "quarantaine"; folder = $m.Folder; file_name = $m.Name; target_path = $mv.Dest; error_message = $m.Error }
        }
        else { Write-Log "QUARANTAINE IMPOSSIBLE : $($m.Name) : $($mv.Error)" "ERREUR" }
    }
}

# Disjoncteur : PAUSE generale + concurrence reduite. N'arrete JAMAIS le run (c'est l'heure limite qui l'arrete).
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
        # reprise progressive : +1 worker tous les 10 succes consecutifs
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
        'succes'   { Register-Success $m }
        'ignore'   { Register-Unchanged $m }
        'invalide' { Register-Invalid $m }
        'echec'    {
            $it = $script:itemsByKey[$m.Key]
            if ($it) { $it.TotalAttempts += $m.Attempts; $it.LastError = $m.Error }
            $script:retryNext.Add($it)
        }
        'fatal'    { $script:fatalMsg = "Authentification refusee : $($m.Error)"; $script:shared.Stop = $true; $script:notRun++ }
        default    { $script:notRun++ }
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
    $done = $script:successCount + $script:unchangedCount + $script:invalidCount
    $elapsed = (Get-Date) - $runStart
    $rate = if ($elapsed.TotalMinutes -gt 0) { $done / $elapsed.TotalMinutes } else { 0 }
    Write-Log ("PROGRESSION : {0}/{1} traites ({2} envoyes, {3} deja a jour, {4} invalides) | {5} echecs d'essai dont {6} pannes transitoires | concurrence {7}/{8} | {9:N1} fichiers/min | restant {10}" -f `
        $done, $Total, $script:successCount, $script:unchangedCount, $script:invalidCount, $script:attemptFailures, $script:transientFailures, $script:shared.MaxActive, $Workers, $rate, [Math]::Max(0, $script:outstanding))
    try {
        [System.IO.File]::WriteAllText($lockInfoPath, ("PID {0} | {1} | demarre {2} | heartbeat {3} | {4}/{5} fichiers" -f `
            $PID, [Security.Principal.WindowsIdentity]::GetCurrent().Name, $runStart.ToString('yyyy-MM-dd HH:mm:ss'),
            (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $done, $Total))
    } catch { }
}

# ------------------------------------------------------------
# CODE EXECUTE PAR CHAQUE WORKER (un runspace par worker)
# Un worker ne touche JAMAIS aux fichiers de log / suivi : il poste des messages dans $Ctx.Msgs.
# ------------------------------------------------------------
$workerScript = {
    param($Ctx)
    $ErrorActionPreference = 'Stop'
    . ([scriptblock]::Create($Ctx.SharedFunctions))        # memes fonctions que le chef (SHA-256, validation, deplacement)
    $rnd = New-Object System.Random(([Environment]::TickCount + 7919 * ($Ctx.Index + 1)))
    $client = $Ctx.Client                                  # HttpClient partage (thread-safe, connexions persistantes)
    $ownClient = $false

    # Plan B : un client HTTP (donc un pool de connexions) par worker
    if ($Ctx.IsolateClients) {
        $h0 = New-Object System.Net.Http.HttpClientHandler
$h0.UseProxy = $false
        $client = New-Object System.Net.Http.HttpClient($h0)
        $client.Timeout = [TimeSpan]::FromSeconds($Ctx.RequestTimeoutSec)
        $client.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::Parse($Ctx.AuthHeader)
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('SABC-TransfertOA/1.1-isolated')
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

    # ENVOI (PUT Kudu VFS). Ne leve jamais d'exception.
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

    # LIT le fichier du portail et le COMPARE au fichier local (taille puis SHA-256).
    # ARCHIVAGE : uniquement apres verification reussie (ou fichier deja identique sur le portail).
    # Securite : si le fichier source a change depuis l'inventaire (M3 l'a reecrit), on ne l'archive PAS.
   
    function Get-RemoteState {
    param([string]$Name, [byte[]]$LocalBytes)

    $uri  = $Ctx.BaseUri + [Uri]::EscapeDataString($Name)
    $req  = $null
    $resp = $null

    try {
        $req = New-Object System.Net.Http.HttpRequestMessage(
            [System.Net.Http.HttpMethod]::Get,
            $uri
        )

        $resp = $client.SendAsync(
            $req,
            [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
        ).GetAwaiter().GetResult()

        $status = [int]$resp.StatusCode

        if ($status -eq 404) {
            return @{
                State        = 'absent'
                Status       = 404
                Error        = $null
                RemoteLength = $null
            }
        }

        if (-not $resp.IsSuccessStatusCode) {
            $body = ''
            try {
                $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            } catch { }

            if ($body.Length -gt 160) {
                $body = $body.Substring(0,160)
            }

            return @{
                State        = 'erreur'
                Status       = $status
                Error        = $body
                RemoteLength = $null
            }
        }

        $len = $resp.Content.Headers.ContentLength

        if ($null -ne $len -and [long]$len -ne $LocalBytes.LongLength) {
            return @{
                State        = 'taille'
                Status       = $status
                Error        = $null
                RemoteLength = [long]$len
            }
        }

        if ($null -ne $len -and [long]$len -gt ([long]$Ctx.MaxCompareBytes)) {
            return @{
                State        = 'contenu'
                Status       = $status
                Error        = $null
                RemoteLength = [long]$len
            }
        }

        $rb = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()

        return @{
            State        = (Compare-Content $LocalBytes $rb)
            Status       = $status
            Error        = $null
            RemoteLength = $rb.LongLength
        }
    }
    catch {
        return @{
            State        = 'erreur'
            Status       = 0
            Error        = (Get-Err $_.Exception)
            RemoteLength = $null
        }
    }
    finally {
        if ($resp) { $resp.Dispose() }
        if ($req)  { $req.Dispose() }
    }
}

function Wait-Interruptible {
    param([double]$Seconds)

    $until = [DateTime]::UtcNow.AddSeconds($Seconds)

    while (
        -not $Ctx.Shared.Stop -and
        [DateTime]::UtcNow -lt $until
    ) {
        Start-Sleep -Milliseconds 250
    }
}
    function Invoke-Archive {
        param($Item, $R)
        $R.ArchiveEnabled = $true
        $R.Archived = $false; $R.ArchiveDest = $null; $R.ArchiveError = $null
        try {
            $fi = Get-Item -LiteralPath $Item.FullName -ErrorAction Stop
            if ($fi.Length -ne $R.Size -or $fi.LastWriteTimeUtc.Ticks -ne $Item.Ticks) {
                $R.ArchiveError = "le fichier a ete modifie pendant le transfert : non archive, il sera retraite au prochain lancement"
                return
            }
        }
        catch { $R.ArchiveError = "fichier source introuvable : $($_.Exception.Message)"; return }
        $mv = Move-FileSafe -Src $Item.FullName -DestDir $Ctx.ArchiveDir
        $R.Archived = [bool]$mv.Ok; $R.ArchiveDest = $mv.Dest; $R.ArchiveError = $mv.Error
    }

    # Traite UN fichier : lecture, validation, SHA-256, comparaison avec le portail, envoi, verification, archivage, reessais.
    function Process-Item {
        param($Item)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $remoteName = $Item.RemoteName
        $r = @{ Kind = 'final'; Key = $Item.Key; Folder = $Item.Folder; Name = $Item.Name; Status = 'echec'; Attempts = 0
                Error = ''; Size = 0L; Checksum = ''; DurationMs = 0; TotalMs = 0; RemoteSize = $null; Worker = $Ctx.Index
                RemoteName = $remoteName; Reason = 'nouveau'; ArchiveEnabled = $false; Archived = $false; ArchiveDest = $null; ArchiveError = $null }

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

        # validation : fichier invalide = erreur DEFINITIVE (pas de retry, jamais envoye)
        $inv = Test-FileValid -Name $Item.Name -Bytes $bytes -CheckSignature $Ctx.CheckSignature
        if ($inv) {
            $r.Status = 'invalide'; $r.Error = $inv; $r.Attempts = 1
            $r.TotalMs = [int]$sw.ElapsedMilliseconds
            return $r
        }
        $r.Checksum = Get-Sha256Hex $bytes

        # 2) COMPARAISON AVEC LE FICHIER REEL DU PORTAIL : on n'ignore le fichier que si taille ET SHA-256 sont identiques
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
                    if ($Ctx.ArchiveDir) { Invoke-Archive -Item $Item -R $r }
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
            while (-not $Ctx.Shared.Stop -and $Ctx.Shared.PauseUntilTicks -gt [DateTime]::UtcNow.Ticks) { Start-Sleep -Milliseconds 400 }   # disjoncteur : pause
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
                if ($Ctx.ArchiveDir) { Invoke-Archive -Item $Item -R $r }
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
                # Garde-fou "fichier empoisonne" : le portail repond aux AUTRES fichiers (succes < 5 min) mais celui-ci echoue depuis trop longtemps
                $recent = (([DateTime]::UtcNow.Ticks - $Ctx.Shared.LastSuccessTicks) -lt 3000000000) -and ($Ctx.Shared.LastSuccessTicks -gt 0)
                if ($transient -gt $Ctx.MaxTransient -and $recent) { $hard++ }
                $n = [Math]::Min($transient, 6)
                $wait = [Math]::Min($Ctx.TransientCap, $Ctx.BackoffBase * [Math]::Pow(2, $n - 1)) * (0.5 + 0.5 * $rnd.NextDouble())   # exponentiel + jitter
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
            # 'exhausted' = vraie erreur du fichier -> echec (reprise en passe suivante). 'stop' = heure limite : reste a faire, sans penalite.
            $r.Status = if ($exitReason -eq 'exhausted') { 'echec' } else { 'annule' }
        }
        $r.TotalMs = [int]$sw.ElapsedMilliseconds
        return $r
    }

    try {
        while (-not $Ctx.Shared.Stop) {
            if ($Ctx.Index -ge $Ctx.Shared.MaxActive) { Start-Sleep -Milliseconds 300; continue }   # concurrence reduite : ce worker dort
            $item = $null
            if (-not $Ctx.Queue.TryDequeue([ref]$item)) { Start-Sleep -Milliseconds 150; continue }
            try { $res = Process-Item -Item $item }
            catch {
                $res = @{ Kind = 'final'; Key = $item.Key; Folder = $item.Folder; Name = $item.Name; Status = 'echec'; Attempts = 1
                          Error = ("Erreur interne du worker : " + $_.Exception.Message); Size = 0L; Checksum = ''; DurationMs = 0
                          TotalMs = 0; RemoteSize = $null; Worker = $Ctx.Index; RemoteName = $item.RemoteName; Reason = 'nouveau'
                          ArchiveEnabled = $false; Archived = $false; ArchiveDest = $null; ArchiveError = $null }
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
function Start-TransfertOA {

    # ---------- ETAPE 2 : contexte ----------
    Write-Step 2 "CONTEXTE, PRIORITE ET HEURE LIMITE"
Write-Log ("Mode=Production | workers={0} | essais/fichier={1} | passes={2}" -f `
$Workers,$MaxAttempts,$MaxPasses)
    Write-Log "Source=$SourcePath | Archive=$ArchiveDir | Erreur=$ErrorDir | Destination=$remoteDir | extensions=$($extList -join ',')"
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

    # Fenetre de selection des fichiers
    try {
$script:selNameRx = [regex]::new(
    $NamePattern,
    [Text.RegularExpressions.RegexOptions]::IgnoreCase
)
}
catch {
    throw "-NamePattern invalide ('$NamePattern') : $(Get-ErrorText $_.Exception)"
}

Write-Log ("SELECTION : nom = {0} | fichiers deja presents dans archive = {1}" -f `
    $NamePattern,
    $(if ($IncludeAlreadyArchived) { "INCLUS" } else { "exclus (deja envoyes)" }))

    # ---------- ETAPE 3 : source et suivi ----------
    Write-Step 3 "SOURCE ET SUIVI (ce qui est deja parti)"
    $sourceOk = $false
    for ($i = 1; $i -le 3; $i++) {
        if (Test-Path -LiteralPath $SourcePath) { $sourceOk = $true; break }
        Write-Log "Dossier source inaccessible (essai $i/3), nouvel essai dans 10 s : $SourcePath" "ATTENTE"
        Start-Sleep -Seconds 10
    }
    if (-not $sourceOk) { throw "Dossier source inaccessible apres 3 essais : $SourcePath" }
    Write-Log "Dossier source accessible : $SourcePath"

    if (-not $ForceReprocess -and (Test-Path -LiteralPath $filesTxtPath)) {
        Get-Content -LiteralPath $filesTxtPath -Encoding UTF8 | ForEach-Object {
            $n = $_.Trim([char]0xFEFF, ' ', "`t")
            if ($n) { [void]$script:doneFiles.Add($n) }
        }
    }
    Write-Log "Suivi charge : $($script:doneFiles.Count) fichier(s) deja transferes mais pas encore archives (reprise)"

    # ---------- ETAPE 4 : plan ----------
    Write-Step 4 "INVENTAIRE ET PLAN D'ENVOI"

    # 4a) Noms deja presents dans l'archive = fichiers deja envoyes lors d'un run precedent.
    #     On retire aussi le suffixe horodate ajoute en cas de doublon (nom_yyyyMMdd-HHmmssfff.pdf -> nom.pdf).
    $archivedNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if (-not $IncludeAlreadyArchived -and (Test-Path -LiteralPath $ArchiveDir)) {
        $swA = [System.Diagnostics.Stopwatch]::StartNew()
        $suffixRx = [regex]'^(?<base>.+)_\d{8}-\d{9}(?<ext>\.[^.]+)$'
        try {
            foreach ($p in [System.IO.Directory]::EnumerateFiles($ArchiveDir, '*', [System.IO.SearchOption]::AllDirectories)) {
                $n = [System.IO.Path]::GetFileName($p)
                [void]$archivedNames.Add($n)
                $mm = $suffixRx.Match($n)
                if ($mm.Success) { [void]$archivedNames.Add($mm.Groups['base'].Value + $mm.Groups['ext'].Value) }
            }
        }
        catch { throw "Lecture de l'archive impossible ($ArchiveDir) : $(Get-ErrorText $_.Exception). Relancer, ou utiliser -IncludeAlreadyArchived en connaissance de cause." }
        Write-Log ("Archive lue : {0} nom(s) deja envoyes ({1:N1} s)" -f $archivedNames.Count, ($swA.ElapsedMilliseconds / 1000.0))
    }

    # 4b) Inventaire de la source (dossier racine uniquement : archive\ et error\ ne sont jamais relus).
    #     EnumerateFiles : la date et la taille viennent directement du listing, beaucoup plus rapide que Get-ChildItem | Where-Object.
    $swS = [System.Diagnostics.Stopwatch]::StartNew()
    $scanned = 0; $badName = 0; $outOfRange = 0
    $inWindow = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $di = New-Object System.IO.DirectoryInfo($SourcePath)
    foreach ($f in $di.EnumerateFiles('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
        $scanned++
        if ($extList -notcontains $f.Extension.ToLowerInvariant() -or -not $script:selNameRx.IsMatch($f.Name)) { $badName++; continue }
$inWindow.Add($f)
    }
    # du plus ancien au plus recent (rattrapage dans l'ordre chronologique)
$allFiles = @($inWindow |Sort-Object LastWriteTime, Name)
    Write-Log ("INVENTAIRE : {0} fichier(s) dans la source | {1} hors motif de nom/extension | {2} retenus ({3:N1} s)" -f `
    $scanned,
    $badName,
    $allFiles.Count,
    ($swS.ElapsedMilliseconds / 1000.0))

    # 4c) Decision par fichier
    $all            = New-Object System.Collections.ArrayList
    $pendingArchive = New-Object System.Collections.ArrayList
    $tooFresh = 0
    $alreadyArchived = 0
    $nowUtc = [DateTime]::UtcNow

    foreach ($f in $allFiles) {
        $key = Get-FileKey $f
        $item = [pscustomobject]@{
            Key           = $key
            Folder        = '_OA_Locales'
            Name          = $f.Name
            RemoteName    = $f.Name               # le nom sur le portail est TOUJOURS le nom d'origine (jamais renomme)
            FullName      = $f.FullName
            Size          = $f.Length
            Ticks         = $f.LastWriteTimeUtc.Ticks
            TotalAttempts = 0
            LastError     = ''
        }

        $decision = 'a_envoyer'
        if (-not $ForceReprocess -and $script:doneFiles.Contains($key)) {
            $decision = 'reprise_archivage'
            [void]$pendingArchive.Add($item)
        }
        elseif ($archivedNames.Contains($f.Name)) {
            $decision = 'ignore_deja_dans_archive'
            $alreadyArchived++
        }
        elseif (($nowUtc - $f.LastWriteTimeUtc).TotalSeconds -lt $MinFileAgeSec) {
            $decision = 'reporte_trop_recent'
            $tooFresh++
            Write-Log "Fichier trop recent (modifie il y a moins de $MinFileAgeSec s, M3 ecrit peut-etre encore), reporte : $($f.Name)" "ATTENTE"
        }
        else {
            [void]$all.Add($item)
        }
    }

    $queueItems = @($all)
    if ($MaxFiles -gt 0 -and $queueItems.Count -gt $MaxFiles) {
        $queueItems = @($queueItems | Select-Object -First $MaxFiles)
        Write-Log "Limite active : $MaxFiles fichier(s) (les plus anciens de la periode)" "ATTENTE"
    }
    foreach ($it in $queueItems) { $script:itemsByKey[$it.Key] = $it }
    $script:totalToSend = $queueItems.Count

    # Reprise : fichiers deja transferes et verifies lors d'un run interrompu mais jamais archives
    foreach ($pa in $pendingArchive) {
        $mv = Move-FileSafe -Src $pa.FullName -DestDir $ArchiveDir
        if ($mv.Ok) { $script:archivedCount++; Write-Log "REPRISE ARCHIVAGE : $($pa.Name) -> $($mv.Dest)" "SUCCES" }
        else { $script:archiveFailures++; Write-Log "REPRISE ARCHIVAGE ECHEC : $($pa.Name) : $($mv.Error)" "ALERTE" }
    }

    if ($script:totalToSend -gt 0) {

        # ---------- ETAPE 5 : preflight et workers ----------
        Write-Step 5 "PREFLIGHT DU PORTAIL ET DEMARRAGE DES WORKERS"
        Add-Type -AssemblyName System.Net.Http
        [Net.ServicePointManager]::SecurityProtocol         = [Net.SecurityProtocolType]::Tls12
        [Net.ServicePointManager]::DefaultConnectionLimit   = [Math]::Max(16, $Workers * 2)   # defaut .NET = 2 connexions par hote
        [Net.ServicePointManager]::Expect100Continue        = $false
        [Net.ServicePointManager]::UseNagleAlgorithm        = $false

        try { $cred = & (Join-Path $scriptPath "Get-Secrets.ps1") -TargetName $SecretTarget }
        catch { throw "Secret '$SecretTarget' illisible via Get-Secrets.ps1 : $(Get-ErrorText $_.Exception). Le secret doit exister et etre dechiffre par le MEME compte Windows que celui du lancement (DPAPI)." }
        if (-not $cred) { throw "Get-Secrets.ps1 n'a renvoye aucun identifiant pour '$SecretTarget'." }

        $user = if ($KuduUser) { $KuduUser } else { $cred.UserName }
        if (-not $KuduUser -and $user -like '*\*') { $user = $user.Substring($user.LastIndexOf('\') + 1) }   # "site\$site" -> "$site"
        Write-Log "Identifiants recuperes (utilisateur Kudu : $user)"

        $plain = $cred.GetNetworkCredential().Password
        $b64   = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(("{0}:{1}" -f $user, $plain)))
        $plain = $null
        $authHeader = "Basic $b64"
        $baseUri = "{0}/api/vfs{1}" -f $kuduRoot, $remoteDir
        $rootUri = [Uri]$kuduRoot
        $client  = New-KuduClient -AuthB64 $b64

        # Preflight : reessaie jusqu'a -PreflightGiveUpMinutes (ou l'heure limite), puis code 7
        $giveUp = if ($PreflightGiveUpMinutes -gt 0) { (Get-Date).AddMinutes($PreflightGiveUpMinutes) } else { $script:deadline }
        if ($giveUp -gt $script:deadline) { $giveUp = $script:deadline }
        $state = 'down'
        $try = 0
        while ($true) {
            $try++
            $state = Test-PreflightOnce -Client $client -Root $rootUri -Try $try
            if ($state -ne 'down') { break }
            if ((Get-Date) -ge $giveUp) { break }
            $wait = [int][Math]::Min(15 * $try, 60)
            Write-Log "Portail indisponible (essai $try) : nouvel essai dans $wait s, jusqu'a $($giveUp.ToString('HH:mm:ss'))" "ATTENTE"
            $until = (Get-Date).AddSeconds($wait)
            while ((Get-Date) -lt $until -and (Get-Date) -lt $giveUp) { Start-Sleep -Seconds 1 }
        }
        if ($state -eq 'ok') { if (-not (Initialize-RemoteDir -Client $client -DirUri $baseUri)) { $state = 'down' } }
        if ($state -ne 'ok') {
            if ($state -eq 'auth') { $script:exitCode = 5; Write-Log $script:fatalMsg "ERREUR" }
            else { $script:exitCode = 6; Write-Log "PORTAIL INJOIGNABLE (reseau, proxy ou certificat) apres $try essai(s) : le run s'arrete (code 7), reprise au prochain lancement. Dernier incident : $($script:lastPreflightError)" "ERREUR" }
            $client.Dispose()
            return
        }
Write-Log "MODE RESEAU RETENU : connexion directe (sans proxy)"

        $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $Workers)
        $pool.Open()
        $workerHandles = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $Workers; $i++) {
            $ctx = @{
                Index = $i; Queue = $script:queue; Msgs = $script:msgs; Shared = $script:shared
                Client = $client; BaseUri = $baseUri; AuthHeader = $authHeader; SharedFunctions = $sharedFunctions.ToString()
                IsolateClients = [bool]$IsolateHttpClients; RequestTimeoutSec = $RequestTimeoutSec
                SkipUnchanged = (-not $NoSkipUnchanged); Verify = (-not $NoVerifyAfterPut); MaxCompareBytes = ([long]$MaxCompareMB * 1MB)
                CheckSignature = (-not $NoValidateSignature); ArchiveDir = $ArchiveDir
                MaxAttempts = $MaxAttempts; MaxTransient = $MaxTransientPerFile
                BackoffBase = $backoffBaseSec; BackoffCap = $backoffCapSec; TransientCap = $TransientBackoffCapSec
            }
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($workerScript.ToString()).AddArgument($ctx)
            $workerHandles.Add(@{ PS = $ps; Handle = $ps.BeginInvoke() })
        }
        Write-Log "$Workers worker(s) demarres (connexions HTTPS persistantes, une seule file d'attente)"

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
                    while ($script:queue.TryDequeue([ref]$d)) { $script:outstanding--; $script:notRun++; $d = $null }   # fichiers jamais demarres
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
                [void](Receive-Messages)
                if ((Get-Date) -ge $script:deadline) { $script:stopReason = "heure limite atteinte"; $script:shared.Stop = $true; break }
                Start-Sleep -Seconds 1
            }
            $toSend = $retry
        }

        # arret propre des workers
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
        # Echec definitif OA : le fichier RESTE dans la source (il sera retente au prochain lancement), journalise ici
        foreach ($f in $script:finalFailed) {
            Write-Log "ABANDON apres $($f.TotalAttempts) essai(s) - $($f.Folder)\$($f.Name) - ERREUR : $($f.LastError) (fichier laisse dans la source, repris au prochain lancement)" "ALERTE"
            Write-Event "file_abandoned" @{ status = "abandon"; folder = $f.Folder; file_name = $f.Name; file_size = $f.Size
                attempt = $f.TotalAttempts; error_message = $f.LastError; target_path = $remoteDir }
        }
    }

    # ---------- ETAPE 7 : cloture ----------
    Write-Step 7 "CLOTURE ET BILAN"

    # Nettoyage du suivi : on ne garde que les fichiers transferes qui sont encore dans la source (archivage a refaire)
    # v1.1 : on ne relit plus toute la source (des dizaines de milliers de fichiers), on teste uniquement les fichiers suivis.
    try {
        $keep = New-Object System.Collections.Generic.List[string]
        foreach ($k in $script:doneFiles) {
            $parts = $k.Split('|')
            if ($parts.Count -lt 3) { continue }
            $fi = New-Object System.IO.FileInfo((Join-Path $SourcePath $parts[0]))
            if ($fi.Exists -and (Get-FileKey $fi) -eq $k) { $keep.Add($k) }
        }
        [System.IO.File]::WriteAllLines($filesTxtPath, [string[]]$keep.ToArray(), $utf8NoBom)
    }
    catch { Write-Log "Nettoyage de $filesTxtPath impossible : $(Get-ErrorText $_.Exception)" "ATTENTE" }

    $duration = (Get-Date) - $runStart
    Write-Log "========================================"
    if ($script:durations.Count -gt 0) {
        $sorted = [double[]]($script:durations | Sort-Object)
        Write-Log ("TEMPS PAR FICHIER (envoi + verification) : mediane {0:N2} s | p95 {1:N2} s | max {2:N2} s | {3} mesures" -f `
            ((Get-Percentile $sorted 0.5) / 1000.0), ((Get-Percentile $sorted 0.95) / 1000.0), ($sorted[-1] / 1000.0), $sorted.Count)
    }
    Write-Log ("MOTIFS D'ENVOI : {0} nouveau(x) | {1} taille differente | {2} MEME NOM + MEME TAILLE mais CONTENU DIFFERENT | {3} deja a jour (non renvoyes)" -f `
        $script:reasons.nouveau, $script:reasons.taille, $script:reasons.contenu, $script:unchangedCount)
    Write-Log ("ARCHIVAGE : {0} fichier(s) archive(s) | {1} echec(s) d'archivage | {2} fichier(s) invalide(s) deplace(s) dans error" -f $script:archivedCount, $script:archiveFailures, $script:invalidCount)
    Write-Log ("PANNES : {0} essai(s) en echec dont {1} panne(s) transitoire(s) du portail ou du reseau (jamais comptees contre les fichiers) | {2} declenchement(s) du disjoncteur" -f `
        $script:attemptFailures, $script:transientFailures, $script:breakerTrips)
    $left = [Math]::Max(0, $script:totalToSend - $script:successCount - $script:unchangedCount - $script:invalidCount)
    if ($script:stopReason) {
        if ($script:exitCode -eq 0) { $script:exitCode = 3 }
        $script:runError = "Arret anticipe : $($script:stopReason)"
        Write-Log "ARRET ANTICIPE : $($script:stopReason) - $left fichier(s) restent (repris au prochain lancement)" "ALERTE"
    }
    if ($left -eq 0 -and $script:finalFailed.Count -eq 0 -and $script:invalidCount -eq 0 -and $script:archiveFailures -eq 0 -and $script:exitCode -eq 0) {
        if ($script:totalToSend -eq 0) { Write-Log "Rien a envoyer : aucun fichier OA en attente." "SUCCES" }
        else {
            Write-Log ("TOUS LES FICHIERS SONT A JOUR : {0} envoyes, {1} deja a jour, en {2}" -f `
                $script:successCount, $script:unchangedCount, (Format-Duration $duration)) "SUCCES"
        }
    }
    else {
        if ($script:exitCode -lt 1) { $script:exitCode = 1 }
        Write-Log ("TRANSFERT INCOMPLET : {0} envoyes, {1} deja a jour, {2} invalides, {3} abandonnes, {4} restants, {5} echec(s) d'archivage, en {6}" -f `
            $script:successCount, $script:unchangedCount, $script:invalidCount, $script:finalFailed.Count, $left, $script:archiveFailures, (Format-Duration $duration)) "ALERTE"
    }
}

# ============================================================
# LANCEMENT (verrou d'instance unique + journaux)
# ============================================================
try {
    Rotate-LogIfNeeded -Path $logPath -MaxSizeMB $maxLogSizeMB
    Rotate-LogIfNeeded -Path $eventPath -MaxSizeMB 20
    Remove-OldFiles -Dir $logDir -Filter "Transfert-OA.log.*.zip" -Days $logRetentionDays
    Remove-OldFiles -Dir $logDir -Filter "events.jsonl.*.zip" -Days $logRetentionDays
}
catch { }

Write-Log "========================================"
Write-Log "DEBUT DE LA ROUTINE DE TRANSFERT OA (PRODUCTION, run $runId, PID $PID)"
Write-Log "========================================"

# ETAPE 1 : verrou. Ouverture EXCLUSIVE d'un fichier : si une autre instance le tient, l'ouverture echoue aussitot.
# Windows libere le verrou tout seul si le processus meurt (pas de verrou orphelin).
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
        Start-TransfertOA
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
            files_unchanged = $script:unchangedCount; files_invalid = $script:invalidCount
            files_archived = $script:archivedCount; archive_failures = $script:archiveFailures
            files_sent_new = $script:reasons.nouveau; files_sent_size = $script:reasons.taille; files_sent_content = $script:reasons.contenu
            files_failed = $script:finalFailed.Count; files_total = $script:totalToSend
            transient_failures = $script:transientFailures; breaker_trips = $script:breakerTrips
            total_duration_ms = [int]((Get-Date) - $runStart).TotalMilliseconds
        }
        # liberation du verrou, puis nettoyage des fichiers lock (uniquement si CE processus les detenait)
        if ($null -ne $lockStream) { try { $lockStream.Close(); $lockStream.Dispose() } catch { } }
        try {
            Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $lockInfoPath -Force -ErrorAction SilentlyContinue
        }
        catch { }
    }
    Write-Log "FIN DE LA ROUTINE (code de sortie $($script:exitCode))"
    Write-Log "========================================"
}

exit $script:exitCode
