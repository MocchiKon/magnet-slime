<#
.SYNOPSIS
    Builds the complete Windows app of this fork: what upstream's CI packages (Electron app,
    server jar, firewall scripts, bindings provider) plus the Java runtime the official installer
    adds. Output: the app folder the installer installs and the portable zip.

.DESCRIPTION
    Steps:
      1. Bindings provider (bindings-provider\, CMake with Visual Studio's C++ tools) into
         bindings-provider\build\win-x64, where electron-builder.yml picks it up. The C runtime
         is linked statically, so it also runs where the Visual C++ Redistributable is missing.
      2. tools\build-fork.ps1: server jar, GUI and the unpacked Electron app
         (gui\electron\dist\artifacts\win\win-unpacked), with the checks unless -SkipChecks.
      3. The app folder <OutDir>\magnet-slime: the unpacked app, jre\ (the pinned Temurin JRE of
         installer\components.json, as the official installer puts it) and licenses\.
      4. <OutDir>\magnet-slime-win64.zip (the folder, runs without installing) and
         <OutDir>\app-manifest.json (versions, commit, SHA-256 of every file).

    Tools and caches stay in the "tools" folder next to the checkout (for a checkout in
    X:\work\SlimeVR-Server: X:\work\tools; -ToolsDir sets another): pnpm and its store (see
    build-fork.ps1), the Electron caches and the component downloads (release-cache\).

.PARAMETER OutDir
    Default: build\release\app in the checkout.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\release-app.ps1
#>
[CmdletBinding()]
param(
    [string]$ToolsDir,
    [string]$OutDir,
    [switch]$SkipChecks,
    [switch]$SkipServer,
    [switch]$SkipGui,
    [switch]$SkipBindings
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$repo = Split-Path -Parent $PSScriptRoot
if (-not $ToolsDir) { $ToolsDir = Join-Path (Split-Path -Parent $repo) 'tools' }
if (-not $OutDir) { $OutDir = Join-Path $repo 'build\release\app' }
$cacheDir = Join-Path $ToolsDir 'release-cache'
$bindingsBuild = Join-Path $repo 'bindings-provider\build\win-x64'
$unpackedApp = Join-Path $repo 'gui\electron\dist\artifacts\win\win-unpacked'
$appDir = Join-Path $OutDir 'magnet-slime'

Import-Module (Join-Path $repo 'installer\Components.psm1') -Force

function Write-Step([string]$text) { Write-Host "==> $text" -ForegroundColor Cyan }

function Invoke-Native([string]$what, [scriptblock]$command) {
    & $command
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

function Invoke-Git {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & git -C $repo @args 2>$null } finally { $ErrorActionPreference = $saved }
}

# ------------------------------------------------------------------ bindings provider

# cmake.exe on PATH, else the CMake bundled with a Visual Studio install that has the C++ tools
# (several installs can exist, not all of them with CMake). Returns the cmake path and, for a
# bundled one, its Visual Studio install, which then also compiles.
function Find-CMake {
    $onPath = Get-Command cmake.exe -ErrorAction SilentlyContinue
    if ($onPath) { return @{ cmake = $onPath.Source; vs = $null } }
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path $vswhere) {
        $installs = @(& $vswhere -products * -sort -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath)
        foreach ($vs in $installs) {
            $cmake = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
            if (Test-Path $cmake) { return @{ cmake = $cmake; vs = $vs } }
        }
    }
    throw 'CMake not found: install Visual Studio (Build Tools) with "Desktop development with C++" (includes CMake) or put cmake.exe on PATH'
}

function Build-BindingsProvider {
    $found = Find-CMake
    $cmake = $found.cmake
    Write-Step "Bindings provider (CMake: $cmake)"
    foreach ($p in @('bindings-provider\openvr\headers\openvr.h', 'solarxr-protocol\lib\flatbuffers\include\flatbuffers\flatbuffers.h')) {
        if (-not (Test-Path (Join-Path $repo $p))) { throw "Missing ${p}: run git submodule update --init --recursive" }
    }
    # Static C runtime (/MT; the project's cmake_minimum_required 3.26 enables CMP0091).
    # Upstream's build links it dynamically and then needs the Visual C++ Redistributable, which
    # the official installer only installs together with the SteamVR driver.
    $configure = @('-S', (Join-Path $repo 'bindings-provider'), '-B', $bindingsBuild, '-A', 'x64',
        '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded')
    if ($found.vs) { $configure += "-DCMAKE_GENERATOR_INSTANCE=$($found.vs)" }
    Invoke-Native 'CMake configure' { & $cmake @configure }
    Invoke-Native 'CMake build' { & $cmake --build $bindingsBuild --config Release --parallel }
    foreach ($p in @('Release\SlimeVR-Bindings-Provider.exe', 'openvr_api.dll')) {
        if (-not (Test-Path (Join-Path $bindingsBuild $p))) { throw "Bindings provider build did not produce $p" }
    }
}

# ------------------------------------------------------------------ app folder

function New-AppFolder {
    Write-Step "Assembling $appDir"
    if (-not (Test-Path (Join-Path $unpackedApp 'SlimeVR.exe'))) { throw "Missing $unpackedApp\SlimeVR.exe (GUI not packaged)" }
    if (Test-Path $OutDir) { Remove-Item -Recurse -Force $OutDir }
    New-Item -ItemType Directory -Force $appDir | Out-Null
    Copy-Item -Recurse -Force (Join-Path $unpackedApp '*') $appDir

    # Java runtime, as the official installer lays it out (<install>\jre\bin\java.exe is the
    # first place the app looks for Java)
    $jre = Get-Component 'jre'
    $jreCache = Get-ComponentFiles -Id 'jre' -CacheDir $cacheDir
    $unzipped = Join-Path $OutDir 'jre-unzipped'
    Expand-Zip -Zip (Join-Path $jreCache $jre.files[0].path) -Destination $unzipped
    $top = @(Get-ChildItem -Directory $unzipped)
    if ($top.Count -ne 1) { throw "Unexpected layout of the JRE zip: $($top.Name -join ', ')" }
    Move-Item $top[0].FullName (Join-Path $appDir 'jre')
    Remove-Item -Recurse -Force $unzipped
    $release = Get-Content (Join-Path $appDir 'jre\release') | Where-Object { $_ -match '^JAVA_RUNTIME_VERSION=' }
    if ($release -ne "JAVA_RUNTIME_VERSION=`"$($jre.javaRuntimeVersion)`"") { throw "JRE reports $release, expected $($jre.javaRuntimeVersion)" }

    # Licenses: SlimeVR's original license files must ship unmodified (upstream README)
    $licenses = Join-Path $appDir 'licenses'
    New-Item -ItemType Directory -Force $licenses | Out-Null
    foreach ($f in @('LICENSE-MIT', 'LICENSE-APACHE', 'TRADEMARK.md')) { Copy-Item (Join-Path $repo $f) $licenses }
    Copy-Item (Join-Path $repo 'bindings-provider\openvr\LICENSE') (Join-Path $licenses 'OpenVR-LICENSE.txt')
    Copy-Item (Join-Path $repo 'installer\NOTICE.txt') $licenses

    $required = @(
        'SlimeVR.exe', 'slimevr.jar', 'resources\app.asar', 'SlimeVR-Bindings-Provider.exe', 'openvr_api.dll',
        'firewall.bat', 'firewall_uninstall.bat', 'ThirdPartyNotices.txt', 'jre\bin\java.exe', 'licenses\LICENSE-MIT'
    )
    foreach ($p in $required) { if (-not (Test-Path (Join-Path $appDir $p))) { throw "App folder misses $p" } }

    # Fail early on a JRE that does not start
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $javaOutput = @(& (Join-Path $appDir 'jre\bin\java.exe') -version 2>&1)
        $javaExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $saved }
    $javaVersion = "$($javaOutput[0])"
    if ($javaExit -ne 0) { throw "The bundled Java does not run: $javaVersion" }
    Write-Host "    $javaVersion"
}

function Get-ReleaseTag {
    $tags = @(Invoke-Git tag --points-at HEAD -l 'v*-mag.*' | Where-Object { $_ })
    if ($tags.Count -gt 0) { return $tags[0] }
    return $null
}

function Write-AppManifest {
    Write-Step 'Writing app-manifest.json and the portable zip'
    $tag = Get-ReleaseTag
    $electron = (Get-Content -Raw (Join-Path $repo 'gui\electron\node_modules\electron\package.json') | ConvertFrom-Json).version
    $manifest = [ordered]@{
        name            = 'magnet-slime'
        tag             = $tag
        builtAt         = (Get-Date).ToUniversalTime().ToString('o')
        commit          = Invoke-Git rev-parse HEAD
        dirty           = [bool](Invoke-Git status --porcelain --untracked-files=no)
        electronVersion = $electron
        jre             = (Get-Component 'jre').version
        files           = Get-FileInventory $appDir
    }
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -Encoding UTF8 (Join-Path $OutDir 'app-manifest.json')
    New-Zip -SourceDir $appDir -Zip (Join-Path $OutDir 'magnet-slime-win64.zip') -RootName 'magnet-slime'
    $size = [math]::Round((Get-Item (Join-Path $OutDir 'magnet-slime-win64.zip')).Length / 1MB, 1)
    Write-Host "    $($manifest.files.Count) files, tag $(if ($tag) { $tag } else { '(none)' }), commit $($manifest.commit)$(if ($manifest.dirty) { ' (uncommitted changes)' }), zip $size MB"
}

if (-not $SkipBindings) { Build-BindingsProvider }
& (Join-Path $PSScriptRoot 'build-fork.ps1') -ToolsDir $ToolsDir -SkipChecks:$SkipChecks -SkipServer:$SkipServer -SkipGui:$SkipGui
New-AppFolder
Write-AppManifest
Write-Host ''
Write-Host "App: $appDir"
