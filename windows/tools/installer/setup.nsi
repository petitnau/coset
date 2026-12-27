; Standard Unicode NSIS bootstrapper. All application binaries are x64.
Unicode true
RequestExecutionLevel user
CRCCheck force
SetCompressor /SOLID zlib
SetOverwrite try
Name "Coset"
OutFile "Coset-Setup.exe"
Icon "Coset.ico"
UninstallIcon "Coset.ico"
Page instfiles
UninstPage uninstConfirm
UninstPage instfiles
AutoCloseWindow true
ShowInstDetails nevershow
ShowUninstDetails nevershow

!include LogicLib.nsh
!include x64.nsh
!include "payload.nsh"
!include "hash.nsh"
!insertmacro FileDigest ""
!insertmacro FileDigest "un."

VIProductVersion "${Numbers}"
VIAddVersionKey ProductName "Coset"
VIAddVersionKey FileDescription "Coset for Windows Setup"
VIAddVersionKey ProductVersion "${Version}"
VIAddVersionKey FileVersion "${Version}"
VIAddVersionKey LegalCopyright "Coset contributors"

!define Key "Software\Microsoft\Windows\CurrentVersion\Uninstall\Coset"
!define Classes "Software\Classes"
Var Root
Var Slot
Var Link
Var Old
Var OldDigest
Var NewDigest

!macro Stop Message
    MessageBox MB_OK|MB_ICONSTOP "${Message}" /SD IDOK
    SetErrorLevel 1
    Quit
!macroend

; Never traverse a junction or symbolic link while removing packaged files.
!macro CheckDirectory Path
    StrCpy $8 "${Path}"
    System::Call 'kernel32::GetFileAttributesW(w r8) i.r9 ?e'
    Pop $7
    ${If} $9 == -1
        ${If} $7 != 2
        ${AndIf} $7 != 3
            !insertmacro Stop "Check access to $8."
        ${EndIf}
    ${Else}
        IntOp $9 $9 & 0x410
        ${If} $9 <> 0x10
            !insertmacro Stop "Expected a normal folder at $8."
        ${EndIf}
    ${EndIf}
!macroend

!macro CheckClosed Folder File
    StrCpy $8 "${Folder}\${File}"
    ${If} ${FileExists} "$8"
        System::Call 'kernel32::CreateFileW(w r8, i 0x40000000, i 3, p 0, i 3, i 0x00200000, p 0) p.r9'
        ${If} $9 == -1
            !insertmacro Stop "Close Coset and check that you have write access to $8."
        ${EndIf}
        System::Call 'kernel32::CloseHandle(p r9)'
    ${EndIf}
!macroend

!macro Init
    ${IfNot} ${RunningX64}
        !insertmacro Stop "Coset requires 64-bit Windows with x64 application support."
    ${EndIf}
    SetShellVarContext current
    SetRegView 64
    ${If} $LOCALAPPDATA == ""
    ${OrIf} $SMPROGRAMS == ""
        !insertmacro Stop "The Windows user profile folders are unavailable."
    ${EndIf}
    StrCpy $Root "$LOCALAPPDATA\Programs\Coset"
    StrCpy $Link "$SMPROGRAMS\Coset.lnk"
    StrLen $0 $Root
    ${If} $0 > ${MaxRoot}
        !insertmacro Stop "The local application folder path is too long to install Coset."
    ${EndIf}
    !insertmacro CheckDirectory "$LOCALAPPDATA\Programs"
    !insertmacro CheckDirectory "$Root"
    ReadRegDWORD $Slot HKCU "${Key}" "Slot"
    StrCpy $Old ""
    ${If} $Slot != ""
        IntOp $0 $Slot + 0
        ${If} $0 != $Slot
        ${OrIf} $0 < 1
        ${OrIf} $0 > 9999
            !insertmacro Stop "Check the existing Coset registration before continuing."
        ${EndIf}
        StrCpy $Old "$Root\App-$Slot"
        !insertmacro CheckDirectory "$Old"
    ${EndIf}
!macroend

Function .onInit
    !insertmacro Init
    System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\Coset.Windows.Setup") p.r0 ?e'
    Pop $1
    ${If} $0 == 0
    ${OrIf} $1 == 183
        !insertmacro Stop "Another Coset setup is already running."
    ${EndIf}
    ReadRegStr $0 HKCU "${Key}" "InstallLocation"
    ${If} $0 != $Old
        !insertmacro Stop "The existing Coset registration has changed. Check it before installing."
    ${EndIf}
    ${If} $Old != ""
        !insertmacro CheckClosed "$Old" "Coset.exe"
        !insertmacro CheckClosed "$Old" "coset-service.exe"
        ReadRegStr $OldDigest HKCU "${Key}" "UninstallerSHA256"
        StrCpy $HashPath "$Old\Uninstall.exe"
        Call FileDigest
        ${If} $Digest == ""
        ${OrIf} $Digest != $OldDigest
            !insertmacro Stop "The previous uninstaller is missing or changed. Check $Old."
        ${EndIf}
    ${EndIf}
    Call CheckShortcut
FunctionEnd

Function CheckShortcut
    ${If} ${FileExists} "$Link"
        ReadRegStr $0 HKCU "${Key}" "ShortcutSHA256"
        StrCpy $HashPath $Link
        Call FileDigest
        ${If} $Old == ""
        ${OrIf} $Digest == ""
        ${OrIf} $Digest != $0
            !insertmacro Stop "A different Start menu shortcut exists. Move $Link before installing."
        ${EndIf}
    ${EndIf}
FunctionEnd

; Offer each source type to Explorer without choosing a default. The stable
; ProgID points to the new numbered folder on upgrade. Leave unrelated or
; customized commands alone, even if they use the same ProgID.
!macro OfferSource Extension Label
    !define Id "Coset.${Extension}.1"
    !define Type "${Classes}\${Id}"
    ReadRegStr $0 HKCU "${Type}\shell\open\command" ""
    ${If} $0 == ""
    ${OrIf} $0 == '"$Old\Coset.exe" "%1"'
        ClearErrors
        WriteRegStr HKCU "${Type}" "" "${Label}"
        WriteRegStr HKCU "${Type}\shell\open\command" "" '"$INSTDIR\Coset.exe" "%1"'
        ${IfNot} ${Errors}
            WriteRegStr HKCU "${Classes}\.${Extension}\OpenWithProgids" "${Id}" ""
        ${EndIf}
    ${EndIf}
    !undef Type
    !undef Id
!macroend

!macro WithdrawSource Extension Label
    !define Id "Coset.${Extension}.1"
    !define Type "${Classes}\${Id}"
    ReadRegStr $0 HKCU "${Type}\shell\open\command" ""
    ${If} $0 == '"$INSTDIR\Coset.exe" "%1"'
        DeleteRegValue HKCU "${Classes}\.${Extension}\OpenWithProgids" "${Id}"
        DeleteRegKey /ifempty HKCU "${Classes}\.${Extension}\OpenWithProgids"
        DeleteRegKey /ifempty HKCU "${Classes}\.${Extension}"
        DeleteRegValue HKCU "${Type}\shell\open\command" ""
        DeleteRegKey /ifempty HKCU "${Type}\shell\open\command"
        DeleteRegKey /ifempty HKCU "${Type}\shell\open"
        DeleteRegKey /ifempty HKCU "${Type}\shell"
        ReadRegStr $0 HKCU "${Type}" ""
        ${If} $0 == "${Label}"
            DeleteRegValue HKCU "${Type}" ""
        ${EndIf}
        DeleteRegKey /ifempty HKCU "${Type}"
    ${EndIf}
    !undef Type
    !undef Id
!macroend

!macro SourceTypes Action
    !insertmacro ${Action} tex "LaTeX source"
    !insertmacro ${Action} ltx "LaTeX source"
    !insertmacro ${Action} bib "BibTeX database"
    ; SHCNE_ASSOCCHANGED
    System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'
!macroend

Section "Coset"
    ; Reserve an empty app folder. Never install over an existing directory.
    ClearErrors
    CreateDirectory "$Root"
    IfErrors failed
    !insertmacro CheckDirectory "$Root"
    StrCpy $Slot 0
next:
    IntOp $Slot $Slot + 1
    StrCpy $INSTDIR "$Root\App-$Slot"
    StrCpy $0 $INSTDIR
    System::Call 'kernel32::CreateDirectoryW(w r0, p 0) i.r1 ?e'
    Pop $2
    ${If} $1 == 0
        ${If} $2 == 183
        ${AndIf} $Slot < 9999
            Goto next
        ${EndIf}
        Goto failed
    ${EndIf}
    ClearErrors
    !insertmacro Extract
    IfErrors failed
    SetOutPath "$INSTDIR"
    WriteUninstaller "$INSTDIR\Uninstall.exe"
    IfErrors failed
    StrCpy $HashPath "$INSTDIR\Uninstall.exe"
    Call FileDigest
    StrCmp $Digest "" failed
    StrCpy $NewDigest $Digest

    ; Activate the new version only after extracting all files.
    Call CheckShortcut
    ClearErrors
    CreateShortcut "$Link" "$INSTDIR\Coset.exe" "" "$INSTDIR\Coset.exe" 0
    IfErrors failed
    StrCpy $HashPath $Link
    Call FileDigest
    StrCmp $Digest "" failed
    ClearErrors
    WriteRegStr HKCU "${Key}" "DisplayName" "Coset"
    WriteRegStr HKCU "${Key}" "DisplayVersion" "${Version}"
    WriteRegStr HKCU "${Key}" "DisplayIcon" "$INSTDIR\Coset.exe"
    WriteRegStr HKCU "${Key}" "InstallLocation" "$INSTDIR"
    WriteRegStr HKCU "${Key}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
    WriteRegStr HKCU "${Key}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
    WriteRegDWORD HKCU "${Key}" "NoModify" 1
    WriteRegDWORD HKCU "${Key}" "NoRepair" 1
    WriteRegDWORD HKCU "${Key}" "EstimatedSize" ${SizeKB}
    WriteRegStr HKCU "${Key}" "ShortcutSHA256" "$Digest"
    WriteRegStr HKCU "${Key}" "UninstallerSHA256" "$NewDigest"
    WriteRegDWORD HKCU "${Key}" "Slot" $Slot
    IfErrors failed
    !insertmacro SourceTypes OfferSource

    ; The previous installer knows precisely which files it shipped. _?=
    ; makes uninstallation synchronous, leaving the running exe for us.
    ${If} $Old != ""
        StrCpy $HashPath "$Old\Uninstall.exe"
        Call FileDigest
        ${If} $Digest == $OldDigest
            ClearErrors
            ExecWait '"$Old\Uninstall.exe" /S _?=$Old' $0
            ${IfNot} ${Errors}
            ${AndIf} $0 == 0
                Call FileDigest
                StrCmp $Digest $OldDigest 0 +2
                Delete "$HashPath"
                RMDir "$Old"
            ${EndIf}
        ${EndIf}
    ${EndIf}
    SetErrorLevel 0
    Quit
failed:
    !insertmacro Stop "Could not finish installing Coset. Check free space and access to $Root."
SectionEnd

!macro RemoveFile Name Checksum
    StrCpy $HashPath "$INSTDIR\${Name}"
    Call un.FileDigest
    StrCmp $Digest "${Checksum}" 0 +2
    Delete "$HashPath"
!macroend

Function un.onInit
    !insertmacro Init
    ; A normal removal must match the registration. During an upgrade, the
    ; old uninstaller is running in place in its own numbered app folder.
    StrLen $0 "$Root\App-"
    StrCpy $1 $INSTDIR "" $0
    IntOp $1 $1 + 0
    ${If} $1 < 1
    ${OrIf} $INSTDIR != "$Root\App-$1"
        !insertmacro Stop "Unexpected Coset installation folder."
    ${EndIf}
    ${If} $INSTDIR != $Old
    ${AndIf} $EXEPATH != "$INSTDIR\Uninstall.exe"
        !insertmacro Stop "This copy of Coset is no longer registered."
    ${EndIf}
    !insertmacro CheckDirectory "$INSTDIR"
    ${If} $INSTDIR == $Old
        ReadRegStr $0 HKCU "${Key}" "UninstallerSHA256"
        StrCpy $HashPath "$INSTDIR\Uninstall.exe"
        Call un.FileDigest
        ${If} $Digest == ""
        ${OrIf} $Digest != $0
            !insertmacro Stop "The installed uninstaller has changed. Check $INSTDIR."
        ${EndIf}
    ${EndIf}
    !insertmacro CheckClosed "$INSTDIR" "Coset.exe"
    !insertmacro CheckClosed "$INSTDIR" "coset-service.exe"
FunctionEnd

Section "Uninstall"
    SetOutPath "$TEMP"
    !insertmacro Remove
    ReadRegDWORD $1 HKCU "${Key}" "Slot"
    ${If} $INSTDIR == $Old
    ${AndIf} $1 == $Slot
        !insertmacro SourceTypes WithdrawSource
        ReadRegStr $0 HKCU "${Key}" "ShortcutSHA256"
        StrCpy $HashPath $Link
        Call un.FileDigest
        ${If} $Digest != ""
        ${AndIf} $Digest == $0
            Delete "$Link"
        ${EndIf}
        ReadRegStr $0 HKCU "${Key}" "UninstallerSHA256"
        StrCpy $HashPath "$INSTDIR\Uninstall.exe"
        Call un.FileDigest
        ${If} $Digest != ""
        ${AndIf} $Digest == $0
            Delete "$HashPath"
        ${EndIf}
        DeleteRegKey HKCU "${Key}"
        RMDir "$INSTDIR"
        RMDir "$Root"
    ${EndIf}
    SetErrorLevel 0
SectionEnd
