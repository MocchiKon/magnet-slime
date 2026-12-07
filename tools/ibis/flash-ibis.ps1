<#
.SYNOPSIS
    Backs up and flashes a VYRO Ibis V2 ("Chrysalis") tracker with the raw magnetometer
    firmware, or puts a backup back.

.DESCRIPTION
    For SlimeVR-Tracker-nRF 0.6.9 trackers (ProMicro nRF52840, ICM-45686 with a QMC6309
    magnetometer) that work with the 0.6.9 receiver. One tracker at a time, over USB.

    1. Finds the tracker by its USB id (VID 1209 / PID 7692). The receiver (PID 7690) is
       never opened. If several trackers are plugged in, it asks which.
    2. Reads the tracker's "info" (address, firmware, magnetometer) and asks before changing
       anything.
    3. Sends "dfu": the tracker restarts into its bootloader and a drive SLIMENRFTRK appears.
    4. Checks INFO_UF2.TXT (bootloader, board), then copies CURRENT.UF2 and INFO_UF2.TXT
       into %USERPROFILE%\Ibis-tracker-backups\<address>\<date-time>\, each read twice and
       compared.
    5. Copies the firmware image onto the drive, waits for the tracker to restart and
       prints "info" and "magstat" with a verdict.

    Pairing and calibration are kept: they are stored where a UF2 file cannot write.

.PARAMETER Image
    Firmware image (.uf2) to flash. Default: the daily-use image next to this script in
    firmware\.

.PARAMETER Restore
    A backup folder made by this script (it holds CURRENT.UF2). Flashes that backup.

.PARAMETER Check
    Only reads "info" and "magstat" from the tracker and prints the verdict. Changes nothing.

.PARAMETER DryRun
    Prints every step with what it would do. Opens no serial port and writes nothing.

.PARAMETER BackupRoot
    Where backups go. Default: %USERPROFILE%\Ibis-tracker-backups.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\flash-ibis.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\flash-ibis.ps1 -Check

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\flash-ibis.ps1 -Restore "$env:USERPROFILE\Ibis-tracker-backups\AABBCCDDEEFF\2026-12-07_14-30-00"
#>
[CmdletBinding(DefaultParameterSetName = 'Flash')]
param(
    [Parameter(ParameterSetName = 'Flash')]
    [string]$Image,

    [Parameter(ParameterSetName = 'Restore', Mandatory = $true)]
    [string]$Restore,

    [Parameter(ParameterSetName = 'Check', Mandatory = $true)]
    [switch]$Check,

    [switch]$DryRun,

    [string]$BackupRoot = (Join-Path $env:USERPROFILE 'Ibis-tracker-backups')
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------------------

$script:IbisScriptPath = $MyInvocation.MyCommand.Path
$script:IbisDefaultImage = 'mag-0.6.9_add3ed9_daily.uf2'
$script:IbisTrackerId = 'VID_1209&PID_7692'          # tracker firmware running (console)
$script:IbisReceiverId = 'VID_1209&PID_7690'         # receiver: never opened
$script:IbisBootloaderId = 'VID_239A&PID_00B3'       # tracker in bootloader mode
$script:IbisDriveLabel = 'SLIMENRFTRK'
$script:IbisBoardId = 'nRF52840-SlimeNRFTracker-ProMicro'
$script:IbisTarget = 'promicro_uf2/nrf52840/chrysalis'
$script:IbisImu = 'ICM-45686'
$script:IbisVersionPrefix = '0.6.9'
$script:IbisReadOnlyCommands = @('info', 'magstat', 'uptime')
# UF2: families the SlimeVR nRF52840 bootloader takes, and the application area it lets a
# UF2 file write (the settings with pairing and calibration and the bootloader lie above it)
$script:IbisUf2Families = @([Convert]::ToUInt32('ADA52840', 16), [Convert]::ToUInt32('239A00B3', 16))
$script:IbisAppStart = 0x1000
$script:IbisAppEnd = 0xEA000
$script:IbisWaitDeviceSeconds = 60
$script:IbisWaitBootloaderSeconds = 30
$script:IbisWaitRestartSeconds = 60
$script:IbisSettleSeconds = 6        # after a restart: sensor and magnetometer setup

$script:IbisLog = New-Object System.Collections.Generic.List[string]

# ---------------------------------------------------------------------------------------
# Output and input (kept small so that tests can replace them)
# ---------------------------------------------------------------------------------------

function Write-IbisLine {
    param([string]$Text = '', [string]$Color = '')
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
    $script:IbisLog.Add($Text)
}

function Write-IbisStep { param([string]$Text) Write-IbisLine ''; Write-IbisLine "== $Text" 'Cyan' }
function Write-IbisOk { param([string]$Text) Write-IbisLine $Text 'Green' }
function Write-IbisWarn { param([string]$Text) Write-IbisLine $Text 'Yellow' }
function Write-IbisFail { param([string]$Text) Write-IbisLine $Text 'Red' }
function Write-IbisDry { param([string]$Text) Write-IbisLine "[dry run] $Text" 'DarkYellow' }

function Read-IbisAnswer {
    param([string]$Prompt)
    $answer = Read-Host $Prompt
    $script:IbisLog.Add("$Prompt $answer")
    $answer
}

function Confirm-Ibis {
    param([string]$Question)
    $a = Read-IbisAnswer "$Question Type y and press Enter to continue, anything else stops"
    ($a -ne $null) -and ($a.Trim() -match '^(y|yes)$')
}

function Wait-IbisMs { param([int]$Milliseconds) Start-Sleep -Milliseconds $Milliseconds }

function Get-IbisTimestamp { Get-Date -Format 'yyyy-MM-dd_HH-mm-ss' }

# ---------------------------------------------------------------------------------------
# Firmware images
# ---------------------------------------------------------------------------------------

function Get-IbisSha256 {
    param([string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant()
}

function Get-IbisBytesSha256 {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '').ToUpperInvariant() }
    finally { $sha.Dispose() }
}

# Parses a UF2 file and returns what the checks need. Throws if it is not a UF2 file.
function Read-IbisUf2 {
    param([Parameter(Mandatory = $true)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -eq 0 -or ($bytes.Length % 512) -ne 0) {
        throw "$Path is not a UF2 file (its size, $($bytes.Length) bytes, is not a multiple of 512)."
    }
    $magic0 = [Convert]::ToUInt32('0A324655', 16)
    $magic1 = [Convert]::ToUInt32('9E5D5157', 16)
    $magicEnd = [Convert]::ToUInt32('0AB16F30', 16)
    $count = $bytes.Length / 512
    $families = @{}
    $low = [uint64]::MaxValue
    $high = [uint64]0
    $flagsOk = $true
    $payload = New-Object System.IO.MemoryStream
    for ($i = 0; $i -lt $count; $i++) {
        $o = $i * 512
        if ([BitConverter]::ToUInt32($bytes, $o) -ne $magic0 -or [BitConverter]::ToUInt32($bytes, $o + 4) -ne $magic1 -or [BitConverter]::ToUInt32($bytes, $o + 508) -ne $magicEnd) {
            throw "$Path is not a UF2 file (block $i has no UF2 markers)."
        }
        $flags = [BitConverter]::ToUInt32($bytes, $o + 8)
        $addr = [uint64][BitConverter]::ToUInt32($bytes, $o + 12)
        $size = [BitConverter]::ToUInt32($bytes, $o + 16)
        $blockNo = [BitConverter]::ToUInt32($bytes, $o + 20)
        $numBlocks = [BitConverter]::ToUInt32($bytes, $o + 24)
        $family = [BitConverter]::ToUInt32($bytes, $o + 28)
        if ($size -gt 476 -or $blockNo -ne $i -or $numBlocks -ne $count) {
            throw "$Path is damaged (block ${i}: size $size, number $blockNo of $numBlocks, expected $count blocks)."
        }
        if (($flags -band 0x2000) -eq 0 -or ($flags -band 0x1) -ne 0) { $flagsOk = $false }
        $families[$family] = $true
        if ($addr -lt $low) { $low = $addr }
        if ($addr + $size -gt $high) { $high = $addr + $size }
        $payload.Write($bytes, $o + 32, [int]$size)
    }
    $text = [System.Text.Encoding]::GetEncoding(28591).GetString($payload.ToArray())
    $version = $null; $commit = $null
    if ($text -match 'SlimeVR-Tracker-nRF (\S+) \(Commit ([0-9a-fA-F]{7,40})') { $version = $Matches[1]; $commit = $Matches[2].ToLowerInvariant() }
    [pscustomobject]@{
        Path         = $Path
        Name         = Split-Path -Leaf $Path
        Size         = $bytes.Length
        Sha256       = Get-IbisBytesSha256 $bytes
        Blocks       = $count
        Families     = @($families.Keys)
        FlagsOk      = $flagsOk
        Low          = $low
        High         = $high
        Version      = $version
        Commit       = $commit
        ForChrysalis = $text.Contains($script:IbisTarget)
        RawMagStream = $text.Contains('Raw stream: %s')
    }
}

# Returns the reasons an image must not be flashed onto an Ibis tracker (none: it may).
function Test-IbisImage {
    param([Parameter(Mandatory = $true)]$Uf2)
    $problems = @()
    foreach ($f in $Uf2.Families) {
        if ($script:IbisUf2Families -notcontains $f) { $problems += ('it is for another chip family (0x{0:X8})' -f $f) }
    }
    if (-not $Uf2.FlagsOk) { $problems += 'it has blocks that are not meant for the main flash' }
    if ($Uf2.Low -lt $script:IbisAppStart -or $Uf2.High -gt $script:IbisAppEnd) {
        $problems += ('it writes 0x{0:X} to 0x{1:X}, outside the application area 0x{2:X} to 0x{3:X}' -f $Uf2.Low, $Uf2.High, $script:IbisAppStart, $script:IbisAppEnd)
    }
    if (-not $Uf2.ForChrysalis) { $problems += "it is not built for the Chrysalis board ($script:IbisTarget)" }
    if (-not $Uf2.Version) { $problems += 'it does not look like SlimeVR-Tracker-nRF firmware' }
    $problems
}

# SHA-256 listed for an image in the SHA256SUMS file next to it, or $null.
function Get-IbisListedHash {
    param([string]$ImagePath)
    $sums = Join-Path (Split-Path -Parent $ImagePath) 'SHA256SUMS'
    if (-not (Test-Path -LiteralPath $sums)) { return $null }
    $leaf = Split-Path -Leaf $ImagePath
    foreach ($line in (Get-Content -LiteralPath $sums)) {
        if ($line -match '^([0-9a-fA-F]{64}) [ *](.+?)\s*$' -and $Matches[2] -eq $leaf) { return $Matches[1].ToUpperInvariant() }
    }
    $null
}

# ---------------------------------------------------------------------------------------
# USB devices (read-only enumeration)
# ---------------------------------------------------------------------------------------

function Get-IbisPnpParent {
    param([string]$InstanceId)
    try { [string](Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data }
    catch { $null }
}

function Get-IbisCleanSerial {
    param([string]$Serial)
    # Windows makes up an id with '&' when a device has no usable serial number
    if (-not $Serial -or $Serial.Contains('&')) { return $null }
    $Serial.ToUpperInvariant()
}

# Trackers, receivers and trackers in bootloader mode on USB:
# objects with Kind (Tracker, Receiver, Bootloader), Port (COMn or $null), Serial (or $null).
function Get-IbisUsbDevices {
    $found = New-Object System.Collections.Generic.List[object]
    $entities = @(Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object {
            $_.DeviceID -and $_.DeviceID -match ('^USB\\(' + [regex]::Escape($script:IbisTrackerId) + '|' + [regex]::Escape($script:IbisReceiverId) + '|' + [regex]::Escape($script:IbisBootloaderId) + ')')
        })
    foreach ($e in $entities) {
        $id = [string]$e.DeviceID
        if ($id -match ('^USB\\' + [regex]::Escape($script:IbisBootloaderId) + '\\([^\\]+)$')) {
            $found.Add([pscustomobject]@{ Kind = 'Bootloader'; Port = $null; Serial = (Get-IbisCleanSerial $Matches[1]); InstanceId = $id })
            continue
        }
        if ($id -match [regex]::Escape($script:IbisBootloaderId)) { continue }
        $kind = if ($id -match [regex]::Escape($script:IbisTrackerId)) { 'Tracker' } else { 'Receiver' }
        $port = $null
        if ([string]$e.Name -match '\((COM\d+)\)') { $port = $Matches[1] }
        elseif ([string]$e.PNPClass -eq 'Ports') {
            try { $port = [string](Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Enum\$id\Device Parameters" -Name PortName -ErrorAction Stop).PortName } catch { $port = $null }
        }
        if (-not $port) { continue }   # only the serial console interface of each device
        $serial = $null
        $pattern = '^USB\\VID_1209&PID_769[02]\\([^\\]+)$'
        if ($id -match $pattern) { $serial = $Matches[1] }      # not a composite device
        else {
            $parent = Get-IbisPnpParent $id
            if ($parent -and $parent -match $pattern) { $serial = $Matches[1] }
        }
        $found.Add([pscustomobject]@{ Kind = $kind; Port = $port; Serial = (Get-IbisCleanSerial $serial); InstanceId = $id })
    }
    $found.ToArray()   # callers wrap the result in @()
}

# Drive letters ("E:") of volumes named SLIMENRFTRK.
function Get-IbisBootDrives {
    $drives = @()
    try {
        $drives = @(Get-Volume -ErrorAction Stop | Where-Object { $_.DriveLetter -and $_.FileSystemLabel -eq $script:IbisDriveLabel } | ForEach-Object { "$($_.DriveLetter):" })
    }
    catch {
        $drives = @(Get-CimInstance Win32_LogicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.VolumeName -eq $script:IbisDriveLabel } | ForEach-Object { [string]$_.DeviceID })
    }
    $drives   # callers wrap the result in @()
}

function Get-IbisDeviceLabel {
    param($Device)
    $serial = if ($Device.Serial) { $Device.Serial } else { 'unknown' }
    if ($Device.Port) { "$($Device.Port), USB serial $serial" } else { "USB serial $serial" }
}

# ---------------------------------------------------------------------------------------
# Tracker console (only ever opened on a tracker, never on the receiver)
# ---------------------------------------------------------------------------------------

function Assert-IbisTracker {
    param($Device)
    if (-not $Device -or $Device.Kind -ne 'Tracker' -or -not $Device.Port) {
        throw 'Internal error: a serial port was about to be opened on something that is not a tracker. Stopped.'
    }
}

function New-IbisSerialPort {
    param([string]$Port)
    $sp = New-Object System.IO.Ports.SerialPort $Port, 115200, 'None', 8, 'One'
    $sp.DtrEnable = $true
    $sp.RtsEnable = $true
    $sp.ReadTimeout = 500
    $sp.WriteTimeout = 1000
    $sp
}

function Open-IbisSerialPort {
    param($SerialPort)
    try { $SerialPort.Open() }
    catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        if ($inner -is [System.UnauthorizedAccessException]) {
            throw "$($SerialPort.PortName) is in use by another program (for example a serial console in SlimeVR, Arduino or a terminal). Close it and run the script again."
        }
        throw "$($SerialPort.PortName) could not be opened: $($inner.Message) Is the cable still plugged in?"
    }
}

function Close-IbisSerialPort {
    param($SerialPort)
    try { if ($SerialPort.IsOpen) { $SerialPort.Close() } } catch { }
    try { $SerialPort.Dispose() } catch { }
}

# Collects what the tracker prints until it has been quiet for half a second.
function Read-IbisSerialReply {
    param($SerialPort)
    $sb = New-Object System.Text.StringBuilder
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $last = -1
    while ($watch.ElapsedMilliseconds -lt 5000) {
        Start-Sleep -Milliseconds 100
        $chunk = $SerialPort.ReadExisting()
        if ($chunk) { [void]$sb.Append($chunk); $last = $watch.ElapsedMilliseconds }
        elseif ($last -ge 0 -and ($watch.ElapsedMilliseconds - $last) -ge 500) { break }
    }
    ($sb.ToString() -replace ([string][char]27 + '\[[0-9;]*[A-Za-z]'), '')
}

# Sends read-only console commands; returns a hashtable command -> answer.
function Invoke-IbisConsole {
    param([Parameter(Mandatory = $true)]$Device, [Parameter(Mandatory = $true)][string[]]$Commands)
    Assert-IbisTracker $Device
    foreach ($c in $Commands) {
        if ($script:IbisReadOnlyCommands -notcontains $c) { throw "Internal error: '$c' is not a read-only console command. Stopped." }
    }
    $sp = New-IbisSerialPort $Device.Port
    Open-IbisSerialPort $sp
    try {
        Start-Sleep -Milliseconds 400
        [void]$sp.ReadExisting()
        $answers = @{}
        foreach ($c in $Commands) {
            $sp.Write("$c`r`n")
            $answers[$c] = Read-IbisSerialReply $sp
        }
        $answers
    }
    finally { Close-IbisSerialPort $sp }
}

# Sends "dfu": the tracker restarts into its UF2 bootloader.
function Send-IbisDfu {
    param([Parameter(Mandatory = $true)]$Device)
    Assert-IbisTracker $Device
    $sp = New-IbisSerialPort $Device.Port
    Open-IbisSerialPort $sp
    try {
        Start-Sleep -Milliseconds 300
        [void]$sp.ReadExisting()
        try { $sp.Write("dfu`r`n") } catch { Write-IbisWarn "Writing to $($Device.Port) ended with: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 500
    }
    finally { Close-IbisSerialPort $sp }
}

# ---------------------------------------------------------------------------------------
# Reading what the tracker says
# ---------------------------------------------------------------------------------------

function Get-IbisField {
    param([string]$Text, [string]$Label)
    if ($Text -match ('(?m)^' + [regex]::Escape($Label) + ':[ \t]*([^\r\n]*)')) { return $Matches[1].Trim() }
    $null
}

function ConvertFrom-IbisInfo {
    param([string]$Text)
    $firmware = $null; $version = $null; $commit = $null
    if ($Text -match '(?m)^(SlimeVR-Tracker-nRF[^\r\n]*)') { $firmware = $Matches[1].Trim() }
    if ($firmware -and $firmware -match '^SlimeVR-Tracker-nRF (\S+) \(Commit ([0-9a-fA-F]+)') { $version = $Matches[1]; $commit = $Matches[2].ToLowerInvariant() }
    $address = Get-IbisField $Text 'Device address'
    if ($address -and $address -notmatch '^[0-9A-Fa-f]{12}$') { $address = $null }
    [pscustomobject]@{
        Firmware     = $firmware
        Version      = $version
        Commit       = $commit
        Target       = Get-IbisField $Text 'Target'
        Imu          = Get-IbisField $Text 'IMU'
        Magnetometer = Get-IbisField $Text 'Magnetometer'
        TrackerId    = Get-IbisField $Text 'Tracker ID'
        Address      = if ($address) { $address.ToUpperInvariant() } else { $null }
        Receiver     = Get-IbisField $Text 'Receiver address'
    }
}

# Verdict on the magnetometer from "magstat" (or "info", which holds the same lines).
function Get-IbisMagVerdict {
    param([string]$Text)
    $detected = Get-IbisField $Text 'Magnetometer detected'
    $stream = Get-IbisField $Text 'Raw stream'
    $selftest = $null
    if ($Text -match 'configuration (-?\d+), self-test (-?\d+)') { $selftest = [int]$Matches[2] }
    $reads = $null; $failed = $null
    if ($Text -match 'Raw stream reads: (\d+), failed: (\d+)') { $reads = [int64]$Matches[1]; $failed = [int64]$Matches[2] }
    $again = 'Press the tracker''s button once (it restarts), wait 10 seconds and check again with: flash-ibis.ps1 -Check'

    if ($stream -and $stream -match '^not built') {
        return [pscustomobject]@{ Ok = $false; Text = 'Magnetometer: this firmware has no raw magnetometer stream.'; Advice = $null }
    }
    if (-not $detected) {
        return [pscustomobject]@{ Ok = $false; Text = 'Magnetometer: the tracker did not report a magnetometer status.'; Advice = 'Is this the magnetometer firmware? Its "info" has no Magnetometer section.' }
    }
    if ($detected -eq 'None') {
        $why = ''
        if ($selftest -eq $null) { $why = '' }
        elseif ($selftest -eq 0) { $why = ' (the IMU''s I2C master works, but no magnetometer was found at the scan)' }
        elseif ($selftest -eq -6) { $why = ' (the IMU''s I2C master works, but nothing answered at the magnetometer''s address)' }
        else { $why = " (the IMU's I2C master did not start: self-test $selftest)" }
        return [pscustomobject]@{ Ok = $false; Text = "Magnetometer: NOT FOUND$why."; Advice = "$again. The tracker still tracks like a stock tracker, without the magnetometer." }
    }
    if ($stream -and $stream -match '^running') {
        $line = "Magnetometer: $detected, raw stream running"
        $advice = $null
        if ($reads -ne $null -and $reads -ge 20 -and $failed * 10 -gt $reads) {
            $line += " (but $failed of $reads reads failed)"
            $advice = $again
        }
        return [pscustomobject]@{ Ok = ($advice -eq $null); Text = $line; Advice = $advice }
    }
    if ($stream -and $stream -match '^not configured') {
        return [pscustomobject]@{ Ok = $false; Text = "Magnetometer: $detected found, but it could not be configured: no raw stream."; Advice = $again }
    }
    [pscustomobject]@{ Ok = $false; Text = "Magnetometer: $detected, raw stream: $(if ($stream) { $stream } else { 'no status' })."; Advice = $again }
}

function ConvertFrom-IbisBootInfo {
    param([string]$Text)
    $version = $null
    if ($Text -match 'UF2 Bootloader (\S+)') { $version = $Matches[1] }
    [pscustomobject]@{
        Bootloader = $version
        BoardId    = Get-IbisField $Text 'Board-ID'
        Model      = Get-IbisField $Text 'Model'
        SoftDevice = Get-IbisField $Text 'SoftDevice'
    }
}

function Write-IbisTrackerSummary {
    param($Device, $Info)
    Write-IbisLine "  USB:           $(Get-IbisDeviceLabel $Device)"
    Write-IbisLine "  Tracker ID:    $(if ($Info.TrackerId) { $Info.TrackerId } else { '?' })"
    Write-IbisLine "  Address:       $(if ($Info.Address) { $Info.Address } else { '?' })"
    Write-IbisLine "  Firmware:      $(if ($Info.Firmware) { $Info.Firmware } else { '?' })"
    Write-IbisLine "  Board:         $(if ($Info.Target) { $Info.Target } else { '?' })"
    Write-IbisLine "  IMU:           $(if ($Info.Imu) { $Info.Imu } else { '?' })"
    Write-IbisLine "  Magnetometer:  $(if ($Info.Magnetometer) { $Info.Magnetometer } else { 'none reported (firmware without the magnetometer stream)' })"
    Write-IbisLine "  Receiver:      $(if ($Info.Receiver) { $Info.Receiver } else { '?' })"
}

# ---------------------------------------------------------------------------------------
# Finding and choosing the tracker
# ---------------------------------------------------------------------------------------

function Write-IbisUsbHints {
    Write-IbisLine 'No tracker found on USB yet. Check:'
    Write-IbisLine '  - The cable must carry data: many USB-C cables only charge.'
    Write-IbisLine '  - Turn the USB-C plug over: some trackers connect only one way round.'
    Write-IbisLine '  - Move the tracker or press its button once to wake it up.'
    Write-IbisLine '  - Windows plays its "device connected" sound when the tracker is seen.'
}

# Waits until a tracker console or a tracker in bootloader mode is on USB.
function Find-IbisDevices {
    param([bool]$Dry)
    $hinted = $false
    $scan = $null
    for ($i = 0; $i -le $script:IbisWaitDeviceSeconds; $i++) {
        $devices = @(Get-IbisUsbDevices)
        $trackers = @($devices | Where-Object { $_.Kind -eq 'Tracker' })
        $boot = @($devices | Where-Object { $_.Kind -eq 'Bootloader' })
        $drives = @(Get-IbisBootDrives)
        $scan = [pscustomobject]@{ Devices = $devices; Trackers = $trackers; Bootloaders = $boot; Drives = $drives }
        if ($trackers.Count -gt 0 -or $drives.Count -gt 0 -or $Dry) { return $scan }
        if ($boot.Count -gt 0) { Wait-IbisMs 1000; continue }   # bootloader seen, its drive not mounted yet
        if (-not $hinted) {
            $receivers = @($devices | Where-Object { $_.Kind -eq 'Receiver' })
            if ($receivers.Count -gt 0) {
                Write-IbisLine "Only the receiver is plugged in ($($receivers[0].Port)). This script never opens or flashes the receiver."
            }
            Write-IbisUsbHints
            Write-IbisLine "Waiting up to $($script:IbisWaitDeviceSeconds) seconds for a tracker (Ctrl+C stops)..."
            $hinted = $true
        }
        Wait-IbisMs 1000
    }
    if ($scan -and $scan.Bootloaders.Count -gt 0) { return $scan }
    $null
}

# Reads "info" from each tracker and asks which one, if there are several.
function Select-IbisTracker {
    param([object[]]$Trackers)
    if ($Trackers.Count -eq 1) { return $Trackers[0] }
    Write-IbisLine "$($Trackers.Count) trackers are plugged in:"
    for ($i = 0; $i -lt $Trackers.Count; $i++) {
        $t = $Trackers[$i]
        $desc = 'console busy or not answering'
        try {
            $info = ConvertFrom-IbisInfo ((Invoke-IbisConsole -Device $t -Commands 'info')['info'])
            if ($info.Address) { $desc = "tracker ID $($info.TrackerId), address $($info.Address), $($info.Firmware)" }
        }
        catch { $desc = $_.Exception.Message }
        Write-IbisLine ("  [{0}] {1}: {2}" -f ($i + 1), (Get-IbisDeviceLabel $t), $desc)
    }
    $a = Read-IbisAnswer "Which tracker? Type its number and press Enter (anything else stops)"
    $n = 0
    if ([int]::TryParse(([string]$a).Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Trackers.Count) { return $Trackers[$n - 1] }
    $null
}

# ---------------------------------------------------------------------------------------
# Bootloader, backup, copy, restart
# ---------------------------------------------------------------------------------------

# Waits for the bootloader drive of the tracker that was on this port with this USB serial.
# (No drive was there before "dfu": the script stops earlier if one is.)
function Wait-IbisBootloader {
    param([string]$Serial, [string]$Port)
    for ($i = 0; $i -lt $script:IbisWaitBootloaderSeconds; $i++) {
        Wait-IbisMs 1000
        $drives = @(Get-IbisBootDrives)
        if ($drives.Count -eq 0) { continue }
        if ($drives.Count -gt 1) { throw "$($drives.Count) drives named $script:IbisDriveLabel are present ($($drives -join ', ')). Unplug the other trackers and run the script again." }
        $devices = @(Get-IbisUsbDevices)
        $boot = @($devices | Where-Object { $_.Kind -eq 'Bootloader' })
        if ($Serial -and @($boot | Where-Object { $_.Serial -eq $Serial }).Count -eq 1) { return $drives[0] }
        if ($boot.Count -ne 1) { continue }
        if (@($devices | Where-Object { $_.Kind -eq 'Tracker' -and $_.Port -eq $Port }).Count -gt 0) {
            throw "A tracker in bootloader mode appeared, but the tracker on $Port is still running: it is another tracker. Unplug the other trackers and run the script again."
        }
        if ($Serial -and $boot[0].Serial) { Write-IbisWarn "  In bootloader mode the tracker reports USB serial $($boot[0].Serial) instead of $Serial; it is the only one, continuing." }
        return $drives[0]
    }
    $null
}

# Second read of a file on the bootloader drive (a function so that tests can replace it).
function Read-IbisDriveFile {
    param([string]$Path)
    , [System.IO.File]::ReadAllBytes($Path)   # the comma returns the array as one object
}

# Copies one file from the drive into the backup folder, reads it a second time and
# compares. Returns its SHA-256.
function Backup-IbisFile {
    param([string]$Drive, [string]$Name, [string]$Folder)
    $source = Join-Path $Drive $Name
    $target = Join-Path $Folder $Name
    if (-not (Test-Path -LiteralPath $source)) { throw "$source is missing: this does not look like the tracker's bootloader drive." }
    if (Test-Path -LiteralPath $target) { throw "$target already exists. Backups are never overwritten." }
    Copy-Item -LiteralPath $source -Destination $target
    $first = Get-IbisSha256 $target
    $second = Get-IbisBytesSha256 ([byte[]](Read-IbisDriveFile $source))
    if ($first -ne $second) {
        throw "The two reads of $Name differ (SHA-256 $first and $second). The backup is not reliable, so nothing was flashed."
    }
    $first
}

# Copies the image onto the bootloader drive. The drive disappears when the tracker
# restarts at the end, and Windows may report an error then: that is normal.
function Copy-IbisImage {
    param([string]$ImagePath, [string]$Drive)
    $name = Split-Path -Leaf $ImagePath
    if ($name -ieq 'CURRENT.UF2') { $name = 'RESTORE.UF2' }   # do not write over the drive's own CURRENT.UF2
    try { Copy-Item -LiteralPath $ImagePath -Destination (Join-Path $Drive $name) }
    catch { Write-IbisLine "  Windows reported: $($_.Exception.Message) (normal when the tracker restarts as the copy ends)" }
}

# Waits until the drive is gone and the tracker's console is back: the tracker with this USB
# serial, or else the one tracker console that is not among the other trackers plugged in.
function Wait-IbisRestart {
    param([string]$Serial, [string[]]$OtherPorts = @())
    $driveGone = $false
    for ($i = 0; $i -lt $script:IbisWaitRestartSeconds; $i++) {
        Wait-IbisMs 1000
        $driveGone = (@(Get-IbisBootDrives).Count -eq 0)
        if (-not $driveGone) { continue }
        $trackers = @(Get-IbisUsbDevices | Where-Object { $_.Kind -eq 'Tracker' })
        $match = @($trackers | Where-Object { $Serial -and $_.Serial -eq $Serial })
        if ($match.Count -eq 1) { return [pscustomobject]@{ Device = $match[0]; DriveGone = $true; Seconds = $i + 1 } }
        $new = @($trackers | Where-Object { $OtherPorts -notcontains $_.Port })
        if ($new.Count -eq 1 -and $i -ge 2) { return [pscustomobject]@{ Device = $new[0]; DriveGone = $true; Seconds = $i + 1 } }
    }
    [pscustomobject]@{ Device = $null; DriveGone = $driveGone; Seconds = $script:IbisWaitRestartSeconds }
}

function Write-IbisBootloaderAdvice {
    param([string]$Drive, [string]$BackupFolder)
    Write-IbisWarn "The tracker is waiting in bootloader mode (drive $Drive). It leaves that mode only when a firmware image is copied onto the drive."
    if ($BackupFolder -and (Test-Path -LiteralPath (Join-Path $BackupFolder 'CURRENT.UF2'))) {
        Write-IbisWarn "To put its firmware back, run: powershell -ExecutionPolicy Bypass -File `"$script:IbisScriptPath`" -Restore `"$BackupFolder`""
    }
    else {
        Write-IbisWarn 'To leave it unchanged: copy CURRENT.UF2 from that drive into a folder on the PC, then copy that file back onto the drive under another name (for example RESTORE.UF2).'
        Write-IbisWarn 'Or run this script again: it finds the tracker in bootloader mode, backs it up and flashes it.'
    }
}

# ---------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------

function Invoke-IbisMain {
    param(
        [ValidateSet('Flash', 'Restore', 'Check')][string]$Mode,
        [string]$ImagePath,
        [string]$RestoreFolder,
        [bool]$Dry,
        [string]$BackupRootFolder
    )
    $script:IbisLog.Clear()
    $script:IbisInfoBefore = $null
    $backupFolder = $null
    $wroteBackup = $false
    try {
        Write-IbisLine "Ibis tracker firmware tool ($Mode$(if ($Dry) { ', dry run: no port is opened, nothing is written' }))" 'Cyan'

        # 1. The image ---------------------------------------------------------------
        $uf2 = $null
        $backupMeta = @{}
        if ($Mode -ne 'Check') {
            Write-IbisStep 'Firmware image'
            if ($Mode -eq 'Restore') {
                if (-not (Test-Path -LiteralPath $RestoreFolder -PathType Container)) { Write-IbisFail "No such folder: $RestoreFolder"; return 1 }
                $RestoreFolder = (Resolve-Path -LiteralPath $RestoreFolder).ProviderPath
                $ImagePath = Join-Path $RestoreFolder 'CURRENT.UF2'
                if (-not (Test-Path -LiteralPath $ImagePath)) { Write-IbisFail "$RestoreFolder holds no CURRENT.UF2. Give the folder of one backup (...\<address>\<date-time>)."; return 1 }
                $metaFile = Join-Path $RestoreFolder 'backup-info.txt'
                if (Test-Path -LiteralPath $metaFile) {
                    foreach ($line in (Get-Content -LiteralPath $metaFile)) {
                        if ($line -match '^([A-Za-z0-9 .\-]+?):\s+(.+?)\s*$') { $backupMeta[$Matches[1]] = $Matches[2] }
                    }
                }
                if (-not $backupMeta['Address']) {
                    # older backups: ...\<address>\CURRENT.UF2 or ...\<address>\<date-time>\CURRENT.UF2
                    $names = @(Split-Path -Leaf $RestoreFolder)
                    $parent = Split-Path -Parent $RestoreFolder
                    if ($parent) { $names += Split-Path -Leaf $parent }
                    foreach ($p in $names) {
                        if ($p -match '^[0-9A-Fa-f]{12}$') { $backupMeta['Address'] = $p.ToUpperInvariant(); break }
                    }
                }
            }
            else {
                if (-not $ImagePath) { $ImagePath = Join-Path (Join-Path $PSScriptRoot 'firmware') $script:IbisDefaultImage }
                if (-not (Test-Path -LiteralPath $ImagePath -PathType Leaf)) { Write-IbisFail "No such file: $ImagePath"; return 1 }
                $ImagePath = (Resolve-Path -LiteralPath $ImagePath).ProviderPath
            }
            try { $uf2 = Read-IbisUf2 $ImagePath } catch { Write-IbisFail $_.Exception.Message; return 1 }
            Write-IbisLine "  File:          $ImagePath"
            Write-IbisLine ("  Size:          {0:N0} bytes, SHA-256 {1}" -f $uf2.Size, $uf2.Sha256)
            Write-IbisLine "  Firmware:      SlimeVR-Tracker-nRF $($uf2.Version), commit $($uf2.Commit)$(if ($uf2.RawMagStream) { ', raw magnetometer stream' } else { ', no magnetometer stream' })"
            $problems = @(Test-IbisImage $uf2)
            if ($problems.Count -gt 0) {
                Write-IbisFail "This image is not flashed: $($problems -join '; ')."
                return 1
            }
            $expected = if ($Mode -eq 'Restore') { $backupMeta['CURRENT.UF2 SHA-256'] } else { Get-IbisListedHash $ImagePath }
            if ($expected) {
                if ($expected.ToUpperInvariant() -ne $uf2.Sha256) {
                    Write-IbisFail "The file's SHA-256 does not match the one recorded for it ($expected): it is damaged or was changed. Stopped."
                    return 1
                }
                Write-IbisOk '  Checksum:      matches the recorded SHA-256'
            }
            if ($uf2.Name -match 'crash-to-bootloader') {
                Write-IbisWarn '  Note: a test build. After a crash it waits in bootloader mode instead of restarting.'
            }
        }

        # 2. The tracker --------------------------------------------------------------
        Write-IbisStep 'Tracker on USB'
        $found = Find-IbisDevices -Dry $Dry
        if (-not $found) { Write-IbisFail 'No tracker was plugged in. Nothing was changed.'; return 1 }
        foreach ($r in @($found.Devices | Where-Object { $_.Kind -eq 'Receiver' })) {
            Write-IbisLine "  Receiver on $($r.Port): ignored (this script never opens the receiver)."
        }

        $device = $null
        $info = $null
        $serial = $null
        $drive = $null
        $inBootloader = $false

        if ($found.Drives.Count -gt 0 -or $found.Bootloaders.Count -gt 0) {
            if ($found.Trackers.Count -gt 0) {
                Write-IbisFail "A tracker in bootloader mode ($(@($found.Drives) -join ', ')) and a running tracker are both plugged in. Unplug one of them and run the script again."
                return 1
            }
            if ($found.Drives.Count -ne 1 -or $found.Bootloaders.Count -gt 1) {
                Write-IbisFail "$([Math]::Max($found.Drives.Count, $found.Bootloaders.Count)) trackers in bootloader mode, or its drive is not ready yet. Plug in only one tracker and run the script again."
                return 1
            }
            $inBootloader = $true
            $drive = $found.Drives[0]
            if ($found.Bootloaders.Count -eq 1) { $serial = $found.Bootloaders[0].Serial }
            Write-IbisLine "  A tracker is already in bootloader mode: drive $drive$(if ($serial) { ", USB serial $serial" })."
            if ($Mode -eq 'Check') {
                Write-IbisFail '  In bootloader mode a tracker has no console to check. Flash it (run the script without -Check), or copy an image onto the drive.'
                return 1
            }
            Write-IbisLine '  Its address cannot be read in this mode: the backup is filed under its USB serial number.'
        }
        elseif ($found.Trackers.Count -eq 0) {
            if (-not $Dry) { Write-IbisFail 'No tracker found.'; return 1 }
            Write-IbisDry 'No tracker is plugged in now. The steps below show what would happen with one.'
            $device = [pscustomobject]@{ Kind = 'Tracker'; Port = 'COM?'; Serial = $null; InstanceId = $null }
        }
        else {
            if ($Dry) {
                $device = $found.Trackers[0]
                if ($found.Trackers.Count -gt 1) {
                    Write-IbisDry "$($found.Trackers.Count) trackers found ($((@($found.Trackers) | ForEach-Object { $_.Port }) -join ', ')). Would read 'info' from each and ask which one; showing the first."
                }
            }
            else {
                $device = Select-IbisTracker $found.Trackers
                if (-not $device) { Write-IbisLine 'Stopped. Nothing was changed.'; return 2 }
            }
            $serial = $device.Serial
            Write-IbisLine "  Tracker: $(Get-IbisDeviceLabel $device)"
        }

        # 3. What the tracker runs ----------------------------------------------------
        if (-not $inBootloader) {
            Write-IbisStep 'Tracker information'
            if ($Dry) {
                Write-IbisDry "Would open $($device.Port) and send 'info' (read-only)$(if ($Mode -eq 'Check') { " and 'magstat'" })."
                if ($Mode -eq 'Check') {
                    Write-IbisDry 'Would print the tracker information and the magnetometer verdict.'
                    Write-IbisLine ''
                    Write-IbisOk 'Dry run finished. Nothing was opened or written.'
                    return 0
                }
                Write-IbisDry "Would check: board $script:IbisTarget, IMU $script:IbisImu$(if ($Mode -eq 'Flash') { ", firmware $script:IbisVersionPrefix" })."
                $info = [pscustomobject]@{ Address = $null; TrackerId = $null; Firmware = $null; Version = $null; Commit = $null; Target = $null; Imu = $null; Magnetometer = $null; Receiver = $null }
            }
            else {
                $commands = @('info')
                try { $answers = Invoke-IbisConsole -Device $device -Commands $commands }
                catch { Write-IbisFail $_.Exception.Message; return 1 }
                $infoText = $answers['info']
                $info = ConvertFrom-IbisInfo $infoText
                if (-not $info.Firmware) {
                    Write-IbisFail "The tracker on $($device.Port) did not answer 'info'. Unplug it, plug it in again and run the script again."
                    if ($infoText) { Write-IbisLine "  It printed: $($infoText.Trim())" }
                    return 1
                }
                Write-IbisTrackerSummary $device $info
                $script:IbisInfoBefore = $infoText

                if ($Mode -eq 'Check') {
                    if (-not $info.Magnetometer) {
                        Write-IbisWarn 'Verdict: this tracker runs firmware without the magnetometer stream. Run the script without -Check to flash it.'
                        return 1
                    }
                    try { $ms = (Invoke-IbisConsole -Device $device -Commands 'magstat')['magstat'] } catch { Write-IbisFail $_.Exception.Message; return 1 }
                    Write-IbisLine ''
                    foreach ($l in ($ms -split "`r?`n")) { if ($l.Trim() -and $l.Trim() -ne 'magstat') { Write-IbisLine "  $($l.TrimEnd())" } }
                    $v = Get-IbisMagVerdict $ms
                    Write-IbisLine ''
                    if ($v.Ok) { Write-IbisOk "Verdict: $($v.Text)"; return 0 }
                    Write-IbisFail "Verdict: $($v.Text)"
                    if ($v.Advice) { Write-IbisLine $v.Advice }
                    return 1
                }

                if ($info.Target -ne $script:IbisTarget) {
                    Write-IbisFail "This tracker reports the board '$($info.Target)'; this script is only for Ibis V2 Chrysalis trackers ($script:IbisTarget). Nothing was changed."
                    return 1
                }
                if ($info.Imu -ne $script:IbisImu) {
                    Write-IbisFail "This tracker reports the IMU '$($info.Imu)'; the firmware is for the $script:IbisImu. Nothing was changed."
                    return 1
                }
                if ($Mode -eq 'Flash' -and -not ($info.Version -and $info.Version.StartsWith($script:IbisVersionPrefix))) {
                    Write-IbisFail "This tracker runs firmware $($info.Version), not $script:IbisVersionPrefix. The magnetometer firmware is 0.6.9 and talks only to a receiver with 0.6.9 firmware; a tracker with newer firmware usually has a newer receiver and would no longer connect after flashing. Nothing was changed."
                    return 1
                }
                if (-not $info.Address) { Write-IbisWarn '  The tracker did not report its address: the backup is filed under its USB serial number.' }
                if ($Mode -eq 'Flash' -and $uf2.Commit -and $info.Commit -and $uf2.Commit.StartsWith($info.Commit.Substring(0, [Math]::Min(7, $info.Commit.Length)))) {
                    Write-IbisWarn "  This tracker already runs commit $($info.Commit), the same as the image. Flashing it again changes the build variant only (or nothing)."
                }
                if ($Mode -eq 'Restore' -and $backupMeta['Address'] -and $info.Address -and $backupMeta['Address'] -ne $info.Address) {
                    Write-IbisWarn "  This backup was taken from tracker $($backupMeta['Address']); the connected tracker is $($info.Address)."
                    Write-IbisWarn '  The vendor put the same firmware on every unit, so this works, but check that you picked the right folder.'
                }
            }
        }
        elseif ($Mode -eq 'Restore' -and $backupMeta['USB serial'] -and $serial -and $backupMeta['USB serial'] -ne $serial) {
            Write-IbisWarn "  This backup was taken from the tracker with USB serial $($backupMeta['USB serial']); the connected one has $serial."
        }

        # 4. Confirmation -------------------------------------------------------------
        $key = if ($info -and $info.Address) { $info.Address } elseif ($Dry -and -not $inBootloader) { '<address>' } elseif ($serial) { "usb-$serial" } else { 'unknown-tracker' }
        $stamp = Get-IbisTimestamp
        $backupFolder = Join-Path (Join-Path $BackupRootFolder $key) $stamp
        $who = if ($info -and $info.Address) { "tracker $($info.TrackerId) ($($info.Address))" } elseif ($Dry) { 'the tracker' } else { "the tracker in bootloader mode ($drive)" }
        $question = "Back up $who and flash it with $($uf2.Name)$(if ($Mode -eq 'Restore') { " from $RestoreFolder" })?"
        Write-IbisLine ''
        if ($Dry) { Write-IbisDry "Would ask: $question (y/N)" }
        elseif (-not (Confirm-Ibis $question)) { Write-IbisLine 'Stopped. Nothing was changed.'; return 2 }

        # 5. Bootloader ---------------------------------------------------------------
        Write-IbisStep 'Bootloader'
        if ($Dry) {
            if (-not $inBootloader) { Write-IbisDry "Would send 'dfu' on $($device.Port) and wait up to $($script:IbisWaitBootloaderSeconds) s for the drive $script:IbisDriveLabel." }
            Write-IbisDry "Would read INFO_UF2.TXT and require Board-ID $script:IbisBoardId and no SoftDevice; bootloader 0.9.2-SlimeVR.7 expected."
        }
        else {
            if (Test-Path -LiteralPath $backupFolder) { Write-IbisFail "$backupFolder already exists. Backups are never overwritten; run the script again in a second."; return 1 }
            if (-not $inBootloader) {
                Write-IbisLine "  Sending 'dfu' on $($device.Port)..."
                try { Send-IbisDfu $device } catch { Write-IbisFail $_.Exception.Message; return 1 }
                $drive = Wait-IbisBootloader -Serial $serial -Port $device.Port
                if (-not $drive) {
                    Write-IbisFail "The drive $script:IbisDriveLabel did not appear within $($script:IbisWaitBootloaderSeconds) seconds. Nothing was written."
                    Write-IbisLine 'If the tracker still runs, unplug it, plug it in again and run the script again. If a drive appeared later, run the script again: it continues from bootloader mode.'
                    return 1
                }
                Write-IbisLine "  Bootloader drive: $drive"
            }
            $bootText = [System.IO.File]::ReadAllText((Join-Path $drive 'INFO_UF2.TXT'))
            $boot = ConvertFrom-IbisBootInfo $bootText
            Write-IbisLine "  Bootloader:    $($boot.Bootloader)"
            Write-IbisLine "  Board-ID:      $($boot.BoardId)"
            Write-IbisLine "  SoftDevice:    $($boot.SoftDevice)"
            if ($boot.BoardId -ne $script:IbisBoardId) {
                Write-IbisFail "Unexpected board '$($boot.BoardId)' (expected $script:IbisBoardId). Nothing was written."
                Write-IbisBootloaderAdvice $drive $null
                return 1
            }
            if ($boot.SoftDevice -and $boot.SoftDevice -notmatch '^not found') {
                Write-IbisFail "This bootloader has a SoftDevice ($($boot.SoftDevice)); the firmware is built for a bootloader without one. Nothing was written."
                Write-IbisBootloaderAdvice $drive $null
                return 1
            }
            if (-not ($boot.Bootloader -and $boot.Bootloader.StartsWith('0.9.2-SlimeVR'))) {
                Write-IbisWarn "  This bootloader is not the 0.9.2-SlimeVR one the firmware was tested with. Continuing: if it does not take the image, the script says so."
            }
        }

        # 6. Backup -------------------------------------------------------------------
        Write-IbisStep 'Backup'
        if ($Dry) {
            Write-IbisDry "Would create $backupFolder (never overwriting one that exists)."
            Write-IbisDry 'Would copy CURRENT.UF2 (the firmware now on the tracker) and INFO_UF2.TXT there, read each a second time and stop if the SHA-256 differs.'
        }
        else {
            [void](New-Item -ItemType Directory -Path $backupFolder)
            $wroteBackup = $true
            $infoHash = Backup-IbisFile $drive 'INFO_UF2.TXT' $backupFolder
            Write-IbisLine '  INFO_UF2.TXT   copied, second read identical'
            $currentHash = Backup-IbisFile $drive 'CURRENT.UF2' $backupFolder
            $current = Read-IbisUf2 (Join-Path $backupFolder 'CURRENT.UF2')
            Write-IbisLine ("  CURRENT.UF2    copied, second read identical ({0:N0} bytes, SHA-256 {1})" -f $current.Size, $currentHash)
            Write-IbisLine "                 holds SlimeVR-Tracker-nRF $($current.Version), commit $($current.Commit)"
            if ($script:IbisInfoBefore) { [System.IO.File]::WriteAllText((Join-Path $backupFolder 'console-info-before.txt'), $script:IbisInfoBefore) }
            $meta = @(
                'Ibis tracker backup made by flash-ibis.ps1 before flashing.',
                "Date: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
                "Tracker ID: $(if ($info) { $info.TrackerId })",
                "Address: $(if ($info) { $info.Address })",
                "USB serial: $serial",
                "Firmware: $(if ($info -and $info.Firmware) { $info.Firmware } else { "SlimeVR-Tracker-nRF $($current.Version) (Commit $($current.Commit)), read from CURRENT.UF2" })",
                "Bootloader: $($boot.Bootloader)",
                "Board-ID: $($boot.BoardId)",
                "CURRENT.UF2 SHA-256: $currentHash",
                "INFO_UF2.TXT SHA-256: $infoHash",
                "Flashed afterwards: $($uf2.Name) (SHA-256 $($uf2.Sha256))",
                '',
                'CURRENT.UF2 is the application only (no bootloader, pairing or calibration).',
                'To put it back:',
                "  powershell -ExecutionPolicy Bypass -File `"$script:IbisScriptPath`" -Restore `"$backupFolder`""
            )
            [System.IO.File]::WriteAllLines((Join-Path $backupFolder 'backup-info.txt'), [string[]]$meta)
            Write-IbisOk "  Backup: $backupFolder"
        }

        # 7. Flash --------------------------------------------------------------------
        Write-IbisStep 'Flashing'
        if ($Dry) {
            Write-IbisDry "Would copy $($uf2.Name) onto the drive$(if ($uf2.Name -ieq 'CURRENT.UF2') { ' as RESTORE.UF2' }); the tracker restarts when the copy ends."
            Write-IbisDry "Would wait up to $($script:IbisWaitRestartSeconds) s for the drive to go and the tracker's console to come back."
        }
        else {
            Write-IbisLine "  Copying $($uf2.Name) onto $drive ..."
            Copy-IbisImage $uf2.Path $drive
            $otherPorts = @($found.Trackers | Where-Object { -not $device -or $_.Port -ne $device.Port } | ForEach-Object { [string]$_.Port })
            $restart = Wait-IbisRestart -Serial $serial -OtherPorts $otherPorts
            if (-not $restart.Device) {
                if (-not $restart.DriveGone) {
                    Write-IbisFail "The drive is still there after $($script:IbisWaitRestartSeconds) seconds: the bootloader did not take the image."
                    Write-IbisBootloaderAdvice $drive $backupFolder
                }
                else {
                    Write-IbisFail "The drive is gone (the image was taken), but the tracker's console did not come back within $($script:IbisWaitRestartSeconds) seconds."
                    Write-IbisLine 'Unplug the tracker, plug it in again (turn the plug over if nothing happens) and check with: flash-ibis.ps1 -Check'
                    Write-IbisLine "Backup: $backupFolder"
                }
                return 1
            }
            $device = $restart.Device
            Write-IbisLine "  The tracker restarted after $($restart.Seconds) s ($($device.Port))."
        }

        # 8. Check --------------------------------------------------------------------
        Write-IbisStep 'Check'
        if ($Dry) {
            Write-IbisDry "Would wait $($script:IbisSettleSeconds) s, then send 'info'$(if ($uf2.RawMagStream) { " and 'magstat'" }) and print the verdict."
            Write-IbisDry "Undo would be: powershell -ExecutionPolicy Bypass -File `"$script:IbisScriptPath`" -Restore `"$backupFolder`""
            Write-IbisLine ''
            Write-IbisOk 'Dry run finished. Nothing was opened or written.'
            return 0
        }
        Wait-IbisMs ($script:IbisSettleSeconds * 1000)
        $after = $null; $ms = $null
        try {
            $commands = if ($uf2.RawMagStream) { @('info', 'magstat') } else { @('info') }
            $answers = Invoke-IbisConsole -Device $device -Commands $commands
            $after = ConvertFrom-IbisInfo $answers['info']
            if ($uf2.RawMagStream) {
                $ms = $answers['magstat']
                if ((Get-IbisField $ms 'Magnetometer detected') -eq 'None') {
                    Wait-IbisMs 3000   # the scan may not have finished
                    $ms = (Invoke-IbisConsole -Device $device -Commands 'magstat')['magstat']
                }
            }
            [System.IO.File]::WriteAllText((Join-Path $backupFolder 'console-info-after.txt'), [string]$answers['info'] + "`r`n" + [string]$ms)
        }
        catch {
            Write-IbisFail "The tracker restarted, but its console could not be read: $($_.Exception.Message)"
            Write-IbisLine 'Check it later with: flash-ibis.ps1 -Check'
            return 1
        }
        Write-IbisTrackerSummary $device $after
        $ok = $true
        if ($info -and $info.Address -and $after.Address -ne $info.Address) {
            Write-IbisFail "  The tracker now reports the address $($after.Address), before it was $($info.Address)."
            $ok = $false
        }
        if ($uf2.Commit -and -not ($after.Commit -and $uf2.Commit.StartsWith($after.Commit))) {
            Write-IbisFail "  The tracker runs commit $($after.Commit), the image is commit $($uf2.Commit)."
            $ok = $false
        }
        if ($info -and $info.Receiver -and $after.Receiver -ne $info.Receiver) {
            Write-IbisWarn "  The receiver address changed from $($info.Receiver) to $($after.Receiver): pair the tracker again in SlimeVR if it does not connect."
        }
        Write-IbisLine ''
        if ($ok) { Write-IbisOk "Firmware: $($after.Firmware)" }
        if ($uf2.RawMagStream) {
            $v = Get-IbisMagVerdict $ms
            if ($v.Ok) { Write-IbisOk $v.Text } else { Write-IbisFail $v.Text; if ($v.Advice) { Write-IbisLine $v.Advice }; $ok = $false }
        }
        else {
            Write-IbisLine 'This firmware has no magnetometer stream (as expected for the original firmware).'
        }
        Write-IbisLine ''
        Write-IbisLine "Backup of the previous firmware: $backupFolder"
        Write-IbisLine "Undo: powershell -ExecutionPolicy Bypass -File `"$script:IbisScriptPath`" -Restore `"$backupFolder`""
        Write-IbisLine 'Pairing and calibration were not touched. Unplug the tracker when you are done: on USB it stays awake for up to 15 minutes.'
        if ($ok) { return 0 } else { return 1 }
    }
    catch {
        Write-IbisFail "Stopped: $($_.Exception.Message)"
        if ($drive -and -not $Dry -and @(Get-IbisBootDrives) -contains $drive) {
            Write-IbisBootloaderAdvice $drive $(if ($wroteBackup -and (Test-Path -LiteralPath (Join-Path $backupFolder 'backup-info.txt'))) { $backupFolder } else { $null })
        }
        return 1
    }
    finally {
        if ($wroteBackup -and $backupFolder -and (Test-Path -LiteralPath $backupFolder)) {
            try { [System.IO.File]::WriteAllLines((Join-Path $backupFolder 'flash-log.txt'), [string[]]$script:IbisLog.ToArray()) } catch { }
        }
    }
}

# Run unless dot-sourced (the tests dot-source this file and call Invoke-IbisMain).
if ($MyInvocation.InvocationName -ne '.') {
    $script:IbisInfoBefore = $null
    $mode = $PSCmdlet.ParameterSetName
    $code = Invoke-IbisMain -Mode $mode -ImagePath $Image -RestoreFolder $Restore -Dry ([bool]$DryRun) -BackupRootFolder $BackupRoot
    exit $code
}
