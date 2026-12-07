<#
.SYNOPSIS
    Builds the offline Windows installer (installer\magnet-slime.nsi) from the app folder of
    tools\release-app.ps1 and the pinned components of installer\components.json.

.DESCRIPTION
    NSIS and the components are downloaded into the tools folder next to the checkout
    (release-cache\, nsis\) and checked against their SHA-256 first. The payload is staged in
    <OutDir>\payload:

        driver\slimevr\          SteamVR driver (from the pinned driver release)
        usb\                     USB serial drivers (from the pinned SlimeVR-Installer commit)
        vc_redist.x64.exe        Visual C++ Redistributable
        scripts\                 the installer's PowerShell steps
        magnet-slime-files.txt   every installed file and folder, for updates and the uninstaller
        license.txt              shown by the installer

.PARAMETER Version
    Release version without the leading v, e.g. 22.0.0-rc.6-mag.1.

.PARAMETER TestBuild
    Builds the test variant (see magnet-slime.nsi; used by installer\test-installer.ps1).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File installer\build-installer.ps1 -Version 22.0.0-rc.6-mag.1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Version,
    [string]$AppDir,
    [string]$OutDir,
    [string]$OutFile,
    [string]$ToolsDir,
    [switch]$TestBuild,
    [ValidateSet('lzma', 'zlib', 'bzip2')][string]$Compressor = 'lzma'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$repo = Split-Path -Parent $PSScriptRoot
if (-not $ToolsDir) { $ToolsDir = Join-Path (Split-Path -Parent $repo) 'tools' }
if (-not $AppDir) { $AppDir = Join-Path $repo 'build\release\app\magnet-slime' }
if (-not $OutDir) { $OutDir = Join-Path $repo $(if ($TestBuild) { 'build\release\installer-test' } else { 'build\release\installer' }) }
if (-not $OutFile) { $OutFile = Join-Path $OutDir $(if ($TestBuild) { 'magnet-slime-setup-test.exe' } else { 'magnet-slime-setup.exe' }) }
$cacheDir = Join-Path $ToolsDir 'release-cache'
$payload = Join-Path $OutDir 'payload'

Import-Module (Join-Path $PSScriptRoot 'Components.psm1') -Force

function Write-Step([string]$text) { Write-Host "==> $text" -ForegroundColor Cyan }

# 22.0.0-rc.6-mag.1 -> base 22.0.0, file version 22.0.0.1
if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)(?:-(?!mag\.)[0-9A-Za-z.-]+?)?(?:-mag\.(\d+))?$') {
    throw "Version '$Version' is not <upstream version>-mag.<n>"
}
$base = @{ major = $Matches[1]; minor = $Matches[2]; patch = $Matches[3] }
$magNumber = if ($Matches[4]) { $Matches[4] } else { '0' }
$viVersion = "$($base.major).$($base.minor).$($base.patch).$magNumber"

function Get-Makensis {
    $nsis = Get-Component 'nsis'
    $zipDir = Get-ComponentFiles -Id 'nsis' -CacheDir $cacheDir
    $target = Join-Path $ToolsDir "nsis\nsis-$($nsis.version)"
    $makensis = Join-Path $target 'makensis.exe'
    $marker = Join-Path $target '.sha256'
    $sha = $nsis.files[0].sha256
    if (-not ((Test-Path $makensis) -and (Test-Path $marker) -and ((Get-Content $marker) -eq $sha))) {
        Write-Step "Unpacking NSIS $($nsis.version) into $target"
        $unzipped = Join-Path $ToolsDir 'nsis\unzipped'
        Expand-Zip -Zip (Join-Path $zipDir $nsis.files[0].path) -Destination $unzipped
        if (Test-Path $target) { Remove-Item -Recurse -Force $target }
        Move-Item (Join-Path $unzipped "nsis-$($nsis.version)") $target
        Remove-Item -Recurse -Force $unzipped
        Set-Content -Encoding ASCII $marker $sha
    }
    return $makensis
}

function New-Payload {
    Write-Step "Staging the payload in $payload"
    if (-not (Test-Path (Join-Path $AppDir 'slimevr.exe'))) { throw "No app in ${AppDir}: run tools\release-app.ps1 first" }
    if (Test-Path $payload) { Remove-Item -Recurse -Force $payload }
    New-Item -ItemType Directory -Force $payload | Out-Null

    $driver = Get-Component 'steamvr-driver'
    $driverCache = Get-ComponentFiles -Id 'steamvr-driver' -CacheDir $cacheDir
    Expand-Zip -Zip (Join-Path $driverCache $driver.files[0].path) -Destination (Join-Path $payload 'driver')
    if (-not (Test-Path (Join-Path $payload 'driver\slimevr\driver.vrdrivermanifest'))) { throw 'Unexpected layout of the SteamVR driver zip' }

    $usbCache = Get-ComponentFiles -Id 'usb-drivers' -CacheDir $cacheDir
    Copy-Item -Recurse $usbCache (Join-Path $payload 'usb')

    $vcCache = Get-ComponentFiles -Id 'vcredist' -CacheDir $cacheDir
    Copy-Item (Join-Path $vcCache 'vc_redist.x64.exe') $payload

    Copy-Item -Recurse (Join-Path $PSScriptRoot 'scripts') (Join-Path $payload 'scripts')

    # Shown on the installer's license page: the fork's notice and SlimeVR's license, CRLF
    $text = (Get-Content -Raw (Join-Path $PSScriptRoot 'NOTICE.txt')) + "`n`nLICENSE-MIT of SlimeVR (original, also in the licenses folder with LICENSE-APACHE)`n`n" + (Get-Content -Raw (Join-Path $repo 'LICENSE-MIT')) + "`n`nLicense of SlimeVR-Installer, which this installer is based on`n`n" + (Get-Content -Raw (Join-Path $PSScriptRoot 'LICENSE-SlimeVR-Installer.txt'))
    [System.IO.File]::WriteAllText((Join-Path $payload 'license.txt'), ($text -replace "`r?`n", "`r`n"), [System.Text.Encoding]::ASCII)

    # Files and folders the installation consists of; folders deepest first
    $root = (Resolve-Path $AppDir).ProviderPath.TrimEnd('\')
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -File -Force | Sort-Object FullName)) {
        $lines.Add('F ' + $f.FullName.Substring($root.Length + 1))
    }
    $dirs = Get-ChildItem -LiteralPath $root -Recurse -Directory -Force |
        ForEach-Object { $_.FullName.Substring($root.Length + 1) } |
        Sort-Object -Property @{ Expression = { ($_ -split '\\').Count }; Descending = $true }, @{ Expression = { $_ }; Descending = $false }
    foreach ($d in $dirs) { $lines.Add("D $d") }
    [System.IO.File]::WriteAllLines((Join-Path $payload 'magnet-slime-files.txt'), $lines, [System.Text.Encoding]::ASCII)
    foreach ($l in $lines) { if ($l -match '[^\x20-\x7e]') { throw "Non-ASCII file name in the app: $l" } }
    Write-Host "    $($lines.Count) entries in magnet-slime-files.txt"
}

$makensis = Get-Makensis
New-Payload
New-Item -ItemType Directory -Force (Split-Path -Parent $OutFile) | Out-Null

Write-Step "makensis ($(if ($TestBuild) { 'test build, ' })$Compressor) -> $OutFile"
$defines = @(
    "/DVERSION=$Version", "/DVI_VERSION=$viVersion",
    "/DBASE_MAJOR=$($base.major)", "/DBASE_MINOR=$($base.minor)", "/DBASE_PATCH=$($base.patch)",
    "/DAPP_DIR=$((Resolve-Path $AppDir).ProviderPath)", "/DPAYLOAD_DIR=$payload",
    "/DOUTFILE=$OutFile", "/DCOMPRESSOR=$Compressor"
)
if ($TestBuild) { $defines += '/DTESTBUILD' }
& $makensis /V2 /INPUTCHARSET UTF8 @defines (Join-Path $PSScriptRoot 'magnet-slime.nsi')
if ($LASTEXITCODE -ne 0) { throw "makensis failed (exit code $LASTEXITCODE)" }

$item = Get-Item $OutFile
Write-Host ("    {0}: {1:N1} MB, sha256 {2}" -f $item.Name, ($item.Length / 1MB), (Get-FileSha256 $item.FullName))
