; magnet-slime installer: an offline installer for the magnet-slime fork of SlimeVR Server.
;
; Based on the official SlimeVR web installer (https://github.com/SlimeVR/SlimeVR-Installer,
; branch server-rewrite, MIT License, Copyright (c) 2021 SlimeVR, see
; LICENSE-SlimeVR-Installer.txt): same install folder, same uninstall registry key, same SteamVR
; driver, Java runtime, Visual C++ Redistributable, USB drivers and firewall rules. Everything
; is inside the installer (pinned in components.json) instead of being downloaded, and an
; existing SlimeVR installation of any age is replaced.
;
; Built by build-installer.ps1, which passes:
;   VERSION      release version without the leading v, e.g. 22.0.0-rc.6-mag.1
;   VI_VERSION   the same as four numbers for the file version resource, e.g. 22.0.0.1
;   BASE_MAJOR, BASE_MINOR, BASE_PATCH   the upstream version the release is based on
;   APP_DIR      the app folder (tools\release-app.ps1)
;   PAYLOAD_DIR  driver\slimevr, usb\, vc_redist.x64.exe, scripts\, magnet-slime-files.txt, license.txt
;   OUTFILE      the installer to write
;   TESTBUILD    (optional) test variant, see below
;
; TESTBUILD: a variant for automated tests on a developer PC (installer\test-installer.ps1). It
; runs without administrator rights and must be given /TESTROOT=<folder>. The install folder must
; be inside it; user data, Steam, start menu and desktop are folders inside it; the registry is
; replaced by <TESTROOT>\registry.ini. Firewall rules, USB drivers, the Visual C++ Redistributable
; and the folder permissions are not touched, only logged. Everything else is the same code.

Unicode True
ManifestDPIAware true

!macro RequireDefine name
    !ifndef ${name}
        !error "${name} is not defined: build with installer\build-installer.ps1"
    !endif
!macroend
!insertmacro RequireDefine VERSION
!insertmacro RequireDefine VI_VERSION
!insertmacro RequireDefine BASE_MAJOR
!insertmacro RequireDefine BASE_MINOR
!insertmacro RequireDefine BASE_PATCH
!insertmacro RequireDefine APP_DIR
!insertmacro RequireDefine PAYLOAD_DIR
!insertmacro RequireDefine OUTFILE
!ifndef COMPRESSOR
    !define COMPRESSOR lzma
!endif

SetCompressor /SOLID ${COMPRESSOR}
!if "${COMPRESSOR}" == "lzma"
    SetCompressorDictSize 64
!endif

!include MUI2.nsh
!include LogicLib.nsh
!include nsDialogs.nsh
!include FileFunc.nsh
!include WordFunc.nsh
!include TextFunc.nsh
!include x64.nsh
!include WinVer.nsh
!include Sections.nsh

!define PRODUCT "magnet-slime"
!define PRODUCT_URL "https://github.com/MocchiKon/magnet-slime"
!define DISCLAIMER "an unofficial fork of SlimeVR Server, not affiliated with or endorsed by SlimeVR B.V."
; Same key and folder as the official installer, so the fork replaces SlimeVR instead of being
; installed next to it (both would use the same SteamVR driver, ports and settings).
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\SlimeVR"
!define DATA_DIR "dev.slimevr.SlimeVR"
!define STARTMENU_FOLDER "SlimeVR Server"
!define SHORTCUT_NAME "SlimeVR Server (magnet-slime)"
!define FILE_LIST "magnet-slime-files.txt"
!define QUICK_SETUP_URL "https://docs.slimevr.dev/quick-setup.html#connecting-and-preparing-your-trackers"

Name "${PRODUCT} ${VERSION}"
Caption "${PRODUCT} ${VERSION} Setup"
UninstallCaption "${PRODUCT} Uninstall"
OutFile "${OUTFILE}"
InstallDir "$PROGRAMFILES\SlimeVR Server"
BrandingText "${PRODUCT} ${VERSION} - unofficial, not affiliated with SlimeVR B.V."
ShowInstDetails show
ShowUninstDetails show
SetOverwrite on
!ifdef TESTBUILD
    RequestExecutionLevel user
!else
    ; Program Files, firewall rules, USB drivers, the Visual C++ Redistributable
    RequestExecutionLevel admin
!endif

VIProductVersion "${VI_VERSION}"
VIFileVersion "${VI_VERSION}"
VIAddVersionKey ProductName "${PRODUCT}"
VIAddVersionKey ProductVersion "${VERSION}"
VIAddVersionKey FileVersion "${VERSION}"
VIAddVersionKey FileDescription "${PRODUCT} ${VERSION} Setup (unofficial SlimeVR Server fork)"
VIAddVersionKey CompanyName "${PRODUCT} (unofficial)"
VIAddVersionKey LegalCopyright "SlimeVR contributors and ${PRODUCT} contributors, MIT or Apache-2.0"
VIAddVersionKey Comments "${PRODUCT_URL} - ${DISCLAIMER}"

; ------------------------------------------------------------------ variables

Var ExistingDir         ; folder of the installation being replaced, "" for a fresh install
Var ExistingKind        ; what was found there, for the user
Var ExistingNewer       ; 1 if it is a newer SlimeVR than the one this release is based on
Var InstDirExisted      ; 1 if the install folder existed before (no cleanup of it on failure)
Var SteamDir
Var RoamingDir          ; %APPDATA% (test build: inside the test root)
Var LocalAppDir    ; %LOCALAPPDATA%
Var StartMenuDir
Var DesktopDir
Var LogFile
Var Warnings
Var SteamVRRunning
Var SlimeVRRunning
Var LabelSteamVR
Var LabelSlimeVR
Var FinishText
!ifdef TESTBUILD
    Var TestRoot
!endif

; ------------------------------------------------------------------ registry (test build: an ini file)

!ifdef TESTBUILD
    !macro RegWriteStr name value
        WriteINIStr "$TestRoot\registry.ini" "Uninstall" "${name}" `${value}`
    !macroend
    !macro RegWriteDword name value
        WriteINIStr "$TestRoot\registry.ini" "Uninstall" "${name}" `${value}`
    !macroend
    !macro RegReadStr out name
        ReadINIStr ${out} "$TestRoot\registry.ini" "Uninstall" "${name}"
    !macroend
    !macro RegDeleteKey
        DeleteINISec "$TestRoot\registry.ini" "Uninstall"
    !macroend
!else
    !macro RegWriteStr name value
        WriteRegStr HKLM "${UNINSTALL_KEY}" "${name}" `${value}`
    !macroend
    !macro RegWriteDword name value
        WriteRegDWORD HKLM "${UNINSTALL_KEY}" "${name}" `${value}`
    !macroend
    !macro RegReadStr out name
        ReadRegStr ${out} HKLM "${UNINSTALL_KEY}" "${name}"
    !macroend
    !macro RegDeleteKey
        DeleteRegKey HKLM "${UNINSTALL_KEY}"
    !macroend
!endif

; ------------------------------------------------------------------ helpers shared by installer and uninstaller

; Writes a line to the details view and the log file (UTF-16, the PowerShell steps append to it)
!macro DefineLog un
Function ${un}LogLine
    Exch $0
    Push $1
    DetailPrint "$0"
    ${If} $LogFile != ""
        ClearErrors
        FileOpen $1 "$LogFile" a
        ${IfNot} ${Errors}
            FileSeek $1 0 END
            FileWriteUTF16LE $1 "$0$\r$\n"
            FileClose $1
        ${EndIf}
    ${EndIf}
    Pop $1
    Pop $0
FunctionEnd

Function ${un}StartLog
    Exch $0
    StrCpy $LogFile $0
    Push $1
    ClearErrors
    FileOpen $1 "$LogFile" w
    ${IfNot} ${Errors}
        FileWriteUTF16LE /BOM $1 ""
        FileClose $1
    ${EndIf}
    Pop $1
    Pop $0
FunctionEnd

Function ${un}AddWarning
    Exch $0
    Push $0
    Call ${un}LogLine
    ${If} $Warnings == ""
        StrCpy $Warnings "- $0"
    ${Else}
        StrCpy $Warnings "$Warnings$\r$\n- $0"
    ${EndIf}
    Pop $0
FunctionEnd

; Which SlimeVR and SteamVR processes run (by name, for the warnings on the first page; the
; exact check by folder is stop-processes.ps1). Toolhelp snapshot through the System plugin.
Function ${un}CheckRunning
    Push $0
    Push $1
    Push $2
    Push $3
    StrCpy $SteamVRRunning 0
    StrCpy $SlimeVRRunning 0
    System::Call 'kernel32::CreateToolhelp32Snapshot(i 2, i 0) p .r0'
    ${If} $0 <> -1
    ${AndIf} $0 <> 0
        ; PROCESSENTRY32W
        System::Call '*(&l4, i 0, i 0, p 0, i 0, i 0, i 0, i 0, i 0, &w260 "") p .r1'
        System::Call 'kernel32::Process32FirstW(p r0, p r1) i .r2'
        ${DoWhile} $2 <> 0
            System::Call '*$1(i, i, i, p, i, i, i, i, i, &w260 .r3)'
            ${If} $3 == "vrserver.exe"
            ${OrIf} $3 == "vrmonitor.exe"
            ${OrIf} $3 == "vrcompositor.exe"
            ${OrIf} $3 == "vrdashboard.exe"
            ${OrIf} $3 == "vrwebhelper.exe"
                StrCpy $SteamVRRunning 1
            ${ElseIf} $3 == "slimevr.exe"
            ${OrIf} $3 == "slimevr-ui.exe"
            ${OrIf} $3 == "SlimeVR-Feeder-App.exe"
            ${OrIf} $3 == "SlimeVR-Bindings-Provider.exe"
                StrCpy $SlimeVRRunning 1
            ${EndIf}
            System::Call 'kernel32::Process32NextW(p r0, p r1) i .r2'
        ${Loop}
        System::Free $1
        System::Call 'kernel32::CloseHandle(p r0)'
    ${EndIf}
    Pop $3
    Pop $2
    Pop $1
    Pop $0
FunctionEnd

; Labels and Next button of the first page, every 2 seconds
Function ${un}UpdateRunningLabels
    Call ${un}CheckRunning
    ${If} $SteamVRRunning == 1
        ${NSD_SetText} $LabelSteamVR "SteamVR is running. Close SteamVR to continue."
    ${Else}
        ${NSD_SetText} $LabelSteamVR ""
    ${EndIf}
    ${If} $SlimeVRRunning == 1
        ${NSD_SetText} $LabelSlimeVR "SlimeVR is running. It will be closed when you continue."
    ${Else}
        ${NSD_SetText} $LabelSlimeVR ""
    ${EndIf}
    GetDlgItem $0 $HWNDPARENT 1
    ${If} $SteamVRRunning == 1
        EnableWindow $0 0
    ${Else}
        EnableWindow $0 1
    ${EndIf}
FunctionEnd

; Runs a PowerShell script from $PLUGINSDIR (64-bit PowerShell, as the official installer).
; Push the arguments; returns the exit code (or "error") on the stack.
Function ${un}RunPowerShell
    Exch $0
    ${DisableX64FSRedirection}
    nsExec::ExecToLog '"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass $0'
    ${EnableX64FSRedirection}
    Exch
    Pop $0
FunctionEnd

; Closes everything that runs from $INSTDIR. Returns 0 when nothing is left running.
Function ${un}StopProcesses
    Push $0
    Push $1
    System::Call 'kernel32::GetCurrentProcessId() i .r1'
    Push '-File "$PLUGINSDIR\stop-processes.ps1" -Dir "$INSTDIR" -ExcludePid $1 -LogFile "$LogFile"'
    Call ${un}RunPowerShell
    Pop $0
    Pop $1
    Exch $0
FunctionEnd

; Unregisters and deletes the SlimeVR Feeder App of installations from before SlimeVR v20, as
; the official installer does
Function ${un}RemoveFeederApp
    ${If} ${FileExists} "$INSTDIR\Feeder-App\SlimeVR-Feeder-App.exe"
        Push "Unregistering the SlimeVR Feeder App (not used since SlimeVR v20)..."
        Call ${un}LogLine
        nsExec::ExecToLog '"$INSTDIR\Feeder-App\SlimeVR-Feeder-App.exe" --uninstall'
        Pop $0
        Push "Feeder App unregistration returned $0"
        Call ${un}LogLine
    ${EndIf}
    RMDir /r "$INSTDIR\Feeder-App"
FunctionEnd

; Deletes the files and folders listed in $INSTDIR\magnet-slime-files.txt ("F path" / "D path",
; folders deepest first). Lines that could point outside the folder are ignored: the folder is
; writable by all users.
Function ${un}DeleteListedFiles
    Push $0
    Push $1
    Push $2
    Push $3
    ${If} ${FileExists} "$INSTDIR\${FILE_LIST}"
        ClearErrors
        FileOpen $0 "$INSTDIR\${FILE_LIST}" r
        ${IfNot} ${Errors}
            ${Do}
                ClearErrors
                FileRead $0 $1
                ${If} ${Errors}
                    ${ExitDo}
                ${EndIf}
                ${TrimNewLines} "$1" $1
                StrCpy $2 $1 2
                StrCpy $3 $1 "" 2
                ${If} $3 == ""
                    ${Continue}
                ${EndIf}
                ${WordFind} "$3" ".." "E+1" $R9
                ${IfNot} ${Errors}
                    ${Continue}
                ${EndIf}
                ${WordFind} "$3" ":" "E+1" $R9
                ${IfNot} ${Errors}
                    ${Continue}
                ${EndIf}
                StrCpy $R9 $3 1
                ${If} $R9 == "\"
                ${OrIf} $R9 == "/"
                    ${Continue}
                ${EndIf}
                ${If} $2 == "F "
                    Delete "$INSTDIR\$3"
                ${ElseIf} $2 == "D "
                    RMDir "$INSTDIR\$3"
                ${EndIf}
            ${Loop}
            FileClose $0
        ${EndIf}
        Delete "$INSTDIR\${FILE_LIST}"
    ${EndIf}
    Pop $3
    Pop $2
    Pop $1
    Pop $0
FunctionEnd

; 1 if a folder is safe to clean: not a drive root or a system or profile folder
Function ${un}IsSafeDir
    Exch $0
    Push $1
    StrLen $1 $0
    ${If} $1 < 4
    ${OrIf} $0 == "$WINDIR"
    ${OrIf} $0 == "$SYSDIR"
    ${OrIf} $0 == "$PROGRAMFILES"
    ${OrIf} $0 == "$PROGRAMFILES64"
    ${OrIf} $0 == "$COMMONFILES"
    ${OrIf} $0 == "$COMMONFILES64"
    ${OrIf} $0 == "$PROFILE"
    ${OrIf} $0 == "$DESKTOP"
    ${OrIf} $0 == "$DOCUMENTS"
    ${OrIf} $0 == "$APPDATA"
    ${OrIf} $0 == "$LOCALAPPDATA"
    ${OrIf} $0 == "$TEMP"
        StrCpy $0 0
    ${Else}
        StrCpy $0 1
    ${EndIf}
    Pop $1
    Exch $0
FunctionEnd

; Shortcuts of this fork and of the official installer (all point at the same SlimeVR.exe)
Function ${un}RemoveShortcuts
    Delete "$StartMenuDir\${STARTMENU_FOLDER}\${SHORTCUT_NAME}.lnk"
    Delete "$StartMenuDir\${STARTMENU_FOLDER}\Uninstall ${SHORTCUT_NAME}.lnk"
    Delete "$StartMenuDir\${STARTMENU_FOLDER}\SlimeVR Server.lnk"
    Delete "$StartMenuDir\${STARTMENU_FOLDER}\Uninstall SlimeVR Server.lnk"
    RMDir "$StartMenuDir\${STARTMENU_FOLDER}"
    Delete "$StartMenuDir\SlimeVR Server.lnk"
    Delete "$StartMenuDir\Uninstall SlimeVR Server.lnk"
    Delete "$DesktopDir\SlimeVR Server.lnk"
    Delete "$DesktopDir\${SHORTCUT_NAME}.lnk"
FunctionEnd

; Folders of the user and of Steam (test build: inside the test root)
Function ${un}InitPaths
!ifdef TESTBUILD
    ${GetParameters} $0
    ClearErrors
    ${GetOptions} "$0" "/TESTROOT=" $TestRoot
    ${If} ${Errors}
    ${OrIf} $TestRoot == ""
        MessageBox MB_ICONSTOP "Test build: /TESTROOT=<folder> is required." /SD IDOK
        SetErrorLevel 10
        Quit
    ${EndIf}
    StrCpy $RoamingDir "$TestRoot\AppData\Roaming"
    StrCpy $LocalAppDir "$TestRoot\AppData\Local"
    StrCpy $StartMenuDir "$TestRoot\StartMenu"
    StrCpy $DesktopDir "$TestRoot\Desktop"
    ReadINIStr $SteamDir "$TestRoot\registry.ini" "Steam" "InstallPath"
!else
    StrCpy $RoamingDir "$APPDATA"
    StrCpy $LocalAppDir "$LOCALAPPDATA"
    StrCpy $StartMenuDir "$SMPROGRAMS"
    StrCpy $DesktopDir "$DESKTOP"
    ${If} ${RunningX64}
        ReadRegStr $SteamDir HKLM "SOFTWARE\WOW6432Node\Valve\Steam" "InstallPath"
    ${Else}
        ReadRegStr $SteamDir HKLM "SOFTWARE\Valve\Steam" "InstallPath"
    ${EndIf}
!endif
    ${If} $SteamDir != ""
    ${AndIfNot} ${FileExists} "$SteamDir\*.*"
        StrCpy $SteamDir ""
    ${EndIf}
FunctionEnd

; Test build: refuse an install folder outside the test root
Function ${un}CheckTestDir
!ifdef TESTBUILD
    StrLen $0 "$TestRoot\"
    StrCpy $1 "$INSTDIR" $0
    ${If} $1 != "$TestRoot\"
        MessageBox MB_ICONSTOP "Test build: the install folder must be inside $TestRoot" /SD IDOK
        SetErrorLevel 11
        Quit
    ${EndIf}
!endif
FunctionEnd
!macroend

!insertmacro DefineLog ""
!insertmacro DefineLog "un."

!define Log "!insertmacro LogMacro"
!macro LogMacro text
    Push `${text}`
    !ifdef __UNINSTALL__
        Call un.LogLine
    !else
        Call LogLine
    !endif
!macroend
!define Warn "!insertmacro WarnMacro"
!macro WarnMacro text
    Push `${text}`
    !ifdef __UNINSTALL__
        Call un.AddWarning
    !else
        Call AddWarning
    !endif
!macroend

; ------------------------------------------------------------------ pages

!define MUI_ABORTWARNING
!define MUI_UNABORTWARNING

Page Custom StartPage StartPageLeave

!define MUI_LICENSEPAGE_TEXT_TOP "${PRODUCT} is open source software. Licenses and included components:"
!define MUI_LICENSEPAGE_TEXT_BOTTOM "These licenses do not need to be accepted to use the software. Click Next to continue."
!define MUI_LICENSEPAGE_BUTTON "$(^NextBtn)"
!insertmacro MUI_PAGE_LICENSE "${PAYLOAD_DIR}\license.txt"

!define MUI_COMPONENTSPAGE_SMALLDESC
!insertmacro MUI_PAGE_COMPONENTS

!define MUI_PAGE_CUSTOMFUNCTION_PRE DirectoryPre
!insertmacro MUI_PAGE_DIRECTORY

!insertmacro MUI_PAGE_INSTFILES

!define MUI_PAGE_CUSTOMFUNCTION_PRE FinishPre
!define MUI_PAGE_CUSTOMFUNCTION_SHOW FinishShow
!define MUI_FINISHPAGE_TITLE "${PRODUCT} ${VERSION} is installed"
!define MUI_FINISHPAGE_TEXT "$FinishText"
!define MUI_FINISHPAGE_TEXT_LARGE
!define MUI_FINISHPAGE_RUN
!define MUI_FINISHPAGE_RUN_TEXT "Start SlimeVR Server (magnet-slime)"
!define MUI_FINISHPAGE_RUN_FUNCTION LaunchApp
!define MUI_FINISHPAGE_SHOWREADME
!define MUI_FINISHPAGE_SHOWREADME_TEXT "Open the SlimeVR quick setup guide"
!define MUI_FINISHPAGE_SHOWREADME_FUNCTION OpenQuickSetup
!define MUI_FINISHPAGE_LINK "${PRODUCT} on GitHub: magnetometer setup and help"
!define MUI_FINISHPAGE_LINK_LOCATION "${PRODUCT_URL}#using-it"
!define MUI_FINISHPAGE_NOREBOOTSUPPORT
!insertmacro MUI_PAGE_FINISH

UninstPage Custom un.StartPage un.StartPageLeave
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"

; ------------------------------------------------------------------ detection and first page

; 1 if the folder holds a SlimeVR installation of any age (or of this fork)
Function IsSlimeVRDir
    Exch $0
    ${If} ${FileExists} "$0\${FILE_LIST}"
    ${OrIf} ${FileExists} "$0\SlimeVR.exe"
    ${OrIf} ${FileExists} "$0\slimevr.jar"
    ${OrIf} ${FileExists} "$0\slimevr-ui.exe"
    ${OrIf} ${FileExists} "$0\run.bat"
        StrCpy $0 1
    ${Else}
        StrCpy $0 0
    ${EndIf}
    Exch $0
FunctionEnd

; Finds an installation to replace: the official installer's registry key (InstallLocation, or
; InstallPath as written by its first version), else the default folder.
Function DetectExisting
    StrCpy $ExistingDir ""
    StrCpy $ExistingKind ""
    StrCpy $ExistingNewer 0
    !insertmacro RegReadStr $0 "InstallLocation"
    ${If} $0 == ""
        !insertmacro RegReadStr $0 "InstallPath"
        ; "C:\...", quoted
        StrCpy $1 $0 1
        ${If} $1 == '"'
            StrCpy $0 $0 "" 1
            StrCpy $0 $0 -1
        ${EndIf}
    ${EndIf}
    ${If} $0 != ""
    ${AndIf} ${FileExists} "$0\*.*"
        StrCpy $INSTDIR $0
    ${EndIf}
    Call ClassifyInstDir
FunctionEnd

; Whether $INSTDIR holds a SlimeVR installation, and which. Run again for the folder chosen on the
; folder page.
Function ClassifyInstDir
    StrCpy $ExistingDir ""
    StrCpy $ExistingKind ""
    StrCpy $ExistingNewer 0
    Push $INSTDIR
    Call IsSlimeVRDir
    Pop $0
    ${If} $0 != 1
        Return
    ${EndIf}
    StrCpy $ExistingDir $INSTDIR

    !insertmacro RegReadStr $1 "MagnetSlimeVersion"
    ${If} ${FileExists} "$INSTDIR\${FILE_LIST}"
        StrCpy $ExistingKind "${PRODUCT} $1"
    ${ElseIf} ${FileExists} "$INSTDIR\resources\app.asar"
        StrCpy $ExistingKind "SlimeVR (Electron app)"
    ${ElseIf} ${FileExists} "$INSTDIR\SlimeVR.exe"
        StrCpy $ExistingKind "SlimeVR (Tauri app)"
    ${Else}
        StrCpy $ExistingKind "SlimeVR (Java version started with run.bat)"
    ${EndIf}

    ; A newer upstream release (by the numeric file version of SlimeVR.exe)
    ${If} ${FileExists} "$INSTDIR\resources\app.asar"
        ClearErrors
        ${GetFileVersion} "$INSTDIR\SlimeVR.exe" $2
        ${IfNot} ${Errors}
            ${VersionCompare} "$2" "${BASE_MAJOR}.${BASE_MINOR}.${BASE_PATCH}.0" $3
            ${If} $3 == 1
                StrCpy $ExistingNewer 1
                StrCpy $ExistingKind "$ExistingKind, version $2"
            ${EndIf}
        ${EndIf}
    ${EndIf}
FunctionEnd

Function StartPage
    !insertmacro MUI_HEADER_TEXT "Welcome" "${PRODUCT} ${VERSION}: SlimeVR Server with magnetometer drift correction"
    nsDialogs::Create 1018
    Pop $0
    ${If} $0 == error
        Abort
    ${EndIf}

    ${NSD_CreateLabel} 0 0 100% 30u "This installs ${PRODUCT} ${VERSION}, ${DISCLAIMER}"
    Pop $0
    ${NSD_CreateLink} 0 30u 100% 10u "${PRODUCT_URL}"
    Pop $0
    ${NSD_OnClick} $0 OpenProductUrl

    ${If} $ExistingDir != ""
        StrCpy $1 "Found $ExistingKind in $\"$ExistingDir$\". It will be replaced by ${PRODUCT}. Your settings and tracker configuration (%APPDATA%\${DATA_DIR}) are kept."
        ${If} $ExistingNewer == 1
            StrCpy $1 "$1 That SlimeVR is newer than the version ${PRODUCT} is based on (${BASE_MAJOR}.${BASE_MINOR}.${BASE_PATCH}): its settings are backed up first."
        ${EndIf}
    ${Else}
        StrCpy $1 "No SlimeVR installation was found. Click Next to install."
    ${EndIf}
    ${NSD_CreateLabel} 0 46u 100% 40u "$1"
    Pop $0

    ${If} $SteamDir == ""
        ${NSD_CreateLabel} 0 88u 100% 20u "Steam was not found: the SteamVR driver will not be installed. Install Steam and SteamVR, start SteamVR once, then run this installer again."
        Pop $0
    ${EndIf}

    ${NSD_CreateLabel} 0 112u 100% 10u ""
    Pop $LabelSteamVR
    ${NSD_CreateLabel} 0 124u 100% 10u ""
    Pop $LabelSlimeVR
    Call UpdateRunningLabels
    GetFunctionAddress $0 UpdateRunningLabels
    nsDialogs::CreateTimer $0 2000
    nsDialogs::Show
FunctionEnd

Function StartPageLeave
    GetFunctionAddress $0 UpdateRunningLabels
    nsDialogs::KillTimer $0
    Call CheckRunning
    ${If} $SteamVRRunning == 1
        MessageBox MB_ICONEXCLAMATION "SteamVR is running. Close SteamVR to continue."
        GetFunctionAddress $0 UpdateRunningLabels
        nsDialogs::CreateTimer $0 2000
        Abort
    ${EndIf}
    ${If} $SlimeVRRunning == 1
        MessageBox MB_OKCANCEL|MB_ICONQUESTION "SlimeVR is running. Setup will close it before installing.$\r$\n$\r$\nContinue?" IDOK +4
        GetFunctionAddress $0 UpdateRunningLabels
        nsDialogs::CreateTimer $0 2000
        Abort
    ${EndIf}
FunctionEnd

Function OpenProductUrl
    Pop $0
    ExecShell "open" "${PRODUCT_URL}"
FunctionEnd

Function DirectoryPre
    ; An existing installation is replaced where it is
    ${If} $ExistingDir != ""
        Abort
    ${EndIf}
FunctionEnd

Function FinishPre
    ${If} $Warnings == ""
        StrCpy $FinishText "${PRODUCT} ${VERSION} was installed in $\"$INSTDIR$\".$\r$\n$\r$\nIt is ${DISCLAIMER}"
    ${Else}
        StrCpy $FinishText "${PRODUCT} ${VERSION} was installed in $\"$INSTDIR$\", with these problems:$\r$\n$Warnings$\r$\n$\r$\nDetails: $INSTDIR\install.log"
    ${EndIf}
FunctionEnd

Function FinishShow
    ; The quick setup guide is for new users
    ${If} $ExistingDir != ""
        ${NSD_Uncheck} $mui.FinishPage.ShowReadme
    ${EndIf}
FunctionEnd

Function LaunchApp
    ; Through Explorer, so SlimeVR runs as the user and not elevated (as the official installer)
!ifdef TESTBUILD
    ${Log} "TEST: would start $INSTDIR\SlimeVR.exe"
!else
    Exec '"$WINDIR\explorer.exe" "$INSTDIR\SlimeVR.exe"'
!endif
FunctionEnd

Function OpenQuickSetup
    ExecShell "open" "${QUICK_SETUP_URL}"
FunctionEnd

Function .onInstFailed
    ${Log} "Installation failed."
    CopyFiles /SILENT "$LogFile" "$TEMP\magnet-slime-install.log"
    ; Remove a half-written fresh installation (the official installer does the same)
    ${If} $InstDirExisted == 0
        RMDir /r "$INSTDIR"
    ${EndIf}
FunctionEnd

; ------------------------------------------------------------------ install sections

Section "-prepare" SEC_PREPARE
    ; The folder page may have changed the folder: a SlimeVR there is replaced as well, and only a
    ; folder this installer creates is deleted again if the installation fails
    ${If} $ExistingDir == ""
        Call ClassifyInstDir
    ${EndIf}
    ${If} ${FileExists} "$INSTDIR\*.*"
        StrCpy $InstDirExisted 1
    ${Else}
        StrCpy $InstDirExisted 0
    ${EndIf}

    ${GetTime} "" "L" $0 $1 $2 $3 $4 $5 $6
    ${Log} "${PRODUCT} ${VERSION} setup, $2-$1-$0 $4:$5:$6"
    ${Log} "Install folder: $INSTDIR"
    ${If} $ExistingDir != ""
        ${Log} "Replacing: $ExistingKind"
    ${EndIf}
!ifdef TESTBUILD
    ${Log} "TEST BUILD, test root $TestRoot"
!endif
    ${If} $SteamDir == ""
        ${Warn} "SteamVR driver not installed: Steam was not found. Install Steam and SteamVR, start SteamVR once, then run this installer again."
    ${EndIf}

    ${If} ${FileExists} "$INSTDIR\*.*"
        ${Log} "Closing SlimeVR..."
        Call StopProcesses
        Pop $0
        ${If} $0 != 0
            Abort "Could not close SlimeVR (see above). Close it and run the installer again."
        ${EndIf}
    ${EndIf}

    ; Shortcuts of an earlier installation, also the official installer's (they point at the same
    ; program): replaced by the ones selected on the components page
    Call RemoveShortcuts

    ${If} $ExistingDir == ""
        Return
    ${EndIf}
    Push $INSTDIR
    Call IsSafeDir
    Pop $0
    ${If} $0 != 1
        Abort "Refusing to clean $INSTDIR: not a program folder."
    ${EndIf}

    ; Settings written by a newer SlimeVR: keep a copy before an older server touches them
    ${If} $ExistingNewer == 1
    ${AndIf} ${FileExists} "$RoamingDir\${DATA_DIR}\*.*"
        ${GetTime} "" "L" $0 $1 $2 $3 $4 $5 $6
        StrCpy $7 "$RoamingDir\${DATA_DIR}-backup-$2$1$0-$4$5$6"
        ${Log} "Backing up the settings of the newer SlimeVR to $7"
        nsExec::ExecToLog '"$SYSDIR\robocopy.exe" "$RoamingDir\${DATA_DIR}" "$7" /E /XD electron logs /R:1 /W:1 /NP'
        Pop $0
        ${If} $0 >= 8
            Abort "Could not back up $RoamingDir\${DATA_DIR} (robocopy $0)."
        ${EndIf}
    ${EndIf}

    ; Settings of SlimeVR versions that kept vrconfig.yml in the program folder: the server
    ; imports %APPDATA%\dev.slimevr.SlimeVR\vrconfig.yml when it has no newer settings
    ${If} ${FileExists} "$INSTDIR\vrconfig.yml"
    ${AndIfNot} ${FileExists} "$RoamingDir\${DATA_DIR}\vrconfig.yml"
        ${Log} "Copying the old settings file vrconfig.yml to $RoamingDir\${DATA_DIR}"
        CreateDirectory "$RoamingDir\${DATA_DIR}"
        CopyFiles /SILENT "$INSTDIR\vrconfig.yml" "$RoamingDir\${DATA_DIR}\vrconfig.yml"
    ${EndIf}

    ${Log} "Removing the files of the earlier installation..."
    Call RemoveFeederApp
    ; Driver registered from the program folder by very old installations
    ${If} ${FileExists} "$INSTDIR\driver\*.*"
        Push '-File "$PLUGINSDIR\steamcleanexternaldrivers.ps1" -OpenVrConfigPath "$LocalAppDir\openvr\openvrpaths.vrpath" -LogFile "$LogFile"'
        Call RunPowerShell
        Pop $0
    ${EndIf}
    ; Files of an earlier magnet-slime
    Call DeleteListedFiles
    ; Files of the official releases of every age: Java server, Tauri and Electron apps, the
    ; Java runtime. Kept: vrconfig.yml, logs, Recordings and anything else not SlimeVR's.
    RMDir /r "$INSTDIR\jre"
    RMDir /r "$INSTDIR\resources"
    RMDir /r "$INSTDIR\locales"
    RMDir /r "$INSTDIR\swiftshader"
    RMDir /r "$INSTDIR\driver"
    RMDir /r "$INSTDIR\licenses"
    Delete "$INSTDIR\SlimeVR.exe"
    Delete "$INSTDIR\slimevr-ui.exe"
    Delete "$INSTDIR\slimevr.jar"
    Delete "$INSTDIR\SlimeVR-Bindings-Provider.exe"
    Delete "$INSTDIR\*.dll"
    Delete "$INSTDIR\*.pak"
    Delete "$INSTDIR\*.bin"
    Delete "$INSTDIR\*.dat"
    Delete "$INSTDIR\LICENSE*"
    Delete "$INSTDIR\ThirdPartyNotices.txt"
    Delete "$INSTDIR\vk_swiftshader_icd.json"
    Delete "$INSTDIR\version"
    Delete "$INSTDIR\firewall.bat"
    Delete "$INSTDIR\firewall_uninstall.bat"
    Delete "$INSTDIR\steamvr.ps1"
    Delete "$INSTDIR\steamcleanexternaldrivers.ps1"
    Delete "$INSTDIR\steamcleanexternaldrivers.lnk"
    Delete "$INSTDIR\run.bat"
    Delete "$INSTDIR\run.ico"
    Delete "$INSTDIR\*.lck"
    Delete "$INSTDIR\install.log"
    Delete "$INSTDIR\uninstall.exe"
    ${If} ${FileExists} "$INSTDIR\SlimeVR.exe"
    ${OrIf} ${FileExists} "$INSTDIR\slimevr.jar"
    ${OrIf} ${FileExists} "$INSTDIR\jre\bin\*.*"
    ${OrIf} ${FileExists} "$INSTDIR\resources\app.asar"
        Abort "Could not remove the earlier installation's files (still in use?). Restart Windows and run the installer again."
    ${EndIf}

    ; Caches of the old user interfaces, as the official installer does on updates (settings stay)
    RMDir /r "$LocalAppDir\${DATA_DIR}"
    RMDir /r "$RoamingDir\${DATA_DIR}\electron"
SectionEnd

Section "${PRODUCT} (SlimeVR Server) with Java 25" SEC_APP
    SectionIn RO
    ${Log} "Installing ${PRODUCT} ${VERSION}..."
    SetOutPath "$INSTDIR"
    File /r "${APP_DIR}\*"
    File "${PAYLOAD_DIR}\${FILE_LIST}"
    File "${PAYLOAD_DIR}\scripts\steamvr.ps1"
    WriteUninstaller "$INSTDIR\uninstall.exe"
    ${IfNot} ${FileExists} "$INSTDIR\SlimeVR.exe"
    ${OrIfNot} ${FileExists} "$INSTDIR\jre\bin\java.exe"
        Abort "The program files could not be written."
    ${EndIf}
SectionEnd

Section "SteamVR driver" SEC_DRIVER
    ${If} $SteamDir == ""
        ${Warn} "SteamVR driver not installed: Steam was not found. Install Steam and SteamVR, start SteamVR once, then run this installer again."
        Return
    ${EndIf}
    ${Log} "Installing the SteamVR driver..."
    SetOutPath "$PLUGINSDIR\driver"
    File /r "${PAYLOAD_DIR}\driver\*"
    SetOutPath "$INSTDIR"

    ; Remove SlimeVR drivers registered from other folders (very old installations)
    Push '-File "$PLUGINSDIR\steamcleanexternaldrivers.ps1" -OpenVrConfigPath "$LocalAppDir\openvr\openvrpaths.vrpath" -LogFile "$LogFile"'
    Call RunPowerShell
    Pop $0

    StrCpy $1 ""  ; SteamVR folder chosen by the user
    ${Do}
        ${If} $1 == ""
            Push '-File "$PLUGINSDIR\steamvr.ps1" -SteamPath "$SteamDir" -DriverPath "$PLUGINSDIR\driver\slimevr" -LogFile "$LogFile"'
        ${Else}
            Push '-File "$PLUGINSDIR\steamvr.ps1" -SteamPath "$SteamDir" -SteamVRPath "$1" -DriverPath "$PLUGINSDIR\driver\slimevr" -LogFile "$LogFile"'
        ${EndIf}
        Call RunPowerShell
        Pop $0
        ${If} $0 == 0
            ${ExitDo}
        ${ElseIf} $0 == 2
            ${If} ${Silent}
                ${Warn} "SteamVR driver not installed: SteamVR was not found in the Steam libraries. Install SteamVR, start it once, then run this installer again."
                ${ExitDo}
            ${EndIf}
            MessageBox MB_YESNO|MB_ICONQUESTION "SteamVR was not found in your Steam libraries.$\r$\n$\r$\nSelect the SteamVR folder yourself? Choose No to install without the SteamVR driver." IDYES pick_folder
            ${Warn} "SteamVR driver not installed: SteamVR was not found. Install SteamVR, start it once, then run this installer again."
            ${ExitDo}
            pick_folder:
            nsDialogs::SelectFolderDialog "Select the SteamVR folder (it contains the bin and drivers folders)" "$SteamDir\steamapps\common"
            Pop $1
            ${If} $1 == "error"
                StrCpy $1 ""
                ${Warn} "SteamVR driver not installed: no SteamVR folder was selected."
                ${ExitDo}
            ${EndIf}
        ${Else}
            ${If} ${Silent}
                ${Warn} "SteamVR driver not installed: it could not be copied into SteamVR (see above)."
                ${ExitDo}
            ${EndIf}
            MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "The SteamVR driver could not be copied into SteamVR. Make sure SteamVR is closed.$\r$\n$\r$\nRetry, or Cancel to continue without updating the driver." IDRETRY +3
            ${Warn} "SteamVR driver not updated: it could not be copied into SteamVR (SteamVR running?). Close SteamVR and run this installer again."
            ${ExitDo}
        ${EndIf}
    ${Loop}
SectionEnd

Section "Visual C++ Redistributable (for the SteamVR driver)" SEC_VCREDIST
    ${Log} "Installing the Microsoft Visual C++ Redistributable..."
!ifdef TESTBUILD
    ${Log} "TEST: would run vc_redist.x64.exe /install /quiet /norestart"
!else
    SetOutPath "$PLUGINSDIR"
    File "${PAYLOAD_DIR}\vc_redist.x64.exe"
    ${If} ${Silent}
        nsExec::ExecToLog '"$PLUGINSDIR\vc_redist.x64.exe" /install /quiet /norestart'
    ${Else}
        nsExec::ExecToLog '"$PLUGINSDIR\vc_redist.x64.exe" /install /passive /norestart'
    ${EndIf}
    Pop $0
    ${If} $0 == 0
        ${Log} "Visual C++ Redistributable installed."
    ${ElseIf} $0 == 1638
        ${Log} "Visual C++ Redistributable: the same or a newer version is already installed."
    ${ElseIf} $0 == 3010
    ${OrIf} $0 == 1641
        ${Log} "Visual C++ Redistributable installed, Windows needs a restart."
        SetRebootFlag true
    ${Else}
        ${Warn} "Visual C++ Redistributable not installed (code $0). The SteamVR driver needs it: install it from https://aka.ms/vc14/vc_redist.x64.exe"
    ${EndIf}
    SetOutPath "$INSTDIR"
!endif
SectionEnd

!macro UsbDriver name folder inf
    ${Log} "Installing the ${name} USB driver..."
!ifdef TESTBUILD
    ${Log} "TEST: would run pnputil -i -a ${folder}\${inf}"
!else
    SetOutPath "$PLUGINSDIR\usb\${folder}"
    File /r "${PAYLOAD_DIR}\usb\${folder}\*"
    ${DisableX64FSRedirection}
    nsExec::ExecToLog '"$SYSDIR\PnPutil.exe" -i -a "$PLUGINSDIR\usb\${folder}\${inf}"'
    ${EnableX64FSRedirection}
    Pop $0
    ${If} $0 == 0
        ${Log} "${name} driver installed."
    ${ElseIf} $0 == 259
        ${Log} "${name} driver: no device needs it or a newer driver is installed."
    ${ElseIf} $0 == 3010
        ${Log} "${name} driver installed, Windows needs a restart."
        SetRebootFlag true
    ${Else}
        ${Warn} "${name} USB driver not installed (pnputil code $0)."
    ${EndIf}
    SetOutPath "$INSTDIR"
!endif
!macroend

SectionGroup /e "USB drivers (for flashing and serial console)" SEC_USB
    Section "CP210x driver" SEC_CP210X
        !insertmacro UsbDriver "CP210x" "CP201x" "silabser.inf"
    SectionEnd
    Section "CH340 driver" SEC_CH340
        !insertmacro UsbDriver "CH340" "CH341SER" "CH341SER.INF"
    SectionEnd
    Section /o "CH9102x driver" SEC_CH9102X
        !insertmacro UsbDriver "CH9102x" "CH343SER" "CH343SER.INF"
    SectionEnd
SectionGroupEnd

Section "Start menu shortcuts" SEC_STARTMENU
    CreateDirectory "$StartMenuDir\${STARTMENU_FOLDER}"
    CreateShortcut "$StartMenuDir\${STARTMENU_FOLDER}\${SHORTCUT_NAME}.lnk" "$INSTDIR\SlimeVR.exe"
    CreateShortcut "$StartMenuDir\${STARTMENU_FOLDER}\Uninstall ${SHORTCUT_NAME}.lnk" "$INSTDIR\uninstall.exe"
SectionEnd

Section "Desktop shortcut" SEC_DESKTOP
    CreateShortcut "$DesktopDir\${SHORTCUT_NAME}.lnk" "$INSTDIR\SlimeVR.exe"
SectionEnd

Section "-firewall" SEC_FIREWALL
    ; Rules for the server's ports and the bundled Java, removed first so they are current
!ifdef TESTBUILD
    ${Log} "TEST: would run firewall_uninstall.bat and firewall.bat"
!else
    ${Log} "Updating the firewall rules..."
    nsExec::ExecToLog '"$INSTDIR\firewall_uninstall.bat"'
    Pop $0
    nsExec::ExecToLog '"$INSTDIR\firewall.bat"'
    Pop $0
    ${If} $0 != 0
        ${Warn} "The firewall rules could not be added (code $0). Run firewall.bat in $INSTDIR as administrator."
    ${EndIf}
!endif
SectionEnd

Section "-register" SEC_REGISTER
    ${Log} "Registering the installation..."
    !insertmacro RegWriteStr "InstallLocation" "$INSTDIR"
    !insertmacro RegWriteStr "DisplayName" "SlimeVR Server (magnet-slime, unofficial fork)"
    !insertmacro RegWriteStr "DisplayVersion" "${VERSION}"
    !insertmacro RegWriteStr "MagnetSlimeVersion" "${VERSION}"
    !insertmacro RegWriteStr "Publisher" "${PRODUCT} (not affiliated with SlimeVR B.V.)"
    !insertmacro RegWriteStr "UninstallString" '"$INSTDIR\uninstall.exe"'
    !insertmacro RegWriteStr "QuietUninstallString" '"$INSTDIR\uninstall.exe" /S'
    !insertmacro RegWriteStr "DisplayIcon" "$INSTDIR\SlimeVR.exe"
    !insertmacro RegWriteStr "HelpLink" "${PRODUCT_URL}"
    !insertmacro RegWriteStr "URLInfoAbout" "${PRODUCT_URL}"
    !insertmacro RegWriteStr "URLUpdateInfo" "${PRODUCT_URL}/releases"
    !insertmacro RegWriteDword "NoModify" 1
    !insertmacro RegWriteDword "NoRepair" 1
    ${GetTime} "" "L" $0 $1 $2 $3 $4 $5 $6
    !insertmacro RegWriteStr "InstallDate" "$2$1$0"
    ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
    !insertmacro RegWriteDword "EstimatedSize" $0
SectionEnd

Section "-finish" SEC_FINISH
    ; As the official installer: all users may write to the program folder
!ifdef TESTBUILD
    ${Log} "TEST: would grant BUILTIN\Users full access to $INSTDIR"
!else
    nsExec::ExecToLog '"$SYSDIR\icacls.exe" "$INSTDIR" /grant *S-1-5-32-545:(OI)(CI)F /C /Q'
    Pop $0
!endif
    ${If} $Warnings != ""
        ${Log} "Finished with problems:"
        ${Log} "$Warnings"
    ${Else}
        ${Log} "Finished."
    ${EndIf}
    CopyFiles /SILENT "$LogFile" "$INSTDIR\install.log"
SectionEnd

LangString DESC_APP ${LANG_ENGLISH} "The SlimeVR Server app with magnet-slime's magnetometer support and the Java runtime it needs. Replaces an installed SlimeVR; settings are kept."
LangString DESC_DRIVER ${LANG_ENGLISH} "Copies the SlimeVR driver into SteamVR, replacing an older one. Needs SteamVR to be installed."
LangString DESC_VCREDIST ${LANG_ENGLISH} "Microsoft Visual C++ Redistributable, needed by the SteamVR driver. Installed with the driver."
LangString DESC_USB ${LANG_ENGLISH} "Drivers for the USB serial chips of DIY trackers, used to flash firmware and for the serial console."
LangString DESC_CP210X ${LANG_ENGLISH} "CP210x USB driver: NodeMCU v2, Wemos D1 Mini."
LangString DESC_CH340 ${LANG_ENGLISH} "CH340 USB driver: NodeMCU v3, SlimeVR boards, Wemos D1 Mini."
LangString DESC_CH9102X ${LANG_ENGLISH} "CH9102x USB driver: NodeMCU v2.1."
LangString DESC_STARTMENU ${LANG_ENGLISH} "Start menu folder 'SlimeVR Server' with the app and its uninstaller."
LangString DESC_DESKTOP ${LANG_ENGLISH} "Desktop shortcut to the app."

!insertmacro MUI_FUNCTION_DESCRIPTION_BEGIN
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_APP} $(DESC_APP)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_DRIVER} $(DESC_DRIVER)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_VCREDIST} $(DESC_VCREDIST)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_USB} $(DESC_USB)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_CP210X} $(DESC_CP210X)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_CH340} $(DESC_CH340)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_CH9102X} $(DESC_CH9102X)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_STARTMENU} $(DESC_STARTMENU)
    !insertmacro MUI_DESCRIPTION_TEXT ${SEC_DESKTOP} $(DESC_DESKTOP)
!insertmacro MUI_FUNCTION_DESCRIPTION_END

; ------------------------------------------------------------------ init (after the sections it selects)

Function .onInit
    InitPluginsDir
    StrCpy $InstDirExisted 1
    System::Call 'kernel32::CreateMutex(p 0, i 0, t "magnet-slime-installer") p .r0 ?e'
    Pop $1
    ${If} $1 = 183
        MessageBox MB_ICONSTOP "The ${PRODUCT} installer is already running." /SD IDOK
        SetErrorLevel 12
        Quit
    ${EndIf}
    ${IfNot} ${RunningX64}
    ${OrIfNot} ${AtLeastWin10}
        MessageBox MB_ICONSTOP "${PRODUCT} needs 64-bit Windows 10 or newer." /SD IDOK
        SetErrorLevel 13
        Quit
    ${EndIf}

    Call InitPaths
    SetOutPath "$PLUGINSDIR"
    File "${PAYLOAD_DIR}\scripts\stop-processes.ps1"
    File "${PAYLOAD_DIR}\scripts\steamvr.ps1"
    File "${PAYLOAD_DIR}\scripts\steamcleanexternaldrivers.ps1"
    Push "$PLUGINSDIR\install.log"
    Call StartLog

    Call DetectExisting
    Call CheckTestDir

    ; Defaults of the components; /NOSTEAMVRDRIVER /NOUSBDRIVERS /NOSHORTCUTS turn them off
    ${GetParameters} $0
    ${If} $SteamDir == ""
        !insertmacro UnselectSection ${SEC_DRIVER}
        !insertmacro SetSectionFlag ${SEC_DRIVER} ${SF_RO}
        SectionSetText ${SEC_DRIVER} "SteamVR driver (Steam not found)"
    ${Else}
        ClearErrors
        ${GetOptions} "$0" "/NOSTEAMVRDRIVER" $1
        ${IfNot} ${Errors}
            !insertmacro UnselectSection ${SEC_DRIVER}
        ${EndIf}
    ${EndIf}
    Call SyncVcRedist
    ClearErrors
    ${GetOptions} "$0" "/NOUSBDRIVERS" $1
    ${If} $ExistingDir != ""
    ${OrIfNot} ${Errors}
        ; Already installed by the earlier installation (the official installer does the same)
        !insertmacro UnselectSection ${SEC_CP210X}
        !insertmacro UnselectSection ${SEC_CH340}
        !insertmacro UnselectSection ${SEC_CH9102X}
    ${EndIf}
    ClearErrors
    ${GetOptions} "$0" "/NOSHORTCUTS" $1
    ${IfNot} ${Errors}
        !insertmacro UnselectSection ${SEC_STARTMENU}
        !insertmacro UnselectSection ${SEC_DESKTOP}
    ${EndIf}

    ${If} ${Silent}
        Call CheckRunning
        ${If} $SteamVRRunning == 1
        ${AndIf} ${SectionIsSelected} ${SEC_DRIVER}
            ${Log} "SteamVR is running: close it and run the installer again (or pass /NOSTEAMVRDRIVER)."
            SetErrorLevel 14
            Quit
        ${EndIf}
    ${EndIf}
FunctionEnd

; The Visual C++ Redistributable is installed for the SteamVR driver, as by the official installer
Function SyncVcRedist
    ${If} ${SectionIsSelected} ${SEC_DRIVER}
        !insertmacro SelectSection ${SEC_VCREDIST}
    ${Else}
        !insertmacro UnselectSection ${SEC_VCREDIST}
    ${EndIf}
    !insertmacro SetSectionFlag ${SEC_VCREDIST} ${SF_RO}
FunctionEnd

Function .onSelChange
    Call SyncVcRedist
FunctionEnd


; ------------------------------------------------------------------ uninstaller

Function un.onInit
    InitPluginsDir
    Call un.InitPaths
    Call un.CheckTestDir
    SetOutPath "$PLUGINSDIR"
    File "${PAYLOAD_DIR}\scripts\stop-processes.ps1"
    Push "$PLUGINSDIR\uninstall.log"
    Call un.StartLog
    ${If} ${Silent}
        Call un.CheckRunning
        ${If} $SteamVRRunning == 1
            ${Log} "SteamVR is running: close it and run the uninstaller again."
            SetErrorLevel 14
            Quit
        ${EndIf}
    ${EndIf}
FunctionEnd

Function un.onUninstFailed
    ${Log} "Uninstall failed."
!ifdef TESTBUILD
    CopyFiles /SILENT "$LogFile" "$TestRoot\uninstall.log"
!else
    CopyFiles /SILENT "$LogFile" "$TEMP\magnet-slime-uninstall.log"
!endif
FunctionEnd

Function un.StartPage
    !insertmacro MUI_HEADER_TEXT "Uninstall ${PRODUCT}" "Remove SlimeVR Server (magnet-slime) from this computer"
    nsDialogs::Create 1018
    Pop $0
    ${If} $0 == error
        Abort
    ${EndIf}
    ${NSD_CreateLabel} 0 0 100% 40u "This removes ${PRODUCT} from $\"$INSTDIR$\", its SteamVR driver, shortcuts and firewall rules.$\r$\n$\r$\nYour settings and tracker configuration in %APPDATA%\${DATA_DIR} are kept, as are the USB drivers and the Visual C++ Redistributable."
    Pop $0
    ${NSD_CreateLabel} 0 112u 100% 10u ""
    Pop $LabelSteamVR
    ${NSD_CreateLabel} 0 124u 100% 10u ""
    Pop $LabelSlimeVR
    Call un.UpdateRunningLabels
    GetFunctionAddress $0 un.UpdateRunningLabels
    nsDialogs::CreateTimer $0 2000
    nsDialogs::Show
FunctionEnd

Function un.StartPageLeave
    GetFunctionAddress $0 un.UpdateRunningLabels
    nsDialogs::KillTimer $0
    Call un.CheckRunning
    ${If} $SteamVRRunning == 1
        MessageBox MB_ICONEXCLAMATION "SteamVR is running. Close SteamVR to continue."
        GetFunctionAddress $0 un.UpdateRunningLabels
        nsDialogs::CreateTimer $0 2000
        Abort
    ${EndIf}
FunctionEnd

Section "un.SlimeVR Server" un.SEC_APP
    ${GetTime} "" "L" $0 $1 $2 $3 $4 $5 $6
    ${Log} "${PRODUCT} ${VERSION} uninstall, $2-$1-$0 $4:$5:$6"
    ${Log} "Install folder: $INSTDIR"
    Push $INSTDIR
    Call un.IsSafeDir
    Pop $0
    ${If} $0 != 1
        Abort "Refusing to clean $INSTDIR: not a program folder."
    ${EndIf}

    ${Log} "Closing SlimeVR..."
    Call un.StopProcesses
    Pop $0
    ${If} $0 != 0
        Abort "Could not close SlimeVR (see above). Close it and run the uninstaller again."
    ${EndIf}

    ; SteamVR driver and SlimeVR's trackers in SteamVR's settings (as the official uninstaller)
    ${If} $SteamDir == ""
        ${Log} "Steam not found, no SteamVR driver to remove."
    ${ElseIf} ${FileExists} "$INSTDIR\steamvr.ps1"
        ${Log} "Removing the SteamVR driver..."
        CopyFiles /SILENT "$INSTDIR\steamvr.ps1" "$PLUGINSDIR\steamvr.ps1"
        Push '-File "$PLUGINSDIR\steamvr.ps1" -SteamPath "$SteamDir" -DriverPath "slimevr" -Uninstall -LogFile "$LogFile"'
        Call un.RunPowerShell
        Pop $0
        ${If} $0 == 2
            ${Log} "SteamVR not found, no driver to remove."
        ${ElseIf} $0 != 0
            ${Warn} "The SteamVR driver could not be removed (SteamVR running?)."
        ${EndIf}
    ${EndIf}

!ifdef TESTBUILD
    ${Log} "TEST: would run firewall_uninstall.bat"
!else
    ${If} ${FileExists} "$INSTDIR\firewall_uninstall.bat"
        ${Log} "Removing the firewall rules..."
        nsExec::ExecToLog '"$INSTDIR\firewall_uninstall.bat"'
        Pop $0
    ${EndIf}
!endif

    Call un.RemoveFeederApp
    Call un.RemoveShortcuts
    ; Caches of the user interface (as the official uninstaller); the settings next to them stay
    RMDir /r "$LocalAppDir\${DATA_DIR}"
    RMDir /r "$RoamingDir\${DATA_DIR}\electron"

    ${Log} "Removing the program files..."
    Call un.DeleteListedFiles
    Delete "$INSTDIR\steamvr.ps1"
    Delete "$INSTDIR\install.log"
    Delete "$INSTDIR\*.lck"
    Delete "$INSTDIR\uninstall.exe"
    RMDir "$INSTDIR"
    ${If} ${FileExists} "$INSTDIR\*.*"
        ${Log} "Kept $INSTDIR: it holds files that were not installed by ${PRODUCT}."
    ${EndIf}

    ; Only the key of this installation (another installer may have registered another folder)
    !insertmacro RegReadStr $0 "InstallLocation"
    ${If} $0 == $INSTDIR
        !insertmacro RegDeleteKey
    ${EndIf}
    ${Log} "Done."
!ifdef TESTBUILD
    CopyFiles /SILENT "$LogFile" "$TestRoot\uninstall.log"
!endif
SectionEnd
