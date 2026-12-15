@echo off
setlocal DisableDelayedExpansion
chcp 65001 >nul
rem Keep this entry point short and stable across in-place updates.
"%~dp0driver\Launch.bat" %*
