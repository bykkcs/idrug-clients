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
!insertmacro MUI_PAGE_DIRECTORY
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
; Refuse to replace an in-use file belonging to this installation. Never
; terminate engines by image name: other VPN applications can use the same names.
!macro DeclareOwnedFileCheck NAME
Function ${NAME}
 Pop $0
 IfFileExists "$0" 0 owned_file_done
 SetFileAttributes "$0" NORMAL
 System::Call 'kernel32::CreateFileW(w r0, i 0x40000000, i 0, p 0, i 3, i 0x80, p 0) p.r1'
 ${If} $1 == -1
   MessageBox MB_ICONSTOP "Файл установки используется или недоступен:$\r$\n$0$\r$\nОтключите VPN и закройте iDRUG через меню трея, затем повторите действие."
   Abort
 ${EndIf}
 System::Call 'kernel32::CloseHandle(p r1)'
 owned_file_done:
FunctionEnd
!macroend
!insertmacro DeclareOwnedFileCheck CheckOwnedFile
!insertmacro DeclareOwnedFileCheck un.CheckOwnedFile

Function .onInit
 SetShellVarContext current
 ${IfNot} ${RunningX64}
   MessageBox MB_ICONSTOP "Требуется Windows x64."
   Abort
 ${EndIf}
FunctionEnd
Section "Install"
 SetShellVarContext current
 ; A directory with our marker, uninstaller, rollback or application files belongs to our product.
 IfFileExists "$INSTDIR\native-install.marker" target_ok
 IfFileExists "$INSTDIR\Uninstall.exe" target_ok
 IfFileExists "$INSTDIR\idrug-desktop.exe" target_ok
 IfFileExists "$INSTDIR\idrug-runtime.exe" target_ok
 IfFileExists "$INSTDIR\RUNNING.md" target_ok
 IfFileExists "$INSTDIR\rollback\*.*" target_ok
 IfFileExists "$INSTDIR\cores\*.*" target_ok
 IfFileExists "$INSTDIR\licenses\*.*" target_ok
 ; Check if directory has any non-trivial foreign entries (ignoring "." and "..")
 FindFirst $0 $1 "$INSTDIR\*.*"
 check_dir_loop:
   StrCmp $1 "" dir_is_clean
   StrCmp $1 "." check_dir_next
   StrCmp $1 ".." check_dir_next
   FindClose $0
   MessageBox MB_ICONSTOP "Папка назначения содержит другую установку или файлы. Выберите пустую папку; старая версия останется на месте."
   Abort
 check_dir_next:
   FindNext $0 $1
   Goto check_dir_loop
 dir_is_clean:
   FindClose $0
 target_ok:
 SetOutPath "$INSTDIR"

 DetailPrint "Проверка файлов текущей установки..."
 Push "$INSTDIR\idrug-desktop.exe"
 Call CheckOwnedFile
 Push "$INSTDIR\idrug-runtime.exe"
 Call CheckOwnedFile
 Push "$INSTDIR\RUNNING.md"
 Call CheckOwnedFile
 Push "$INSTDIR\native-install.marker"
 Call CheckOwnedFile
 Push "$INSTDIR\cores\sing-box.exe"
 Call CheckOwnedFile
 Push "$INSTDIR\cores\xray.exe"
 Call CheckOwnedFile
 Push "$INSTDIR\cores\idrug-probe.exe"
 Call CheckOwnedFile
 Push "$INSTDIR\cores\wintun.dll"
 Call CheckOwnedFile
 Push "$INSTDIR\cores\geoip.dat"
 Call CheckOwnedFile
 Push "$INSTDIR\cores\geosite.dat"
 Call CheckOwnedFile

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
 DetailPrint "Предварительная подготовка сетевого адаптера Wintun и правил брандмауэра..."
 nsExec::ExecToLog '"$INSTDIR\idrug-runtime.exe" --install-setup'
 Goto install_done
 install_failed:
 MessageBox MB_ICONSTOP "Не удалось записать файлы. Пожалуйста, закройте iDRUG (в том числе в системном трее) и повторите установку."
 Abort
 install_done:
SectionEnd
Section "Uninstall"
 SetShellVarContext current
 Push "$INSTDIR\idrug-desktop.exe"
 Call un.CheckOwnedFile
 Push "$INSTDIR\idrug-runtime.exe"
 Call un.CheckOwnedFile
 Push "$INSTDIR\RUNNING.md"
 Call un.CheckOwnedFile
 Push "$INSTDIR\native-install.marker"
 Call un.CheckOwnedFile
 Push "$INSTDIR\cores\sing-box.exe"
 Call un.CheckOwnedFile
 Push "$INSTDIR\cores\xray.exe"
 Call un.CheckOwnedFile
 Push "$INSTDIR\cores\idrug-probe.exe"
 Call un.CheckOwnedFile
 Push "$INSTDIR\cores\wintun.dll"
 Call un.CheckOwnedFile
 Push "$INSTDIR\cores\geoip.dat"
 Call un.CheckOwnedFile
 Push "$INSTDIR\cores\geosite.dat"
 Call un.CheckOwnedFile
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
 RMDir /r "$INSTDIR\cores"
 RMDir /r "$INSTDIR\licenses"
 RMDir /r "$INSTDIR\rollback"
 Delete "$INSTDIR\Uninstall.exe"
 SetOutPath "$TEMP"
 RMDir "$INSTDIR"
 ; Legacy and Rust user-data directories in AppData\Roaming are preserved.
SectionEnd
