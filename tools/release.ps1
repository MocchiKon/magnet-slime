<#
.SYNOPSIS
    Builds a Windows release of magnet-slime and, with -Publish, publishes it on GitHub.

.DESCRIPTION
    For a tag v<upstream version>-mag.<n> on the checked-out commit (e.g. v22.0.0-rc.6-mag.1):

      1. tools\release-app.ps1: server jar, GUI, bindings provider, Electron app, Java runtime
         (with the checks: spotless, server tests, GUI lint; -SkipChecks skips them)
      2. installer\build-installer.ps1: the offline installer
      3. build\release\<tag>\: the release assets
             magnet-slime-setup.exe       the installer (what users download)
             magnet-slime-win64.zip       the app without installing (includes Java)
             slimevr.jar                  the server alone
             OpenJDK25U-jre_..._windows_hotspot_....zip, slimevr-openvr-driver-win64.zip,
             vc_redist.x64.exe, slimevr-usb-drivers.zip
                                          copies of the pinned components inside the installer
             release-manifest.json        versions, sources and SHA-256 of everything
             SHA256SUMS.txt
         and release-notes.md (the release's description).
      4. Only with -Publish: gh release create on the GitHub repository (default
         MocchiKon/magnet-slime) as a normal, latest release. Needs gh logged in (or GH_TOKEN),
         the tag pushed, a clean checkout and the tag on HEAD.

    Without -Publish nothing leaves this PC (dry run). The same script runs in GitHub Actions
    (.github/workflows/release.yml).

.EXAMPLE
    git tag -a v22.0.0-rc.6-mag.1 -m "magnet-slime v22.0.0-rc.6-mag.1"
    powershell -ExecutionPolicy Bypass -File tools\release.ps1 -Tag v22.0.0-rc.6-mag.1
    git push origin v22.0.0-rc.6-mag.1
    powershell -ExecutionPolicy Bypass -File tools\release.ps1 -Tag v22.0.0-rc.6-mag.1 -SkipBuild -Publish
#>
[CmdletBinding()]
param(
    # Default: the v*-mag.* tag on HEAD
    [string]$Tag,
    [switch]$Publish,
    [switch]$SkipChecks,
    # Reuse the app and installer already built in build\release (same commit)
    [switch]$SkipBuild,
    [string]$Repository = 'MocchiKon/magnet-slime',
    [string]$ToolsDir,
    # Dry run only: build although HEAD has no tag or the checkout has uncommitted changes
    [switch]$AllowUntagged
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$repo = Split-Path -Parent $PSScriptRoot
if (-not $ToolsDir) { $ToolsDir = Join-Path (Split-Path -Parent $repo) 'tools' }
$buildRoot = Join-Path $repo 'build\release'
$appRoot = Join-Path $buildRoot 'app'
$installerExe = Join-Path $buildRoot 'installer\magnet-slime-setup.exe'
$cacheDir = Join-Path $ToolsDir 'release-cache'

Import-Module (Join-Path $repo 'installer\Components.psm1') -Force

function Write-Step([string]$text) { Write-Host "==> $text" -ForegroundColor Cyan }

function Invoke-Git {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & git -C $repo @args 2>$null } finally { $ErrorActionPreference = $saved }
}

# Runs a native command for its exit code only (its stderr must not stop the script)
function Invoke-Quiet {
    $command = $args[0]
    $rest = @($args | Select-Object -Skip 1)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $command @rest *> $null } finally { $ErrorActionPreference = $saved }
    return $LASTEXITCODE
}

function Find-Gh {
    $gh = Get-Command gh.exe -ErrorAction SilentlyContinue
    if ($gh) { return $gh.Source }
    $default = Join-Path $env:ProgramFiles 'GitHub CLI\gh.exe'
    if (Test-Path $default) { return $default }
    throw 'GitHub CLI (gh) not found: https://cli.github.com/'
}

# ------------------------------------------------------------------ checks

$tagPattern = '^v(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+?)?-mag\.\d+)$'
$headTags = @(Invoke-Git tag --points-at HEAD -l 'v*-mag.*' | Where-Object { $_ })
if (-not $Tag) {
    if ($headTags.Count -eq 1) { $Tag = $headTags[0] }
    elseif ($headTags.Count -gt 1) { throw "HEAD has several release tags ($($headTags -join ', ')): pass -Tag" }
    else { throw 'HEAD has no v*-mag.* tag: pass -Tag (and create the tag, see docs\fork\RELEASING.md)' }
}
if ($Tag -notmatch $tagPattern) { throw "Tag '$Tag' is not v<upstream version>-mag.<n> (e.g. v22.0.0-rc.6-mag.1)" }
$version = $Matches[1]
$commit = Invoke-Git rev-parse HEAD
$dirty = [bool](Invoke-Git status --porcelain)

$problems = @()
if ($headTags -notcontains $Tag) { $problems += "tag $Tag is not on HEAD ($commit): the app would not report its version" }
if ($dirty) { $problems += 'the checkout has uncommitted changes: the app would report a -dirty version' }
if ($problems) {
    if ($Publish -or -not $AllowUntagged) {
        throw ("Cannot build release ${Tag}:`n  " + ($problems -join "`n  ") + "`n(-AllowUntagged builds a dry run anyway)")
    }
    foreach ($p in $problems) { Write-Warning $p }
}

# ------------------------------------------------------------------ build

if (-not $SkipBuild) {
    & (Join-Path $PSScriptRoot 'release-app.ps1') -ToolsDir $ToolsDir -SkipChecks:$SkipChecks
    & (Join-Path $repo 'installer\build-installer.ps1') -Version $version -ToolsDir $ToolsDir -OutFile $installerExe
}
$appManifest = Get-Content -Raw (Join-Path $appRoot 'app-manifest.json') | ConvertFrom-Json
if ($appManifest.commit -ne $commit) { throw "build\release\app was built from $($appManifest.commit), HEAD is ${commit}: build again without -SkipBuild" }
if (-not (Test-Path $installerExe)) { throw "Missing $installerExe" }
if ((Get-Item $installerExe).LastWriteTime -lt (Get-Item (Join-Path $appRoot 'app-manifest.json')).LastWriteTime) {
    throw 'The installer is older than the app build: build again without -SkipBuild'
}

# ------------------------------------------------------------------ assets

$out = Join-Path $buildRoot $Tag
Write-Step "Collecting the release assets in $out"
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory -Force $out | Out-Null

Copy-Item $installerExe (Join-Path $out 'magnet-slime-setup.exe')
Copy-Item (Join-Path $appRoot 'magnet-slime-win64.zip') $out
Copy-Item (Join-Path $appRoot 'magnet-slime\slimevr.jar') $out

$components = (Get-ComponentManifest).components | Where-Object { -not ($_.PSObject.Properties['buildOnly'] -and $_.buildOnly) }
foreach ($c in $components) {
    $dir = Get-ComponentFiles -Id $c.id -CacheDir $cacheDir
    if ($c.PSObject.Properties['releaseArchive']) {
        New-Zip -SourceDir $dir -Zip (Join-Path $out $c.releaseArchive)
    }
    foreach ($f in $c.files) {
        if ($f.PSObject.Properties['release'] -and $f.release) { Copy-Item (Join-Path $dir $f.path) $out }
    }
}

$assets = @(Get-ChildItem -File $out | Sort-Object Name | ForEach-Object {
    [ordered]@{ name = $_.Name; size = $_.Length; sha256 = Get-FileSha256 $_.FullName }
})
$manifest = [ordered]@{
    name            = 'magnet-slime'
    tag             = $Tag
    version         = $version
    commit          = $commit
    repository      = "https://github.com/$Repository"
    builtAt         = (Get-Date).ToUniversalTime().ToString('o')
    electronVersion = $appManifest.electronVersion
    assets          = $assets
    components      = @($components | ForEach-Object {
        [ordered]@{
            id       = $_.id
            name     = $_.name
            version  = $_.version
            license  = $_.license
            homepage = $_.homepage
            files    = @($_.files | ForEach-Object { [ordered]@{ path = $_.path; url = $_.url; sha256 = $_.sha256 } })
        }
    })
    app             = $appManifest.files
}
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $out 'release-manifest.json'), ($manifest | ConvertTo-Json -Depth 8), $utf8)
$sums =@(Get-ChildItem -File $out | Sort-Object Name | ForEach-Object { "$(Get-FileSha256 $_.FullName)  $($_.Name)" })
[System.IO.File]::WriteAllLines((Join-Path $out 'SHA256SUMS.txt'), $sums)

# ------------------------------------------------------------------ notes

$previous = @(Invoke-Git tag --sort=-creatordate -l 'v*-mag.*' | Where-Object { $_ -and $_ -ne $Tag }) | Select-Object -First 1
$componentLines = @($components | ForEach-Object { "| $($_.name) | $($_.version) |" })
$notes = @"
magnet-slime ${Tag}: SlimeVR Server $(($version -split '-mag\.')[0]) with server-side magnetometer fusion. An unofficial fork, not affiliated with or endorsed by SlimeVR B.V.

## Install (Windows 10/11, 64-bit)

Download **magnet-slime-setup.exe** and run it. It contains everything (no downloads during setup) and replaces an installed SlimeVR of any version in place, keeping your settings and tracker configuration (``%APPDATA%\dev.slimevr.SlimeVR``). Close SteamVR first. Then turn on the magnetometer and calibrate each tracker once: [Using it](https://github.com/$Repository#using-it).

To go back to official SlimeVR, uninstall magnet-slime (settings are kept) and install SlimeVR from https://slimevr.dev/download.

**magnet-slime-win64.zip** is the same app without installing (unzip, run ``slimevr.exe``; no SteamVR driver, USB drivers or firewall rules).

## Included

| Component | Version |
|---|---|
| magnet-slime (SlimeVR Server, GUI, bindings provider) | $Tag ($($commit.Substring(0, 8))), Electron $($appManifest.electronVersion) |
$($componentLines -join "`n")

The component files are the authors' own files (the USB drivers zipped from SlimeVR-Installer); ``SHA256SUMS.txt`` and ``release-manifest.json`` list the checksums and sources. Licenses: ``licenses`` folder of the app (SlimeVR's original LICENSE-MIT and LICENSE-APACHE).
$(if ($previous) { "`nChanges since ${previous}: https://github.com/$Repository/compare/$previous...$Tag" })
"@
[System.IO.File]::WriteAllText((Join-Path $buildRoot "$Tag-release-notes.md"), $notes, $utf8)

Write-Host ''
foreach ($a in $assets) { Write-Host ("  {0,-55} {1,10:N1} MB  {2}" -f $a.name, ($a.size / 1MB), $a.sha256) }
Write-Host "  notes: $(Join-Path $buildRoot "$Tag-release-notes.md")"

# ------------------------------------------------------------------ publish

if (-not $Publish) {
    Write-Host ''
    Write-Host "Dry run: nothing published. Publish with -Publish (gh logged in, tag $Tag pushed to $Repository)."
    return
}

$gh = Find-Gh
Write-Step "Publishing $Tag on $Repository"
if ((Invoke-Quiet $gh auth status --hostname github.com) -ne 0) { throw 'gh is not logged in (gh auth login, or set GH_TOKEN)' }
if ((Invoke-Quiet $gh release view $Tag --repo $Repository) -eq 0) { throw "Release $Tag already exists on $Repository (delete it first, or upload with gh release upload --clobber)" }
$files = @(Get-ChildItem -File $out | Sort-Object Name | ForEach-Object { $_.FullName })
& $gh release create $Tag @files --repo $Repository --title "magnet-slime $Tag" --notes-file (Join-Path $buildRoot "$Tag-release-notes.md") --verify-tag --latest
if ($LASTEXITCODE -ne 0) { throw "gh release create failed (exit code $LASTEXITCODE)" }
Write-Host "Published: https://github.com/$Repository/releases/tag/$Tag"
