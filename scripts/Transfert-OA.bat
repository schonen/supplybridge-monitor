@echo off
REM Lanceur du script de transfert OA (M3 -> Portail Fournisseur Azure)
REM Transmet le code de sortie de PowerShell a la tache planifiee / a run_All.bat.
REM Codes : 0 ok | 1 partiel | 2 erreur generale | 3 arret anticipe | 4 confirmation absente
REM         5 autre instance active | 6 authentification refusee | 7 portail inaccessible

setlocal

set SCRIPT_DIR=%~dp0
set PS_SCRIPT=%SCRIPT_DIR%Transfert-OA.ps1

powershell.exe ^
  -NoProfile ^
  -NonInteractive ^
  -ExecutionPolicy Bypass ^
  -File "%PS_SCRIPT%" ^
  -Mode Production ^
  -ConfirmProduction

REM IMPORTANT : transmettre le code de sortie
exit /b %ERRORLEVEL%