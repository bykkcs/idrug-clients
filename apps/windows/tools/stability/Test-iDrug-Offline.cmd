@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -File "%~dp0Test-iDrug-Offline.ps1"
set "rc=%errorlevel%"
if not "%~1"=="--no-pause" pause
exit /b %rc%
