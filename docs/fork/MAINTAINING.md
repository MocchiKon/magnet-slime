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

The GUI changes are rebuilt as described in [MAGNETOMETER.md](MAGNETOMETER.md). Publish with
`git push --force-with-lease origin magnet-slime` (a rebase rewrites the branch).

If upstream restructured the code so much that a rebase is hopeless, re-apply the changes by hand:
the map below says what each one is for.

## What the changes touch, and why

New files (no conflicts expected):

- `server/core/src/main/java/dev/slimevr/tracker/magnetometer/`: the whole algorithm. Depends only
  on the bundled `ktmath` `Quaternion`/`Vector3` and kotlinx-serialization.
- `server/core/src/main/java/dev/slimevr/tracker/imu-sample.kt`: `Tracker.dispatchImuSample`.
- `server/core/src/main/java/dev/slimevr/tracker/behaviours/magnetometer.kt`
- Tests in `server/core/src/test/java/dev/slimevr/tracker/` (`magnetometer/`, `HostMagStatusTest.kt`).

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
| `config/settings.kt` | `globalMagEnabled` defaults to true | Drop or keep, it is a one-line policy |

The invariant to keep: **the heading correction is applied once, where the tracker's own rotation
enters the server**, and everything downstream (resets, refresh of the rotation from the stored
raw rotation, Stay Aligned) works on the corrected rotation. Do not route
`TrackerRotationRefreshBehaviour` through the fusion: it re-dispatches the already corrected
rotation.

## Building on Windows

- JDK 25 (Temurin) is required by the build (the desktop module uses the Java 22+ FFM API).
- `./gradlew :server:desktop:shadowJar` writes `server/desktop/build/libs/slimevr.jar`.
- To try it with an installed SlimeVR of the same release line: close SlimeVR, back up
  `C:\Program Files (x86)\SlimeVR Server\slimevr.jar`, copy the new jar over it, start SlimeVR.
  The GUI and the server must use the same SolarXR protocol revision (the `solarxr-protocol`
  submodule): check that the installed release was built from a commit with the same submodule
  pin. To undo, put the backed-up jar back.
- The tracker configuration this fork adds (`magCalibration` in
  `%AppData%\dev.slimevr.SlimeVR\devices.json`) is ignored by upstream builds, so switching back
  is safe.

## Credits

The magnetometer design (calibration model, heading filter states, many constants) and the
firmware fixes come from Slime Motion Tracker (`nicolas-riera/Slime-Motion-Tracker`), whose
author allowed any use of it. The server code here was written for this server.
