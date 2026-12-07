<#
.SYNOPSIS
    Installs this fork's server jar and GUI bundle into an installed SlimeVR, or restores it.

.DESCRIPTION
    Installs what tools\build-fork.ps1 built (build\magnet-slime-dist) into a SlimeVR installation:

        slimevr.jar                     the server
        resources\app.asar              the GUI
        resources\app.asar.unpacked\    files the GUI runs from outside the archive

    The Electron executable (SlimeVR.exe) and everything else stay. Before anything changes, it
    checks that:

      - the build is complete (SHA-256 of every file against its manifest);
      - SlimeVR is not running from that installation (GUI, server, bindings provider), and
        nothing from it listens on the SolarXR port 21110;
      - SlimeVR.exe is the Electron version the bundle was built with, and does not validate the
        archive's integrity (an Electron fuse), which a replaced archive would fail;
      - the installation folder is writable (Program Files needs an elevated PowerShell).

    What it replaces is backed up once into BackupDir\install-fork (backup.json lists it, with
    hashes). A backup is never overwritten: later installs keep the state from before the first
    one. Installed files are verified by hash. -Restore puts the backed-up files back (and
    removes what did not exist before), verified by hash too; the backup stays.

    Settings, devices.json and calibrations in %APPDATA%\dev.slimevr.SlimeVR are not touched.

.PARAMETER Restore
    Put back the files from before the first install.

.PARAMETER InstallDir
    The SlimeVR installation. Default: C:\Program Files (x86)\SlimeVR Server.

.PARAMETER BackupDir
    Where backups go. Default: the "backups" folder next to the checkout (A:\magnet-slime\backups).

.PARAMETER BuildDir
    The build to install. Default: build\magnet-slime-dist in this checkout.

.EXAMPLE
    # Elevated PowerShell, SlimeVR closed
    powershell -ExecutionPolicy Bypass -File tools\install-fork.ps1
    powershell -ExecutionPolicy Bypass -File tools\install-fork.ps1 -Restore
#>
[CmdletBinding()]
param(
    [switch]$Restore,
    [string]$InstallDir = 'C:\Program Files (x86)\SlimeVR Server',
    [string]$BackupDir,
    [string]$BuildDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$repo = Split-Path -Parent $PSScriptRoot
if (-not $BackupDir) { $BackupDir = Join-Path (Split-Path -Parent $repo) 'backups' }
if (-not $BuildDir) { $BuildDir = Join-Path $repo 'build\magnet-slime-dist' }
$InstallDir = [IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
$backupRoot = Join-Path $BackupDir 'install-fork'
$backupManifest = Join-Path $backupRoot 'backup.json'

# What gets replaced, relative to the installation
$items = @(
    @{ path = 'slimevr.jar'; kind = 'file' },
    @{ path = 'resources\app.asar'; kind = 'file' },
    @{ path = 'resources\app.asar.unpacked'; kind = 'dir' }
)

function Write-Step([string]$text) { Write-Host "==> $text" -ForegroundColor Cyan }

function Stop-Script([string]$text) {
    Write-Host "ERROR: $text" -ForegroundColor Red
    exit 1
}

function Get-Sha256([string]$path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant() }

# Relative path -> SHA-256 of every file of an item (one entry for a file, every file for a folder)
function Get-ItemHashes([string]$root, [string]$relative) {
    $full = Join-Path $root $relative
    $hashes = [ordered]@{}
    if (Test-Path -LiteralPath $full -PathType Leaf) {
        $hashes[$relative.Replace('\', '/')] = Get-Sha256 $full
    } elseif (Test-Path -LiteralPath $full -PathType Container) {
        Get-ChildItem -LiteralPath $full -Recurse -File | Sort-Object FullName | ForEach-Object {
            $hashes[$_.FullName.Substring($root.Length + 1).Replace('\', '/')] = Get-Sha256 $_.FullName
        }
    }
    return $hashes
}

function Test-SameHashes($expected, $actual) {
    if ($expected.Count -ne $actual.Count) { return $false }
    foreach ($key in @($expected.Keys)) {
        if (-not $actual.Contains($key) -or $actual[$key] -ne $expected[$key]) { return $false }
    }
    return $true
}

function ConvertTo-OrderedHashes($object) {
    $hashes = [ordered]@{}
    if ($null -ne $object) { foreach ($p in $object.PSObject.Properties) { $hashes[$p.Name] = $p.Value } }
    return $hashes
}

# ------------------------------------------------------------------ checks

function Test-InstallDirPath([string]$path) {
    if (-not $path) { return $false }
    $full = $path.TrimEnd('\')
    return $full.Equals($InstallDir, [StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith("$InstallDir\", [StringComparison]::OrdinalIgnoreCase)
}

function Assert-NotRunning {
    Write-Step 'Checking that SlimeVR is not running'
    $found = @()
    $processes = @(Get-CimInstance Win32_Process)
    # This script and the shells that started it may name the installation in their command line
    $own = @{}
    $id = $PID
    while ($id -and -not $own.ContainsKey([int]$id)) {
        $own[[int]$id] = $true
        $current = $id
        $process = $processes | Where-Object { $_.ProcessId -eq $current } | Select-Object -First 1
        $id = $null
        if ($process) { $id = $process.ParentProcessId }
    }
    foreach ($p in $processes) {
        if ($own.ContainsKey([int]$p.ProcessId)) { continue }
        $fromInstall = Test-InstallDirPath $p.ExecutablePath
        # A server started with another Java still names the installation's jar
        $usesJar = $p.CommandLine -and $p.CommandLine.IndexOf($InstallDir, [StringComparison]::OrdinalIgnoreCase) -ge 0
        if ($fromInstall -or $usesJar) { $found += "$($p.Name) (pid $($p.ProcessId))" }
    }
    $listeners = @(Get-NetTCPConnection -LocalPort 21110 -State Listen -ErrorAction SilentlyContinue)
    foreach ($l in $listeners) {
        $owner = Get-CimInstance Win32_Process -Filter "ProcessId = $($l.OwningProcess)"
        $path = $null
        $commandLine = $null
        if ($owner) { $path = $owner.ExecutablePath; $commandLine = $owner.CommandLine }
        if (-not $path -and -not $commandLine) {
            # Cannot tell whose server it is: better safe
            $found += "an unidentified process listening on port 21110 (pid $($l.OwningProcess))"
        } elseif ((Test-InstallDirPath $path) -or ($commandLine -and $commandLine.IndexOf($InstallDir, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
            $found += "the SlimeVR server on port 21110 (pid $($l.OwningProcess))"
        }
    }
    if ($found.Count -gt 0) {
        Stop-Script ("SlimeVR is running from $InstallDir`: " + (($found | Select-Object -Unique) -join ', ') +
            '. Close SlimeVR (tray icon > Quit) and run this again.')
    }
}

function Assert-Writable {
    $probe = Join-Path $InstallDir "resources\.magnet-slime-write-test-$PID"
    try {
        [IO.File]::WriteAllText($probe, 'x')
        Remove-Item -LiteralPath $probe -Force
    } catch {
        Stop-Script "Cannot write to $InstallDir\resources ($($_.Exception.Message)). Run this from an elevated PowerShell."
    }
}

# Reads SlimeVR.exe in chunks: the Electron version it reports and its fuse wire
function Get-ElectronInfo([string]$exe) {
    $latin1 = [Text.Encoding]::GetEncoding(28591)
    $sentinel = 'dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX'
    $versionPattern = [regex]'Electron/(\d+\.\d+\.\d+)'
    $version = $null
    $fuses = $null
    $stream = [IO.File]::Open($exe, 'Open', 'Read', 'ReadWrite')
    try {
        $chunk = New-Object byte[] (16MB)
        $carry = ''
        while (($read = $stream.Read($chunk, 0, $chunk.Length)) -gt 0) {
            $text = $carry + $latin1.GetString($chunk, 0, $read)
            if (-not $version) {
                $m = $versionPattern.Match($text)
                if ($m.Success) { $version = $m.Groups[1].Value }
            }
            if (-not $fuses) {
                $i = $text.IndexOf($sentinel, [StringComparison]::Ordinal)
                if ($i -ge 0 -and $i + $sentinel.Length + 2 -lt $text.Length) {
                    $start = $i + $sentinel.Length
                    $length = [int][char]$text[$start + 1]
                    if ($start + 2 + $length -le $text.Length) { $fuses = $text.Substring($start + 2, $length) }
                }
            }
            if ($version -and $fuses) { break }
            # Keep the end of the chunk: a match may straddle two chunks
            $carry = $text.Substring([Math]::Max(0, $text.Length - 256))
        }
    } finally { $stream.Dispose() }
    return @{ version = $version; fuses = $fuses }
}

function Assert-ElectronMatches($manifest) {
    $exe = Join-Path $InstallDir 'SlimeVR.exe'
    if (-not (Test-Path -LiteralPath $exe)) { Stop-Script "No SlimeVR.exe in $InstallDir" }
    Write-Step 'Checking the installed Electron'
    $info = Get-ElectronInfo $exe
    if (-not $info.version) { Stop-Script "Cannot read the Electron version of $exe" }
    if ($info.version -ne $manifest.electronVersion) {
        Stop-Script ("The installation runs Electron $($info.version), the GUI bundle was built for Electron " +
            "$($manifest.electronVersion): it would not fit. Install the matching SlimeVR release first.")
    }
    # Fuse 4: EnableEmbeddedAsarIntegrityValidation ('1' enabled)
    if ($info.fuses -and $info.fuses.Length -gt 4 -and $info.fuses[4] -eq '1') {
        Stop-Script "$exe validates the integrity of app.asar: a replaced archive would not start."
    }
    Write-Host "    Electron $($info.version), archive integrity not enforced"
}

function Read-BuildManifest {
    $path = Join-Path $BuildDir 'manifest.json'
    if (-not (Test-Path -LiteralPath $path)) { Stop-Script "No build in ${BuildDir}: run tools\build-fork.ps1 first" }
    $manifest = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    Write-Step "Verifying the build $($manifest.version) ($($manifest.commit))"
    if ($manifest.dirty) { Write-Host '    Built with uncommitted changes' -ForegroundColor Yellow }
    $expected = [ordered]@{}
    foreach ($f in $manifest.files) { $expected[$f.path] = $f.sha256 }
    $actual = [ordered]@{}
    foreach ($item in $items) {
        $h = Get-ItemHashes $BuildDir $item.path
        foreach ($k in @($h.Keys)) { $actual[$k] = $h[$k] }
    }
    if (-not (Test-SameHashes $expected $actual)) { Stop-Script "The build in $BuildDir does not match its manifest: build it again" }
    foreach ($p in @('slimevr.jar', 'resources/app.asar')) {
        if (-not $expected.Contains($p)) { Stop-Script "The build has no $p" }
    }
    return @{ manifest = $manifest; hashes = $expected }
}

# ------------------------------------------------------------------ backup

function Read-Backup {
    if (-not (Test-Path -LiteralPath $backupManifest)) { return $null }
    return Get-Content -Raw -LiteralPath $backupManifest | ConvertFrom-Json
}

function Save-Backup {
    $existing = Read-Backup
    $entries = [ordered]@{}
    if ($existing) {
        if (-not $existing.installDir.Equals($InstallDir, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-Script "$backupRoot holds a backup of $($existing.installDir), not of $InstallDir. Use another -BackupDir."
        }
        foreach ($e in $existing.items) { $entries[$e.path] = $e }
    }
    $added = @()
    foreach ($item in $items) {
        if ($entries.Contains($item.path)) { continue }
        $source = Join-Path $InstallDir $item.path
        $existed = Test-Path -LiteralPath $source
        $hashes = [ordered]@{}
        if ($existed) {
            $target = Join-Path $backupRoot "files\$($item.path)"
            if (Test-Path -LiteralPath $target) { Stop-Script "$target exists but is not in ${backupManifest}: check the backup by hand" }
            New-Item -ItemType Directory -Force (Split-Path -Parent $target) | Out-Null
            Copy-Item -LiteralPath $source -Destination $target -Recurse
            $hashes = Get-ItemHashes $InstallDir $item.path
            $copied = Get-ItemHashes (Join-Path $backupRoot 'files') $item.path
            if (-not (Test-SameHashes $hashes $copied)) { Stop-Script "The backup copy of $($item.path) differs from the original" }
        }
        $entries[$item.path] = [ordered]@{ path = $item.path; kind = $item.kind; existed = $existed; hashes = $hashes }
        $added += $item.path
    }
    if ($added.Count -eq 0) {
        Write-Host "    Backup from $($existing.createdAt) kept: $backupRoot"
        return
    }
    $createdAt = (Get-Date).ToString('o')
    if ($existing) { $createdAt = $existing.createdAt }
    $backup = [ordered]@{
        createdAt  = $createdAt
        installDir = $InstallDir
        items      = @($entries.Values)
    }
    New-Item -ItemType Directory -Force $backupRoot | Out-Null
    $temp = "$backupManifest.tmp"
    $backup | ConvertTo-Json -Depth 6 | Set-Content -Encoding UTF8 -LiteralPath $temp
    Move-Item -LiteralPath $temp -Destination $backupManifest -Force
    Write-Host "    Backed up $($added -join ', ') to $backupRoot"
}

# ------------------------------------------------------------------ replace

# Replaces an item of the installation with [source] (a file or a folder; $null removes it),
# through a temporary copy next to it so that a failed copy leaves the old one in place
function Set-InstallItem([string]$relative, [string]$source, $expectedHashes) {
    $target = Join-Path $InstallDir $relative
    $staging = "$target.magnet-slime-new"
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    if ($source) {
        Copy-Item -LiteralPath $source -Destination $staging -Recurse
    }
    if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
    if ($source) { Move-Item -LiteralPath $staging -Destination $target }
    $actual = Get-ItemHashes $InstallDir $relative
    if (-not (Test-SameHashes $expectedHashes $actual)) { Stop-Script "$relative does not match after copying: run with -Restore" }
}

function Select-Hashes($hashes, [string]$relative) {
    $prefix = $relative.Replace('\', '/')
    $selected = [ordered]@{}
    foreach ($k in @($hashes.Keys)) {
        if ($k -eq $prefix -or $k.StartsWith("$prefix/")) { $selected[$k] = $hashes[$k] }
    }
    return $selected
}

function Install-Fork {
    $build = Read-BuildManifest
    if (-not (Test-Path -LiteralPath $InstallDir)) { Stop-Script "No SlimeVR installation in $InstallDir" }
    Assert-NotRunning
    Assert-ElectronMatches $build.manifest
    Assert-Writable

    Write-Step 'Backing up what is replaced'
    Save-Backup

    Write-Step "Installing into $InstallDir"
    foreach ($item in $items) {
        $source = Join-Path $BuildDir $item.path
        if (-not (Test-Path -LiteralPath $source)) { $source = $null }
        Set-InstallItem $item.path $source (Select-Hashes $build.hashes $item.path)
        Write-Host "    $($item.path)"
    }
    $record = [ordered]@{
        installedAt = (Get-Date).ToString('o')
        installDir  = $InstallDir
        version     = $build.manifest.version
        commit      = $build.manifest.commit
        files       = $build.hashes
    }
    $record | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $backupRoot 'installed.json')
    Write-Host ''
    Write-Host "Installed $($build.manifest.version), verified by SHA-256. Start SlimeVR as usual." -ForegroundColor Green
    Write-Host "To undo: tools\install-fork.ps1 -Restore"
}

function Restore-Original {
    $backup = Read-Backup
    if (-not $backup) { Stop-Script "No backup in ${backupRoot}: nothing to restore" }
    if (-not $backup.installDir.Equals($InstallDir, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Script "The backup is of $($backup.installDir), not of $InstallDir"
    }
    Assert-NotRunning
    Assert-Writable

    Write-Step 'Checking the backup'
    foreach ($e in $backup.items) {
        if (-not $e.existed) { continue }
        $expected = ConvertTo-OrderedHashes $e.hashes
        $actual = Get-ItemHashes (Join-Path $backupRoot 'files') $e.path
        if (-not (Test-SameHashes $expected $actual)) { Stop-Script "The backup of $($e.path) is damaged; nothing was changed" }
    }

    Write-Step "Restoring $InstallDir as of $($backup.createdAt)"
    foreach ($e in $backup.items) {
        $source = $null
        if ($e.existed) { $source = Join-Path (Join-Path $backupRoot 'files') $e.path }
        Set-InstallItem $e.path $source (ConvertTo-OrderedHashes $e.hashes)
        if ($e.existed) { Write-Host "    $($e.path) restored" } else { Write-Host "    $($e.path) removed (did not exist before)" }
    }
    $installed = Join-Path $backupRoot 'installed.json'
    if (Test-Path -LiteralPath $installed) { Remove-Item -LiteralPath $installed -Force }
    Write-Host ''
    Write-Host 'Restored, verified by SHA-256. The backup stays in place.' -ForegroundColor Green
}

try {
    if ($Restore) { Restore-Original } else { Install-Fork }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    if (-not $Restore -and (Test-Path -LiteralPath $backupManifest)) {
        Write-Host 'The installation may be half updated: run this again, or with -Restore.' -ForegroundColor Yellow
    }
    exit 1
}
