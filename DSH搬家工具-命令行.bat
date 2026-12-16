@echo off
setlocal
title DSH Move Tool
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsh-oneclick.ps1" menu
echo.
pause
endlocal
