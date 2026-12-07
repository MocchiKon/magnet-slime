<#
.SYNOPSIS
    Tests the installer's logic without touching this PC's SlimeVR, SteamVR, registry, firewall
    or drivers: builds the test variant (magnet-slime.nsi with TESTBUILD) and runs it silently
    against fake installations in build\release\installer-test\runs.

.DESCRIPTION
    The test variant runs without administrator rights, refuses an install folder outside its
    test root, keeps "registry" values in <root>\registry.ini, uses <root>\AppData, <root>\Steam,
    <root>\StartMenu and <root>\Desktop, and only logs the firewall, USB driver, Visual C++ and
    permission steps. Everything else (detection, closing SlimeVR, removing old installations,
    copying files, the SteamVR driver scripts, the uninstaller) is the code of the real installer.

    Scenarios:
      fresh          empty PC without Steam; then uninstall
      upstream-v22   official v22 layout with stale files, Steam with SteamVR in a second library,
                     an old driver in SteamVR, an old external driver registration, user settings
                     and caches, the official shortcuts; then uninstall (driver and SteamVR
                     settings cleanup)
      java-era       oldest layout (run.bat, JRE, bundled driver registered as external driver,
                     vrconfig.yml in the program folder, logs and recordings), registered with
                     InstallPath as the first installer wrote it, Steam without SteamVR
      tauri-feeder   Tauri-era layout with the SlimeVR Feeder App (unregistered and removed) and
                     a running slimevr.exe (closed)
      newer          a newer SlimeVR (file version 23.1.0): settings are backed up first
      reinstall      install over this fork's own installation (stale files of the earlier one)
      steamvr-running  SteamVR running: the silent installer stops before changing anything

    Requires the app folder of tools\release-app.ps1 (build\release\app).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File installer\test-installer.ps1
#>
[CmdletBinding()]
param(
    [string]$ToolsDir,
    [string]$Version = '22.0.0-rc.6-mag.0',
    [switch]$SkipBuild,
    [string[]]$Only
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path $repo 'build\release\installer-test'
$runs = Join-Path $work 'runs'
$setup = Join-Path $work 'magnet-slime-setup-test.exe'
$appRoot = Join-Path $repo 'build\release\app'
$appDir = Join-Path $appRoot 'magnet-slime'
$driverPayload = Join-Path $work 'payload\driver\slimevr'

Import-Module (Join-Path $PSScriptRoot 'Components.psm1') -Force

$script:failures = New-Object System.Collections.Generic.List[string]
$script:passes = 0

function Write-Step([string]$text) { Write-Host "==> $text" -ForegroundColor Cyan }

function Assert([bool]$condition, [string]$message) {
    if ($condition) { $script:passes++; Write-Host "    ok    $message" }
    else { $script:failures.Add("[$script:scenario] $message"); Write-Host "    FAIL  $message" -ForegroundColor Red }
}

# ------------------------------------------------------------------ fixtures

# A small console program: records its arguments next to itself, or sleeps with --sleep.
# Compiled with the given file version (the installer reads SlimeVR.exe's version).
function New-FakeExe([string]$Path, [string]$FileVersion = '1.0.0.0') {
    $source = @"
using System;
using System.IO;
using System.Reflection;
[assembly: AssemblyFileVersion("$FileVersion")]
[assembly: AssemblyVersion("$FileVersion")]
public static class FakeProgram {
    public static int Main(string[] args) {
        if (Array.IndexOf(args, "--sleep") >= 0) { System.Threading.Thread.Sleep(600000); return 0; }
        string exe = Assembly.GetExecutingAssembly().Location;
        File.AppendAllText(exe + ".args.txt", string.Join(" ", args) + Environment.NewLine);
        return 0;
    }
}
"@
    New-Item -ItemType Directory -Force (Split-Path -Parent $Path) | Out-Null
    $cache = Join-Path $work "fake-exe-$FileVersion.exe"
    if (-not (Test-Path $cache)) {
        Add-Type -TypeDefinition $source -OutputAssembly $cache -OutputType ConsoleApplication -Language CSharp
    }
    Copy-Item $cache $Path -Force
}

function New-File([string]$Path, [string]$Content = 'old') {
    New-Item -ItemType Directory -Force (Split-Path -Parent $Path) | Out-Null
    [System.IO.File]::WriteAllText($Path, $Content)
}

function New-TestRoot([string]$Name) {
    $root = Join-Path $runs $Name
    if (Test-Path $root) { Remove-Item -Recurse -Force $root }
    foreach ($d in @('AppData\Roaming', 'AppData\Local', 'StartMenu', 'Desktop')) {
        New-Item -ItemType Directory -Force (Join-Path $root $d) | Out-Null
    }
    New-File (Join-Path $root 'registry.ini') ''
    return $root
}

function Set-Ini([string]$Root, [string]$Section, [hashtable]$Values) {
    $ini = Join-Path $Root 'registry.ini'
    $lines = @("[$Section]") + @($Values.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })
    Add-Content -LiteralPath $ini -Value $lines -Encoding ASCII
}

function Get-Ini([string]$Root, [string]$Section) {
    $result = @{}
    $current = $null
    foreach ($line in Get-Content -LiteralPath (Join-Path $Root 'registry.ini')) {
        if ($line -match '^\[(.+)\]$') { $current = $Matches[1]; continue }
        if ($current -eq $Section -and $line -match '^([^=]+)=(.*)$') { $result[$Matches[1]] = $Matches[2] }
    }
    return $result
}

function New-UserData([string]$Root) {
    $data = Join-Path $Root 'AppData\Roaming\dev.slimevr.SlimeVR'
    New-File (Join-Path $data 'settings\Default.json') '{"magnetometer":true}'
    New-File (Join-Path $data 'devices.json') '{"trackers":[]}'
    New-File (Join-Path $data 'gui-settings.dat') 'gui'
    New-File (Join-Path $data 'electron\Cache\data_0') 'cache'
    New-File (Join-Path $data 'logs\log_last_0.log') 'log'
    New-File (Join-Path $Root 'AppData\Local\dev.slimevr.SlimeVR\EBWebView\x') 'webview'
}

# Steam in <root>\Steam, SteamVR in a second library <root>\Library (found via libraryfolders.vdf)
function New-FakeSteam([string]$Root, [switch]$WithSteamVR) {
    $steam = Join-Path $Root 'Steam'
    $library = Join-Path $Root 'Library'
    New-Item -ItemType Directory -Force (Join-Path $steam 'steamapps\common') | Out-Null
    $escaped = $library.Replace('\', '\\')
    New-File (Join-Path $steam 'steamapps\libraryfolders.vdf') "`"libraryfolders`"`n{`n`t`"0`"`n`t{`n`t`t`"path`"`t`t`"$($steam.Replace('\', '\\'))`"`n`t}`n`t`"1`"`n`t{`n`t`t`"path`"`t`t`"$escaped`"`n`t}`n}`n"
    New-File (Join-Path $steam 'config\steamvr.vrsettings') '{"driver_SlimeVR":{"enable":true},"steamvr":{"enableHomeApp":false},"trackers":{"/devices/slimevr/human://LEFT_FOOT":"TrackerRole_LeftFoot","/devices/htc/vive_trackerLHR-1":"TrackerRole_Waist"}}'
    if ($WithSteamVR) {
        $steamVR = Join-Path $library 'steamapps\common\SteamVR'
        New-Item -ItemType Directory -Force (Join-Path $steamVR 'bin') | Out-Null
        New-File (Join-Path $steamVR 'drivers\slimevr\driver.vrdrivermanifest') '{"name":"SlimeVR","directory":"","old":true}'
        New-File (Join-Path $steamVR 'drivers\slimevr\stale-old-driver-file.txt')
        New-File (Join-Path $steamVR 'drivers\lighthouse\driver.vrdrivermanifest') '{"name":"lighthouse"}'
    }
    Set-Ini $Root 'Steam' @{ InstallPath = $steam }
    return $steam
}

function Set-ExternalDrivers([string]$Root, [string[]]$Paths) {
    $list = ($Paths | ForEach-Object { '"' + $_.Replace('\', '\\') + '"' }) -join ','
    New-File (Join-Path $Root 'AppData\Local\openvr\openvrpaths.vrpath') "{`"config`":[`"C:\\fake\\config`"],`"external_drivers`":[$list],`"jsonid`":`"vrpathreg`",`"log`":[`"C:\\fake\\logs`"],`"runtime`":[`"C:\\fake\\SteamVR`"],`"version`":1}"
}

# The official v22 layout: the same names as this build plus files only an older release had
function New-UpstreamV22Install([string]$Dir) {
    foreach ($f in $script:appFiles.Keys) { New-File (Join-Path $Dir $f.Replace('/', '\')) }
    Remove-Item -Recurse -Force (Join-Path $Dir 'licenses')
    Remove-Item -Force (Join-Path $Dir 'slimevr.exe')
    New-File (Join-Path $Dir 'SlimeVR.exe')
    New-File (Join-Path $Dir 'locales\old-language.pak')
    New-File (Join-Path $Dir 'resources\app.asar.unpacked\stale\old.js')
    New-File (Join-Path $Dir 'jre\lib\old-module.jar')
    New-File (Join-Path $Dir 'old-electron-runtime.dll')
    New-File (Join-Path $Dir 'steamvr.ps1')
    New-File (Join-Path $Dir 'install.log')
    New-File (Join-Path $Dir 'uninstall.exe')
}

# ------------------------------------------------------------------ running and checking

function Invoke-Setup([string]$Root, [string]$InstDir, [string]$Extra = '') {
    $arguments = "/S /TESTROOT=`"$Root`" $Extra /D=$InstDir"
    $p = Start-Process -FilePath $setup -ArgumentList $arguments -Wait -PassThru
    return $p.ExitCode
}

function Invoke-Uninstall([string]$Root, [string]$InstDir) {
    $p = Start-Process -FilePath (Join-Path $InstDir 'uninstall.exe') -ArgumentList "/S /TESTROOT=`"$Root`" _?=$InstDir" -Wait -PassThru
    # Run in place (_?=), the uninstaller cannot delete itself
    Remove-Item -Force (Join-Path $InstDir 'uninstall.exe') -ErrorAction SilentlyContinue
    if ((Test-Path -LiteralPath $InstDir) -and -not (Get-ChildItem -LiteralPath $InstDir -Force)) { Remove-Item -LiteralPath $InstDir }
    return $p.ExitCode
}

# The install folder must hold exactly this build's files (by SHA-256), the installer's own files
# and the given extra files that are not the installer's (kept user files)
function Test-InstalledFiles([string]$InstDir, [string[]]$Keep = @()) {
    $root = (Resolve-Path $InstDir).ProviderPath.TrimEnd('\')
    $found = @{}
    foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File -Force) {
        $found[$f.FullName.Substring($root.Length + 1).Replace('\', '/')] = $f.FullName
    }
    $own = @('magnet-slime-files.txt', 'steamvr.ps1', 'uninstall.exe', 'install.log')
    $missing = @($script:appFiles.Keys | Where-Object { -not $found.ContainsKey($_) })
    Assert ($missing.Count -eq 0) "every app file is installed (missing: $($missing -join ', '))"
    $wrong = @($script:appFiles.Keys | Where-Object { $found.ContainsKey($_) -and (Get-FileSha256 $found[$_]) -ne $script:appFiles[$_] })
    Assert ($wrong.Count -eq 0) "every app file has the built content (differs: $($wrong -join ', '))"
    $extra = @($found.Keys | Where-Object { -not $script:appFiles.ContainsKey($_) -and $own -notcontains $_ -and $Keep -notcontains $_ })
    Assert ($extra.Count -eq 0) "no leftover files (found: $($extra -join ', '))"
    foreach ($o in $own) { Assert ($found.ContainsKey($o)) "installer file $o present" }
}

function Get-Log([string]$InstDir) {
    $log = Join-Path $InstDir 'install.log'
    if (Test-Path $log) { return [System.IO.File]::ReadAllText($log) }
    return ''
}

function Test-Registered([string]$Root, [string]$InstDir) {
    $reg = Get-Ini $Root 'Uninstall'
    Assert ($reg['InstallLocation'] -eq $InstDir) 'registered InstallLocation'
    Assert ($reg['MagnetSlimeVersion'] -eq $Version) 'registered MagnetSlimeVersion'
    Assert ($reg['DisplayName'] -like '*magnet-slime*') 'registered DisplayName names the fork'
    Assert ($reg['UninstallString'] -eq "`"$InstDir\uninstall.exe`"") 'registered UninstallString'
    Assert ([int]$reg['EstimatedSize'] -gt 100000) "registered EstimatedSize ($($reg['EstimatedSize']) KB)"
    Assert (Test-Path (Join-Path $Root 'StartMenu\SlimeVR Server\SlimeVR Server (magnet-slime).lnk')) 'start menu shortcut'
    Assert (Test-Path (Join-Path $Root 'Desktop\SlimeVR Server (magnet-slime).lnk')) 'desktop shortcut'
}

function Test-UserDataKept([string]$Root) {
    $data = Join-Path $Root 'AppData\Roaming\dev.slimevr.SlimeVR'
    Assert ((Get-Content -Raw (Join-Path $data 'settings\Default.json')) -eq '{"magnetometer":true}') 'settings kept'
    Assert (Test-Path (Join-Path $data 'devices.json')) 'tracker configuration kept'
    Assert (Test-Path (Join-Path $data 'gui-settings.dat')) 'GUI settings kept'
    Assert (Test-Path (Join-Path $data 'logs\log_last_0.log')) 'logs kept'
}

function Test-DriverInstalled([string]$Root) {
    $driver = Join-Path $Root 'Library\steamapps\common\SteamVR\drivers\slimevr'
    $expected = Get-FileInventory $driverPayload
    $actual = Get-FileInventory $driver
    Assert (($actual | ForEach-Object { "$($_.path) $($_.sha256)" }) -join "`n" -eq (($expected | ForEach-Object { "$($_.path) $($_.sha256)" }) -join "`n")) 'SteamVR driver replaced by the pinned one (old files gone)'
    Assert (Test-Path (Join-Path $Root 'Library\steamapps\common\SteamVR\drivers\lighthouse\driver.vrdrivermanifest')) 'other SteamVR drivers untouched'
}

# ------------------------------------------------------------------ scenarios

function Test-Fresh {
    $root = New-TestRoot 'fresh'
    $inst = Join-Path $root 'Program Files\SlimeVR Server'
    $code = Invoke-Setup $root $inst
    Assert ($code -eq 0) "installer exit code 0 (got $code)"
    Test-InstalledFiles $inst
    Test-Registered $root $inst
    $log = Get-Log $inst
    Assert ($log -match 'Steam was not found') 'missing Steam reported'
    Assert ($log -match 'TEST: would run firewall') 'firewall step reached'
    Assert ($log -notmatch 'Replacing:') 'no existing installation detected'

    $code = Invoke-Uninstall $root $inst
    Assert ($code -eq 0) "uninstaller exit code 0 (got $code)"
    Assert (-not (Test-Path $inst)) 'install folder removed'
    Assert ((Get-Ini $root 'Uninstall').Count -eq 0) 'registration removed'
    Assert (-not (Test-Path (Join-Path $root 'StartMenu\SlimeVR Server'))) 'start menu folder removed'
    Assert (-not (Test-Path (Join-Path $root 'Desktop\SlimeVR Server (magnet-slime).lnk'))) 'desktop shortcut removed'
}

function Test-UpstreamV22 {
    $root = New-TestRoot 'upstream-v22'
    $inst = Join-Path $root 'Program Files\SlimeVR Server'
    New-UpstreamV22Install $inst
    New-UserData $root
    New-FakeSteam $root -WithSteamVR | Out-Null
    $oldDriver = Join-Path $root 'OldDriver\slimevr'
    $otherDriver = Join-Path $root 'OtherDriver'
    New-File (Join-Path $oldDriver 'driver.vrdrivermanifest') '{"name":"SlimeVR"}'
    New-File (Join-Path $otherDriver 'driver.vrdrivermanifest') '{"name":"other"}'
    Set-ExternalDrivers $root @($oldDriver, $otherDriver)
    Set-Ini $root 'Uninstall' @{ InstallLocation = $inst; DisplayName = 'SlimeVR'; UninstallString = "`"$inst\uninstall.exe`"" }
    New-File (Join-Path $root 'StartMenu\SlimeVR Server\SlimeVR Server.lnk')
    New-File (Join-Path $root 'StartMenu\SlimeVR Server\Uninstall SlimeVR Server.lnk')
    New-File (Join-Path $root 'Desktop\SlimeVR Server.lnk')

    $code = Invoke-Setup $root $inst
    Assert ($code -eq 0) "installer exit code 0 (got $code)"
    Test-InstalledFiles $inst
    Test-Registered $root $inst
    Test-UserDataKept $root
    Test-DriverInstalled $root
    $log = Get-Log $inst
    Assert ($log -match 'Replacing: SlimeVR \(Electron app\)') 'upstream v22 detected'
    Assert (-not (Test-Path (Join-Path $root 'AppData\Roaming\dev.slimevr.SlimeVR\electron'))) 'Electron cache removed'
    Assert (-not (Test-Path (Join-Path $root 'AppData\Local\dev.slimevr.SlimeVR'))) 'old WebView cache removed'
    $paths = Get-Content -Raw (Join-Path $root 'AppData\Local\openvr\openvrpaths.vrpath') | ConvertFrom-Json
    Assert (@($paths.external_drivers) -notcontains $oldDriver) 'old external SlimeVR driver unregistered'
    Assert (@($paths.external_drivers) -contains $otherDriver) 'other external driver kept'
    Assert (-not (Test-Path (Join-Path $root 'StartMenu\SlimeVR Server\SlimeVR Server.lnk'))) 'official start menu shortcut replaced'
    Assert (-not (Test-Path (Join-Path $root 'Desktop\SlimeVR Server.lnk'))) 'official desktop shortcut replaced'
    Assert (-not (Test-Path (Join-Path $root 'Library\steamapps\common\SteamVR\drivers\slimevr\stale-old-driver-file.txt'))) 'old driver files gone'

    $code = Invoke-Uninstall $root $inst
    Assert ($code -eq 0) "uninstaller exit code 0 (got $code)"
    Assert (-not (Test-Path $inst)) 'install folder removed'
    Assert (-not (Test-Path (Join-Path $root 'Library\steamapps\common\SteamVR\drivers\slimevr'))) 'SteamVR driver removed'
    Assert (Test-Path (Join-Path $root 'Library\steamapps\common\SteamVR\drivers\lighthouse')) 'other SteamVR drivers kept'
    $vrsettings = Get-Content -Raw (Join-Path $root 'Steam\config\steamvr.vrsettings')
    Assert ($vrsettings -notmatch 'devices/slimevr' -and $vrsettings -notmatch 'driver_SlimeVR') 'SlimeVR trackers and driver settings removed from SteamVR settings'
    Assert ($vrsettings -match 'vive_trackerLHR-1' -and $vrsettings -match 'enableHomeApp') 'other SteamVR settings kept'
    Test-UserDataKept $root
    Assert ((Get-Ini $root 'Uninstall').Count -eq 0) 'registration removed'
}

function Test-JavaEra {
    $root = New-TestRoot 'java-era'
    $inst = Join-Path $root 'Program Files\SlimeVR Server'
    foreach ($f in @('run.bat', 'run.ico', 'slimevr.jar', 'MagnetoLib.dll', 'firewall.bat', 'firewall_uninstall.bat', 'steamvr.ps1', 'uninstall.exe', 'LICENSE', 'log.lck', 'jre\bin\java.exe', 'jre\bin\server\jvm.dll', 'jre\release')) {
        New-File (Join-Path $inst $f)
    }
    New-File (Join-Path $inst 'driver\slimevr\driver.vrdrivermanifest') '{"name":"SlimeVR"}'
    New-File (Join-Path $inst 'vrconfig.yml') "modelVersion: '9'"
    New-File (Join-Path $inst 'logs\log_last_0.log') 'log'
    New-File (Join-Path $inst 'Recordings\recording.bvh') 'bvh'
    Set-ExternalDrivers $root @((Join-Path $inst 'driver\slimevr'))
    New-FakeSteam $root | Out-Null   # Steam without SteamVR
    Set-Ini $root 'Uninstall' @{ InstallPath = "`"$inst`""; DisplayName = 'SlimeVR' }

    $code = Invoke-Setup $root $inst
    Assert ($code -eq 0) "installer exit code 0 (got $code)"
    Test-InstalledFiles $inst @('vrconfig.yml', 'logs/log_last_0.log', 'Recordings/recording.bvh')
    Test-Registered $root $inst
    $log = Get-Log $inst
    Assert ($log -match 'Replacing: SlimeVR \(Java version started with run\.bat\)') 'Java-era installation detected (InstallPath)'
    Assert ($log -match 'SteamVR was not found') 'missing SteamVR reported'
    Assert ((Get-Content -Raw (Join-Path $root 'AppData\Roaming\dev.slimevr.SlimeVR\vrconfig.yml')) -eq "modelVersion: '9'") 'vrconfig.yml copied to the settings folder for import'
    $paths = Get-Content -Raw (Join-Path $root 'AppData\Local\openvr\openvrpaths.vrpath') | ConvertFrom-Json
    Assert (-not $paths.external_drivers) 'driver registered from the program folder unregistered'

    $code = Invoke-Uninstall $root $inst
    Assert ($code -eq 0) "uninstaller exit code 0 (got $code)"
    $left = @(Get-ChildItem -LiteralPath $inst -Recurse -File | ForEach-Object { $_.FullName.Substring($inst.Length + 1) } | Sort-Object)
    Assert (($left -join ',') -eq 'logs\log_last_0.log,Recordings\recording.bvh,vrconfig.yml') "only the user's own files are left ($($left -join ', '))"
}

function Test-TauriFeeder {
    $root = New-TestRoot 'tauri-feeder'
    $inst = Join-Path $root 'Program Files\SlimeVR Server'
    foreach ($f in @('slimevr.jar', 'WebView2Loader.dll', 'firewall.bat', 'firewall_uninstall.bat', 'steamvr.ps1', 'uninstall.exe', 'jre\bin\java.exe', 'jre\release')) {
        New-File (Join-Path $inst $f)
    }
    New-FakeExe (Join-Path $inst 'slimevr.exe')
    New-FakeExe (Join-Path $inst 'Feeder-App\SlimeVR-Feeder-App.exe')
    New-File (Join-Path $inst 'Feeder-App\openvr_api.dll')
    New-UserData $root
    Set-Ini $root 'Uninstall' @{ InstallLocation = $inst; DisplayName = 'SlimeVR' }
    $running = Start-Process -FilePath (Join-Path $inst 'slimevr.exe') -ArgumentList '--sleep' -PassThru -WindowStyle Hidden
    Start-Sleep -Seconds 1

    $code = Invoke-Setup $root $inst
    Assert ($code -eq 0) "installer exit code 0 (got $code)"
    Assert ($running.HasExited) 'running slimevr.exe was closed'
    if (-not $running.HasExited) { $running.Kill() }
    Test-InstalledFiles $inst
    $log = Get-Log $inst
    Assert ($log -match 'Replacing: SlimeVR \(Tauri app\)') 'Tauri-era installation detected'
    Assert ($log -match 'Terminating') 'closing SlimeVR logged'
    Assert ($log -match 'Unregistering the SlimeVR Feeder App') 'Feeder App unregistration logged'
    Assert (-not (Test-Path (Join-Path $inst 'Feeder-App'))) 'Feeder App removed'
    Test-UserDataKept $root
    Assert (-not (Test-Path (Join-Path $root 'AppData\Local\dev.slimevr.SlimeVR'))) 'Tauri WebView data removed'
}

function Test-Newer {
    $root = New-TestRoot 'newer'
    $inst = Join-Path $root 'Program Files\SlimeVR Server'
    New-UpstreamV22Install $inst
    New-FakeExe (Join-Path $inst 'SlimeVR.exe') '23.1.0.0'
    New-UserData $root
    Set-Ini $root 'Uninstall' @{ InstallLocation = $inst; DisplayName = 'SlimeVR' }

    $code = Invoke-Setup $root $inst
    Assert ($code -eq 0) "installer exit code 0 (got $code)"
    Test-InstalledFiles $inst
    $backups = @(Get-ChildItem -Directory (Join-Path $root 'AppData\Roaming') -Filter 'dev.slimevr.SlimeVR-backup-*')
    Assert ($backups.Count -eq 1) 'settings of the newer SlimeVR backed up'
    if ($backups.Count -eq 1) {
        Assert (Test-Path (Join-Path $backups[0].FullName 'settings\Default.json')) 'backup holds the settings'
        Assert (-not (Test-Path (Join-Path $backups[0].FullName 'electron'))) 'backup skips the Electron cache'
    }
    Assert ((Get-Log $inst) -match 'version 23\.1\.0\.0') 'newer version detected'
    Test-UserDataKept $root
}

function Test-Reinstall {
    $root = New-TestRoot 'reinstall'
    $inst = Join-Path $root 'Program Files\SlimeVR Server'
    $code = Invoke-Setup $root $inst '/NOSHORTCUTS'
    Assert ($code -eq 0) "first install exit code 0 (got $code)"
    Assert (-not (Test-Path (Join-Path $root 'Desktop\SlimeVR Server (magnet-slime).lnk'))) '/NOSHORTCUTS honoured'
    # A file the earlier version had and this one does not
    New-File (Join-Path $inst 'resources\from-earlier-version.txt')
    Add-Content -LiteralPath (Join-Path $inst 'magnet-slime-files.txt') -Value 'F resources\from-earlier-version.txt' -Encoding ASCII
    # Lines that must never be followed
    New-File (Join-Path $root 'outside.txt') 'must stay'
    Add-Content -LiteralPath (Join-Path $inst 'magnet-slime-files.txt') -Value @('F ..\..\outside.txt', "F $root\outside.txt") -Encoding ASCII
    New-UserData $root

    $code = Invoke-Setup $root $inst
    Assert ($code -eq 0) "second install exit code 0 (got $code)"
    Test-InstalledFiles $inst
    Assert ((Get-Log $inst) -match "Replacing: magnet-slime $([regex]::Escape($Version))") 'own installation detected with its version'
    Assert (Test-Path (Join-Path $root 'outside.txt')) 'file list cannot delete outside the install folder'
    Test-UserDataKept $root
}

function Test-SteamVRRunning {
    $root = New-TestRoot 'steamvr-running'
    $inst = Join-Path $root 'Program Files\SlimeVR Server'
    New-UpstreamV22Install $inst
    New-FakeSteam $root -WithSteamVR | Out-Null
    Set-Ini $root 'Uninstall' @{ InstallLocation = $inst }
    $vr = Join-Path $root 'fake-steamvr\vrserver.exe'
    New-FakeExe $vr
    $running = Start-Process -FilePath $vr -ArgumentList '--sleep' -PassThru -WindowStyle Hidden
    Start-Sleep -Seconds 1
    try {
        $code = Invoke-Setup $root $inst
        Assert ($code -eq 14) "installer stops with exit code 14 (got $code)"
        Assert ((Get-Content -Raw (Join-Path $inst 'slimevr.jar')) -eq 'old') 'nothing was changed'
        $code = Invoke-Setup $root $inst '/NOSTEAMVRDRIVER'
        Assert ($code -eq 0) "with /NOSTEAMVRDRIVER it installs (got $code)"
        Assert (Test-Path (Join-Path $root 'Library\steamapps\common\SteamVR\drivers\slimevr\stale-old-driver-file.txt')) 'driver left alone'
    } finally {
        if (-not $running.HasExited) { $running.Kill() }
    }
}

# ------------------------------------------------------------------ main

if (-not (Test-Path (Join-Path $appRoot 'app-manifest.json'))) { throw "No app build in ${appRoot}: run tools\release-app.ps1 first" }
$script:appFiles = @{}
foreach ($f in (Get-Content -Raw (Join-Path $appRoot 'app-manifest.json') | ConvertFrom-Json).files) { $script:appFiles[$f.path] = $f.sha256 }

$steamVrNow = Get-Process -Name vrserver, vrmonitor, vrcompositor -ErrorAction SilentlyContinue
if ($steamVrNow) { Write-Warning 'SteamVR is running on this PC: scenarios with a SteamVR driver will stop with exit code 14.' }

if (-not $SkipBuild) {
    Write-Step 'Building the test variant'
    & (Join-Path $PSScriptRoot 'build-installer.ps1') -Version $Version -TestBuild -Compressor zlib -ToolsDir $ToolsDir
}
if (-not (Test-Path $setup)) { throw "Missing $setup" }

$scenarios = [ordered]@{
    'fresh'           = ${function:Test-Fresh}
    'upstream-v22'    = ${function:Test-UpstreamV22}
    'java-era'        = ${function:Test-JavaEra}
    'tauri-feeder'    = ${function:Test-TauriFeeder}
    'newer'           = ${function:Test-Newer}
    'reinstall'       = ${function:Test-Reinstall}
    'steamvr-running' = ${function:Test-SteamVRRunning}
}
foreach ($name in $scenarios.Keys) {
    if ($Only -and $Only -notcontains $name) { continue }
    $script:scenario = $name
    Write-Step "Scenario $name"
    try { & $scenarios[$name] } catch { $script:failures.Add("[$name] threw: $_"); Write-Host "    FAIL  threw: $_" -ForegroundColor Red }
}

Write-Host ''
if ($script:failures.Count) {
    Write-Host "$($script:failures.Count) failed, $script:passes passed:" -ForegroundColor Red
    $script:failures | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
    exit 1
}
Write-Host "All $script:passes checks passed." -ForegroundColor Green
