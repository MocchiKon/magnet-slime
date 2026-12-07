<#
.SYNOPSIS
    Builds this fork for an installed SlimeVR: the server jar and the GUI bundle (app.asar).

.DESCRIPTION
    Runs from the repository checkout and writes everything tools\install-fork.ps1 installs to
    build\magnet-slime-dist (git-ignored):

        slimevr.jar                     the server
        resources\app.asar              the GUI (Electron main, preload and renderer, node modules)
        resources\app.asar.unpacked\    files the GUI runs from outside the archive
        manifest.json                   commit, versions and SHA-256 of every file

    The GUI bundle drops into an installation whose SlimeVR.exe is the same Electron version as
    the one this checkout builds with (checked by install-fork.ps1). Only the archive is
    replaced, not the Electron executable.

    Tools and caches stay in the tools folder next to the checkout (A:\magnet-slime\tools by
    default): pnpm is installed there with npm (Node.js must be installed), and the pnpm store,
    the pnpm, npm and Electron download caches live there too. Nothing is installed system-wide.
    Gradle uses its usual user home (~\.gradle) like any build of this repository.

.PARAMETER ToolsDir
    Folder for pnpm and the caches. Default: the "tools" folder next to the checkout.

.PARAMETER SkipChecks
    Skip spotlessCheck, the server tests, the GUI lint and the GUI unit tests (they run by default).

.PARAMETER SkipServer
    Do not rebuild the server jar (the last one built is used).

.PARAMETER SkipGui
    Do not rebuild the GUI bundle (the last one packaged is used).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\build-fork.ps1
#>
[CmdletBinding()]
param(
    [string]$ToolsDir,
    [switch]$SkipChecks,
    [switch]$SkipServer,
    [switch]$SkipGui
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$repo = Split-Path -Parent $PSScriptRoot
if (-not $ToolsDir) { $ToolsDir = Join-Path (Split-Path -Parent $repo) 'tools' }
$dist = Join-Path $repo 'build\magnet-slime-dist'
$guiElectron = Join-Path $repo 'gui\electron'
$unpackedApp = Join-Path $guiElectron 'dist\artifacts\win\win-unpacked'

function Write-Step([string]$text) { Write-Host "==> $text" -ForegroundColor Cyan }

function Invoke-Native([string]$what, [scriptblock]$command) {
    & $command
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

function Get-Sha256([string]$path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant() }

# git's own messages (no tag found...) must not stop the script: Windows PowerShell turns redirected
# native stderr into errors
function Invoke-Git {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & git -C $repo @args 2>$null } finally { $ErrorActionPreference = $saved }
}

$script:pnpm = $null

# ------------------------------------------------------------------ tools

function Initialize-Tools {
    New-Item -ItemType Directory -Force $ToolsDir | Out-Null
    $packageManager = (Get-Content -Raw (Join-Path $repo 'package.json') | ConvertFrom-Json).packageManager
    if ($packageManager -notmatch '^pnpm@(.+)$') { throw "package.json names no pnpm version ($packageManager)" }
    $pnpmVersion = $Matches[1]
    $pnpmPrefix = Join-Path $ToolsDir 'node\pnpm'
    $pnpmBin = Join-Path $pnpmPrefix 'node_modules\.bin'

    $env:npm_config_cache = Join-Path $ToolsDir 'npm-cache'
    $env:npm_config_update_notifier = 'false'
    $env:pnpm_config_store_dir = Join-Path $ToolsDir 'pnpm-store'
    $env:pnpm_config_cache_dir = Join-Path $ToolsDir 'pnpm-cache'
    $env:pnpm_config_state_dir = Join-Path $ToolsDir 'pnpm-state'
    $env:ELECTRON_CACHE = Join-Path $ToolsDir 'electron-cache'
    $env:electron_config_cache = $env:ELECTRON_CACHE
    $env:ELECTRON_BUILDER_CACHE = Join-Path $ToolsDir 'electron-builder-cache'
    # Git hooks: the install would point the shared git config at .husky
    $env:HUSKY = '0'
    # Only needed to upload source maps to upstream's Sentry
    $env:SENTRYCLI_SKIP_DOWNLOAD = '1'

    $script:pnpm = Join-Path $pnpmBin 'pnpm.cmd'
    $installed = $null
    if (Test-Path $script:pnpm) { $installed = & $script:pnpm --version }
    if ($installed -ne $pnpmVersion) {
        Write-Step "Installing pnpm $pnpmVersion into $pnpmPrefix"
        if (-not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) { throw 'npm not found: install Node.js first' }
        Invoke-Native 'npm install pnpm' { npm.cmd install --prefix $pnpmPrefix --no-fund --no-audit "pnpm@$pnpmVersion" }
    }
    # Scripts of the workspace call pnpm themselves
    $env:PATH = "$pnpmBin;$env:PATH"
}

# ------------------------------------------------------------------ server

function Build-Server {
    Push-Location $repo
    try {
        $tasks = @(':server:desktop:shadowJar')
        if (-not $SkipChecks) { $tasks = @('spotlessCheck', ':server:core:jvmTest') + $tasks }
        Write-Step "Gradle: $($tasks -join ' ')"
        Invoke-Native 'Gradle' { & .\gradlew.bat @tasks --console=plain }
    } finally { Pop-Location }
}

# ------------------------------------------------------------------ GUI

function Build-Gui {
    Push-Location $repo
    try {
        Write-Step 'pnpm install'
        Invoke-Native 'pnpm install' { & $script:pnpm install --frozen-lockfile }
        if (-not $SkipChecks) {
            Write-Step 'GUI lint (as CI)'
            Invoke-Native 'pnpm run lint' { & $script:pnpm run lint }
            Write-Step 'GUI unit tests'
            Invoke-Native 'pnpm run test' { & $script:pnpm --filter '@slimevr/gui-app' run test }
        }
        Write-Step 'GUI build'
        Invoke-Native 'pnpm run build' { & $script:pnpm run build }
    } finally { Pop-Location }

    # Source maps are uploaded to Sentry (and deleted) by upstream's CI, the bundle report is a
    # build by-product: neither belongs in the archive
    Get-ChildItem -Recurse -Filter '*.map' (Join-Path $guiElectron 'out') | Remove-Item -Force
    $stats = Join-Path $repo 'gui\app\stats.html'
    if (Test-Path $stats) { Remove-Item -Force $stats }

    Push-Location $guiElectron
    try {
        Write-Step 'Packaging the GUI (electron-builder, unpacked Windows app)'
        if (Test-Path $unpackedApp) { Remove-Item -Recurse -Force $unpackedApp }
        $version = Get-BundleVersion
        Invoke-Native 'electron-builder' {
            & $script:pnpm exec electron-builder --win --x64 --dir --publish never `
                "--config.extraMetadata.version=$version" `
                "--config.electronDownload.cache=$env:ELECTRON_CACHE"
        }
    } finally { Pop-Location }
}

function Get-BundleVersion {
    # The upstream release the checkout is based on, marked as this fork's build
    $tag = Invoke-Git describe --tags --abbrev=0 --match 'v*'
    $commit = Invoke-Git rev-parse --short=8 HEAD
    $base = '0.0.0'
    if ($tag -match '^v(\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?)$') { $base = $Matches[1] }
    return "$base+magnet-slime.$commit"
}

# ------------------------------------------------------------------ output

function Copy-Dist {
    Write-Step "Collecting the build in $dist"
    $jar = Join-Path $repo 'server\desktop\build\libs\slimevr.jar'
    $asar = Join-Path $unpackedApp 'resources\app.asar'
    $unpacked = Join-Path $unpackedApp 'resources\app.asar.unpacked'
    foreach ($p in @($jar, $asar)) { if (-not (Test-Path $p)) { throw "Missing build output $p" } }

    if (Test-Path $dist) { Remove-Item -Recurse -Force $dist }
    New-Item -ItemType Directory -Force (Join-Path $dist 'resources') | Out-Null
    Copy-Item $jar (Join-Path $dist 'slimevr.jar')
    Copy-Item $asar (Join-Path $dist 'resources\app.asar')
    if (Test-Path $unpacked) { Copy-Item -Recurse $unpacked (Join-Path $dist 'resources\app.asar.unpacked') }

    $files = @(Get-ChildItem -Recurse -File $dist | Sort-Object FullName | ForEach-Object {
        [ordered]@{
            path   = $_.FullName.Substring($dist.Length + 1).Replace('\', '/')
            size   = $_.Length
            sha256 = Get-Sha256 $_.FullName
        }
    })
    $electronVersion = (Get-Content -Raw (Join-Path $guiElectron 'node_modules\electron\package.json') | ConvertFrom-Json).version
    $dirty = [bool](Invoke-Git status --porcelain --untracked-files=no)
    $manifest = [ordered]@{
        builtAt         = (Get-Date).ToString('o')
        commit          = Invoke-Git rev-parse HEAD
        dirty           = $dirty
        version         = Get-BundleVersion
        electronVersion = $electronVersion
        files           = $files
    }
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 (Join-Path $dist 'manifest.json')

    Write-Host ''
    Write-Host "Built $($manifest.version) (Electron $electronVersion) from $($manifest.commit)$(if ($dirty) { ' with uncommitted changes' })"
    foreach ($f in $files) { Write-Host ("  {0,-70} {1}" -f $f.path, $f.sha256) }
    Write-Host ''
    Write-Host 'Install it with tools\install-fork.ps1 (SlimeVR closed, from an elevated PowerShell).'
}

Initialize-Tools
if (-not $SkipServer) { Build-Server }
if (-not $SkipGui) { Build-Gui }
Copy-Dist
