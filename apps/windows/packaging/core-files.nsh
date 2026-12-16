; Every ordinary file installed by the new package, including the uninstaller.
; Core bits correspond to CoreBundle::installer_reuse_mask. Keep runtime first
; (it computes the reuse mask) and expose the desktop executable last.
!macro Payload OP
 !insertmacro ${OP} "idrug-runtime.exe" 0
 !insertmacro ${OP} "cores\VpnBroker.exe" 1
 !insertmacro ${OP} "cores\xray.exe" 2
 !insertmacro ${OP} "cores\wintun.dll" 4
 !insertmacro ${OP} "cores\geoip.dat" 8
 !insertmacro ${OP} "cores\geosite.dat" 16
 !insertmacro ${OP} "RUNNING.md" 0
 !insertmacro ${OP} "licenses\CORE_BUILD.md" 0
 !insertmacro ${OP} "licenses\Go-LICENSE.txt" 0
 !insertmacro ${OP} "licenses\GoogleSans-OFL.txt" 0
 !insertmacro ${OP} "licenses\LICENSE-Wintun" 0
 !insertmacro ${OP} "licenses\Lucide.txt" 0
 !insertmacro ${OP} "licenses\THIRD_PARTY_NOTICES.txt" 0
 !insertmacro ${OP} "licenses\Xray-LICENSE.txt" 0
 !insertmacro ${OP} "licenses\Zeltun-LICENSE.txt" 0
 !insertmacro ${OP} "licenses\flag-icons-MIT.txt" 0
 !insertmacro ${OP} "licenses\x-sys-LICENSE.txt" 0
 !insertmacro ${OP} "licenses\smoltcp-0BSD.txt" 0
 !insertmacro ${OP} "licenses\netstack-smoltcp-MIT.txt" 0
 !insertmacro ${OP} "licenses\IVPN-Split-Source.zip" 0
 !if /FileExists "${STAGE}\Test-ZeltunSelection.ps1"
 !insertmacro ${OP} "Test-ZeltunSelection.ps1" 0
 !endif
 !insertmacro ${OP} "native-install.marker" 0
 !insertmacro ${OP} "Uninstall.exe" 0
 !insertmacro ${OP} "idrug-desktop.exe" 0
!macroend

!macro LegacyPayload OP
 !insertmacro ${OP} "cores\sing-box.exe" 0
 !insertmacro ${OP} "cores\OneXrayCore.exe" 0
 !insertmacro ${OP} "cores\idrug-transport.exe" 0
 !insertmacro ${OP} "cores\idrug-probe.exe" 0
 !insertmacro ${OP} "licenses\go-winio-LICENSE.txt" 0
 !if ! /FileExists "${STAGE}\Test-ZeltunSelection.ps1"
 !insertmacro ${OP} "Test-ZeltunSelection.ps1" 0
 !endif
!macroend

!macro CheckFile Name Bit
 Push "$INSTDIR\${Name}"
 Call CheckOwnedFile
!macroend
!macro CheckUninstallFile Name Bit
 !if "${Name}" != "Uninstall.exe"
 Push "$INSTDIR\${Name}"
 Call un.CheckOwnedFile
 !endif
!macroend
!macro UninstallFile Name Bit
 Delete "$INSTDIR\${Name}"
!macroend

Var Incoming
Var Previous
Var CoreReuseMask
Var RecoveryError
!macro SaveFile Name Bit
 ${If} ${FileExists} "$INSTDIR\${Name}"
  System::Call 'kernel32::CopyFileW(w "$INSTDIR\${Name}", w "$Previous\${Name}", i 1) i.r0'
  StrCmp $0 0 backup_failed
 ${EndIf}
!macroend
!macro CleanupStage Name Bit
 Delete "$Incoming\${Name}"
!macroend
!macro CleanupBackup Name Bit
 Delete "$Previous\${Name}"
!macroend
!macro RequireStaged Name Bit
 IfFileExists "$Incoming\${Name}" +2
 Goto stage_failed
!macroend
!macro CommitFile Name Bit
 IntOp $0 $CoreReuseMask & ${Bit}
 ${If} $0 == 0
  ; Atomic per-file replacement, never truncate a link or an existing file.
  System::Call 'kernel32::MoveFileExW(w "$Incoming\${Name}", w "$INSTDIR\${Name}", i 9) i.r0'
  StrCmp $0 0 install_failed
 ${EndIf}
 !if "${Name}" == "idrug-runtime.exe"
  ; Only the new verified package runtime runs here. It cannot change the network.
  ClearErrors
  ExecWait '"$INSTDIR\idrug-runtime.exe" --installer-core-mask' $0
  IfErrors install_failed
  ${If} $0 < 64
  ${OrIf} $0 > 95
   Goto install_failed
  ${EndIf}
  IntOp $CoreReuseMask $0 & 31
 !endif
!macroend
!macro RestoreFile Name Bit
 ; A missing staged file is the receipt for a completed move. Reused cores
 ; and files not reached yet are left untouched.
 ${IfNot} ${FileExists} "$Incoming\${Name}"
  ${If} ${FileExists} "$Previous\${Name}"
   System::Call 'kernel32::MoveFileExW(w "$Previous\${Name}", w "$INSTDIR\${Name}", i 9) i.r0'
   ${If} $0 == 0
    StrCpy $RecoveryError 1
   ${EndIf}
  ${Else}
   ClearErrors
   Delete "$INSTDIR\${Name}"
   ${If} ${Errors}
    StrCpy $RecoveryError 1
   ${EndIf}
  ${EndIf}
 ${EndIf}
!macroend
!macro VerifyPayload Path Failure
 ClearErrors
 ExecWait '"${Path}\idrug-runtime.exe" --installer-core-mask' $0
 IfErrors ${Failure}
 StrCmp $0 95 +2
 Goto ${Failure}
!macroend
