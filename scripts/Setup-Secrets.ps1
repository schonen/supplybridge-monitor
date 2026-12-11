<#
.SYNOPSIS
    Cree (ou remplace) le fichier d'identifiants chiffre (DPAPI, portee MACHINE) lu par Get-Secrets.ps1.

.DESCRIPTION
    A lancer UNE SEULE FOIS par serveur (et a chaque changement de mot de passe), par un compte qui a
    le droit d'ecrire dans data\secrets (idealement le proprietaire actuel du fichier ou un admin local).

    PORTEE MACHINE (LocalMachine) : tout compte qui peut LIRE le fichier peut le dechiffrer.
    Plus besoin d'un fichier par compte (bpcsad01 pour la tache planifiee, SCHULE01 pour les
    lancements manuels...). La protection repose alors sur les DROITS NTFS, verrouilles ici :
        - SYSTEM et Administrateurs : controle total
        - le compte qui lance ce script : controle total
        - les comptes de -AllowedAccounts : lecture seule
        - (option -AllUsers) TOUS les utilisateurs authentifies du serveur : lecture seule
    L'heritage des droits du dossier parent est desactive.

.PARAMETER TargetName
    Nom du fichier de secrets (defaut : ftps.cred). En production RF : kudu-prod.cred

.PARAMETER Scope
    LocalMachine (defaut, plusieurs comptes) ou CurrentUser (ancien comportement, un seul compte).

.PARAMETER AllowedAccounts
    Comptes autorises en LECTURE (le dechiffrement). Defaut : SABC\bpcsad01 et SABC\SCHULE01.
    Un compte introuvable est signale et ignore.

.PARAMETER AllUsers
    Autorise en LECTURE tous les utilisateurs authentifies du serveur
    (BUILTIN\Users + NT AUTHORITY\Authenticated Users).
    ATTENTION : tout utilisateur connecte au serveur pourra lire les identifiants du portail.

.PARAMETER NoGui
    Saisie en console (Read-Host) au lieu de la fenetre Get-Credential (utile en session distante).

.EXAMPLE
    .\Setup-Secrets.ps1 -TargetName kudu-prod.cred -AllUsers
.EXAMPLE
    .\Setup-Secrets.ps1 -TargetName kudu-prod.cred -AllowedAccounts "SABC\bpcsad01","SABC\SCHULE01","SABC\Groupe-TransfertRF"
#>
param(
    [string]$TargetName = "ftps.cred",
    [ValidateSet("LocalMachine", "CurrentUser")][string]$Scope = "LocalMachine",
    [string[]]$AllowedAccounts = @("SABC\bpcsad01", "SABC\SCHULE01"),
    [switch]$AllUsers,
    [switch]$NoGui
)

$ErrorActionPreference = "Stop"

$scriptPath  = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$projectRoot = Split-Path -Parent $scriptPath
$secretsDir  = Join-Path $projectRoot "data\secrets"
$secretPath  = Join-Path $secretsDir $TargetName
$who         = "{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME

if (-not (Test-Path -LiteralPath $secretsDir)) {
    New-Item -ItemType Directory -Path $secretsDir -Force | Out-Null
    Write-Host "Dossier cree : $secretsDir" -ForegroundColor Green
}

Write-Host ""
Write-Host "=== Configuration des identifiants : $TargetName ===" -ForegroundColor Cyan
Write-Host "Serveur : $env:COMPUTERNAME | execute par : $who | portee DPAPI : $Scope"
if ($Scope -eq "LocalMachine") {
    Write-Host "Le secret sera dechiffrable par les comptes autorises de CE serveur (droits NTFS)." -ForegroundColor Yellow
}
Write-Host ""

# --- Detection d'un ancien fichier (User Scope) : avertit avant remplacement ---------------
if (Test-Path -LiteralPath $secretPath) {
    Write-Host "Un fichier existe deja : $secretPath" -ForegroundColor Yellow
    Write-Host "Il va etre REMPLACE. L'ancien contenu (probablement User Scope) ne sera plus lisible." -ForegroundColor Yellow
    try {
        [void][System.IO.File]::Open($secretPath, 'Open', 'Write', 'None').Close()
    }
    catch {
        throw ("Ecriture impossible de '$secretPath' : $($_.Exception.Message). " +
               "Le fichier a probablement ete cree par un autre compte (ancien User Scope). " +
               "Relancer ce script sous le compte proprietaire (ex. SABC\SCHULE01) " +
               "ou sous un administrateur local ayant pris possession du fichier.")
    }
    $confirm = Read-Host "Confirmer le remplacement ? (O/N)"
    if ($confirm -notmatch '^(o|O|y|Y)') {
        Write-Host "Annule." -ForegroundColor Yellow
        exit 1
    }
}

# --- Saisie des identifiants -------------------------------------------------------------
if ($NoGui) {
    $user = Read-Host "Nom d'utilisateur (ex: `$sabcazupfap101)"
    $pwd1 = Read-Host "Mot de passe" -AsSecureString
    if ([string]::IsNullOrWhiteSpace($user)) { Write-Host "Annule." -ForegroundColor Yellow; exit 1 }
    $credential = New-Object System.Management.Automation.PSCredential($user, $pwd1)
}
else {
    $credential = Get-Credential -Message "Identifiants de publication Kudu / FTPS ($TargetName)"
    if (-not $credential) { Write-Host "Annule par l'utilisateur." -ForegroundColor Yellow; exit 1 }
}

$plainPassword = $credential.GetNetworkCredential().Password
if ([string]::IsNullOrEmpty($plainPassword)) { throw "Mot de passe vide : abandon." }

# --- Chiffrement DPAPI -------------------------------------------------------------------
$data = @{
    Username  = $credential.UserName
    Password  = $plainPassword
    CreatedAt = (Get-Date -Format "o")
    Machine   = $env:COMPUTERNAME
    User      = $env:USERNAME
    Scope     = $Scope
} | ConvertTo-Json

Add-Type -AssemblyName System.Security
$bytes = [System.Text.Encoding]::UTF8.GetBytes($data)
$encrypted = [System.Security.Cryptography.ProtectedData]::Protect(
    $bytes,
    $null,
    [System.Security.Cryptography.DataProtectionScope]::$Scope
)
[Array]::Clear($bytes, 0, $bytes.Length)
$plainPassword = $null
$data = $null

try {
    [System.IO.File]::WriteAllBytes($secretPath, $encrypted)
}
catch {
    throw ("Ecriture impossible de '$secretPath' : $($_.Exception.Message). " +
           "Si le fichier existe deja, le relancer avec le compte qui l'a cree " +
           "(ou un administrateur ayant pris possession du fichier).")
}
Write-Host "Identifiants chiffres dans : $secretPath" -ForegroundColor Green

# --- Droits NTFS : acces strictement limite ----------------------------------------------
$sec = New-Object System.Security.AccessControl.FileSecurity
$sec.SetAccessRuleProtection($true, $false)       # coupe l'heritage : on part d'une liste vide

function Add-AllowRule {
    param($Security, $Sid, [System.Security.AccessControl.FileSystemRights]$Rights)
    $Security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($Sid, $Rights, "Allow")))
}

$sidSystem    = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")       # SYSTEM
$sidAdmins    = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")   # Administrateurs
$sidUsers     = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-545")   # BUILTIN\Users
$sidAuthUsers = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-11")       # Authenticated Users
$sidMe        = [System.Security.Principal.WindowsIdentity]::GetCurrent().User

Add-AllowRule $sec $sidSystem "FullControl"
Add-AllowRule $sec $sidAdmins "FullControl"
Add-AllowRule $sec $sidMe     "FullControl"

$granted = @("SYSTEM", "Administrateurs", $who)
$skipped = @()

if ($Scope -eq "LocalMachine") {
    foreach ($acc in $AllowedAccounts) {
        if ([string]::IsNullOrWhiteSpace($acc)) { continue }
        try {
            $sid = (New-Object System.Security.Principal.NTAccount($acc.Trim())).Translate([System.Security.Principal.SecurityIdentifier])
            Add-AllowRule $sec $sid "ReadAndExecute"
            $granted += $acc.Trim()
        }
        catch {
            $skipped += $acc.Trim()
        }
    }
    if ($AllUsers) {
        Add-AllowRule $sec $sidUsers     "ReadAndExecute"
        Add-AllowRule $sec $sidAuthUsers "ReadAndExecute"
        $granted += "BUILTIN\Users (TOUS les utilisateurs locaux)"
        $granted += "NT AUTHORITY\Authenticated Users"
        Write-Host "ATTENTION : -AllUsers actif : tout utilisateur authentifie de ce serveur peut lire les identifiants du portail." -ForegroundColor Yellow
    }
}
else {
    Write-Host "Portee CurrentUser : seuls $who (et les administrateurs) pourront dechiffrer ; -AllowedAccounts ignore." -ForegroundColor Yellow
}

Set-Acl -Path $secretPath -AclObject $sec

Write-Host "Acces accordes : $($granted -join ' | ')" -ForegroundColor Green
if ($skipped.Count -gt 0) {
    Write-Host "Comptes introuvables (ignores) : $($skipped -join ', ') -> verifier l'orthographe DOMAINE\compte" -ForegroundColor Yellow
}

# --- Verification : relecture + dechiffrement par le compte courant -----------------------
try {
    $check = [System.IO.File]::ReadAllBytes($secretPath)
    $plain = [System.Security.Cryptography.ProtectedData]::Unprotect($check, $null, [System.Security.Cryptography.DataProtectionScope]::$Scope)
    $info  = [System.Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
    [Array]::Clear($plain, 0, $plain.Length)
    Write-Host ("Verification OK : relu et dechiffre par {0} (utilisateur stocke : {1})" -f $who, $info.Username) -ForegroundColor Green
}
catch {
    throw "Verification ECHOUEE : $($_.Exception.Message)"
}

Write-Host ""
Write-Host "Droits NTFS finaux :" -ForegroundColor Cyan
(Get-Acl -Path $secretPath).Access | Format-Table IdentityReference, FileSystemRights, AccessControlType -AutoSize

Write-Host ""
Write-Host "Prochaine etape : tester avec un AUTRE compte (bpcsad01 et un compte standard)" -ForegroundColor Cyan
Write-Host "  Get-Secrets.ps1 -TargetName $TargetName  doit renvoyer l'utilisateur Kudu." -ForegroundColor Cyan