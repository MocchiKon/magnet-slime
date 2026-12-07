# Maintaining the fork

This fork is maintained on its own; it is not meant to be merged upstream. From time to time it
is brought up to a newer upstream SlimeVR Server release and its changes are re-applied on top.

## Branch, base and remotes

- One branch, `magnet-slime`: an upstream **release tag** plus this fork's commits. It follows
  upstream's releases, not a moving branch (upstream builds the v22 releases from
  `server-rewrite`; its `main` is no longer developed), so every fork release is a known upstream
  release plus the fork's changes.
- **Based on: `v22.0.0-rc.6`** (`0f649034a`). Update this line with every move to a new tag. To see
  it from the repository (the nearest upstream tag, skipping the fork's own release tags):

  ```powershell
  git describe --tags --abbrev=0 --match "v*" --exclude "*-mag.*"
  git log --oneline v22.0.0-rc.6..magnet-slime   # the fork's commits on top of it
  ```

- Fork releases are tagged `v<upstream tag>-mag.<n>` (`v22.0.0-rc.6-mag.1`, `-mag.2`... ; after a
  move to a new upstream tag, `n` starts again at 1). The app's update check and the firmware
  update order versions this way (`gui/app/src/utils/fork-version.ts`); releasing is described in
  [RELEASING.md](RELEASING.md).
- Remotes: `upstream` is `https://github.com/SlimeVR/SlimeVR-Server.git`, `origin` is the fork,
  `https://github.com/MocchiKon/magnet-slime.git`.
- The companion firmware forks: SlimeVR-Tracker-ESP (branch `raw-magnetometer`
  on upstream `main`; on GitHub `MocchiKon/magnet-slime-tracker-esp`, whose releases
  `v<upstream firmware version>-mag.<n>` the app offers as tracker firmware updates) and the nRF
  tracker firmware used by the Ibis trackers (see the README's Ibis section).

## Updating to a newer upstream release

```powershell
git fetch upstream --tags
git describe --tags --abbrev=0 --match "v*" --exclude "*-mag.*"   # the tag the fork is on now
git rebase --onto <new tag> <old tag> magnet-slime                # e.g. --onto v22.0.0 v22.0.0-rc.6
git submodule update --init --recursive
```

`--onto` moves exactly the fork's commits (those after the old tag) onto the new tag, whatever
else upstream's branches did meanwhile. Rebasing keeps them as a readable list on top of upstream
(`git log <new tag>..magnet-slime`). Then update the **Based on** line above. Resolve conflicts
with the map below, then check and build from the repository root (JDK 25 required):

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
- GUI: `gui/app/src/utils/fork-version.ts` (orders `v<upstream version>-mag.<n>` versions) and
  its test `gui/app/test/fork-version.test.ts`.
- GUI: the tracking checklist steps "Turn on the magnetometer" and "Calibrate the magnetometers": `gui/app/src/hooks/magnetometer-checklist.ts`,
  `gui/app/src/utils/magnetometer-checklist.ts` (with `gui/app/test/magnetometer-checklist.test.ts`),
  `gui/app/src/components/magnetometer/MagnetometerChecklistStep.tsx`.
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
| `gui/app/public/i18n/en/translation.ftl` | `magnetometer-state-*`, `tracker-settings-magnetometer*`, `settings-general-tracker_mechanics-mag_sensitivity*`, `tracking_checklist-MAGNETOMETER_DISABLED*`, `tracking_checklist-MAGNETOMETER_CALIBRATION*`; `version_update-description` and `firmware_update-devices-description` name this fork | English only; other languages fall back to it |
| `gui/app/src/App.tsx` (again) | `GH_REPO` is `MocchiKon/magnet-slime`; `fetchReleases` orders tags with `fork-version.ts` instead of `semver.coerce`; the `firmware-tool` onboarding route is removed | The app's own repository and its update check must stay the fork's, or users get upstream releases offered |
| `gui/app/src/components/TopBar.tsx`, `VersionUpdateModal.tsx` | Update links go to the fork's latest release on every OS (upstream's Windows link, slimevr.dev/download, installs upstream); the dialog compares with `fork-version.ts` and remembers under `magnetSlimeLastVersionFound` | Same |
| `gui/electron/main/urls.ts` | `github.com/MocchiKon/magnet-slime` and `-tracker-esp` in the allowlist | Without it the app refuses to open the fork's pages |
| `gui/electron/main/index.ts` | `FIRMWARE_REPO`: firmware releases and assets from `MocchiKon/magnet-slime-tracker-esp` | Tracker firmware updates must come from the fork's firmware |
| `gui/app/src/hooks/firmware-update.ts` | Releases ordered and compared with `fork-version.ts`; boards without a file not offered; `deploy.json` optional; cache keys `magnet-slime-firmware-*` (the storage is shared with an upstream install) | Wherever the GUI decides that a tracker needs an update |
| `gui/app/src/components/settings/settings-pages.tsx`, `SettingsSidebar.tsx`, `SettingsLayout.tsx` | The DIY firmware tool's page, link and menu entry are removed (it builds official firmware on SlimeVR's build server); its code stays | Any new entry point to the firmware tool must go too |
| `gui/app/package.json` | `test` script (Node's test runner) | Keep; upstream has no GUI tests |
| `gui/app/src/hooks/tracking-checklist.ts` | The steps are computed in a `useMemo` from the last server response, so that the magnetometer steps (`withMagnetometerSteps`: 201 before the full reset, 200 before Stay Aligned) and their mutes (`withMagnetometerMutes`) update without a server message; a permanent mute of those steps goes to `setMuted` (GUI config), not to the server; labels for ids 200 and 201; un-ignoring returns a new array (upstream mutated it in place) | Wherever the GUI turns the server's checklist into the shown steps |
| `gui/app/src/components/tracking-checklist/TrackingChecklist.tsx`, `settings/pages/components/TrackingChecklistSettings.tsx` | Contents of steps 200 and 201 (`MagnetometerChecklistStep.tsx`); both among the rows, named with `checklistStepName` | Wherever step contents and the mute toggles are listed |
| `gui/app/src/hooks/config.ts` | `magnetometerChecklistMutedSteps` (default empty) | Any GUI-side persisted setting |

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
  with Node's own test runner, which runs the TypeScript itself: the script passes
  `--experimental-strip-types`, which Node 22.6 to 23.5 need (CI uses upstream's `.node-version`,
  22.17) and newer Node accepts; the tests must use only erasable syntax (no enums, so no
  `solarxr-protocol` imports). Upstream has no GUI tests. They cover the fork's version comparator (`gui/app/src/utils/fork-version.ts`)
  and the magnetometer checklist steps' logic (`gui/app/src/utils/magnetometer-checklist.ts`).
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
