<#
    Removes SlimeVR drivers registered as SteamVR "external drivers" (how very old SlimeVR
    installations registered the driver from their own folder). SteamVR would otherwise load
    that old driver next to the one in its drivers folder.

    Based on steamcleanexternaldrivers.ps1 of SlimeVR-Installer
    (https://github.com/SlimeVR/SlimeVR-Installer, MIT License, Copyright (c) 2021 SlimeVR).
    Changes: the OpenVR paths file and the log are parameters, the file is only rewritten when
    something was removed.
#>
[CmdletBinding(PositionalBinding = $false)]
param (
    [string]$OpenVrConfigPath = "$env:LOCALAPPDATA\openvr\openvrpaths.vrpath",
    [string]$LogFile
)

$ErrorActionPreference = 'Stop'

function Write-Log([string]$Message) {
    Write-Host $Message
    if ($LogFile) { Add-Content -LiteralPath $LogFile -Value $Message -Encoding Unicode }
}

try {
    if (-not (Test-Path -LiteralPath $OpenVrConfigPath)) {
        Write-Log "OpenVR config not found at '$OpenVrConfigPath'. Skipping external driver prune."
        exit 0
    }
    $config = Get-Content -LiteralPath $OpenVrConfigPath -Encoding UTF8 | Out-String | ConvertFrom-Json
    Write-Log "Checking external drivers in '$OpenVrConfigPath' for old SlimeVR drivers..."
    if (-not ($config.PSObject.Properties['external_drivers'] -and $config.external_drivers)) {
        Write-Log 'No external drivers registered.'
        exit 0
    }
    $kept = @()
    $removed = 0
    foreach ($path in $config.external_drivers) {
        $manifestPath = Join-Path $path 'driver.vrdrivermanifest'
        if (-not (Test-Path -LiteralPath $manifestPath)) {
            Write-Log "VR driver path '$path' has no manifest."
            $kept += $path
            continue
        }
        $manifest = Get-Content -LiteralPath $manifestPath -Encoding UTF8 | Out-String | ConvertFrom-Json
        if ($manifest.name -eq 'SlimeVR') {
            Write-Log "Found external SlimeVR driver in '$path'. Removing..."
            $removed++
            continue
        }
        $kept += $path
    }
    if ($removed -eq 0) {
        Write-Log 'No old SlimeVR driver registered.'
        exit 0
    }
    if ($kept.Count -eq 0) { $config.external_drivers = $null } else { $config.external_drivers = $kept }
    [System.IO.File]::WriteAllLines($OpenVrConfigPath, (ConvertTo-Json -InputObject $config -Compress))
    Write-Log "Updated OpenVR config at '$OpenVrConfigPath'"
    exit 0
} catch {
    Write-Log "Could not check SteamVR's external drivers: $_"
    exit 1
}
