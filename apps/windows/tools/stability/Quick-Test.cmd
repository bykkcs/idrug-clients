@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File Test-Package.ps1 || goto end
powershell.exe -NoProfile -ExecutionPolicy Bypass -File Test-ExcludedConnection.ps1
:end
pause
