Unicode true
!include "MUI2.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"
!include "x64.nsh"
!define PRODUCT "iDRUG Connections Rust"
!define KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\iDRUGConnectionsRust"
Name "${PRODUCT}"
OutFile "${OUTPUT}"
InstallDir "$LOCALAPPDATA\iDRUG Connections Rust"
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
VIAddVersionKey /LANG=1033 "ProductName" "iDRUG Connections Rust"
VIAddVersionKey /LANG=1033 "FileDescription" "iDRUG Connections Rust installer"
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
 MessageBox MB_ICONSTOP "В папке назначения есть другая установка. Сохраните её перед установкой Rust-клиента."
 Abort
 init_done:
FunctionEnd
Section "Install"
 SetShellVarContext current
 SetOutPath "$INSTDIR"
 IfFileExists "$INSTDIR\native-install.marker" 0 write_files
 CreateDirectory "$INSTDIR\rollback"
 CopyFiles /SILENT "$INSTDIR\idrug-desktop.exe" "$INSTDIR\rollback\idrug-desktop.exe"
 CopyFiles /SILENT "$INSTDIR\idrug-runtime.exe" "$INSTDIR\rollback\idrug-runtime.exe"
 write_files:
 ClearErrors
 File "${STAGE}\idrug-desktop.exe"
 IfErrors install_failed
 File "${STAGE}\idrug-runtime.exe"
 File "${STAGE}\RUNNING.md"
 SetOutPath "$INSTDIR\cores"
 File "${STAGE}\cores\xray.exe"
 File "${STAGE}\cores\sing-box.exe"
 File "${STAGE}\cores\idrug-probe.exe"
 File "${STAGE}\cores\wintun.dll"
 File "${STAGE}\cores\geoip.dat"
 File "${STAGE}\cores\geosite.dat"
 SetOutPath "$INSTDIR\licenses"
 File /r "${STAGE}\licenses\*"
 SetOutPath "$INSTDIR"
 FileOpen $0 "$INSTDIR\native-install.marker" w
 FileWrite $0 "${VERSION}"
 FileClose $0
 WriteUninstaller "$INSTDIR\Uninstall.exe"
 CreateDirectory "$SMPROGRAMS\iDRUG Connections Rust"
 CreateShortcut "$SMPROGRAMS\iDRUG Connections Rust\iDRUG.lnk" "$INSTDIR\idrug-desktop.exe"
 CreateShortcut "$DESKTOP\iDRUG Connections Rust.lnk" "$INSTDIR\idrug-desktop.exe"
 WriteRegStr HKCU "${KEY}" "DisplayName" "${PRODUCT}"
 WriteRegStr HKCU "${KEY}" "DisplayVersion" "${VERSION}"
 WriteRegStr HKCU "${KEY}" "UninstallString" '$\"$INSTDIR\Uninstall.exe$\"'
 WriteRegStr HKCU "${KEY}" "InstallLocation" "$INSTDIR"
 WriteRegDWORD HKCU "${KEY}" "NoModify" 1
 WriteRegDWORD HKCU "${KEY}" "NoRepair" 1
 Goto install_done
 install_failed:
 MessageBox MB_ICONSTOP "Не удалось записать файлы. Закройте Rust-клиент. Предыдущие EXE сохранены в папке rollback."
 Abort
 install_done:
SectionEnd
Section "Uninstall"
 SetShellVarContext current
 DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "iDRUG Connections Rust"
 DeleteRegKey HKCU "${KEY}"
 Delete "$DESKTOP\iDRUG Connections Rust.lnk"
 Delete "$SMPROGRAMS\iDRUG Connections Rust\iDRUG.lnk"
 RMDir "$SMPROGRAMS\iDRUG Connections Rust"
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
