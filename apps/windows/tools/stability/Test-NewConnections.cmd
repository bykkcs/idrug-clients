@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File Test-NewConnections.ps1 -Samples 35
pause
