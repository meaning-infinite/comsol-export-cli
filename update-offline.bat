@echo off
setlocal DisableDelayedExpansion
rem Windows PowerShell must find its own modules first when started from PowerShell 7.
if defined PSModulePath set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules;%PSModulePath%"
chcp 65001 >nul
title COMSOL Export CLI - Offline Update
set "COMSOL_OFFLINE_INSTALLER=%~dp0update.ps1"
setlocal EnableDelayedExpansion
rem Parse this block before the installer replaces the running batch file.
(
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$u = $ExecutionContext.InvokeCommand.GetCommand($env:COMSOL_OFFLINE_INSTALLER, 'ExternalScript'); if (-not $u -or -not $u.Parameters.ContainsKey('AutoOffline')) { Write-Host 'Copy the new update.ps1 next to update-offline.bat and retry.'; exit 2 }; & $u -AutoOffline; exit $LASTEXITCODE"
    set "rc=!errorlevel!"
    pause
    exit /b !rc!
)
