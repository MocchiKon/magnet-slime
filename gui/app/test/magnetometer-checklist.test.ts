// Unit tests of src/utils/magnetometer-checklist.ts (the checklist steps "Turn on the
// magnetometer" and "Calibrate the magnetometers"), run by Node's own test runner like
// fork-version.test.ts.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  MAGNETOMETER_CALIBRATION_STEP_ID,
  MAGNETOMETER_STEP_ID,
  anyTrackerHasMagnetometer,
  calibrationStepState,
  insertStepBefore,
  isMagnetometerStep,
  magnetometerStepState,
  setMagnetometerMute,
  trackersToCalibrate,
  withMagnetometerMutes,
} from '../src/utils/magnetometer-checklist.ts';

// SolarXR's TrackingChecklistStepId.STAY_ALIGNED_CONFIGURED
const STAY_ALIGNED = 10;
const CALIBRATION = { residual: 0.03, dipDeg: 60, headingOffsetDeg: 0 };

const fused = (trackerId: number, state: string, calibrated: boolean) => ({
  trackerId,
  serverFused: true,
  state,
  calibration: calibrated ? CALIBRATION : null,
});
const onTracker = (trackerId: number) => ({
  trackerId,
  serverFused: false,
  state: 'ON_TRACKER',
  calibration: null,
});

test('the GUI steps are told apart from the SolarXR ones', () => {
  assert.equal(isMagnetometerStep(MAGNETOMETER_STEP_ID), true);
  assert.equal(isMagnetometerStep(MAGNETOMETER_CALIBRATION_STEP_ID), true);
  assert.equal(isMagnetometerStep(STAY_ALIGNED), false);
  assert.equal(isMagnetometerStep(0), false);
});

test('a tracker has a magnetometer unless the channel reports NONE', () => {
  assert.equal(anyTrackerHasMagnetometer([]), false);
  assert.equal(anyTrackerHasMagnetometer(['NONE', 'NONE']), false);
  assert.equal(anyTrackerHasMagnetometer(['NONE', 'OFF']), true);
  assert.equal(anyTrackerHasMagnetometer(['ON_TRACKER']), true);
  assert.equal(anyTrackerHasMagnetometer(['LOCKED', 'NONE']), true);
});

test('no step until the magnetometer channel sent the setting', () => {
  assert.equal(magnetometerStepState(null, true), null);
  assert.equal(magnetometerStepState(null, false), null);
  assert.equal(
    calibrationStepState(null, [fused(1, 'UNCALIBRATED', false)], new Set([1])),
    null
  );
});

test('"Turn on" is open while the setting is off and shown only with a magnetometer', () => {
  assert.deepEqual(magnetometerStepState(false, true), { valid: false, enabled: true });
  assert.deepEqual(magnetometerStepState(true, true), { valid: true, enabled: true });
  assert.deepEqual(magnetometerStepState(false, false), {
    valid: false,
    enabled: false,
  });
});

test('the trackers to calibrate: connected, fused by the server, on, without a calibration', () => {
  const trackers = [
    fused(1, 'UNCALIBRATED', false),
    fused(2, 'LOCKED', true),
    fused(3, 'CALIBRATING', false),
    fused(4, 'WAITING', false),
    fused(5, 'OFF', false),
    onTracker(6),
    fused(7, 'UNCALIBRATED', false),
  ];
  const ids = trackersToCalibrate(trackers, new Set([1, 2, 3, 4, 5, 6])).map(
    (t) => t.trackerId
  );
  // 2 is calibrated, 5 is off, 6 calibrates itself, 7 is not connected
  assert.deepEqual(ids, [1, 3, 4]);
});

test('"Calibrate" applies with a fused tracker on, and is done once all are calibrated', () => {
  const active = new Set([1, 2]);
  assert.deepEqual(
    calibrationStepState(
      true,
      [fused(1, 'UNCALIBRATED', false), fused(2, 'LOCKED', true)],
      active
    ),
    { valid: false, enabled: true }
  );
  assert.deepEqual(
    calibrationStepState(
      true,
      [fused(1, 'ACQUIRING', true), fused(2, 'LOCKED', true)],
      active
    ),
    { valid: true, enabled: true }
  );
  // Only trackers that fuse it themselves, or only disconnected ones: nothing to do
  assert.deepEqual(calibrationStepState(true, [onTracker(1)], active), {
    valid: true,
    enabled: false,
  });
  assert.deepEqual(
    calibrationStepState(true, [fused(3, 'UNCALIBRATED', false)], active),
    { valid: true, enabled: false }
  );
  // The magnetometer off for the tracker or for all: not used, nothing to calibrate
  assert.deepEqual(calibrationStepState(true, [fused(1, 'OFF', false)], active), {
    valid: true,
    enabled: false,
  });
  assert.deepEqual(calibrationStepState(false, [fused(1, 'OFF', false)], active), {
    valid: true,
    enabled: false,
  });
});

test('a step goes before the given one, or last without it', () => {
  const step = { id: MAGNETOMETER_STEP_ID };
  const ids = (steps: { id: number }[]) => steps.map((s) => s.id);
  assert.deepEqual(
    ids(
      insertStepBefore(
        [{ id: 7 }, { id: 2 }, { id: STAY_ALIGNED }, { id: 13 }],
        step,
        STAY_ALIGNED
      )
    ),
    [7, 2, MAGNETOMETER_STEP_ID, STAY_ALIGNED, 13]
  );
  assert.deepEqual(ids(insertStepBefore([{ id: 7 }, { id: 2 }], step, STAY_ALIGNED)), [
    7,
    2,
    MAGNETOMETER_STEP_ID,
  ]);
  assert.deepEqual(ids(insertStepBefore([], step, STAY_ALIGNED)), [
    MAGNETOMETER_STEP_ID,
  ]);
});

test('inserting does not change the server list', () => {
  const steps = [{ id: STAY_ALIGNED }];
  insertStepBefore(steps, { id: MAGNETOMETER_STEP_ID }, STAY_ALIGNED);
  assert.deepEqual(steps, [{ id: STAY_ALIGNED }]);
});

test('permanent mutes are kept by name and added to the ignored steps once', () => {
  let muted = setMagnetometerMute([], MAGNETOMETER_STEP_ID, true);
  assert.deepEqual(muted, ['MAGNETOMETER_DISABLED']);
  muted = setMagnetometerMute(muted, MAGNETOMETER_STEP_ID, true);
  assert.deepEqual(muted, ['MAGNETOMETER_DISABLED']);
  muted = setMagnetometerMute(muted, MAGNETOMETER_CALIBRATION_STEP_ID, true);
  assert.deepEqual(muted, ['MAGNETOMETER_DISABLED', 'MAGNETOMETER_CALIBRATION']);
  assert.deepEqual(withMagnetometerMutes([3, MAGNETOMETER_STEP_ID], muted), [
    3,
    MAGNETOMETER_STEP_ID,
    MAGNETOMETER_CALIBRATION_STEP_ID,
  ]);
  muted = setMagnetometerMute(muted, MAGNETOMETER_STEP_ID, false);
  assert.deepEqual(muted, ['MAGNETOMETER_CALIBRATION']);
  assert.deepEqual(withMagnetometerMutes([3, 10], muted), [
    3,
    10,
    MAGNETOMETER_CALIBRATION_STEP_ID,
  ]);
  assert.deepEqual(withMagnetometerMutes([3, MAGNETOMETER_STEP_ID], []), [3]);
  // A SolarXR step is not the GUI's to mute
  assert.deepEqual(setMagnetometerMute(['MAGNETOMETER_DISABLED'], STAY_ALIGNED, true), [
    'MAGNETOMETER_DISABLED',
  ]);
});
