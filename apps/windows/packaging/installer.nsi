Unicode true
!include "MUI2.nsh"
!include "FileFunc.nsh"
!include "LogicLib.nsh"
!include "core-files.nsh"
!include "x64.nsh"
!define PRODUCT "iDrug Connections"
!define KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\iDRUGConnectionsRuntimeTest"
Name "${PRODUCT}"
OutFile "${OUTPUT}"
InstallDir "$LOCALAPPDATA\iDrug\Connections"
InstallDirRegKey HKCU "${KEY}" "InstallLocation"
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
VIAddVersionKey /LANG=1033 "ProductName" "${PRODUCT}"
VIAddVersionKey /LANG=1033 "FileDescription" "iDrug Connections for Windows"
VIAddVersionKey /LANG=1033 "FileVersion" "${VERSION}"
VIAddVersionKey /LANG=1033 "ProductVersion" "${VERSION}"
VIAddVersionKey /LANG=1033 "LegalCopyright" "iDRUG"
CRCCheck force
Var WaitTicks
Var ShowSent

; Through 0.3.16, an exiting GUI can wait for one last tray event on a
; blocking worker. Post its own Show event once per attempt. A live GUI opens.
; Never send Quit, Toggle or WM_CLOSE, and never touch another installation.
Function WakeLegacyTray
 StrCmp $ShowSent 1 done
 StrCmp $0 "$INSTDIR\idrug-desktop.exe" 0 done
 StrCpy $ShowSent 1
 StrCpy $4 0
 StrCpy $5 0
 find_tray:
  IntOp $5 $5 + 1
  IntCmp $5 65 done 0 done
  System::Call 'user32::FindWindowExW(p 0, p r4, w "iDRUG.NativeTray.v1", p 0) p.r4'
  StrCmp $4 0 done
  System::Call 'user32::GetWindowThreadProcessId(p r4, *i .r6) i.r7'
  StrCmp $7 0 find_tray
  ; PROCESS_QUERY_LIMITED_INFORMATION. Fail closed if access is denied.
  System::Call 'kernel32::OpenProcess(i 0x1000, i 0, i r6) p.r7'
  StrCmp $7 0 find_tray
  System::Call 'kernel32::QueryFullProcessImageNameW(p r7, i 0, w .r8, *i ${NSIS_MAX_STRLEN}) i.r9'
  System::Call 'kernel32::CloseHandle(p r7)'
  StrCmp $9 0 find_tray
  ; Paths from the shell and the registry can differ in letter case.
  System::Call 'kernel32::CompareStringOrdinal(w r8, i -1, w r0, i -1, i 1) i.r9'
  StrCmp $9 2 0 find_tray
  System::Call 'user32::GetWindowThreadProcessId(p r4, *i .r8) i.r9'
  StrCmp $9 0 done
  StrCmp $8 $6 0 done
  ; WM_APP + 17, tray ID 1, WM_LBUTTONUP (Event::Show).
  System::Call 'user32::PostMessageW(p r4, i 0x8011, p 1, p 0x0202)'
 done:
FunctionEnd

; Never modify attributes or kill processes to make an update succeed.
!macro DeclareOwnedFileCheck NAME
Function ${NAME}
 Pop $0
 StrCpy $3 0
 check_again:
  System::Call 'kernel32::GetFileAttributesW(w r0) i.r1 ?e'
  Pop $2
  StrCmp $1 -1 check_error
  ; Don't wait for, or try to change, read-only files, directories or links.
  IntOp $1 $1 & 0x411
  StrCmp $1 0 0 owned_file_denied
  System::Call 'kernel32::CreateFileW(w r0, i 0x40000000, i 0, p 0, i 3, i 0x80, p 0) p.r1 ?e'
  Pop $2
  StrCmp $1 -1 check_error
  System::Call 'kernel32::CloseHandle(p r1)'
  Goto owned_file_done
 check_error:
  StrCmp $2 2 owned_file_done
  StrCmp $2 3 owned_file_done
  ; Sharing/lock violations, mapped executables, delete pending or access
  ; denied while an image is unloading. Other failures require intervention.
  StrCmp $2 32 wait_for_file
  StrCmp $2 33 wait_for_file
  StrCmp $2 1224 wait_for_file
  StrCmp $2 303 wait_for_file
  StrCmp $2 5 0 owned_file_denied
 wait_for_file:
  StrCmp $WaitTicks 0 owned_file_busy
  StrCmp $3 0 0 +2
  DetailPrint "$(Waiting) $0"
  !if "${NAME}" == "CheckOwnedFile"
   StrCmp $3 5 0 +2
   Call WakeLegacyTray
  !endif
  IntOp $3 $3 + 1
  IntOp $WaitTicks $WaitTicks - 1
  Sleep 100
  Goto check_again
 owned_file_busy:
  StrCmp $2 5 owned_file_denied
  MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$(InUse)$\r$\n$0$\r$\nWin32 $2" /SD IDCANCEL IDRETRY retry_check
  Goto refused
 owned_file_denied:
  MessageBox MB_RETRYCANCEL|MB_ICONSTOP "$(NoAccess)$\r$\n$0" /SD IDCANCEL IDRETRY retry_check
 refused:
  SetErrorLevel 3
  Abort
 retry_check:
  StrCpy $WaitTicks 100
  StrCpy $ShowSent 0
  StrCpy $3 0
  Goto check_again
 owned_file_done:
FunctionEnd
!macroend

LangString Waiting ${LANG_RUSSIAN} "Ожидаем освобождения файла"
LangString Waiting ${LANG_ENGLISH} "Waiting for file"
LangString InUse ${LANG_RUSSIAN} "Файл по-прежнему занят. Завершите iDrug через меню трея и нажмите «Повторить». Если старая версия зависла, отмените установку и после перезагрузки откройте установщик до запуска iDrug."
LangString InUse ${LANG_ENGLISH} "File is still in use. Quit iDrug from the system tray and click Retry. If the previous version is unresponsive, cancel and run setup after a restart before opening iDrug."
LangString NoAccess ${LANG_RUSSIAN} "Не удаётся изменить файл. Проверьте права на папку, атрибут «Только чтение» и отсутствие ссылок. Если файл открыт, закройте его и нажмите «Повторить»."
LangString NoAccess ${LANG_ENGLISH} "Cannot modify this file. Check folder permissions, read-only attributes and links. If the file is in use, close it and click Retry."
LangString OtherFiles ${LANG_RUSSIAN} "Выберите локальную папку без посторонних файлов и ссылок."
LangString OtherFiles ${LANG_ENGLISH} "Select a local directory without unrelated files or links."
LangString InstallFailure ${LANG_RUSSIAN} "Не удалось записать или проверить комплект iDrug. Проверьте свободное место и доступ к папке установки."
LangString InstallFailure ${LANG_ENGLISH} "Could not write or verify the iDrug package. Check free disk space and folder permissions."
LangString RecoverFailure ${LANG_RUSSIAN} "Не все файлы удалось восстановить. Не запускайте клиент до восстановления предыдущей версии из резервной папки."
LangString RecoverFailure ${LANG_ENGLISH} "Some files could not be restored. Recover the previous installation from the backup folder before launching iDrug."
!insertmacro DeclareOwnedFileCheck CheckOwnedFile
!insertmacro DeclareOwnedFileCheck un.CheckOwnedFile

!macro CheckDirectory Directory
 System::Call 'kernel32::GetFileAttributesW(w "${Directory}") i.r1'
 ${If} $1 <> -1
  IntOp $1 $1 & 0x410
  ; LogicLib != compares strings. IntOp renders FILE_ATTRIBUTE_DIRECTORY
  ; as decimal 16 even though the attribute constant is written in hex.
  ${If} $1 <> 0x10
   MessageBox MB_ICONSTOP "$(OtherFiles)" /SD IDOK
   SetErrorLevel 2
   Abort
  ${EndIf}
 ${EndIf}
!macroend

!macro Preflight Prefix
 ${GetRoot} "$INSTDIR" $0
 System::Call 'kernel32::GetDriveTypeW(w "$0\") i.r1'
 ${If} $1 != 2
 ${AndIf} $1 != 3
 ${AndIf} $1 != 6
  MessageBox MB_ICONSTOP "$(OtherFiles)" /SD IDOK
  SetErrorLevel 2
  Abort
 ${EndIf}
 !insertmacro CheckDirectory "$INSTDIR"
 !insertmacro CheckDirectory "$INSTDIR\cores"
 !insertmacro CheckDirectory "$INSTDIR\licenses"
 !insertmacro CheckDirectory "$INSTDIR\rollback"
 ; One shared ten-second budget for the entire automatic preflight.
 StrCpy $WaitTicks 100
 StrCpy $ShowSent 0
 !if "${Prefix}" == "CheckFile"
  ; A legacy tray can also keep its helpers alive. Check the GUI first,
  ; then check it again at the end of Payload like every other install.
  !insertmacro CheckFile "idrug-desktop.exe" 0
 !endif
 !insertmacro Payload ${Prefix}
 !insertmacro LegacyPayload ${Prefix}
!macroend

Function CleanupStage
 SetOutPath "$INSTDIR"
 !insertmacro Payload CleanupStage
 RMDir "$Incoming\cores"
 RMDir "$Incoming\licenses"
 RMDir "$Incoming"
FunctionEnd

Function CleanupBackup
 !insertmacro Payload CleanupBackup
 !insertmacro LegacyPayload CleanupBackup
 RMDir "$Previous\cores"
 RMDir "$Previous\licenses"
 RMDir "$Previous"
FunctionEnd


Function .onInit
 SetShellVarContext current
 ${IfNot} ${RunningX64}
   MessageBox MB_ICONSTOP "Требуется Windows x64."
   Abort
 ${EndIf}
FunctionEnd
Section "Install"
 SetShellVarContext current
 ; Earlier uninstallers retain licenses and rollback but remove the marker.
 IfFileExists "$INSTDIR\native-install.marker" target_ok
 StrCpy $3 0
 ClearErrors
 FindFirst $0 $1 "$INSTDIR\*"
 IfErrors target_ok
 inspect_item:
  StrCmp $1 "." next_item
  StrCmp $1 ".." next_item
  StrCmp $1 "rollback" check_directory
  StrCmp $1 "licenses" check_directory
  Goto foreign_item
 check_directory:
  StrCpy $3 1
  System::Call 'kernel32::GetFileAttributesW(w "$INSTDIR\$1") i.r2'
  IntOp $2 $2 & 0x410
  IntCmp $2 0x10 next_item foreign_item foreign_item
 next_item:
  ClearErrors
  FindNext $0 $1
  IfErrors inspected inspect_item
 foreign_item:
  FindClose $0
 refuse_directory:
  MessageBox MB_ICONSTOP "$(OtherFiles)" /SD IDOK
  SetErrorLevel 2
  Abort
 inspected:
  FindClose $0
  StrCmp $3 0 target_ok
  IfFileExists "$INSTDIR\rollback\previous-1\idrug-desktop.exe" known_remnants
  IfFileExists "$INSTDIR\rollback\idrug-desktop.exe" known_remnants
  IfFileExists "$INSTDIR\rollback\idrug-runtime.exe" known_remnants
  IfFileExists "$INSTDIR\rollback\licenses-1\CORE_BUILD.md" known_remnants
  IfFileExists "$INSTDIR\licenses\CORE_BUILD.md" 0 refuse_directory
  IfFileExists "$INSTDIR\licenses\THIRD_PARTY_NOTICES.txt" 0 refuse_directory
 known_remnants:
 target_ok:
 !insertmacro Preflight CheckFile
 ClearErrors
 SetOutPath "$INSTDIR"
 IfErrors install_failed_early
 CreateDirectory "$INSTDIR\rollback"
 IfErrors install_failed_early
 ; Reserve a private staging directory on the same volume. Never reuse
 ; stale scratch space, rollback folders, links or user-provided files.
 StrCpy $2 0
 reserve_stage:
  IntOp $2 $2 + 1
  IntCmp $2 10000 install_failed_early 0 install_failed_early
  StrCpy $Incoming "$INSTDIR\rollback\incoming-$2"
  System::Call 'kernel32::CreateDirectoryW(w "$Incoming", p 0) i.r0'
  StrCmp $0 0 0 extract_package
  IfFileExists "$Incoming\." reserve_stage install_failed_early
 extract_package:
  ClearErrors
  SetOutPath "$Incoming"
  IfErrors stage_failed
  SetOverwrite try
  File /r "${STAGE}\*"
  IfErrors stage_failed
  WriteUninstaller "$Incoming\Uninstall.exe"
  IfErrors stage_failed
  !insertmacro Payload RequireStaged
  !insertmacro VerifyPayload "$Incoming" stage_failed
  SetOutPath "$INSTDIR"
  StrCpy $2 0
 reserve_backup:
  IntOp $2 $2 + 1
  IntCmp $2 10000 stage_failed 0 stage_failed
  StrCpy $Previous "$INSTDIR\rollback\previous-$2"
  System::Call 'kernel32::CreateDirectoryW(w "$Previous", p 0) i.r0'
  StrCmp $0 0 0 backup
  IfFileExists "$Previous\." reserve_backup stage_failed
 backup:
  ClearErrors
  CreateDirectory "$Previous\cores"
  CreateDirectory "$Previous\licenses"
  IfErrors backup_failed
  !insertmacro Payload SaveFile
  !insertmacro LegacyPayload SaveFile
  ClearErrors
  CreateDirectory "$INSTDIR\cores"
  CreateDirectory "$INSTDIR\licenses"
  IfErrors backup_failed
  StrCpy $CoreReuseMask 0
  !insertmacro Payload CommitFile
  !insertmacro VerifyPayload "$INSTDIR" install_failed
  ; Retire unused helpers only after the new payload is complete.
  ${If} ${FileExists} "$Previous\native-install.marker"
   !insertmacro LegacyPayload UninstallFile
  ${EndIf}
  Call CleanupStage
  ; Remove empty folders after a clean install. Non-empty backups are kept.
  RMDir "$Previous\cores"
  RMDir "$Previous\licenses"
  RMDir "$Previous"
  RMDir "$INSTDIR\rollback"
  ClearErrors

 CreateDirectory "$SMPROGRAMS\${PRODUCT}"
 CreateShortcut "$SMPROGRAMS\${PRODUCT}\${PRODUCT}.lnk" "$INSTDIR\idrug-desktop.exe"
 CreateShortcut "$DESKTOP\${PRODUCT}.lnk" "$INSTDIR\idrug-desktop.exe"
 Delete "$DESKTOP\iDRUG Connections Runtime Test.lnk"
 Delete "$SMPROGRAMS\iDRUG Connections Runtime Test\iDRUG Connections Runtime Test.lnk"
 RMDir "$SMPROGRAMS\iDRUG Connections Runtime Test"
 WriteRegStr HKCU "${KEY}" "DisplayName" "${PRODUCT}"
 WriteRegStr HKCU "${KEY}" "DisplayVersion" "${VERSION}"
 WriteRegStr HKCU "${KEY}" "UninstallString" '$\"$INSTDIR\Uninstall.exe$\"'
 WriteRegStr HKCU "${KEY}" "InstallLocation" "$INSTDIR"
 WriteRegDWORD HKCU "${KEY}" "NoModify" 1
 WriteRegDWORD HKCU "${KEY}" "NoRepair" 1
 Goto install_done
 install_failed:
  StrCpy $RecoveryError 0
  !insertmacro Payload RestoreFile
  ${If} $RecoveryError != 0
   Call CleanupStage
   MessageBox MB_ICONSTOP "$(RecoverFailure)$\r$\n$Previous" /SD IDOK
   SetErrorLevel 5
   Abort
  ${EndIf}
 backup_failed:
  Call CleanupBackup
 stage_failed:
  Call CleanupStage
  RMDir "$INSTDIR\cores"
  RMDir "$INSTDIR\licenses"
  RMDir "$INSTDIR\rollback"
 install_failed_early:
  MessageBox MB_ICONSTOP "$(InstallFailure)" /SD IDOK
  SetErrorLevel 4
  Abort
 install_done:
SectionEnd

Section "Uninstall"
 SetShellVarContext current
 IfFileExists "$INSTDIR\native-install.marker" +2
 Abort
 !insertmacro Preflight CheckUninstallFile
 ; Do not clear the startup value of a different (e.g. portable) installation.
 ReadRegStr $0 HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "iDRUG Connections"
 ${If} $0 == '"$INSTDIR\idrug-desktop.exe" --startup'
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "iDRUG Connections"
 ${EndIf}

 DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "iDRUG Connections Runtime Test"
 DeleteRegKey HKCU "${KEY}"
 Delete "$DESKTOP\${PRODUCT}.lnk"
 Delete "$SMPROGRAMS\${PRODUCT}\${PRODUCT}.lnk"
 RMDir "$SMPROGRAMS\${PRODUCT}"
 Delete "$DESKTOP\iDRUG Connections Runtime Test.lnk"
 Delete "$SMPROGRAMS\iDRUG Connections Runtime Test\iDRUG Connections Runtime Test.lnk"
 RMDir "$SMPROGRAMS\iDRUG Connections Runtime Test"
 !insertmacro Payload UninstallFile
 !insertmacro LegacyPayload UninstallFile
 RMDir "$INSTDIR\cores"
 RMDir "$INSTDIR\licenses"
 RMDir "$INSTDIR"
 ; Preserve all user profiles, diagnostics, unrelated files and previous versions.
SectionEnd
