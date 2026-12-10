# Tests for calibrate-ibis.ps1 with a simulated tracker. No serial port is opened.
#
#   powershell -ExecutionPolicy Bypass -File tools\ibis\test\calibrate-ibis.Tests.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)) 'calibrate-ibis.ps1')

function Write-TrackerText { param([string]$Text) $script:Shown += $Text }
function Wait-TrackerMs { param([int]$Milliseconds) }

# Answers each command with its replies, one per read; UNPLUG throws as a lost port does.
function New-FakePort {
    param([hashtable]$Replies)
    $p = [pscustomobject]@{ Replies = $Replies; Queue = (New-Object System.Collections.Queue); Sent = @() }
    $p | Add-Member ScriptMethod Write { param($s) $c = $s.Trim(); $this.Sent += $c; foreach ($x in @($this.Replies[$c])) { $this.Queue.Enqueue($x) } }
    $p | Add-Member ScriptMethod ReadExisting {
        if ($this.Queue.Count -eq 0) { return '' }
        $x = [string]$this.Queue.Dequeue()
        if ($x -eq 'UNPLUG') { throw 'the port is closed' }
        $x
    }
    $p
}

$script:Failed = 0
function Test-Run {
    param([string]$Name, [string]$What, [hashtable]$Replies, [int]$Code, [string]$Shows, [string]$Sends)
    $script:Shown = ''
    $port = New-FakePort $Replies
    $got = Invoke-Calibration $What $port 5
    $sent = $port.Sent -join ','
    if ($got -eq $Code -and $script:Shown -match $Shows -and $sent -eq $Sends) { Write-Host "PASS  $Name" }
    else { $script:Failed++; Write-Host "FAIL  $Name : code $got, sent $sent, shown $($script:Shown)" }
}

$info = "Device address: AABBCCDDEEFF`r`nGyroscope bias: 1 2 3`r`n"
Test-Run 'info' 'Info' @{ info = $info } 0 'AABBCCDDEEFF' 'info'
Test-Run 'info: no answer' 'Info' @{} 1 '^$' 'info'
Test-Run 'gyro: saved, the new values are shown' 'Gyro' @{ calibrate = 'No motion detected', 'Reading data', "Finished cali", 'bration'; info = $info } 0 'Saved[\s\S]*AABBCCDDEEFF' 'calibrate,info'
Test-Run 'gyro: motion' 'Gyro' @{ calibrate = 'Motion detected'; info = $info } 1 'Not saved' 'calibrate,info'
Test-Run 'gyro: silence' 'Gyro' @{ info = $info } 1 'did not report' 'calibrate,info'
Test-Run 'gyro: unplugged' 'Gyro' @{ calibrate = 'UNPLUG' } 1 'try again' 'calibrate'
Test-Run 'six sides: saved' 'SixSide' @{ '6-side' = '0 side done', '5 side done', 'Finished calibration'; info = $info } 0 'Saved' '6-side,info'
Test-Run 'six sides: unplugged goes on' 'SixSide' @{ '6-side' = 'Waiting', 'UNPLUG' } 0 'goes on calibrating' '6-side'
Test-Run 'six sides: motion' 'SixSide' @{ '6-side' = "Motion detected`r`nRestoring previous calibration"; info = $info } 1 'Not saved' '6-side,info'
Test-Run 'six sides: time is up' 'SixSide' @{ '6-side' = 'Waiting for the next side... 1' } 1 'Stopped listening' '6-side'
Test-Run 'colour codes are removed' 'Info' @{ info = "$([char]27)[0mDevice address: X" } 0 '^Device' 'info'

if ($script:Failed) { Write-Host "$($script:Failed) failed"; exit 1 }
Write-Host 'all passed'
