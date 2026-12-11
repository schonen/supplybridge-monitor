@echo off
REM Lanceur du script de transfert RF (version securisee)
REM Corrige le probleme F6 : transmet le code de sortie a la tache planifiee.

setlocal

set SCRIPT_DIR=%~dp0
set PS_SCRIPT=%SCRIPT_DIR%Transfert-RF.v2.ps1

REM Mode : Test ou Production (a adapter en production)
set MODE=Test

powershell.exe -NonInteractive -ExecutionPolicy Bypass -File "%PS_SCRIPT%" -Mode %MODE%

REM IMPORTANT : transmettre le code de sortie
exit /b %ERRORLEVEL%
