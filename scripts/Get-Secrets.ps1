<#
.SYNOPSIS
    Lit les identifiants (Kudu / FTPS) depuis le fichier chiffre (DPAPI) et retourne un PSCredential.

.DESCRIPTION
    Dechiffre data\secrets\<TargetName> (dossier "data" situe a cote du dossier du script).

    PORTEE DPAPI :
      - LocalMachine (format actuel, cree par Setup-Secrets.ps1) : le fichier est dechiffrable par
        N'IMPORTE QUEL compte de CETTE machine qui peut le LIRE (droits NTFS).
      - CurrentUser (ancien format) : seul le compte qui a cree le fichier peut le lire. Il est
        encore accepte (avec un avertissement) pour ne pas casser une installation existante,
        mais il doit etre RECREE via Setup-Secrets.ps1.

    Le fichier est lie a la machine : copie sur un autre serveur, il ne se dechiffre plus.

.PARAMETER TargetName
    Nom du fichier de secrets dans data\secrets (defaut : ftps.cred). En prod RF : kudu-prod.cred.

.OUTPUTS
    System.Management.Automation.PSCredential

.EXAMPLE
    $cred = .\Get-Secrets.ps1 -TargetName kudu-prod.cred
    $cred.UserName
#>
param(
    [string]$TargetName = "ftps.cred"
)

$ErrorActionPreference = "Stop"

$scriptPath  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$projectRoot = Split-Path -Parent $scriptPath
$secretPath  = Join-Path $projectRoot ("data\secrets\{0}" -f $TargetName)
$who         = "{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME

if (-not (Test-Path -LiteralPath $secretPath)) {
    throw "Fichier de secrets introuvable : $secretPath. Lancez d'abord Setup-Secrets.ps1 -TargetName $TargetName (une seule fois, sur ce serveur)."
}

Add-Type -AssemblyName System.Security

# 1) Lecture du fichier (echoue ici = probleme de DROITS NTFS, pas de chiffrement)
try {
    $encrypted = [System.IO.File]::ReadAllBytes($secretPath)
}
catch {
    throw ("Lecture impossible de '$secretPath' par $who : $($_.Exception.Message). " +
           "Verifier les droits NTFS du fichier (relancer Setup-Secrets.ps1 -TargetName $TargetName " +
           "avec -AllUsers ou -AllowedAccounts incluant ce compte).")
}

# 2) Dechiffrement : portee Machine d'abord, puis ancien format (utilisateur)
$bytes     = $null
$usedScope = $null
$failures  = @()
foreach ($scope in @("LocalMachine", "CurrentUser")) {
    try {
        $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
            $encrypted,
            $null,
            [System.Security.Cryptography.DataProtectionScope]::$scope
        )
        $usedScope = $scope
        break
    }
    catch {
        $failures += ("{0} : {1}" -f $scope, $_.Exception.Message)
    }
}

if ($null -eq $bytes) {
    throw ("Dechiffrement impossible de '$secretPath' par $who ($($failures -join ' | ')). " +
           "Causes possibles : " +
           "(1) le fichier a ete cree par un autre compte avec l'ancien format User Scope " +
               "-> relancer Setup-Secrets.ps1 -TargetName $TargetName sur ce serveur ; " +
           "(2) le fichier a ete copie depuis un autre serveur " +
               "-> la cle DPAPI Machine est liee a CE serveur ; " +
           "(3) droits NTFS insuffisants (voir message ci-dessus).")
}

if ($usedScope -eq "CurrentUser") {
    Write-Warning ("Secret '$TargetName' en ancien format (reserve a un seul compte). " +
                   "Relancer Setup-Secrets.ps1 -TargetName $TargetName -AllUsers " +
                   "pour le rendre utilisable par tous les comptes du serveur.")
}

# 3) Construction du PSCredential
try {
    $json = [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
}
finally {
    [Array]::Clear($bytes, 0, $bytes.Length)   # efface le secret en clair de la memoire
}

if (-not $json.Username -or -not $json.Password) {
    throw "Le fichier '$secretPath' est corrompu ou incomplet (Username / Password manquants). Le recreer avec Setup-Secrets.ps1."
}

$securePassword = ConvertTo-SecureString $json.Password -AsPlainText -Force
$credential = New-Object System.Management.Automation.PSCredential($json.Username, $securePassword)

return $credential