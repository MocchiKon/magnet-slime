# magnet-slime

An unofficial fork of [SlimeVR Server](https://github.com/SlimeVR/SlimeVR-Server) that uses the
trackers' **magnetometers on the server** to stop heading (yaw) drift. It is not affiliated with
or endorsed by SlimeVR B.V.

Everything else is upstream SlimeVR Server, release `v22.0.0-rc.6` (see [Branch](#branch)). The
fork is maintained on its own and brought up to newer upstream releases from time to time.

## What it adds

- **Heading drift removal.** For trackers whose firmware sends raw magnetometer samples but only
  fuses gyro and accelerometer, the server estimates the heading of the earth's field and corrects
  the tracker's drifting heading with it. Yaw resets are needed far less often.
- **Manual guided magnetometer calibration.** Gain, soft iron, hard iron and how the magnetometer chip
  is mounted relative to the IMU are fitted from the IMU orientation during a guided calibration.
  No per-board axis tables: any tracker that streams raw samples next to its orientation works.
  Calibrations are stored per tracker and are not replaced automatically.
- **Disturbance rejection ("anti-mag").** Samples whose field strength, inclination or heading do
  not fit (a phone next to a tracker, speakers, metal furniture) are rejected or weighted down.
  The learnt gyro drift keeps the heading meanwhile.
- **Recovery without resets.** A tracker that restarts its own fusion (button, reboot) gets its
  heading back from the magnetometer; sleep and radio gaps are ridden through.
- **No jumps.** Turning the feature on, finishing a calibration or turning it off never makes a
  tracker jump.
- **The magnetometer toggles work for HID trackers.** Upstream left them as a TODO; here they
  switch the server-side fusion.

How it works, its limits and how to test it: [docs/fork/MAGNETOMETER.md](docs/fork/MAGNETOMETER.md).

## Differences from upstream

| | Upstream SlimeVR Server | This fork |
|---|---|---|
| Raw magnetometer from HID trackers | Shown in the IMU visualizer only | Calibrated and fused into the heading |
| WiFi trackers running Slime Motion Tracker's ESP firmware (raw magnetometer in packet 210) | Packet ignored | Calibrated and fused into the heading |
| Magnetometer setting default | Off | On (new settings files; existing ones keep their stored value) |
| Magnetometer toggles for HID trackers | No effect (TODO) | Global setting and per-tracker toggle switch the server-side fusion of raw-streaming trackers |
| Tracker magnetometer status | As reported by the firmware | Firmware status kept separately; `magStatus` is the effective one ("Enabled" while the server fuses it) |
| Stay Aligned | Skips trackers whose magnetometer is enabled | Skips trackers whose heading a magnetometer actually holds |
| `devices.json` | | Adds `magCalibration` and `hostMagEnabled` per tracker (ignored by upstream builds) |
| Server log | | Magnetometer progress: coverage, calibration quality, lock, disturbances |
| Trackers without a raw magnetometer stream (official ESP firmware, HID trackers that fuse on the tracker or have none) | | Unchanged |
| App update check and download links | SlimeVR releases (slimevr.dev on Windows) | This fork's releases on GitHub (`MocchiKon/magnet-slime`), ordered as `v<upstream version>-mag.<n>`; builds without a tag do not check |
| Tracker firmware updates (official SlimeVR WiFi boards) | Official SlimeVR-Tracker-ESP releases | This fork's firmware releases (`MocchiKon/magnet-slime-tracker-esp`, `v<upstream firmware version>-mag.<n>`), offered over official firmware of the same or an older version |
| DIY firmware tool (builds official firmware on SlimeVR's server) | In the settings | Hidden |

Performance cost: under 0.1 us per rotation packet and about 0.5 us per magnetometer sample
(measured), plus a 0.1 ms fit every 2 s only while running a guided calibration.

## What trackers need

Firmware that

1. sends its normal 6-axis orientation,
2. also sends raw magnetometer samples (any units, any axes, uncalibrated), about 50/s while
   moving and 5/s or more at rest: over HID (legacy packet type 4 or v3 `MAGNETOMETER` packets,
   with the magnetometer reported as present but not in use), or over WiFi in Slime Motion
   Tracker's packet 210.

| Firmware | Works? |
|---|---|
| SlimeVR-Tracker-nRF 0.6.9 + raw-stream patch (what this fork was developed with: ICM-45686 with a QMC6309 behind its I2C master) | Yes |
| Official SlimeVR-Tracker-nRF | No: it has no raw stream; with a magnetometer it fuses it on the tracker |
| Official SlimeVR-Tracker-ESP (WiFi) | No: it sends no raw magnetometer. On ICM-45686 boards it detects the QMC6309 but never reads it; BNO08x trackers fuse their own magnetometer |
| [Slime Motion Tracker](https://github.com/nicolas-riera/Slime-Motion-Tracker)'s patched ESP firmware | Yes: it makes the QMC6309 on the ICM-45686 work and streams it in packet 210 |
| This fork's ESP firmware (SlimeVR-Tracker-ESP, branch `raw-magnetometer`) | Yes (not yet tried on hardware): ICM-45686 with an auxiliary magnetometer, and BNO08x (experimental); includes a flashing script with backup ([Flashing WiFi trackers](#flashing-wifi-trackers)) |

Trackers that do not stream raw samples behave exactly as upstream.

## Flashing Ibis trackers

For VYRO Ibis V2 ("Chrysalis") trackers with SlimeVR-Tracker-nRF 0.6.9 and the 0.6.9 receiver.
The script backs up each tracker before flashing it. The receiver is not changed and the
trackers stay paired. Flash one tracker first and use it for a session before doing the others.
Details, recovery and the firmware source: [docs/fork/IBIS.md](docs/fork/IBIS.md).

1. Download this repository (Code, Download ZIP) and unpack it.
2. Plug one tracker into the PC with a USB data cable.
3. Open PowerShell in the unpacked folder (Explorer: File, Open Windows PowerShell).
4. Run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\tools\ibis\flash-ibis.ps1
   ```

5. Check the tracker it shows (tracker ID, address, firmware 0.6.9), then type `y` and press Enter.
6. Wait about a minute. A drive `SLIMENRFTRK` comes and goes; Windows may show a window or an error for it.
7. The script ends with `Magnetometer: QMC6309, raw stream running` in green.
8. Unplug the tracker and start again at step 2 with the next one.

To check a tracker later without changing it:

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\ibis\flash-ibis.ps1 -Check
```

To undo, plug the tracker in and run the `-Restore` line the script printed at the end, for example:

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\ibis\flash-ibis.ps1 -Restore "$env:USERPROFILE\Ibis-tracker-backups\AABBCCDDEEFF\2026-12-07_14-30-00"
```

The backups are in `%USERPROFILE%\Ibis-tracker-backups\<tracker address>\<date and time>\`. Keep
them: VYRO no longer offers this firmware for download.

## Flashing WiFi trackers

Only for WiFi trackers (SlimeVR's own and DIY ESP8266/ESP32 boards) with a magnetometer this
fork can use:

- **ICM-45686 or ICM-45605 IMU with a QMC6309 or IST8306 magnetometer on the IMU's auxiliary
  bus.** The main target, on SlimeVR's own boards as on DIY ones.
- **BNO085, BNO086 or BNO080: experimental.** Only if you stay with this server: with the official
  server such a tracker then has no magnetometer at all.

Other trackers gain nothing; leave them on official firmware. The tracker's page in SlimeVR shows
its IMU ("IMU Sensor") and board.

The firmware ([MocchiKon/magnet-slime-tracker-esp](https://github.com/MocchiKon/magnet-slime-tracker-esp))
has **not been tried on a tracker yet**: flash one tracker first and keep its backup. While its
releases are pre-releases SlimeVR does not offer them, so flash by hand as below. Once a release
is a full release, SlimeVR's own boards (`SLIMEVR`, `SLIMEVR_V1_2`) get it as a normal firmware
update over WiFi; DIY boards always need these steps. Details and options: the firmware's
[README](https://github.com/MocchiKon/magnet-slime-tracker-esp#flashing-with-a-backup).

1. Install Python 3 from <https://www.python.org/> (with the `py` launcher). The script installs
   the flashing tool (esptool) into its own folder on the first run.
2. From the firmware's [releases](https://github.com/MocchiKon/magnet-slime-tracker-esp/releases),
   download from the newest one:
   - the image for the board the tracker shows, `BOARD_<board>-firmware.bin`, for example
     `BOARD_SLIMEVR_V1_2-firmware.bin`;
   - "Source code (zip)", and unpack it (it contains the script).
3. Close SlimeVR (it would hold the serial port). Plug the tracker in with a USB data cable and
   switch it on. SlimeVR's own boards must be put in download mode with their boot button, as for
   SlimeVR's firmware tool.
4. Open PowerShell in the unpacked folder (Explorer: File, Open Windows PowerShell) and run, with
   the path of the downloaded image:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\scripts\flash-raw-mag.ps1 "$env:USERPROFILE\Downloads\BOARD_SLIMEVR_V1_2-firmware.bin"
   ```

5. Type the number of the tracker's serial port and check the chip and MAC it shows. The script
   backs up the whole flash (read twice and compared), then asks: type `YES` and press Enter. It
   writes only the firmware (WiFi settings and IMU calibration stay), verifies it and restarts the
   tracker. SlimeVR's own boards then need to be switched off and on.
6. Start SlimeVR. The tracker's page shows firmware `0.7.4-mag.1` (or newer) and a magnetometer
   state; calibrate it as in [Using it](#using-it).

To undo, plug the tracker in and run the `-Restore` line the script printed at the end, for example:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\flash-raw-mag.ps1 -Restore "$env:USERPROFILE\SlimeVR-tracker-backups\ESP8266-AABBCCDDEEFF-20261207-120000.bin" -Port COM5
```

The backups are in `%USERPROFILE%\SlimeVR-tracker-backups`.

## Installing

On Windows 10 or 11 (64-bit):

1. Download `magnet-slime-setup.exe` from the
   [latest release](https://github.com/MocchiKon/magnet-slime/releases/latest).
2. Close SteamVR and run it. Windows asks for administrator rights; the installer is not
   code-signed, so SmartScreen may warn first ("More info", "Run anyway").

It contains everything the official SlimeVR installer sets up and downloads nothing: the app with
its Java runtime, the SteamVR driver, the Visual C++ Redistributable, USB drivers for DIY boards,
firewall rules and shortcuts. An installed SlimeVR of any version is replaced in its folder (it
is closed first); settings, tracker configuration and calibrations in
`%APPDATA%\dev.slimevr.SlimeVR` are kept. Without SteamVR everything else is installed and the
installer says so: install SteamVR, start it once, then run the installer again. To go back to
official SlimeVR, uninstall magnet-slime (settings stay) and install SlimeVR from
<https://slimevr.dev/download>. Details: [docs/fork/RELEASING.md](docs/fork/RELEASING.md#the-installer).

After installing, continue with step 2 of [Using it](#using-it) (step 1 is the alternative of
building and installing it yourself).

## Using it

1. Build the server jar and the GUI, and install them into your SlimeVR installation (Windows,
   SlimeVR closed):

   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\build-fork.ps1
   # from an elevated PowerShell:
   powershell -ExecutionPolicy Bypass -File tools\install-fork.ps1
   ```

   `build-fork.ps1` builds `slimevr.jar` and the GUI bundle (`resources\app.asar`) into
   `build\magnet-slime-dist`, keeping pnpm and its caches in the `tools` folder next to the
   checkout. `install-fork.ps1` refuses to run while SlimeVR runs, checks that the installation's
   Electron matches the bundle, backs up what it replaces once into the `backups` folder next to
   the checkout, installs, and verifies everything by hash. `install-fork.ps1 -Restore` puts the
   backed-up files back. Only the jar and the GUI archive change: the installation's
   `SlimeVR.exe` stays, so the release you install into must use the same Electron version (v22
   releases from rc.5 on do).
2. Settings > Trackers, group **Magnetometer**: **Use magnetometer on all IMU trackers that support
   it** must be on. It is on by default for new settings, but a settings file written by an
   earlier SlimeVR keeps "off": turn it on once. While it is off and a tracker has a
   magnetometer, the tracking checklist shows **Turn on the magnetometer** with a **Turn on**
   button. **Anti-disturbance sensitivity** next to it sets how strictly magnetic disturbances are
   rejected.
3. Calibrate each tracker once: click it on the home page, **Magnetometer** section,
   **Calibrate**, and turn it slowly in every direction (about a minute), away from the PC,
   speakers and metal. Press **Done** when the fit is good; it also ends by itself once all 26
   orientations are covered. The tracking checklist's **Calibrate the magnetometers** lists the
   connected trackers still without a calibration; its **Calibrate** buttons open the tracker
   and start the calibration.
4. Full reset as usual.

The home page shows each tracker's magnetometer state next to its status (OK, Disturbed,
Not calibrated...), its page shows the details. The server log
(`%AppData%\dev.slimevr.SlimeVR\logs`) has them too, lines starting with `Magnetometer of`. More:
[docs/fork/MAGNETOMETER.md](docs/fork/MAGNETOMETER.md#user-interface).

## Building

Same as upstream ([CONTRIBUTING.md](CONTRIBUTING.md)): JDK 25, then

```
./gradlew :server:desktop:shadowJar
```

The jar is `server/desktop/build/libs/slimevr.jar`. To try it in an installed SlimeVR of the same
release line, close SlimeVR, back up `slimevr.jar` in the installation folder, replace it, and
start SlimeVR. Put the backup back to undo.

## Branch

One branch, `magnet-slime`: an upstream release tag (now `v22.0.0-rc.6`) plus this fork's commits
on top. Fork releases are tagged `v<upstream tag>-mag.<n>`, the first `v22.0.0-rc.6-mag.1`. Which
tag the fork is on, and moving it to a newer upstream release:
[docs/fork/MAINTAINING.md](docs/fork/MAINTAINING.md).

## Upstream documentation

Upstream's README, installation and setup guides: <https://github.com/SlimeVR/SlimeVR-Server>
and <https://docs.slimevr.dev/>. Server architecture: [server/README.md](server/README.md).

## License

Like upstream, dual-licensed under MIT or Apache-2.0 ([LICENSE-MIT](LICENSE-MIT),
[LICENSE-APACHE](LICENSE-APACHE)), at your option. The original license files of SlimeVR are kept
unmodified as required. SlimeVR is a trademark of SlimeVR B.V.; see [TRADEMARK.md](TRADEMARK.md).
Contributions to this fork are accepted under the same dual license.
