# ============================================================
# CONFIGURATION
# ============================================================

$ftpHost        = "waws-prod-am2-161.ftp.azurewebsites.windows.net"
$ftpPort        = 21
$ftpUser        = "sabcazupfap101%5C%24sabcazupfap101"
$ftpPassword    = ""
$sourcePath      = "\\sabcweb101\PF_Ordres_Virements_Fournisseurs\RF\"
$winscpPath      = "C:\Program Files (x86)\WinSCP\WinSCP.exe"
$destinationPath = "/site/wwwroot/wwwroot/files/rf/"

$retryDelay      = 3
$maxRetries      = 0


# ============================================================
# FICHIERS DE SUIVI
# ============================================================

$scriptPath     = Split-Path -Parent $MyInvocation.MyCommand.Path
$logPath        = Join-Path $scriptPath "Transfert-RF.log"
$foldersTxtPath = Join-Path $scriptPath "Dossiers-RF.txt"


# ============================================================
# FONCTION LOG
# ============================================================

function Write-Log {
    param (
        [string]$Message,
        [string]$Level = "INFO"
    )

    $date = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "$date [$Level] $Message"

    $line | Out-File `
        -FilePath $logPath `
        -Append `
        -Encoding UTF8

    switch ($Level) {
        "ERREUR"  { Write-Host $line -ForegroundColor Red }
        "SUCCES"  { Write-Host $line -ForegroundColor Green }
        "ATTENTE" { Write-Host $line -ForegroundColor Yellow }
        default   { Write-Host $line }
    }
}


# ============================================================
# FONCTION : TRANSFERT D'UN SEUL FICHIER VIA WINSCP
# ============================================================

function Send-FileViaWinSCP {
    param (
        [string]$LocalFilePath,
        [string]$RemotePath
    )

    $winscpScript = $null

    try {

        $winscpScript = Join-Path `
            $env:TEMP `
            "winscp-rf-$([guid]::NewGuid()).txt"

        @"
option batch abort
option confirm off

open ftps://$($ftpUser):$($ftpPassword)@$($ftpHost):$($ftpPort)/ -explicit

put "$LocalFilePath" "$RemotePath"

exit
"@ | Out-File `
            -FilePath $winscpScript `
            -Encoding UTF8

        $process = Start-Process `
            -FilePath $winscpPath `
            -ArgumentList "/script=`"$winscpScript`" /log=`"$logPath.winscp.log`"" `
            -Wait `
            -PassThru `
            -NoNewWindow

        if ($process.ExitCode -eq 0) {
            return $true
        }
        else {
            Write-Log "WinSCP code retour : $($process.ExitCode)" "ERREUR"
            return $false
        }

    }
    catch {
        Write-Log "Exception Send-FileViaWinSCP : $($_.Exception.Message)" "ERREUR"
        return $false
    }
    finally {
        if ($winscpScript -and (Test-Path $winscpScript)) {
            Remove-Item `
                -Path $winscpScript `
                -Force `
                -ErrorAction SilentlyContinue
        }
    }
}


# ============================================================
# DEBUT DE LA ROUTINE
# ============================================================

Write-Log "========================================" "INFO"
Write-Log "DEBUT DE LA ROUTINE DE TRANSFERT RF" "INFO"
Write-Log "========================================" "INFO"


try {

    if (-not (Test-Path $winscpPath)) {
        throw "WinSCP.exe introuvable : $winscpPath"
    }
    Write-Log "WinSCP.exe trouve : $winscpPath"


    if (-not (Test-Path $sourcePath)) {
        throw "Dossier source inaccessible : $sourcePath"
    }
    Write-Log "Dossier source accessible : $sourcePath"


    $alreadyDone = @()
    if (Test-Path $foldersTxtPath) {
        $alreadyDone = Get-Content $foldersTxtPath -Encoding UTF8 |
                       Where-Object { $_ -ne "" }
    }

    $folders = Get-ChildItem `
        -Path $sourcePath `
        -Directory |
        Where-Object {
            $_.Name -match '^\d{4}-\d{2}-\d{2}$' -and
            $alreadyDone -notcontains $_.Name
        } |
        Sort-Object Name

    Write-Log "$($folders.Count) dossier(s) a traiter (deja traites : $($alreadyDone.Count))"


    # ============================================================
    # COMPTAGE TOTAL DES FICHIERS
    # ============================================================

    $totalFiles   = 0
    $successFiles = 0

    foreach ($folder in $folders) {
        $totalFiles += (Get-ChildItem -Path $folder.FullName -File |
                       Where-Object {
                           $_.Extension -ieq ".pdf" -or
                           $_.Extension -ieq ".tif"
                       }).Count
    }

    Write-Log "Total fichiers a transferer : $totalFiles"


    # ============================================================
    # TRAITEMENT DOSSIER PAR DOSSIER
    # ============================================================

    foreach ($folder in $folders) {

        Write-Log "----------------------------------------"
        Write-Log "DOSSIER : $($folder.Name)"

        $files = Get-ChildItem `
            -Path $folder.FullName `
            -File |
            Where-Object {
                $_.Extension -ieq ".pdf" -or
                $_.Extension -ieq ".tif"
            }

        Write-Log "$($files.Count) fichier(s) trouve(s) dans $($folder.Name)"

        foreach ($file in $files) {

            $transferred = $false
            $attempt     = 0

            while (-not $transferred) {

                $attempt++

                if ($maxRetries -gt 0 -and $attempt -gt $maxRetries) {
                    Write-Log "ABANDON apres $maxRetries tentative(s) : $($file.Name)" "ERREUR"
                    break
                }

                Write-Log "Tentative $attempt : $($file.Name)"

                $ok = Send-FileViaWinSCP `
                    -LocalFilePath $file.FullName `
                    -RemotePath $destinationPath

                if ($ok) {
                    $successFiles++
                    Write-Log "[$successFiles/$totalFiles] SUCCES - $($file.Name) -> $destinationPath" "SUCCES"
                    $transferred = $true
                }
                else {
                    Write-Log "Echec tentative $attempt : $($file.Name)" "ERREUR"
                    Write-Log "Nouvelle tentative dans $retryDelay secondes..." "ATTENTE"
                    Start-Sleep -Seconds $retryDelay
                }
            }
        }

        Write-Log "DOSSIER TERMINE : $($folder.Name)" "SUCCES"
        $folder.Name | Out-File `
            -FilePath $foldersTxtPath `
            -Append `
            -Encoding UTF8
    }

    Write-Log "========================================" "SUCCES"
    Write-Log "TOUS LES FICHIERS ONT ETE TRAITES : $successFiles/$totalFiles" "SUCCES"
    Write-Log "========================================" "SUCCES"

}
catch {
    Write-Log "ERREUR GENERALE : $($_.Exception.Message)" "ERREUR"
    Write-Log $_.ScriptStackTrace "ERREUR"
}
finally {
    Write-Log "FIN DE LA ROUTINE AU REVOIR"
    Write-Log "========================================"
}