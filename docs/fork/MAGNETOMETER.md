# Server-side magnetometer fusion

How the magnetometer support of this fork works, what it needs from a tracker, how to tune
and test it, and its limits.

## The problem

Most SlimeVR trackers fuse only the gyroscope and the accelerometer ("6-axis"). Gravity fixes
pitch and roll, but nothing fixes the heading (yaw): it drifts by the residual gyro bias,
typically 0.5 to 4 degrees per minute. That is why yaw resets are needed every 10 to 20 minutes.

A magnetometer gives an absolute heading reference. Fusing it on the tracker works when the
magnetometer is well calibrated and the field is clean, which indoors it often is not. This fork
fuses it on the server instead, where there is time and memory for a careful calibration and for
rejecting disturbances, and where it works the same for every tracker model.

## What the tracker must send

- Its normal 6-axis orientation (quaternion), as always.
- Raw magnetometer samples, in any units and any axis order, uncalibrated.
- A magnetometer status of **present but not in use** (`DISABLED`). This is how the server knows
  the samples are raw and the orientation does not use them. A tracker that fuses the
  magnetometer itself reports `ENABLED` and is left alone.

Supported inputs:

| Input | Samples | Notes |
|---|---|---|
| HID legacy protocol (nRF 0.6.x receivers), packet type 4 | quaternion + magnetometer in one packet | Same quaternion as the sample: exact pairing |
| HID v3 protocol, `MAGNETOMETER` packets | separate from rotation | Paired with the latest rotation |
| UDP, packet 210 (Slime Motion Tracker's ESP firmware extension: sensor id, x, y, z as big-endian int16 raw counts) | separate from rotation, also inside bundles | Paired with the latest rotation. Such a tracker reports no magnetometer of its own: receiving packet 210 marks it as raw-streaming |
| UDP, official SlimeVR-Tracker-ESP | none | The SlimeVR protocol has no raw magnetometer packet (packet 9 is deprecated) |

Rates: about 50 Hz while moving and 5 to 15 Hz at rest work well. Below about 5 Hz the
fusion still works but reacts more slowly.

The nRF firmware used to develop this streams type 4 packets instead of every third rotation
packet while moving (about 55/s) and one every 132 ms at rest. See
[Tracker firmware](#tracker-firmware) below.

## How it works

Code: `server/core/src/main/java/dev/slimevr/tracker/magnetometer/`.

### Calibration (`calibrator.kt`)

For every sample k with the IMU orientation R_k (sensor to world), the calibrated reading must be
the earth field e seen from the sensor:

```
K * raw_k + c = R_k^T * e
```

This is linear in the 15 unknowns (the 3x3 matrix K, the offset c, the field e), so the
least-squares solution is the eigenvector of the smallest eigenvalue of a 15x15 normal matrix,
scaled so that |e| = 1. K absorbs gain, soft iron and the mounting of the magnetometer chip
relative to the IMU (axis order, signs, small rotations), c the hard iron. So no per-board axis
table is needed, and the field's inclination (dip) comes out of the fit.

- Samples are binned by the direction of "up" in the sensor frame (26 directions), 20 per bin,
  so that hours in one orientation cannot crowd out the others.
- Samples are stored with the corrected orientation, which neither drifts nor jumps when the
  tracker's fusion restarts, so samples hours apart still agree. None are taken while a restart is
  being checked. Before the first calibration (nothing corrects the drift yet) they expire after
  10 minutes and a suspected restart clears them.
- **Automatic**: while the fusion runs, samples are collected during normal use. Without a
  calibration a fit is tried every 2 s once 45 % of the orientation range is covered. With one, a
  new fit replaces it every 20 s only if it explains the samples clearly better (fit error under
  6.5 % and a 30 % smaller strength-and-inclination error). Replacements carry a heading offset
  that keeps the heading where the previous calibration had it.
- **Guided** (the tracker page's **Calibrate** button): `TrackerMagnetometer.startGuidedCalibration()`
  collects samples from scratch (also in a disturbed field, and the automatic calibration pauses)
  and refits them every 2 s as a preview: fit error, and whether the fit is sane. It runs until
  the user ends it (**Done**, `finishGuidedCalibration()`) or all 26 orientations are covered,
  and both end it the same way: a fit made at that moment is saved when it is sane (succeeded),
  otherwise nothing changes and the reason is kept (failed: too few orientations, orientations too
  alike, fit error too high, field too distorted, near a magnetic pole). **Cancel** stops it and
  keeps what was collected for the automatic calibration. A **safety timeout** stops a
  calibration nobody ends after 15 minutes of samples (`GUIDED_TIMEOUT`) without saving anything:
  even a sane preview is dropped, and so are the samples, so the automatic calibration starts over.
  It only starts while the fusion runs for the tracker. Its outcome (succeeded, failed, cancelled,
  timed out, interrupted by switching the fusion off) is kept for the user interface.
- Sanity limits: fit error under 15 %, soft-iron stretch under 2.5x, inclination under 85
  degrees (near the magnetic poles the horizontal field is too weak for a heading).
- Stored per tracker in `devices.json` (`magCalibration`).

### Heading filter (`heading-filter.kt`)

A Kalman filter estimates the heading of the field in the tracker's drifting world frame, its
drift rate (the residual gyro bias about the vertical) and the drift rate's slope against the IMU
temperature. The heading correction applied to the tracker is the change of that heading.

- The magnetometer heading is a noisy measurement whose errors decorrelate slowly (indoor fields
  vary by degrees across a room): 8 degrees per 2 s of samples. The gyro drift is learnt while the
  field is clean, so during a disturbance the heading drifts much less than the raw one.
- **Disturbance rejection**: a sample is rejected when the field strength or inclination differs
  from the expected one (by default 21 % / 10 degrees), or when its heading is further from the
  prediction than the gyro can explain. Near-misses are weighted down smoothly. A still tracker's
  repeated samples count less and less (it keeps seeing the same local disturbance).
- **Local reference**: the expected strength and inclination follow the field where the player
  is (another room, a building's steel) while the heading agrees with the gyro.
- **Relocks**:
  - after an IMU glitch (a jump faster than any limb): the next clean samples set the heading;
  - after a possible fusion restart (a silence of 80 ms or more followed by a turn about the
    vertical of over 10 degrees plus 1.5 times what the angular speed before the silence explains,
    for example the tracker's button or a reboot): 0.5 s of clean field decides; an offset over 25
    degrees is taken as a restart and undone with a glide, a smaller one is ignored (it was a radio
    gap or a wake from sleep);
  - while rejected, an offset that stays the same while the tracker turns by 90 degrees over 4 s is
    taken as the truth (a disturbance would change with the orientation; drift does not);
  - in a clean field, an offset of 15 degrees or more that stays put for 1.5 s while the tracker
    turns 30 degrees is taken at once instead of the slow Kalman pull.
- Heading jumps reach the output with a 0.3 s glide.

### Per tracker (`tracker-magnetometer.kt`)

- Estimates the angular speed from the orientation stream (samples above 6 rad/s are skipped
  because orientation and field are not simultaneous) and detects restarts and glitches. Packets
  are timestamped when the server handles them and HID delivers them in bursts, so a glitch (a
  jump over 20 degrees faster than 40 rad/s) is measured over at least 30 ms.
- Applies the correction `Ry(anchor - heading)` to every orientation before the rest of the server
  sees it. The anchor is set when a heading is first taken so that the correction continues from
  its current value: **enabling the feature, finishing a calibration or clearing one never makes
  a tracker jump**. Disabling it keeps the last correction.

### Integration

| Where | What |
|---|---|
| `tracker/imu-sample.kt` | `Tracker.dispatchImuSample()`: inputs hand orientation and magnetometer to the fusion and dispatch the corrected rotation |
| `hid/behaviours/legacy/rotation.kt`, `hid/behaviours/v3/motion.kt` | HID inputs use it |
| `hid/behaviours/legacy/device-info.kt`, `hid/behaviours/v3/sensor-info.kt` | Firmware magnetometer status goes to `SetFirmwareMagStatus` |
| `tracker/module.kt`, `tracker/reducer.kt` | `firmwareMagStatus`, `hostMag`, `hostMagChoice`, `globalMagEnabled` in the tracker state; `magStatus` stays the effective status shown in the GUI, computed from the firmware status, the global setting and the tracker's choice |
| `tracker/behaviours/magnetometer.kt` | Mirrors the global setting, switches the fusion on and off, logs its progress |
| `tracker/behaviours/config.kt`, `config/devices.kt` | Calibration (`magCalibration`) and choice (`hostMagEnabled`) persisted per tracker |
| `tracker/behaviours/stay-aligned.kt` | Stay Aligned skips a tracker once the magnetometer actually holds its heading |
| `solarxr/rpc/mag.kt` | The per-tracker magnetometer toggle sets the tracker's choice for HID trackers; the global one works through the mirrored setting |
| `tracker/magnetometer-commands.kt` | Start, cancel and clear a calibration; each publishes the new status into the tracker state at once |
| `magnetometer/` (`channel.kt`, `messages.kt`) | The JSON side channel of the user interface, see [User interface](#user-interface) |
| `config/settings.kt` | `trackersConfig.magSensitivity` (default 0.5), applied live to every tracker by `tracker/behaviours/magnetometer.kt` |

Because the correction is applied where the rotation enters the server, resets, mounting,
acceleration, the skeleton and every output see a heading that does not drift. Nothing else had
to change.

## Using it

1. Install the fork's server jar and GUI (README, "Using it"), or run your own build.
2. Settings > Trackers, group **Magnetometer**: **Use magnetometer on all IMU trackers that support
   it** must be on. This fork turns it on by default for new settings files; files written before
   keep their stored value. Every tracker that streams raw samples gets the fusion; each tracker's
   page has its own **Allow magnetometer** toggle (on by default). With the global setting off, no
   tracker is fused, whatever its own toggle says, and the tracking checklist warns (see
   [User interface](#user-interface)).
3. Calibrate each tracker once: open it from the home page, **Magnetometer** section,
   **Calibrate**, then away from the PC, speakers and metal furniture turn it slowly in every
   direction (upside down, on each side, figure eights). The sphere shows which orientations still
   need samples: bring each dot to the top, under the arrow. **Done** is enabled once the samples
   give a sane calibration; press it when the fit error is low (a few percent), usually within a
   minute. With all 26 orientations covered the calibration ends by itself. Wearing the trackers
   also calibrates them over time.
4. Do your usual full reset. From then on the heading holds; resets are only needed for mounting.

The home page shows each tracker's magnetometer state next to its status (see
[User interface](#user-interface)). The server log has the same story in more detail:
`%AppData%\dev.slimevr.SlimeVR\logs\slimevr-server_*.log`, lines starting with `Magnetometer of`.

## Performance

Measured on a Ryzen 7 7800X3D (JRE 25), by the fusion alone:

| Work | Cost | How often |
|---|---|---|
| Rotation packet (speed, restart check, correction) | ~0.08 us | every rotation packet (up to ~165/s per tracker) |
| Magnetometer sample (binning, filter) | ~0.5 us | every sample (~55/s moving) |
| Calibration fit (520 samples, 15x15 eigen-decomposition) | ~0.11 ms | every 20 s per tracker (2 s while uncalibrated or during a guided calibration) |
| Memory | under 100 KB | per tracker |

For 10 trackers that is under 0.5 ms of CPU per second. The server's existing per-packet work is
far larger. No added latency: the correction is one quaternion multiplication.

On the tracker side (not this repository), streaming the magnetometer costs radio air time and
battery: on the nRF firmware a type 4 packet replaces a rotation packet, so the packet rate does
not grow, but the magnetometer reads and the magnetometer itself draw current (estimated 0.7 to
1.2 mA while moving).

## Limits and known issues

- **A uniform field change cannot be told apart from the earth field.** If the field differs the
  same way in every orientation (another room, near a steel beam), it is taken as the local field
  after a while (that is what the relock is for). The heading is then off by the angle the local
  field differs from the earth field there. Typical indoor differences: up to 10 degrees from
  place to place.
- **Lying on a metal bed frame or next to speakers** is a strong, position-dependent disturbance.
  The filter then holds the heading on the gyro and the learnt drift, which is still better than
  without the magnetometer, but not drift free.
- **Absolute north is not used**: the correction is anchored per server session, so a full reset
  is still needed after starting the server, as always.
- **First calibration takes orientation variety.** A tracker worn on a leg only sees a few
  orientations: turn it in hand once, or the automatic calibration may take a long time.
- **Near the magnetic poles** (inclination over 85 degrees) calibration is refused.
- **The user interface needs this fork's GUI and server together.** The GUI of an official
  release shows none of it (the toggles still work); this fork's GUI with an official server shows
  what it showed before.
- **The magnetometer toggle cannot switch the tracker's own magnetometer over HID.** For
  trackers that fuse it themselves, the toggle answers with the current state.
- If a tracker's magnetometer is not found at a cold start, the tracker reports none and the
  fusion stops until it is found again.

## Tuning

`MagHeadingSettings` (in `heading-filter.kt`) holds every constant with a comment. Only
`sensitivity` (0 tolerant, 1 strict, default 0.5) is exposed: Settings > Trackers > Magnetometer >
**Anti-disturbance sensitivity**, stored as `trackersConfig.magSensitivity` in the settings file and
applied to every tracker at once (the filters keep their state). Higher rejects smaller
disturbances: field strength tolerance 35 % at 0 down to 8 % at 1, inclination 16 to 4 degrees,
heading 25 to 6 degrees.

## User interface

Modelled on Slime Motion Tracker's overlay. GUI code: `gui/app/src/hooks/magnetometer.ts` (the
channel client) and `gui/app/src/components/magnetometer/`.

- **Home page** (cards and table): next to each IMU tracker's status, a compass and the
  magnetometer state: **None** (no magnetometer), **Off** (off for the tracker or globally),
  **On tracker** (the tracker fuses it itself, for example BNO08x), **Waiting** (no samples yet),
  **Not calibrated** with the orientation coverage, **Calibrating** with the progress,
  **Acquiring** (calibrated, waiting for a clean field), **OK** (green: the magnetometer holds the
  heading) and **Disturbed** (orange: the heading follows the gyro and the learnt drift). Greyed out
  while the tracker is disconnected.
- **Tracker page**, first section **Magnetometer**: the state with an explanation, the tracker's
  **Allow magnetometer** toggle and, for trackers the server fuses, the calibration (fit error,
  inclination), the learnt drift, the heading correction applied now and the field of the last
  sample (strength relative to the calibration, inclination). **Calibrate** runs the guided
  calibration: progress bar of the orientations covered out of 26, samples, the live fit error
  (or what is still missing), a sphere of the 26 orientation bins turned with the tracker (green:
  enough samples, purple: some, dim: none; the ringed dot under the arrow is the one being
  filled), **Done** (enabled once the samples give a sane calibration) and **Cancel**. When it
  ends, the sphere stays with the result: **Calibration saved** (with the fit error),
  **Calibration failed** (with the reason) or **Stopped**, and **Close** and **Recalibrate**.
  **Clear calibration** asks first; the tracker then collects samples from scratch, without a
  heading jump.
- **Settings > Trackers > Magnetometer**: **Anti-disturbance sensitivity** (see [Tuning](#tuning)).
- **Tracking checklist**, two steps:
  - **Calibrate the magnetometers**, after "Calibrate your trackers": applies while the global
    setting is on and a connected tracker has its magnetometer fused by the server and turned on;
    lists those still without a calibration, each with **Calibrate**, which opens the tracker's
    page and starts the guided calibration there. Shown done once all are calibrated (by a guided
    calibration or by wearing them). Trackers that fuse the magnetometer themselves calibrate it
    themselves and are not listed; disconnected trackers neither.
  - **Turn on the magnetometer**, before Stay Aligned: while **Use magnetometer on all IMU
    trackers that support it** is off and a tracker has a magnetometer. **Turn on** switches the
    setting on (the same request as the toggle). Shown only while the setting is off.

  Both are warnings, like Stay Aligned's: they do not hold up the steps after them. **Ignore**
  hides one until the GUI restarts, Settings > Tracking checklist turns one off for good.
  SolarXR's checklist steps are a fixed enum the server fills, so the GUI adds these itself
  (`gui/app/src/hooks/magnetometer-checklist.ts`, ids 200 and 201, outside the enum) from the
  side channel's `globalEnabled` and tracker statuses and the data feed's tracker statuses; their
  permanent mutes are kept in the GUI config (`magnetometerChecklistMutedSteps`), because the
  server stores mutes only for SolarXR steps.

### Side channel

The SolarXR protocol has no messages for any of this, and extending it would mean forking the
protocol repository and regenerating its bindings at every upstream update. So the server's
SolarXR WebSocket server (Ktor, port 21110, `server/desktop/.../ipc/ws-server.kt`) also serves
**`ws://localhost:21110/magnet-slime/magnetometer`**: JSON text frames, one object each, with a
`type`. The GUI connects to it like to SolarXR, from the renderer, using the same `ip`/`port` URL
parameters; the Electron app sets no content security policy, so this works in the packaged app
as in development. Without the channel (an official server) the GUI retries less and less often
(3 s doubling to 30 s) and shows nothing new.

Server to GUI:

```jsonc
// Once, on connection
{"type": "hello", "protocol": 2, "binDirections": [[x, y, z], ... 26], "binTarget": 3,
 "binCapacity": 20, "guidedTimeout": 900, "defaultSensitivity": 0.5}

// When anything changed (checked every 250 ms, every 100 ms while a tracker is subscribed),
// and every 2 s anyway
{"type": "status", "globalEnabled": true, "sensitivity": 0.5, "trackers": [
  {"trackerId": 3, "deviceId": 2,           // SolarXR ids, as in the data feed
   "state": "LOCKED",                        // NONE OFF ON_TRACKER WAITING UNCALIBRATED CALIBRATING ACQUIRING LOCKED DISTURBED
   "offReason": null,                        // GLOBAL or TRACKER when OFF
   "serverFused": true, "allowed": true,     // raw-streaming firmware; the tracker's own toggle
   "coverage": 0.62,                         // automatic calibration: full at 18 of the 26 orientations
   "calibrationProgress": 0.73,              // orientations covered out of the 26
   "guided": "NONE",                         // NONE RUNNING SUCCEEDED FAILED CANCELLED TIMED_OUT INTERRUPTED
   "guidedElapsed": 0.0,
   // Last fit of the guided calibration: preview every 2 s while RUNNING, the final one after
   // (problem: TOO_FEW_ORIENTATIONS UNDETERMINED HIGH_FIT_ERROR DISTORTED NEAR_POLE), or null
   "guidedFit": {"ok": true, "residual": 0.043, "problem": null},
   "calibration": {"residual": 0.041, "dipDeg": 66.2, "headingOffsetDeg": 0.0},   // or null
   "headingCorrectionDeg": -12.4, "driftDegPerMin": 0.85,
   "fieldStrength": 1.01, "fieldDipDeg": 65.8,
   "detail": {"bins": [0, 3, ...26], "samples": 213, "up": [x, y, z]}  // subscribed trackers only
  }]}

// Answer to a command
{"type": "result", "id": 7, "command": "start-calibration", "trackerId": 3, "ok": false,
 "error": "NOT_RUNNING"}
```

Trackers listed: IMU trackers and any tracker with a magnetometer. Ratios are 0..1, angles in
degrees; fields that do not apply are `null`. `up` is the direction of "up" in the tracker's
sensor frame, the same frame as `binDirections`.

GUI to server (`id` is optional and echoed in the result):

```jsonc
{"type": "subscribe", "trackerIds": [3]}                  // detail for these trackers (no answer)
{"type": "start-calibration", "trackerId": 3, "id": 7}
{"type": "finish-calibration", "trackerId": 3, "id": 11}  // Done: ok when it ended; "guided" says
                                                          // SUCCEEDED (saved) or FAILED (guidedFit.problem)
{"type": "cancel-calibration", "trackerId": 3, "id": 8}
{"type": "clear-calibration", "trackerId": 3, "id": 9}    // also removes it from devices.json
{"type": "set-sensitivity", "value": 0.6, "id": 10}       // 0..1, stored in the settings
```

Errors: `NOT_SERVER_FUSED` (the tracker does not stream raw samples), `NOT_RUNNING` (the fusion is
off for it), `NOT_CALIBRATING` (finish or cancel without a calibration running, for example
because it just ended by itself), `UNKNOWN_TRACKER`, `BAD_REQUEST`. A new status follows every command at once. The channel is as open as the SolarXR
port itself (any local program can use both). Server code: `server/core/.../magnetometer/`; the
Android server does not serve it.

## Testing

Unit tests drive the fusion with a simulated tracker (drifting heading, magnetometer axes rotated
and scaled, hard and soft iron, noise):
`server/core/src/test/java/dev/slimevr/tracker/magnetometer/`.

```
./gradlew :server:core:jvmTest --tests "dev.slimevr.tracker.magnetometer.*" --tests "dev.slimevr.magnetometer.*"
```

`MagnetometerControlTest` covers the live sensitivity change and every way a guided calibration
ends: Done with a sane fit (and that it does not end by itself before all 26 orientations, with a
preview every 2 s), all 26 orientations covered, Done without a sane fit, a disturbed field
(failed, with the reason), cancel, the safety timeout (nothing saved, samples dropped) and
switching the fusion off. `MagnetometerTest` checks the reasons a fit gives. `MagnetometerChannelTest`
covers the channel: the status of every kind of tracker, the commands and their errors, that
Done saves the calibration into `devices.json` and a cleared one leaves it, and that the
sensitivity reaches every tracker's fusion.

On real trackers:

1. Calibrate as above; the log should report a fit error of a few percent and the local
   inclination (about 50 to 70 degrees in Europe, see a geomagnetic calculator).
2. Wear the trackers 20+ minutes without a yaw reset, then stand facing forward: feet and hip
   should still point forward.
3. Press a tracker's button (fusion restart): within a few seconds it points the right way again
   without a reset.
4. Put a phone next to a tracker for a minute while moving: the log reports a disturbance and
   the heading must not follow it.
5. Leave a tracker still until it sleeps, then wake it: no jump.

## Official WiFi trackers

Official SlimeVR-Tracker-ESP firmware (checked at its November 2026 `main`) sends no raw
magnetometer samples, so this feature does nothing for it:

- the raw magnetometer packet (9) was removed from the protocol long ago;
- on ICM-45686 boards with a QMC6309 on the IMU's auxiliary bus, the magnetometer is detected
  but its I2C writes use a read command and polling is a TODO, so it is never configured or read;
- only BNO08x (and old MPU-9250) trackers use a magnetometer, fused on the tracker; the global
  magnetometer switch turns that on and off as in upstream. Note that with this fork's default
  the switch is on, so new installs also enable the on-tracker magnetometer of BNO08x trackers.

Slime Motion Tracker's patched ESP firmware fixes that auxiliary bus, keeps the tracker's fusion
6-axis and streams the raw counts in packet 210 (50 Hz moving, 10 Hz at rest). This fork reads that
packet, so WiFi trackers flashed with it get the server-side fusion. Points to know before
flashing official trackers with it:

- It is built for one board in Slime Motion Tracker's own setup (Wemos D1 mini, ICM-45686 rotated
  90 degrees, QMC6309): another board needs its own build configuration (board, IMU, rotation).
- Its author allowed any use of the repository (to the fork owner, December 2026); it has no
  license file, so ask them to add one before builds are passed around widely.
- Packet 210 is a private extension. If upstream ever assigns 210 to something else, this fork
  must follow upstream.
- It also changes how linear acceleration is rotated for IMUs mounted at 90 or 270 degrees (it
  fixes a mirroring in upstream's firmware). That was not checked against the server's
  acceleration handling; it does not affect rotation or the magnetometer.

### This fork's WiFi firmware

The companion firmware fork ([MocchiKon/magnet-slime-tracker-esp](https://github.com/MocchiKon/magnet-slime-tracker-esp),
branch `raw-magnetometer`) brings Slime Motion Tracker's fixes onto current official
firmware for any board:

- **ICM-45686 with a magnetometer on its auxiliary bus** (QMC6309 and the other magnetometers the
  official driver knows): the auxiliary bus writes are fixed and the raw samples are streamed in
  packet 210 at 50 Hz moving, 10 Hz at rest. A sample equal to the previous one is not sent (some
  magnetometers measure slower than they are read).
- **BNO08x (experimental)**: the chip's own magnetometer fusion is switched off (Game Rotation
  Vector) and its raw magnetometer report is streamed in packet 210. These trackers then report no
  magnetometer of their own, so the server never switches them to on-chip fusion. With the
  official server they have no magnetometer at all.
- Raw streaming is a build option (`RAW_MAGNETOMETER_STREAM`, on by default); off gives the
  official behaviour.
- It also fixes a memory corruption in I2C reads longer than 127 bytes (worth offering upstream on
  its own).
- `scripts/flash-raw-mag.ps1` backs up the whole flash (read twice, compared), then writes only
  the application, so WiFi settings and IMU calibration stay; it prints how to restore and has a
  dry-run mode.
- Every board configuration builds; **none of it has run on hardware yet**.
- Its releases are published as `MocchiKon/magnet-slime-tracker-esp`, tagged
  `v<upstream firmware version>-mag.<n>`, with upstream's file names. This fork's GUI takes its
  tracker firmware updates from there only (official SlimeVR boards, over WiFi as upstream): a
  tracker reporting `0.7.4-mag.1` is offered `0.7.4-mag.2`, one on official `0.7.4` or older is
  offered the fork's, and nothing replaces newer firmware. A release without a `deploy.json`
  (upstream's staged rollout) is offered to everyone at once. The DIY firmware tool, which builds
  official firmware on SlimeVR's server, is hidden. The official SlimeVR GUI still offers official
  firmware, which removes the raw stream.

## Tracker firmware

The trackers this was developed with run SlimeVR-Tracker-nRF 0.6.9 with a patch that adds
`CONFIG_SENSOR_MAG_RAW_STREAM`: the QMC6309 behind the ICM-45686's I2C master is read at the
stream rate and sent raw in packet type 4, the fusion stays 6-axis and the device info reports the
magnetometer as present but disabled. The patches, ready-built images and a flashing script with
backup are in `tools/ibis/`; see [IBIS.md](IBIS.md). Any firmware that follows the three rules in
[What the tracker must send](#what-the-tracker-must-send) works.
