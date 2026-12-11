<#
.SYNOPSIS
    Importe events.jsonl dans PostgreSQL (table transfer_events). Rejouable sans doublon.

.DESCRIPTION
    1. Verifie le fichier (existe, pas de BOM).
    2. Genere un petit script SQL temporaire : TRUNCATE de la table tampon, \copy du fichier, puis ingest.sql.
    3. Lance psql. L'identification se fait par le fichier pgpass.conf ou la variable PGPASSWORD :
       AUCUN mot de passe n'est ecrit dans ce script.

    La logique d'import est dans backend/sql/ingest.sql (SQL pur) : le futur backend Python pourra la reutiliser.

.PARAMETER EventsFile
    Fichier JSONL a importer (defaut : data/logs/events.jsonl).

.PARAMETER PsqlPath
    Chemin de psql(.exe). Detecte automatiquement si omis.

.EXAMPLE
    .\scripts\Ingest-Events.ps1
#>
param(
    [string]$EventsFile = "",
    [string]$PsqlPath   = "",
    [string]$DbHost     = "localhost",
    [int]$Port          = 5432,
    [string]$Database   = "supervision",
    [string]$User       = "supervision"
)

$ErrorActionPreference = "Stop"

$scriptPath  = Split-Path -Parent $MyInvocation.MyCommand.Path
$projectRoot = Split-Path -Parent $scriptPath
$sqlDir      = Join-Path $projectRoot "backend/sql"
if (-not $EventsFile) { $EventsFile = Join-Path $projectRoot "data/logs/events.jsonl" }

# --- psql ---
if (-not $PsqlPath) {
    $cmd = Get-Command psql -ErrorAction SilentlyContinue
    if ($cmd) { $PsqlPath = $cmd.Source }
    else {
        $found = Get-ChildItem "C:\Program Files\PostgreSQL\*\bin\psql.exe" -ErrorAction SilentlyContinue |
                 Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) { $PsqlPath = $found.FullName }
    }
}
if (-not $PsqlPath) { throw "psql introuvable. Utilise -PsqlPath." }

# --- fichier d'evenements ---
if (-not (Test-Path $EventsFile)) { throw "Fichier introuvable : $EventsFile" }
$EventsFile = (Resolve-Path $EventsFile).Path

if ((Get-Item $EventsFile).Length -eq 0) {
    Write-Host "Fichier vide : rien a importer."
    exit 0
}

# Un BOM en tete rendrait la 1re ligne illisible pour PostgreSQL : on refuse clairement
$fs = [System.IO.File]::OpenRead($EventsFile)
try { $head = New-Object byte[] 3; $n = $fs.Read($head, 0, 3) } finally { $fs.Dispose() }
if ($n -eq 3 -and $head[0] -eq 0xEF -and $head[1] -eq 0xBB -and $head[2] -eq 0xBF) {
    throw "Le fichier commence par un BOM UTF-8. Regenere-le avec la version actuelle de Transfert-RF.v2.ps1."
}

# --- script SQL temporaire ---
# \copy ne sait pas utiliser de variable : on ecrit le chemin directement (barres obliques, apostrophes doublees).
# QUOTE/DELIMITER = caracteres de controle : une ligne JSON entiere arrive dans UNE colonne, sans interpretation.
$copyPath  = $EventsFile.Replace('\', '/').Replace("'", "''")
$ingestSql = Get-Content (Join-Path $sqlDir "ingest.sql") -Raw -Encoding UTF8

$sql = @"
\set ON_ERROR_STOP on
TRUNCATE staging_events_raw;
\copy staging_events_raw (line) FROM '$copyPath' WITH (FORMAT csv, QUOTE e'\x01', DELIMITER e'\x02')
$ingestSql
"@

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("ingest-" + [guid]::NewGuid().ToString() + ".sql")
$oldEncoding = $env:PGCLIENTENCODING

try {
    [System.IO.File]::WriteAllText($tmp, $sql, (New-Object System.Text.UTF8Encoding($false)))

    # Sans cela, psql sous Windows lit le fichier avec la page de code de la console : accents corrompus
    $env:PGCLIENTENCODING = "UTF8"

    Write-Host "Import de $EventsFile -> $Database@$DbHost" -ForegroundColor Cyan
    & $PsqlPath -X -q -w -v ON_ERROR_STOP=1 -h $DbHost -p $Port -U $User -d $Database -f $tmp
    if ($LASTEXITCODE -ne 0) {
        throw "psql a echoue (code $LASTEXITCODE). Verifie la connexion, pgpass.conf et que schema.sql a ete applique."
    }
}
finally {
    $env:PGCLIENTENCODING = $oldEncoding
    if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}
