Unicode true
!include "MUI2.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"
!include "x64.nsh"
!define PRODUCT "iDRUG Connections"
!define KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\iDRUGConnections"
Name "${PRODUCT}"
OutFile "${OUTPUT}"
InstallDir "$LOCALAPPDATA\iDRUG Connections"
RequestExecutionLevel user
SetCompressor /SOLID lzma
!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "Russian"
!insertmacro MUI_LANGUAGE "English"
VIProductVersion "${VERSION}.0"
VIAddVersionKey /LANG=1033 "ProductName" "iDRUG Connections"
VIAddVersionKey /LANG=1033 "FileDescription" "iDRUG Connections installer"
VIAddVersionKey /LANG=1033 "FileVersion" "${VERSION}"
VIAddVersionKey /LANG=1033 "LegalCopyright" "iDRUG"
Function .onInit
 SetShellVarContext current
 ${IfNot} ${RunningX64}
   MessageBox MB_ICONSTOP "Требуется Windows x64."
   Abort
 ${EndIf}
 IfFileExists "$INSTDIR\idrug-desktop.exe" 0 init_done
 IfFileExists "$INSTDIR\native-install.marker" init_done 0
 MessageBox MB_ICONSTOP "В папке назначения есть другая установка. Сохраните её перед установкой."
 Abort
 init_done:
FunctionEnd
Section "Install"
 SetShellVarContext current
 SetOutPath "$INSTDIR"

 DetailPrint "Остановка процессов..."
 nsExec::Exec 'taskkill /F /IM idrug-desktop.exe'
 nsExec::Exec 'taskkill /F /IM idrug-runtime.exe'
 nsExec::Exec 'taskkill /F /IM sing-box.exe'
 nsExec::Exec 'taskkill /F /IM xray.exe'
 nsExec::Exec 'taskkill /F /IM idrug-probe.exe'
 Sleep 500

 SetFileAttributes "$INSTDIR\idrug-desktop.exe" NORMAL
 SetFileAttributes "$INSTDIR\idrug-runtime.exe" NORMAL
 SetFileAttributes "$INSTDIR\RUNNING.md" NORMAL
 SetFileAttributes "$INSTDIR\native-install.marker" NORMAL
 SetFileAttributes "$INSTDIR\cores\sing-box.exe" NORMAL
 SetFileAttributes "$INSTDIR\cores\xray.exe" NORMAL
 SetFileAttributes "$INSTDIR\cores\idrug-probe.exe" NORMAL
 SetFileAttributes "$INSTDIR\cores\wintun.dll" NORMAL
 SetFileAttributes "$INSTDIR\cores\geoip.dat" NORMAL
 SetFileAttributes "$INSTDIR\cores\geosite.dat" NORMAL

 IfFileExists "$INSTDIR\native-install.marker" 0 write_files
 CreateDirectory "$INSTDIR\rollback"
 CopyFiles /SILENT "$INSTDIR\idrug-desktop.exe" "$INSTDIR\rollback\idrug-desktop.exe"
 CopyFiles /SILENT "$INSTDIR\idrug-runtime.exe" "$INSTDIR\rollback\idrug-runtime.exe"
 write_files:
 ClearErrors
 File "${STAGE}\idrug-desktop.exe"
 File "${STAGE}\idrug-runtime.exe"
 File "${STAGE}\RUNNING.md"
 IfErrors install_failed

 SetOutPath "$INSTDIR\cores"
 Delete "$INSTDIR\cores\sing-box.exe"
 Delete "$INSTDIR\cores\xray.exe"
 Delete "$INSTDIR\cores\idrug-probe.exe"
 Delete "$INSTDIR\cores\wintun.dll"
 Delete "$INSTDIR\cores\geoip.dat"
 Delete "$INSTDIR\cores\geosite.dat"
 ClearErrors
 File "${STAGE}\cores\xray.exe"
 File "${STAGE}\cores\sing-box.exe"
 File "${STAGE}\cores\idrug-probe.exe"
 File "${STAGE}\cores\wintun.dll"
 File "${STAGE}\cores\geoip.dat"
 File "${STAGE}\cores\geosite.dat"
 IfErrors install_failed

 SetOutPath "$INSTDIR\licenses"
 File /r "${STAGE}\licenses\*"
 SetOutPath "$INSTDIR"
 FileOpen $0 "$INSTDIR\native-install.marker" w
 FileWrite $0 "${VERSION}"
 FileClose $0
 WriteUninstaller "$INSTDIR\Uninstall.exe"
 CreateDirectory "$SMPROGRAMS\iDRUG Connections"
 CreateShortcut "$SMPROGRAMS\iDRUG Connections\iDRUG Connections.lnk" "$INSTDIR\idrug-desktop.exe"
 CreateShortcut "$DESKTOP\iDRUG Connections.lnk" "$INSTDIR\idrug-desktop.exe"
 WriteRegStr HKCU "${KEY}" "DisplayName" "${PRODUCT}"
 WriteRegStr HKCU "${KEY}" "DisplayVersion" "${VERSION}"
 WriteRegStr HKCU "${KEY}" "UninstallString" '$\"$INSTDIR\Uninstall.exe$\"'
 WriteRegStr HKCU "${KEY}" "InstallLocation" "$INSTDIR"
 WriteRegDWORD HKCU "${KEY}" "NoModify" 1
 WriteRegDWORD HKCU "${KEY}" "NoRepair" 1
 Goto install_done
 install_failed:
 MessageBox MB_ICONSTOP "Не удалось записать файлы. Пожалуйста, закройте iDRUG (в том числе в системном трее) и повторите установку."
 Abort
 install_done:
SectionEnd
Section "Uninstall"
 SetShellVarContext current
 DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "iDRUG Connections"
 DeleteRegKey HKCU "${KEY}"
 Delete "$DESKTOP\iDRUG Connections.lnk"
 Delete "$SMPROGRAMS\iDRUG Connections\iDRUG Connections.lnk"
 RMDir "$SMPROGRAMS\iDRUG Connections"
 Delete "$INSTDIR\idrug-desktop.exe"
 Delete "$INSTDIR\idrug-runtime.exe"
 Delete "$INSTDIR\RUNNING.md"
 Delete "$INSTDIR\native-install.marker"
 Delete "$INSTDIR\cores\xray.exe"
 Delete "$INSTDIR\cores\sing-box.exe"
 Delete "$INSTDIR\cores\idrug-probe.exe"
 Delete "$INSTDIR\cores\wintun.dll"
 Delete "$INSTDIR\cores\geoip.dat"
 Delete "$INSTDIR\cores\geosite.dat"
 RMDir "$INSTDIR\cores"
 Delete "$INSTDIR\Uninstall.exe"
 RMDir "$INSTDIR"
 ; Both legacy and Rust user-data directories, logs and rollback are preserved.
SectionEnd
