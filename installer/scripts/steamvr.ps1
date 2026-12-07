<#
    Installs or removes the SlimeVR driver in SteamVR's drivers folder.

    Based on steamvr.ps1 of SlimeVR-Installer (https://github.com/SlimeVR/SlimeVR-Installer,
    MIT License, Copyright (c) 2021 SlimeVR). Changes: distinct exit codes, an explicit SteamVR
    folder, both libraryfolders.vdf locations, no failure when steamvr.vrsettings is missing,
    a log file.

    Exit codes: 0 done, 1 failed (SteamVR running, files locked, disk full...), 2 SteamVR not found.
#>
[CmdletBinding(PositionalBinding = $false)]
param (
    # Steam's folder (registry HKLM\SOFTWARE\WOW6432Node\Valve\Steam InstallPath)
    [string]$SteamPath,
    # SteamVR's folder; skips the search through the Steam libraries
    [string]$SteamVRPath,
    # The driver folder to install (...\slimevr); on -Uninstall only its name is used
    [string]$DriverPath = 'slimevr',
    [switch]$Uninstall,
    [string]$LogFile
)

$ErrorActionPreference = 'Stop'

function Write-Log([string]$Message) {
    Write-Host $Message
    if ($LogFile) { Add-Content -LiteralPath $LogFile -Value $Message -Encoding Unicode }
}

# Required for System.Web.Script.Serialization.JavaScriptSerializer
[void][System.Reflection.Assembly]::LoadWithPartialName('System.Web.Extensions')

function Find-SteamVR {
    if ($SteamVRPath) {
        if (Test-Path -LiteralPath (Join-Path $SteamVRPath 'bin')) { return $SteamVRPath }
        Write-Log "`"$SteamVRPath`" is not a SteamVR folder (it has no bin folder)."
        return $null
    }
    if (-not $SteamPath) { return $null }
    $candidates = @("$SteamPath\steamapps\common\SteamVR")
    foreach ($vdf in @("$SteamPath\steamapps\libraryfolders.vdf", "$SteamPath\config\libraryfolders.vdf")) {
        if (-not (Test-Path -LiteralPath $vdf)) { continue }
        $found = Select-String -LiteralPath $vdf -Pattern '"path"\s+"(.+?)"' -AllMatches
        foreach ($match in $found.Matches) {
            $library = $match.Groups[1].Value -replace '\\\\', '\'
            $candidates += "$library\steamapps\common\SteamVR"
        }
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath "$candidate\bin") { return $candidate }
    }
    return $null
}

# Remove SlimeVR's trackers and its driver settings from SteamVR's settings (as the official
# uninstaller does)
function Remove-TrackerSettings {
    if (-not $SteamPath) { return }
    $settingsPath = "$SteamPath\config\steamvr.vrsettings"
    if (-not (Test-Path -LiteralPath $settingsPath)) {
        Write-Log "No SteamVR settings at `"$settingsPath`"."
        return
    }
    Write-Log "Removing SlimeVR trackers from `"$settingsPath`""
    $content = Get-Content -LiteralPath $settingsPath -Encoding UTF8 | Out-String
    $json = New-Object -TypeName 'System.Web.Script.Serialization.JavaScriptSerializer' -Property @{ MaxJsonLength = [System.Int32]::MaxValue }
    $settings = $json.DeserializeObject($content)
    [void]$settings.Remove('driver_SlimeVR')
    if ($settings.ContainsKey('trackers') -and $settings['trackers'] -and $settings['trackers'].Count) {
        $trackers = New-Object -TypeName 'System.Collections.Generic.Dictionary[[string], [object]]'
        foreach ($tracker in $settings['trackers'].GetEnumerator()) {
            if ($tracker.Key -match '^/devices/slimevr/') { continue }
            $trackers[$tracker.Key] = $tracker.Value
        }
        [void]$settings.Remove('trackers')
        $settings.Add('trackers', $trackers)
    }
    [System.IO.File]::WriteAllLines($settingsPath, $json.Serialize($settings))
}

try {
    if ($Uninstall) {
        try { Remove-TrackerSettings } catch { Write-Log "Could not update SteamVR's settings: $_" }
    }

    Write-Log 'Looking for SteamVR...'
    $steamVR = Find-SteamVR
    if (-not $steamVR) {
        Write-Log 'SteamVR was not found.'
        exit 2
    }
    $driverFolder = Split-Path -Path $DriverPath -Leaf
    $target = Join-Path $steamVR "drivers\$driverFolder"
    if (Test-Path -LiteralPath $target) {
        try {
            Remove-Item -Recurse -Force -LiteralPath $target
        } catch {
            Write-Log "Could not remove the old SlimeVR driver in `"$target`": $($_.Exception.Message) Make sure SteamVR is closed."
            exit 1
        }
    }
    if ($Uninstall) {
        Write-Log "Removed the SlimeVR driver from `"$target`""
        exit 0
    }
    try {
        Copy-Item -Recurse -Force -LiteralPath $DriverPath -Destination (Join-Path $steamVR 'drivers')
    } catch {
        Write-Log "Could not copy the SlimeVR driver to `"$target`": $($_.Exception.Message) Make sure SteamVR is closed and there is enough free disk space."
        exit 1
    }
    if (-not (Test-Path -LiteralPath "$target\driver.vrdrivermanifest")) {
        Write-Log "The SlimeVR driver in `"$target`" is incomplete."
        exit 1
    }
    Write-Log "Installed the SlimeVR driver to `"$target`""
    exit 0
} catch {
    Write-Log "SteamVR driver step failed: $_"
    exit 1
}
