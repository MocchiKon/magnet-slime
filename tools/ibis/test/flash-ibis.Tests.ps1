# Tests for flash-ibis.ps1 with a simulated tracker, receiver and bootloader drive.
# No serial port is opened and nothing is copied onto a real drive: the device functions are
# replaced, and the "bootloader drive" is a folder under %TEMP%.
#
#   powershell -ExecutionPolicy Bypass -File tools\ibis\test\flash-ibis.Tests.ps1

$ErrorActionPreference = 'Stop'
$testDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$scriptPath = Join-Path (Split-Path -Parent $testDir) 'flash-ibis.ps1'
. $scriptPath
$ErrorActionPreference = 'Stop'

# The originals, for the guard tests
$OriginalInvokeConsole = ${function:Invoke-IbisConsole}
$OriginalSendDfu = ${function:Send-IbisDfu}

$Root = Join-Path ([System.IO.Path]::GetTempPath()) ('flash-ibis-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Path $Root)
$DailyImage = Join-Path (Split-Path -Parent $testDir) 'firmware\mag-0.6.9_add3ed9_daily.uf2'

# ---------------------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------------------

function New-FakeUf2 {
    param([string]$Path, [string]$Text, [uint32]$Family = [Convert]::ToUInt32('239A00B3', 16), [uint32]$Start = 0x1000, [int]$Blocks = 8)
    $data = [System.Text.Encoding]::ASCII.GetBytes($Text)
    $out = New-Object byte[] ($Blocks * 512)
    for ($i = 0; $i -lt $Blocks; $i++) {
        $o = $i * 512
        $fields = @([Convert]::ToUInt32('0A324655', 16), [Convert]::ToUInt32('9E5D5157', 16), [uint32]0x2000, [uint32]($Start + 256 * $i), [uint32]256, [uint32]$i, [uint32]$Blocks, $Family)
        for ($f = 0; $f -lt 8; $f++) { [BitConverter]::GetBytes([uint32]$fields[$f]).CopyTo($out, $o + 4 * $f) }
        for ($b = 0; $b -lt 256; $b++) { $k = $i * 256 + $b; if ($k -lt $data.Length) { $out[$o + 32 + $b] = $data[$k] } }
        [BitConverter]::GetBytes([Convert]::ToUInt32('0AB16F30', 16)).CopyTo($out, $o + 508)
    }
    [System.IO.File]::WriteAllBytes($Path, $out)
}

$StockText = ('x' * 300) + 'SlimeVR-Tracker-nRF 0.6.9+0 (Commit b0ae68d4b83a, Build 2025-09-07 02:22:53)' + ('y' * 200) + 'promicro_uf2/nrf52840/chrysalis'
$StockUf2 = Join-Path $Root 'stock.uf2'
New-FakeUf2 -Path $StockUf2 -Text $StockText -Blocks 16

$InfoUf2Text = "UF2 Bootloader 0.9.2-SlimeVR.7 lib/nrfx (v2.0.0) lib/tinyusb (0.12.0-145-g9775e7691) lib/uf2 (remotes/origin/configupdate-9-gadbb8c7)`r`nModel: SlimeVR SlimeNRF Tracker ProMicro`r`nBoard-ID: nRF52840-SlimeNRFTracker-ProMicro`r`nDate: Jun 18 2025`r`nSoftDevice: not found`r`n"

function Get-SimInfo {
    param($T)
    $mag = ''
    if ($T.Firmware -ne 'stock') {
        $name = if ($T.Firmware -eq 'magnone') { 'None' } else { 'QMC6309' }
        $mag = "`r`nMagnetometer: $name`r`nInterface: I2C, external`r`nAddress: 0xFC00`r`n" + (Get-SimMagstat $T)
    }
    "info`r`nSlimeVR SlimeNRF Tracker ProMicro`r`nSlimeVR-Tracker-nRF $($T.Version) (Commit $($T.Commit), Build 2026-12-07 14:28:00)`r`n`r`nBoard: promicro_uf2`r`nSOC: nrf52840`r`nTarget: $($T.Target)`r`n`r`nIMU: $($T.Imu)`r`nInterface: SPI`r`nAddress: 0x00F2`r`n$mag`r`nAccelerometer matrix:`r`n0.00000 1.00000 0.00000 0.00000`r`nGyroscope bias: 0.38542 -0.08745 0.18663`r`n`r`nFusion: VQF`r`n`r`nTracker ID: $($T.TrackerId)`r`nDevice address: $($T.Address)`r`nReceiver address: 112233445566`r`n`r`nBattery: Waiting for valid reading`r`n"
}

function Get-SimMagstat {
    param($T)
    if ($T.Firmware -eq 'magnone') {
        return "IMU I2C master: configuration 0, self-test -6, status 0x03, device status 0x0E`r`nIMU I2C master transactions: 20, failed: 20`r`nMagnetometer detected: None`r`n"
    }
    "IMU I2C master: configuration 0, self-test 0, status 0x03, device status 0x0E`r`nIMU I2C master setup: 1 self-tests, the first gave 0 (status 0x02)`r`nIMU I2C master setup before the scan: 2 self-tests, the first gave -6 (status 0x03), 2 setups since the start`r`nIMU I2C master transactions: 131, failed: 18`r`nMagnetometer detected: QMC6309`r`nRaw stream: running, rest rate (10Hz)`r`nRaw stream reads: 104, failed: 0, packets: 88`r`nLast raw sample (gauss): -1.0668 -0.7993 -0.1565`r`n"
}

# ---------------------------------------------------------------------------------------
# Simulation: one tracker that can be in app or bootloader mode, a receiver, extra trackers
# ---------------------------------------------------------------------------------------

function Reset-Sim {
    param([string]$Mode = 'app')
    $drive = Join-Path $Root ('drive-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $script:Sim = @{
        Mode         = $Mode                 # app, boot, off
        Port         = 'COM99'
        Serial       = 'ABCDEF0123456789'
        T            = @{ Firmware = 'stock'; Version = '0.6.9+0'; Commit = 'b0ae68d4b83a'; Target = 'promicro_uf2/nrf52840/chrysalis'; Imu = 'ICM-45686'; TrackerId = '3'; Address = 'AABBCCDDEEFF' }
        CurrentFile  = $StockUf2             # what CURRENT.UF2 reads as
        Drive        = $drive
        Receiver     = $true
        Extra        = @()                   # more trackers: @{ Port; Serial; T }
        AcceptImage  = $true
        AfterMag     = 'mag'                 # firmware state after flashing an image with the stream
        Calls        = New-Object System.Collections.Generic.List[string]
        Answers      = New-Object System.Collections.Generic.Queue[string]
        Prompts      = New-Object System.Collections.Generic.List[string]
        Flashed      = $null                 # path of the last image the "bootloader" took
        Stamp        = '2026-12-07_15-00-00'
    }
    if ($Mode -eq 'boot') { New-SimDrive }
}

function New-SimDrive {
    [void](New-Item -ItemType Directory -Path $Sim.Drive -Force)
    Copy-Item -LiteralPath $Sim.CurrentFile -Destination (Join-Path $Sim.Drive 'CURRENT.UF2')
    [System.IO.File]::WriteAllText((Join-Path $Sim.Drive 'INFO_UF2.TXT'), $InfoUf2Text)
}

# The bootloader takes a .uf2 file copied onto the drive and restarts into it.
function Sync-Sim {
    if ($Sim.Mode -ne 'boot' -or -not $Sim.AcceptImage -or -not (Test-Path -LiteralPath $Sim.Drive)) { return }
    $new = @(Get-ChildItem -LiteralPath $Sim.Drive -Filter '*.uf2' | Where-Object { $_.Name -ne 'CURRENT.UF2' })
    if ($new.Count -eq 0) { return }
    $kept = Join-Path $Root ('flashed-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.uf2')
    Copy-Item -LiteralPath $new[0].FullName -Destination $kept
    $u = Read-IbisUf2 $kept
    $Sim.Flashed = $kept
    $Sim.FlashedName = $new[0].Name
    $Sim.CurrentFile = $kept
    $Sim.T.Commit = $u.Commit
    $Sim.T.Version = $u.Version
    $Sim.T.Firmware = if ($u.RawMagStream) { $Sim.AfterMag } else { 'stock' }
    Remove-Item -LiteralPath $Sim.Drive -Recurse -Force
    $Sim.Mode = 'app'
    if ($Sim.SerialAfterFlash) { $Sim.Serial = $Sim.SerialAfterFlash }
}

function Get-IbisUsbDevices {
    Sync-Sim
    $list = @()
    if ($Sim.Receiver) { $list += [pscustomobject]@{ Kind = 'Receiver'; Port = 'COM3'; Serial = 'FEDCBA9876543210'; InstanceId = 'sim-receiver' } }
    if ($Sim.Mode -eq 'app') { $list += [pscustomobject]@{ Kind = 'Tracker'; Port = $Sim.Port; Serial = $Sim.Serial; InstanceId = 'sim-tracker' } }
    if ($Sim.Mode -eq 'boot') { $list += [pscustomobject]@{ Kind = 'Bootloader'; Port = $null; Serial = $(if ($Sim.BootSerial) { $Sim.BootSerial } else { $Sim.Serial }); InstanceId = 'sim-boot' } }
    foreach ($e in $Sim.Extra) { $list += [pscustomobject]@{ Kind = 'Tracker'; Port = $e.Port; Serial = $e.Serial; InstanceId = 'sim-extra' } }
    $list
}

function Get-IbisBootDrives {
    Sync-Sim
    if ($Sim.Mode -eq 'boot' -and (Test-Path -LiteralPath $Sim.Drive)) { $Sim.Drive }
}

function Invoke-IbisConsole {
    param($Device, [string[]]$Commands)
    Assert-IbisTracker $Device
    foreach ($c in $Commands) { if ($script:IbisReadOnlyCommands -notcontains $c) { throw "not read-only: $c" } }
    $Sim.Calls.Add("console $($Device.Port) $($Commands -join ',')")
    $t = $null
    if ($Device.Port -eq $Sim.Port -and $Sim.Mode -eq 'app') { $t = $Sim.T }
    foreach ($e in $Sim.Extra) { if ($Device.Port -eq $e.Port) { $t = $e.T } }
    if (-not $t) { throw "$($Device.Port) could not be opened (simulated)" }
    $answers = @{}
    foreach ($c in $Commands) { $answers[$c] = if ($c -eq 'info') { Get-SimInfo $t } elseif ($c -eq 'magstat') { "magstat`r`n" + (Get-SimMagstat $t) } else { "Uptime: 00:00:10`r`n" } }
    $answers
}

function Send-IbisDfu {
    param($Device)
    Assert-IbisTracker $Device
    $Sim.Calls.Add("dfu $($Device.Port)")
    if ($Device.Port -ne $Sim.Port) { throw 'dfu sent to the wrong tracker' }
    $Sim.Mode = 'boot'
    New-SimDrive
}

function Read-IbisAnswer {
    param([string]$Prompt)
    $Sim.Prompts.Add($Prompt)
    if ($Sim.Answers.Count -eq 0) { throw "unexpected prompt: $Prompt" }
    $Sim.Answers.Dequeue()
}

function Wait-IbisMs { param([int]$Milliseconds) }
function Get-IbisTimestamp { $Sim.Stamp }
function Write-IbisLine { param([string]$Text = '', [string]$Color = '') $script:IbisLog.Add($Text) }

# ---------------------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------------------

$script:Passed = 0
$script:Failed = 0

function Assert-That {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "assertion failed: $Message" }
}

function Get-LogText { $script:IbisLog -join "`n" }

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Host "PASS  $Name" -ForegroundColor Green
    }
    catch {
        $script:Failed++
        Write-Host "FAIL  $Name : $($_.Exception.Message)" -ForegroundColor Red
        Write-Host ("      log: " + ((Get-LogText) -replace "`n", "`n           ")) -ForegroundColor DarkGray
    }
}

function Get-Backups {
    param([string]$BackupRoot)
    if (-not (Test-Path -LiteralPath $BackupRoot)) { return @() }
    @(Get-ChildItem -LiteralPath $BackupRoot -Recurse -Filter 'CURRENT.UF2' | ForEach-Object { $_.DirectoryName })
}

# ---------------------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------------------

Test-Case 'images: the daily image parses and passes the checks' {
    $u = Read-IbisUf2 $DailyImage
    Assert-That ($u.Commit -eq 'add3ed9ca45e') "commit $($u.Commit)"
    Assert-That ($u.Version -eq '0.6.9+0') "version $($u.Version)"
    Assert-That $u.RawMagStream 'raw stream string'
    Assert-That $u.ForChrysalis 'chrysalis target'
    Assert-That (@(Test-IbisImage $u).Count -eq 0) "problems: $(@(Test-IbisImage $u) -join '; ')"
    Assert-That ((Get-IbisListedHash $DailyImage) -eq $u.Sha256) 'SHA256SUMS entry'
}

Test-Case 'images: wrong family, address range and board are refused' {
    $p = Join-Path $Root 'bad-family.uf2'
    New-FakeUf2 -Path $p -Text $StockText -Family 0x12345678
    Assert-That ((@(Test-IbisImage (Read-IbisUf2 $p)) -join ';') -match 'family') 'family'
    $p = Join-Path $Root 'bad-range.uf2'
    New-FakeUf2 -Path $p -Text $StockText -Start 0xE9F00 -Blocks 4
    Assert-That ((@(Test-IbisImage (Read-IbisUf2 $p)) -join ';') -match 'outside the application area') 'range'
    $p = Join-Path $Root 'bad-board.uf2'
    New-FakeUf2 -Path $p -Text ($StockText -replace 'chrysalis', 'spi')
    Assert-That ((@(Test-IbisImage (Read-IbisUf2 $p)) -join ';') -match 'Chrysalis') 'board'
    $p = Join-Path $Root 'not-uf2.uf2'
    [System.IO.File]::WriteAllBytes($p, (New-Object byte[] 1024))
    $threw = $false; try { [void](Read-IbisUf2 $p) } catch { $threw = $true }
    Assert-That $threw 'zero bytes are not a UF2 file'
}

Test-Case 'guards: the console and dfu refuse a receiver and non read-only commands without opening a port' {
    $receiver = [pscustomobject]@{ Kind = 'Receiver'; Port = 'COM3'; Serial = 'X'; InstanceId = 'x' }
    $tracker = [pscustomobject]@{ Kind = 'Tracker'; Port = 'COM250'; Serial = 'Y'; InstanceId = 'y' }
    foreach ($case in @(
            @{ Block = { & $OriginalInvokeConsole -Device $receiver -Commands 'info' }; Expect = 'not a tracker' },
            @{ Block = { & $OriginalSendDfu -Device $receiver }; Expect = 'not a tracker' },
            @{ Block = { & $OriginalInvokeConsole -Device $tracker -Commands 'set' }; Expect = 'not a read-only' },
            @{ Block = { & $OriginalInvokeConsole -Device $tracker -Commands 'dfu' }; Expect = 'not a read-only' },
            @{ Block = { & $OriginalInvokeConsole -Device $tracker -Commands 'reboot' }; Expect = 'not a read-only' })) {
        $msg = ''
        try { & $case.Block } catch { $msg = $_.Exception.Message }
        Assert-That ($msg -match $case.Expect) "expected '$($case.Expect)', got '$msg'"
    }
}

Test-Case 'verdicts: magstat lines' {
    $t = @{ Firmware = 'mag' }
    $v = Get-IbisMagVerdict (Get-SimMagstat $t)
    Assert-That ($v.Ok -and $v.Text -eq 'Magnetometer: QMC6309, raw stream running') $v.Text
    $v = Get-IbisMagVerdict (Get-SimMagstat @{ Firmware = 'magnone' })
    Assert-That (-not $v.Ok -and $v.Text -match 'NOT FOUND' -and $v.Text -match 'nothing answered') $v.Text
    $v = Get-IbisMagVerdict "Magnetometer detected: QMC6309`r`nRaw stream: not configured, motion rate (0Hz)`r`n"
    Assert-That (-not $v.Ok -and $v.Text -match 'could not be configured') $v.Text
    $v = Get-IbisMagVerdict "Magnetometer detected: QMC6309`r`nRaw stream: running, motion rate (100Hz)`r`nRaw stream reads: 100, failed: 30, packets: 60`r`n"
    Assert-That (-not $v.Ok -and $v.Text -match '30 of 100') $v.Text
}

$BR = Join-Path $Root 'backups'

Test-Case 'flash: stock tracker gets the daily image, backup first, receiver untouched' {
    Reset-Sim
    $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 0) "exit $code"
    $calls = $Sim.Calls -join ' | '
    Assert-That ($calls -eq 'console COM99 info | dfu COM99 | console COM99 info,magstat') $calls
    Assert-That ($calls -notmatch 'COM3') 'receiver opened'
    $folder = Join-Path $BR 'AABBCCDDEEFF\2026-12-07_15-00-00'
    Assert-That ((Get-IbisSha256 (Join-Path $folder 'CURRENT.UF2')) -eq (Get-IbisSha256 $StockUf2)) 'backup equals the stock firmware'
    Assert-That ([System.IO.File]::ReadAllText((Join-Path $folder 'INFO_UF2.TXT')) -eq $InfoUf2Text) 'INFO_UF2.TXT'
    $meta = Get-Content -LiteralPath (Join-Path $folder 'backup-info.txt') -Raw
    Assert-That ($meta -match "CURRENT.UF2 SHA-256: $(Get-IbisSha256 $StockUf2)") 'hash recorded'
    Assert-That ($meta -match 'Address: AABBCCDDEEFF') 'address recorded'
    Assert-That (Test-Path -LiteralPath (Join-Path $folder 'flash-log.txt')) 'log written'
    Assert-That (Test-Path -LiteralPath (Join-Path $folder 'console-info-before.txt')) 'console before'
    Assert-That ((Get-IbisSha256 $Sim.Flashed) -eq (Get-IbisSha256 $DailyImage)) 'the drive got the daily image'
    Assert-That ((Get-LogText) -match 'Magnetometer: QMC6309, raw stream running') 'verdict'
    Assert-That ((Get-LogText) -match [regex]::Escape("-Restore `"$folder`"")) 'undo command printed'
}

Test-Case 'restore: the backup goes back, a new backup is taken, the old one is untouched' {
    $first = Join-Path $BR 'AABBCCDDEEFF\2026-12-07_15-00-00'
    $firstHash = Get-IbisSha256 (Join-Path $first 'CURRENT.UF2')
    Reset-Sim
    $Sim.T.Firmware = 'mag'; $Sim.T.Commit = 'add3ed9ca45e'; $Sim.CurrentFile = $DailyImage
    $Sim.Stamp = '2026-12-07_15-10-00'
    $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Restore -RestoreFolder $first -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 0) "exit $code"
    Assert-That ($Sim.FlashedName -eq 'RESTORE.UF2') "copied as $($Sim.FlashedName)"
    Assert-That ((Get-IbisSha256 $Sim.Flashed) -eq $firstHash) 'the backup was flashed'
    Assert-That ((Get-IbisSha256 (Join-Path $first 'CURRENT.UF2')) -eq $firstHash) 'first backup unchanged'
    $second = Join-Path $BR 'AABBCCDDEEFF\2026-12-07_15-10-00'
    Assert-That ((Get-IbisSha256 (Join-Path $second 'CURRENT.UF2')) -eq (Get-IbisSha256 $DailyImage)) 'second backup holds the magnetometer firmware'
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info | dfu COM99 | console COM99 info') ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'no magnetometer stream \(as expected') 'restore verdict'
}

Test-Case 'restore: a damaged backup is refused before anything is sent' {
    $dir = Join-Path $Root 'damaged\AABBCCDDEEFF\2026-01-01_00-00-00'
    [void](New-Item -ItemType Directory -Path $dir -Force)
    Copy-Item -LiteralPath $StockUf2 -Destination (Join-Path $dir 'CURRENT.UF2')
    [System.IO.File]::WriteAllLines((Join-Path $dir 'backup-info.txt'), [string[]]@('CURRENT.UF2 SHA-256: ' + ('0' * 64)))
    Reset-Sim
    $code = Invoke-IbisMain -Mode Restore -RestoreFolder $dir -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 1) "exit $code"
    Assert-That ($Sim.Calls.Count -eq 0) ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'does not match the one recorded') 'message'
}

Test-Case 'flash: answering no changes nothing' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_15-20-00'
    $Sim.Answers.Enqueue('n')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 2) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info') ($Sim.Calls -join ' | ')
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $BR 'AABBCCDDEEFF\2026-12-07_15-20-00'))) 'no backup folder'
}

Test-Case 'flash: only the receiver plugged in: nothing is opened' {
    Reset-Sim -Mode off
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 1) "exit $code"
    Assert-That ($Sim.Calls.Count -eq 0) ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'Only the receiver is plugged in') 'receiver message'
}

Test-Case 'flash: two trackers: asks which, stops on an invalid answer' {
    Reset-Sim
    $Sim.Extra = @(@{ Port = 'COM98'; Serial = '1111222233334444'; T = @{ Firmware = 'stock'; Version = '0.6.9+0'; Commit = 'b0ae68d4b83a'; Target = 'promicro_uf2/nrf52840/chrysalis'; Imu = 'ICM-45686'; TrackerId = '6'; Address = '112233445599' } })
    $Sim.Answers.Enqueue('x')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 2) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info | console COM98 info') ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'address 112233445599') 'second tracker listed'
}

Test-Case 'flash: two trackers: flashes the chosen one only' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_15-30-00'
    $Sim.Extra = @(@{ Port = 'COM98'; Serial = '1111222233334444'; T = @{ Firmware = 'stock'; Version = '0.6.9+0'; Commit = 'b0ae68d4b83a'; Target = 'promicro_uf2/nrf52840/chrysalis'; Imu = 'ICM-45686'; TrackerId = '6'; Address = '112233445599' } })
    $Sim.Answers.Enqueue('1'); $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 0) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info | console COM98 info | console COM99 info | dfu COM99 | console COM99 info,magstat') ($Sim.Calls -join ' | ')
}

Test-Case 'flash: after the restart the tracker is found even if its USB serial differs, not mixed up with another' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_15-35-00'
    $Sim.SerialAfterFlash = '5555666677778888'
    $Sim.Extra = @(@{ Port = 'COM98'; Serial = '1111222233334444'; T = @{ Firmware = 'stock'; Version = '0.6.9+0'; Commit = 'b0ae68d4b83a'; Target = 'promicro_uf2/nrf52840/chrysalis'; Imu = 'ICM-45686'; TrackerId = '6'; Address = '112233445599' } })
    $Sim.Answers.Enqueue('1'); $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 0) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -match 'dfu COM99 \| console COM99 info,magstat$') ($Sim.Calls -join ' | ')
}

Test-Case 'flash: a bootloader USB serial that differs from the running one is accepted when it is the only one' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_15-36-00'
    $Sim.BootSerial = '7777888899990000'
    $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 0) "exit $code"
    Assert-That ((Get-LogText) -match 'instead of ABCDEF0123456789') 'note'
}

Test-Case 'flash: other firmware versions, boards and IMUs are refused before dfu' {
    foreach ($change in @(
            @{ Key = 'Version'; Value = '1.0.0'; Expect = 'runs firmware 1\.0\.0, not 0\.6\.9' },
            @{ Key = 'Target'; Value = 'promicro_uf2/nrf52840/spi'; Expect = 'reports the board' },
            @{ Key = 'Imu'; Value = 'LSM6DSV'; Expect = 'reports the IMU' })) {
        Reset-Sim
        $Sim.T[$change.Key] = $change.Value
        $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
        Assert-That ($code -eq 1) "exit $code for $($change.Key)"
        Assert-That ($Sim.Prompts.Count -eq 0) "asked for $($change.Key)"
        Assert-That ((Get-LogText) -match $change.Expect) "message for $($change.Key)"
        Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info') ($Sim.Calls -join ' | ')
    }
}

Test-Case 'flash: an existing backup folder is never overwritten (stops before dfu)' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_15-40-00'
    $existing = Join-Path $BR 'AABBCCDDEEFF\2026-12-07_15-40-00'
    [void](New-Item -ItemType Directory -Path $existing -Force)
    [System.IO.File]::WriteAllText((Join-Path $existing 'CURRENT.UF2'), 'keep me')
    $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 1) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info') ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'already exists\. Backups are never overwritten') 'message'
    Assert-That ([System.IO.File]::ReadAllText((Join-Path $existing 'CURRENT.UF2')) -eq 'keep me') 'existing file kept'
}

Test-Case 'flash: two reads of CURRENT.UF2 differ: stops, the image is not copied' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_15-50-00'
    $Sim.Answers.Enqueue('y')
    function Read-IbisDriveFile { param([string]$Path) $b = [System.IO.File]::ReadAllBytes($Path); if ($Path -like '*CURRENT.UF2') { $b[100] = $b[100] -bxor 0xFF }; , $b }
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 1) "exit $code"
    Assert-That ($null -eq $Sim.Flashed) 'nothing flashed'
    Assert-That (@(Get-ChildItem -LiteralPath $Sim.Drive -Filter '*.uf2' | Where-Object { $_.Name -ne 'CURRENT.UF2' }).Count -eq 0) 'no image on the drive'
    Assert-That ((Get-LogText) -match 'two reads of CURRENT.UF2 differ') 'message'
    Assert-That ((Get-LogText) -match 'waiting in bootloader mode') 'bootloader advice'
}

Test-Case 'flash: the bootloader does not take the image' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_16-00-00'
    $Sim.AcceptImage = $false
    $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 1) "exit $code"
    Assert-That ((Get-LogText) -match 'did not take the image') 'message'
    Assert-That ((Get-LogText) -match '-Restore') 'restore advice'
}

Test-Case 'flash: magnetometer not found after the flash: reads magstat again, says what to do' {
    Reset-Sim
    $Sim.Stamp = '2026-12-07_16-10-00'
    $Sim.AfterMag = 'magnone'
    $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 1) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info | dfu COM99 | console COM99 info,magstat | console COM99 magstat') ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'Magnetometer: NOT FOUND') 'verdict'
    Assert-That ((Get-LogText) -match '-Check') 'advice'
}

Test-Case 'flash: a tracker already in bootloader mode is backed up under its USB serial' {
    Reset-Sim -Mode boot
    $Sim.Stamp = '2026-12-07_16-20-00'
    $Sim.Answers.Enqueue('y')
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 0) "exit $code"
    Assert-That (Test-Path -LiteralPath (Join-Path $BR 'usb-ABCDEF0123456789\2026-12-07_16-20-00\CURRENT.UF2')) 'backup under the serial'
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info,magstat') ($Sim.Calls -join ' | ')
}

Test-Case 'check: magnetometer firmware' {
    Reset-Sim
    $Sim.T.Firmware = 'mag'; $Sim.T.Commit = 'add3ed9ca45e'
    $code = Invoke-IbisMain -Mode Check -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 0) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info | console COM99 magstat') ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'Verdict: Magnetometer: QMC6309, raw stream running') 'verdict'
}

Test-Case 'check: stock firmware' {
    Reset-Sim
    $code = Invoke-IbisMain -Mode Check -Dry $false -BackupRootFolder $BR
    Assert-That ($code -eq 1) "exit $code"
    Assert-That (($Sim.Calls -join ' | ') -eq 'console COM99 info') ($Sim.Calls -join ' | ')
    Assert-That ((Get-LogText) -match 'without the magnetometer stream') 'verdict'
}

Test-Case 'dry run: no port, no prompt, nothing written' {
    Reset-Sim
    function Invoke-IbisConsole { throw 'dry run opened a port' }
    function Send-IbisDfu { throw 'dry run sent dfu' }
    function Copy-IbisImage { throw 'dry run copied' }
    $dryRoot = Join-Path $Root 'dry-backups'
    foreach ($mode in 'Flash', 'Check') {
        $code = Invoke-IbisMain -Mode $mode -ImagePath $DailyImage -Dry $true -BackupRootFolder $dryRoot
        Assert-That ($code -eq 0) "exit $code ($mode)"
    }
    $code = Invoke-IbisMain -Mode Restore -RestoreFolder (Join-Path $BR 'AABBCCDDEEFF\2026-12-07_15-00-00') -Dry $true -BackupRootFolder $dryRoot
    Assert-That ($code -eq 0) "exit $code (Restore)"
    Assert-That ($Sim.Prompts.Count -eq 0) 'prompted'
    Reset-Sim -Mode off
    $code = Invoke-IbisMain -Mode Flash -ImagePath $DailyImage -Dry $true -BackupRootFolder $dryRoot
    Assert-That ($code -eq 0) "exit $code (no tracker)"
    Assert-That (-not (Test-Path -LiteralPath $dryRoot)) 'backup root created'
    Assert-That ($Sim.Prompts.Count -eq 0) 'prompted'
    Assert-That ((Get-LogText) -match 'Dry run finished') 'finished'
}

Remove-Item -LiteralPath $Root -Recurse -Force
Write-Host ''
Write-Host "$script:Passed passed, $script:Failed failed"
if ($script:Failed -gt 0) { exit 1 }
