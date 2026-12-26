@echo off
setlocal DisableDelayedExpansion
rem Windows PowerShell must find its own modules first when started from PowerShell 7.
if defined PSModulePath set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules;%PSModulePath%"
title COMSOL Control Hub
if /i "%~1"=="-Classic" goto classic
:launch
rem Per-window handoff ID, in the same format as the saved GUI sessions.
set "COMSOL_TUI_LAUNCHER=%RANDOM%%RANDOM%%RANDOM%%RANDOM%%RANDOM%%RANDOM%00000000000000000000000000000000"
set "COMSOL_TUI_LAUNCHER=%COMSOL_TUI_LAUNCHER:~0,32%"
rem Parse the return path before the running program can replace this file.
rem Only a completed install with a saved session returns the restart code.
(
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\cli.ps1" %*
    if errorlevel 75 if not errorlevel 76 (
        set "COMSOL_EXPORT_RESTORE=%COMSOL_TUI_LAUNCHER%"
        echo   COMSOL Control Hub   Restarting...
        goto launch
    )
    if errorlevel 1 goto failed
    exit /b 0
)
:failed
set "rc=%errorlevel%"
pause
exit /b %rc%
:classic
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-Cli.ps1" %*
exit /b %errorlevel%
