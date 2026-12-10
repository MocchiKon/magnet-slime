# Ibis trackers: magnetometer firmware

VYRO's Ibis V2 trackers have a magnetometer (a QMC6309, found on every unit flashed so far) that
their firmware never reads. This page describes a firmware that streams it to the server, so
that this fork can stop the heading drift ([MAGNETOMETER.md](MAGNETOMETER.md)), and the script
that flashes it with a backup. The short version is the README section "Flashing Ibis trackers".

## Which trackers

- **VYRO Ibis V2 "Chrysalis"**: ProMicro nRF52840 board, ICM-45686 IMU with the QMC6309 wired
  to the IMU's auxiliary I2C bus, Adafruit UF2 bootloader 0.9.2-SlimeVR.7.
- Running **SlimeVR-Tracker-nRF 0.6.9** (console `info`: `SlimeVR-Tracker-nRF 0.6.9+0 (Commit
  b0ae68d4b83a, ...)`, `Target: promicro_uf2/nrf52840/chrysalis`) with the **0.6.9 receiver**
  (Holyiot-21017, USB id 1209:7690).
- Not for VYRO's newer "Mochi" boards, nor for trackers already updated to newer official
  firmware: those use a newer receiver firmware, and a 0.6.9-based tracker would not connect to
  it.

The script reads the tracker's board, IMU and firmware version and the bootloader's board id
first and refuses anything else.

**The receiver is not changed and the trackers do not need to be paired again.** Pairing and
calibration live in a flash area that a UF2 file cannot write (above 0xEA000); after three
flashes of one tracker its pairing and gyroscope calibration were unchanged. Only the
"Accumulated" uptime counter in `info` starts again when a different firmware is flashed.

## What the firmware changes

It is the 0.6.9 source VYRO built from, plus 14 small patches
([tools/ibis/firmware](../../tools/ibis/firmware/README.md)):

- **The magnetometer is reached.** In 0.6.9 the setup of the IMU's I2C master is a stub, so the
  scan for a magnetometer behind the IMU never runs. The patches implement it, set it up again
  after every IMU reset, and after a cold start wait up to 150 ms for the QMC6309, which is not
  ready at once (without that wait most cold starts ended without a magnetometer).
- **Raw samples go to the server** in the standard packet type 4 (rotation plus magnetometer),
  which the unchanged receiver already forwards: chip axes, uncalibrated. While the tracker
  moves, a type 4 packet replaces every third rotation packet, so the radio sends no more packets
  than before; the acceleration that packet leaves out is carried in the next one.
- **The tracker's own fusion stays 6-axis**, as in 0.6.9, and the tracker reports its
  magnetometer as present but not in use. That tells the server the samples are raw.
- **Console:** `info` gains a Magnetometer section, and `magstat` prints the magnetometer state.
- **The accelerometer's 6-side calibration is repaired.** It fitted nine values to six resting
  faces, so its cross-axis terms were noise (two runs on one tracker differed by up to 0.008).
  It now fits the offset and the scale of each axis and leaves the cross-axis terms zero; runs on
  one tracker agree to 0.0005 g. A calibration made with an older firmware stays stored until
  `6-side` is run again.
- Sleep, the button, the LED, the battery reading and the radio protocol are unchanged.

## Rates, sleep and battery

| | Value | Measured? |
|---|---|---|
| Magnetometer samples while moving | about 55/s (one every 18 ms, in place of a rotation packet) | Designed; not measured on a moving tracker |
| While awake and still (after 2 s without motion) | one every 132 ms, 7-8/s | Seen |
| While asleep | none, as before | Seen |
| Sleep | unchanged: resting trackers went to sleep about 15 minutes after they were last handled, with the stream running, on battery and on USB | Measured (25-minute log, three trackers) |
| Magnetometer found at start | on all three flashed trackers; on one of them at 8 of 8 cold starts (7 needing 2-3 tries within the 150 ms wait) and 3 of 3 restarts | Measured |
| Battery | estimated: +0.7 to 1.2 mA while moving (15 to 35 % shorter runtime while moving), +0.15 to 0.2 mA while awake and still | **Not measured** against a stock tracker |

Also not measured yet: the sensor loop time and tracking quality against stock. Report what you
see.

## With the official SlimeVR server and other programs

- **Official SlimeVR Server:** works like a stock tracker. It reads packet type 4 as a rotation
  packet (checked in its source, the v0.x and the v22 line) and never uses a magnetometer
  itself, so the heading drifts as before; the raw samples show up only in its IMU visualizer.
  While moving, a third of the rotation packets carry no acceleration of their own (the next one
  carries the mean of both).
- **This fork:** calibrates the magnetometer and corrects the heading. Trackers without this
  firmware behave as before, so mixed sets work.
- **Other programs reading the receiver** (for example SludgeVR): they see a firmware change on
  each flashed tracker (SludgeVR then drops its stored mounting once), the acceleration pattern
  above, and at rest a rotation packet every 132 ms where a stock tracker sends none, which can
  upset a "no packet means still" rule. Not tried.

## Calibrating the tracker itself

Two calibrations, over USB, both optional (the flash script never starts them):

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\ibis\calibrate-ibis.ps1 Gyro
powershell -ExecutionPolicy Bypass -File .\tools\ibis\calibrate-ibis.ps1 SixSide
```

- `Gyro` (console `calibrate`): the gyroscope's zero offset. Leave the tracker switched on for about five minutes,
  then lay it down at any angle and do not touch it or its cable for about seven seconds.
- `SixSide` (console `6-side`): the accelerometer. Rest the tracker on each of its six faces, in any order: an even
  blink means it waits for a still face, a steady light that it records, two quick flashes that
  the face is done. Once started it runs on the tracker, so the cable can be unplugged.

Both restart the tracker's heading. `calibrate-ibis.ps1 Info` shows the stored values. Calibrate the
magnetometer after `SixSide`, not before: its fit uses the tracker's tilt.

**Flash one tracker first** and use it for a whole session (tracking, sleep and wake, charging)
before flashing the others.

## Flashing

The README has the steps. What `tools/ibis/flash-ibis.ps1` does (Windows PowerShell 5.1, no
installs):

1. Checks the image: a UF2 file for the nRF52840 that writes only the application area
   (0x1000 to 0xEA000), built for the Chrysalis board, and matching `SHA256SUMS`.
2. Finds the tracker by its USB id (1209:7692), never by COM number. The receiver (1209:7690) is
   listed as ignored and never opened. With several trackers plugged in it shows each one and
   asks which.
3. Reads `info` and shows the tracker ID, address, firmware, board, IMU, magnetometer and
   receiver; refuses other boards, IMUs or firmware versions; asks before changing anything.
4. Sends `dfu`. The tracker restarts into its bootloader and a drive `SLIMENRFTRK` appears.
   Windows may open a window for it.
5. Checks `INFO_UF2.TXT` (bootloader version, board `nRF52840-SlimeNRFTracker-ProMicro`, no
   SoftDevice).
6. Backs up `CURRENT.UF2` (the firmware on the tracker) and `INFO_UF2.TXT` into
   `%USERPROFILE%\Ibis-tracker-backups\<address>\<date-time>\`, each read twice and compared by
   SHA-256; stops if they differ, never overwrites a backup. It also saves `info`, the hashes and
   a log there.
7. Copies the image onto the drive. The drive disappears and the tracker restarts; Windows may
   report an error at that moment, which is normal.
8. Waits for the tracker's console, then prints `info` and `magstat` and a verdict:
   `Magnetometer: QMC6309, raw stream running`, or what went wrong and what to do.

Options: `-Check` only reads `info` and `magstat` (changes nothing); `-DryRun` prints each step
without opening a port or writing anything; `-Image <file>` flashes another image (the
reference test build, a rebuild); `-Restore <backup folder>` puts a backup back.

Only `info`, `magstat` and `dfu` are ever sent. (Some console commands change the tracker or,
like `set` without an argument, crash the 0.6.9 firmware; the script cannot send them.)

`tools/ibis/test/flash-ibis.Tests.ps1` runs the script against a simulated tracker, receiver and
bootloader drive (no port is opened): flashing, restoring, refusals, a failed backup read, a
bootloader that does not take the image, a missing magnetometer, the dry run. Run it after
changing the script.

## Undo

Plug the tracker in and run the `-Restore` command the script printed at the end, for example

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\ibis\flash-ibis.ps1 -Restore "$env:USERPROFILE\Ibis-tracker-backups\AABBCCDDEEFF\2026-12-07_14-30-00"
```

It flashes the backed-up `CURRENT.UF2` the same way (and backs up the current firmware first).
`CURRENT.UF2` holds the application only, not the bootloader, pairing or calibration, which are
never touched. Keep the backups: VYRO no longer offers the 0.6.9 tracker firmware for download.

## Troubleshooting

- **No tracker found:** use a data cable (many USB-C cables only charge); turn the USB-C plug over
  (on some trackers the socket connects only one way round); move the tracker or press its button
  once to wake it. The script waits a minute for it.
- **"COMn is in use by another program":** close the serial console in SlimeVR, Arduino, a
  terminal, or another copy of the script. SlimeVR itself can stay open.
- **Magnetometer NOT FOUND after flashing:** press the tracker's button once (it restarts), wait
  10 s, run the script with `-Check`. The tracker still tracks like a stock one meanwhile. If it
  stays not found, put the backup back and report the `magstat` lines.
- **The drive stays and the tracker does not restart:** the bootloader did not take the image.
  The tracker waits in bootloader mode until an image is copied; run the printed `-Restore`
  command, or copy the backup's `CURRENT.UF2` onto the drive under another name, for example
  `RESTORE.UF2`.
- **The script was stopped while the tracker was in bootloader mode:** run it again. It finds
  the tracker in bootloader mode, backs it up (filed under its USB serial number, as the address
  cannot be read in that mode) and flashes it.
- **On USB the tracker stays awake** for up to 15 minutes without motion (the 0.6.9 firmware
  postpones sleep while plugged in). That is normal; unplug it when done.

## Recovery when the firmware does not start

Flashing never touches the bootloader, so a tracker can always be brought back:

1. While a firmware runs, four or five quick presses of the button also put the tracker into
   bootloader mode (the drive `SLIMENRFTRK` appears).
2. If no firmware runs (no LED, no console, the button does nothing), only the bootloader is
   left, and it reads no button. Open the case and double-tap RESET: connect the ProMicro's RST
   pin to GND twice within half a second. The drive appears.
3. Copy the backup's `CURRENT.UF2` (as `RESTORE.UF2`) or the daily image onto the drive, or run
   the script with `-Restore`, which handles a tracker already in bootloader mode.

The daily image restarts after a crash, as the stock firmware does. The test build
(`..._crash-to-bootloader.uf2`) instead stays in bootloader mode after a crash, so that a
firmware that crashed at every start could still be replaced without opening the case.

## Source

The firmware source travels with this fork as a patch series on top of the 0.6.9 commit
`b0ae68d4b83a`, with images, checksums and build steps: [tools/ibis/firmware](../../tools/ibis/firmware/README.md).
SlimeVR-Tracker-nRF is MIT / Apache-2.0; so are the patches.

## For the fork owner

State of the trackers on the 0.6.9 receiver (10 December 2026; tracker IDs as `info` prints them):

| Tracker | Firmware | Next |
|---|---|---|
| 0, 1, 4, 5, 7 | The daily image `mag-0.6.9_5ab7735_daily.uf2`, with the gyroscope and 6-side calibrations done | Use 0, 4 and 5 for a whole session; calibrate the magnetometers again (the tilt changed). 1 is the "unreliable" one |
| 2, 3, 6 | Stock 0.6.9 (the worn ones) | Stay stock until SludgeVR's worn comparison (its manual test MT-9) is recorded, then flash |
