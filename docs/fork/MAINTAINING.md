# Maintaining the fork

This fork is maintained on its own; it is not meant to be merged upstream. From time to time it
is brought up to the newest upstream SlimeVR Server and its changes are re-applied on top.

## Branch and remotes

- One branch, `magnet-slime`: upstream's `server-rewrite` (the branch upstream builds the v22
  releases from; upstream's `main` is no longer developed) plus this fork's commits.
- Remotes: `upstream` is `https://github.com/SlimeVR/SlimeVR-Server.git`, `origin` is the fork on
  GitHub.
- The companion firmware forks are kept the same way: `A:\magnet-slime\SlimeVR-Tracker-ESP`
  (branch `raw-magnetometer` on upstream `main`) and the nRF tracker firmware used by the Ibis
  trackers (see the README's Ibis section).

## Updating to a newer upstream

```powershell
git fetch upstream
git rebase upstream/server-rewrite
git submodule update --init --recursive
```

Rebasing keeps the fork's commits as a readable list on top of upstream (`git log
upstream/server-rewrite..magnet-slime`). Resolve conflicts with the map below, then check and build
from the repository root (JDK 25 required):

```powershell
./gradlew spotlessApply
./gradlew spotlessCheck :server:core:jvmTest :server:desktop:shadowJar
```

The GUI is checked as CI does (`pnpm i && pnpm run lint`) and built with the server by
`tools\build-fork.ps1` (see [Building on Windows](#building-on-windows)). Publish with
`git push --force-with-lease origin magnet-slime` (a rebase rewrites the branch).

If upstream restructured the code so much that a rebase is hopeless, re-apply the changes by hand:
the map below says what each one is for.

## What the changes touch, and why

New files (no conflicts expected):

- `server/core/src/main/java/dev/slimevr/tracker/magnetometer/`: the whole algorithm. Depends only
  on the bundled `ktmath` `Quaternion`/`Vector3` and kotlinx-serialization.
- `server/core/src/main/java/dev/slimevr/tracker/imu-sample.kt`: `Tracker.dispatchImuSample`.
- `server/core/src/main/java/dev/slimevr/tracker/behaviours/magnetometer.kt`
- `server/core/src/main/java/dev/slimevr/tracker/magnetometer-commands.kt`: start, cancel and
  clear a calibration from the user interface.
- `server/core/src/main/java/dev/slimevr/magnetometer/`: the user interface's JSON side channel
  (instead of a SolarXR protocol extension, which would need a fork of the protocol repository).
- Tests in `server/core/src/test/java/dev/slimevr/tracker/` (`magnetometer/`, `HostMagStatusTest.kt`)
  and `server/core/src/test/java/dev/slimevr/magnetometer/`.
- GUI: `gui/app/src/hooks/magnetometer.ts` (the channel client), `gui/app/src/components/magnetometer/`,
  `gui/app/src/components/commons/icon/CompassIcon.tsx`,
  `gui/app/src/components/settings/pages/components/MagnetometerSensitivitySetting.tsx`.
- `tools/build-fork.ps1`, `tools/install-fork.ps1`.

Hooks in upstream files (where conflicts can happen):

| File | Hook | If upstream moved it |
|---|---|---|
| `tracker/module.kt` | `TrackerState.firmwareMagStatus`, `hostMag`, `hostMagChoice`, `globalMagEnabled`, the three derived properties; actions `SetFirmwareMagStatus`, `SetHostMagStatus`, `SetHostMagChoice`, `SetGlobalMagEnabled`; `Tracker.magnetometer`; `TrackerMagnetometerBehaviour` in the behaviour list; the fusion is created with the stored calibration | Keep the state fields and the per-tracker `TrackerMagnetometer` next to wherever the tracker state lives |
| `tracker/reducer.kt` | Cases for the four actions. For raw-streaming firmware the effective `magStatus` is ENABLED when the global setting is on and the tracker's choice is not off; other trackers are not touched | Same logic in the new reducer |
| `hid/behaviours/legacy/rotation.kt`, `hid/behaviours/v3/motion.kt` | Rotation and magnetometer go through `dispatchImuSample` instead of `SetRotation` | Every input that receives a tracker's own orientation and raw magnetometer must call `dispatchImuSample` (or the fusion directly) before the rotation is stored |
| `hid/behaviours/legacy/device-info.kt`, `hid/behaviours/v3/sensor-info.kt` | Firmware magnetometer status goes to `SetFirmwareMagStatus` instead of overwriting `magStatus` | Wherever the device reports its magnetometer status |
| `tracker/behaviours/config.kt`, `config/devices.kt` | `magCalibration` and `hostMagEnabled` stored per tracker and restored; `magEnabled` is not overwritten for server-fused trackers | Wherever per-tracker config is persisted |
| `tracker/behaviours/stay-aligned.kt` | Skip uses `headingFromMagnetometer` instead of `magStatus == ENABLED` | Any drift-correction feature should skip trackers whose heading the magnetometer holds |
| `solarxr/rpc/mag.kt` | Per-tracker toggle of a raw-streaming tracker (HID or UDP) sets its choice, the request answers with it; the global toggle skips them (they follow the setting) | Wherever the toggles are handled |
| `udp/packets.kt`, `udp/behaviours.kt` | Packet 210 (`RawMagnetometer`); UDP rotations go through `dispatchImuSample`; `syncMagStatus` leaves raw-streaming trackers alone | Wherever UDP packets are parsed and dispatched |
| `config/settings.kt` | `globalMagEnabled` defaults to true; `magSensitivity` (default 0.5) | The sensitivity belongs next to the global magnetometer setting |
| `tracker/reducer.kt` (again) | `SetHostMagStatus` drops a status with an older `revision` | Keep: commands and the tracker's input publish statuses from different threads |
| `server/desktop/.../ipc/ws-server.kt` | `webSocket(MAGNETOMETER_CHANNEL_PATH)` route next to the SolarXR one | Wherever the server's WebSocket routes are, same port as SolarXR |
| `gui/app/src/App.tsx` | `MagnetometerChannel` mounted next to `Preload` | Anywhere inside the WebSocket API provider |
| `gui/app/src/components/tracker/TrackerCard.tsx`, `TrackersTable.tsx` | `MagnetometerIndicator` next to `TrackerStatus` | Wherever the home page shows a tracker's status |
| `gui/app/src/components/tracker/TrackerSettings.tsx` | `TrackerMagnetometerSection` first in the settings column; the old per-tracker toggle moved into it | First section of the tracker page |
| `gui/app/src/components/settings/pages/components/MagnetometerToggleSetting.tsx` | `embedded` variant (the toggle without its title) | Keep the toggle's RPC logic in one place |
| `gui/app/src/components/settings/pages/TrackersSettings.tsx` | `magSensitivity` row in the Magnetometer group | Next to the global magnetometer toggle |
| `gui/app/public/i18n/en/translation.ftl` | `magnetometer-state-*`, `tracker-settings-magnetometer*`, `settings-general-tracker_mechanics-mag_sensitivity*` | English only; other languages fall back to it |

The invariant to keep: **the heading correction is applied once, where the tracker's own rotation
enters the server**, and everything downstream (resets, refresh of the rotation from the stored
raw rotation, Stay Aligned) works on the corrected rotation. Do not route
`TrackerRotationRefreshBehaviour` through the fusion: it re-dispatches the already corrected
rotation.

## Building on Windows

- JDK 25 (Temurin) is required by the build (the desktop module uses the Java 22+ FFM API).
- `./gradlew :server:desktop:shadowJar` writes `server/desktop/build/libs/slimevr.jar`.
- `tools\build-fork.ps1` builds the jar and the GUI bundle into `build\magnet-slime-dist`
  (with a `manifest.json` of SHA-256 hashes), running spotlessCheck, the server tests, the GUI
  lint and the GUI unit tests first (`-SkipChecks` skips them). pnpm (the version `package.json`
  names) is installed with npm into the `tools` folder next to the checkout, and the pnpm store and
  the pnpm, npm and Electron download caches stay there; Node.js must be installed, corepack is
  not used (Node 25+ no longer ships it).
- The GUI unit tests (`gui/app/test/*.test.ts`, `pnpm --filter @slimevr/gui-app run test`) run
  with Node's own test runner, which runs TypeScript directly (Node 23.6 or newer); upstream has
  no GUI tests. They cover the fork's version comparator (`gui/app/src/utils/fork-version.ts`).
- The GUI bundle is the Electron app's `resources\app.asar` (main process, preload, renderer and
  node modules) plus `resources\app.asar.unpacked`, packaged by electron-builder (`--dir`) with the
  repository's configuration. It drops into an installation whose `SlimeVR.exe` is the same
  Electron version: v22.0.0-rc.5 and this branch both use Electron 44.0.0, and the release's
  executable does not enforce the archive's integrity (the `EnableEmbeddedAsarIntegrityValidation`
  fuse is off; electron-builder only flips fuses when `electronFuses` is configured). When
  upstream moves to another Electron, install the matching release first.
- `tools\install-fork.ps1` (elevated, SlimeVR closed) installs the jar and the GUI bundle: it
  checks that nothing runs from the installation, the Electron version and fuse, backs up what it
  replaces once into the `backups` folder next to the checkout (`install-fork\backup.json`, never
  overwritten), copies and verifies by hash. `-Restore` puts the backup back.
- The GUI and the server must use the same SolarXR protocol revision (the `solarxr-protocol`
  submodule): the GUI bundle is built from this checkout, so they do.
- Builds made here have no Sentry DSN (upstream's CI sets them, or a repository-root `.env.local`):
  neither the GUI nor the server built here sends error reports.
- The tracker configuration this fork adds (`magCalibration` in
  `%AppData%\dev.slimevr.SlimeVR\devices.json`) is ignored by upstream builds, so switching back
  is safe.

## Credits

The magnetometer design (calibration model, heading filter states, many constants) and the
firmware fixes come from Slime Motion Tracker (`nicolas-riera/Slime-Motion-Tracker`), whose
author allowed any use of it. The server code here was written for this server.
