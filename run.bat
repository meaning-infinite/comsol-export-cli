@echo off
chcp 65001 >nul
setlocal
rem Windows PowerShell must find its own modules first when started from PowerShell 7.
if defined PSModulePath set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules;%PSModulePath%"
set "COMSOL_TUI_LAUNCHER=1"
title COMSOL TUI
if /i "%~1"=="-Classic" goto classic
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0cli.ps1" %*
set "rc=%errorlevel%"
if not "%rc%"=="0" pause
exit /b %rc%
:classic
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0driver\Start-Cli.ps1" %*
exit /b %errorlevel%
