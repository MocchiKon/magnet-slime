<#
.SYNOPSIS
    Calibrates the gyroscope or the accelerometer of an Ibis V2 ("Chrysalis") tracker over USB,
    or shows what is stored on it.

.DESCRIPTION
    One tracker at a time on USB. The receiver is never opened. Close the program that uses the
    tracker's serial console first.

    Info     prints the tracker's "info". Changes nothing.
    Gyro     measures the gyroscope's zero offset. The tracker must lie still.
    SixSide  calibrates the accelerometer on six faces. Use firmware 5ab7735 or newer: older
             ones store noise as cross-axis terms. The tracker may be unplugged once it runs.

    Both calibrations replace the stored one and restart the tracker's heading.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\calibrate-ibis.ps1 Gyro
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Info', 'Gyro', 'SixSide')]
    [string]$What = 'Info',

    # How long to show the tracker's messages. The tracker itself has no such limit.
    [int]$TimeoutSeconds = 0
)

$script:TrackerUsbId = 'VID_1209&PID_7692'   # tracker firmware running; the receiver is PID_7690

function Get-TrackerPort {
    $ports = @(Get-CimInstance Win32_SerialPort | Where-Object { $_.PNPDeviceID -match [regex]::Escape($script:TrackerUsbId) })
    if ($ports.Count -ne 1) { throw "Expected exactly one tracker on USB, found $($ports.Count)." }
    $ports[0].DeviceID
}

function Open-TrackerPort {
    $p = New-Object System.IO.Ports.SerialPort (Get-TrackerPort), 115200, 'None', 8, 'One'
    $p.DtrEnable = $true; $p.RtsEnable = $true; $p.WriteTimeout = 1000
    $p.Open()
    $p
}

function Write-TrackerText { param([string]$Text) Write-Host $Text -NoNewline }
function Wait-TrackerMs { param([int]$Milliseconds) Start-Sleep -Milliseconds $Milliseconds }

# Sends one command and shows what comes back until a line matches $Until, or the time is up.
# Returns Status (Done, Timeout, Unplugged) and Text (everything received).
function Invoke-TrackerCommand {
    param($Port, [string]$Command, [string]$Until, [int]$TimeoutMs)
    $text = ''; $waited = 0; $step = 100
    try {
        $null = $Port.ReadExisting()
        $Port.Write($Command + "`r`n")
        while ($waited -lt $TimeoutMs) {
            Wait-TrackerMs $step; $waited += $step
            $new = $Port.ReadExisting() -replace '\x1b\[[0-9;]*[A-Za-z]', ''
            if ($new) { $text += $new; Write-TrackerText $new }
            if ($Until -and $text -cmatch $Until) { return [pscustomobject]@{ Status = 'Done'; Text = $text } }
        }
    }
    catch {
        return [pscustomobject]@{ Status = 'Unplugged'; Text = $text }
    }
    [pscustomobject]@{ Status = 'Timeout'; Text = $text }
}

# What a calibration's messages mean: Saved, Kept (the old one was restored) or Unknown.
function Get-CalibrationVerdict {
    param([string]$Text)
    # Case matters: "No motion detected" is part of a good run
    if ($Text -cmatch 'Finished calibration') { return 'Saved' }
    if ($Text -cmatch 'Restoring previous calibration|Motion detected') { return 'Kept' }
    'Unknown'
}

function Invoke-Calibration {
    param([string]$What, $Port, [int]$TimeoutSeconds)
    if ($What -eq 'Info') {
        $r = Invoke-TrackerCommand $Port 'info' '' 1300
        return $(if ($r.Text -match 'Device address') { 0 } else { 1 })
    }
    $end = 'Finished calibration|Restoring previous calibration|Motion detected'
    if ($What -eq 'Gyro') {
        Write-TrackerText "Do not touch the tracker or its cable.`r`n"
        if ($TimeoutSeconds -le 0) { $TimeoutSeconds = 30 }
        $r = Invoke-TrackerCommand $Port 'calibrate' $end ($TimeoutSeconds * 1000)
    }
    else {
        Write-TrackerText "Rest the tracker on each of its six faces. Even blink: waiting. Steady light: recording, do not move it. Two flashes: face done.`r`n"
        if ($TimeoutSeconds -le 0) { $TimeoutSeconds = 600 }
        $r = Invoke-TrackerCommand $Port '6-side' $end ($TimeoutSeconds * 1000)
    }
    if ($r.Status -eq 'Unplugged') {
        if ($What -eq 'SixSide') {
            Write-TrackerText "`r`nThe tracker was unplugged. It goes on calibrating: do the six faces, plug it in again and run this script with Info.`r`n"
            return 0
        }
        Write-TrackerText "`r`nThe tracker was unplugged. Plug it in and try again.`r`n"
        return 1
    }
    $verdict = Get-CalibrationVerdict $r.Text
    $code = 1
    if ($verdict -eq 'Saved') { Write-TrackerText "`r`n`r`nSaved. The values now stored:`r`n"; $code = 0 }
    elseif ($verdict -eq 'Kept') { Write-TrackerText "`r`n`r`nNot saved: the tracker moved, or the result was not usable. The old calibration was kept. Try again.`r`n" }
    elseif ($What -eq 'SixSide') { Write-TrackerText "`r`n`r`nStopped listening. The tracker still waits for the remaining faces. Finish them and run this script with Info.`r`n"; return 1 }
    else { Write-TrackerText "`r`n`r`nThe tracker did not report a result. Try again.`r`n" }
    Wait-TrackerMs 1000
    $null = Invoke-TrackerCommand $Port 'info' '' 1300
    $code
}

# Run, unless dot-sourced (the tests do that)
if ($MyInvocation.InvocationName -ne '.') {
    $port = $null
    $code = 1
    try {
        $port = Open-TrackerPort
        Start-Sleep -Milliseconds 400
        $code = Invoke-Calibration $What $port $TimeoutSeconds
    }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red }
    finally { if ($port) { try { $port.Close() } catch { } } }
    exit $code
}
