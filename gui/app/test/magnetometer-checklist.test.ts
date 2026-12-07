// Unit tests of src/utils/magnetometer-checklist.ts (the checklist step "Turn on the
// magnetometer"), run by Node's own test runner like fork-version.test.ts.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  MAGNETOMETER_STEP_ID,
  anyTrackerHasMagnetometer,
  insertStepBefore,
  magnetometerStepState,
  withMagnetometerMute,
} from '../src/utils/magnetometer-checklist.ts';

// SolarXR's TrackingChecklistStepId.STAY_ALIGNED_CONFIGURED
const STAY_ALIGNED = 10;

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
});

test('the step is open while the setting is off and shown only with a magnetometer', () => {
  assert.deepEqual(magnetometerStepState(false, true), { valid: false, enabled: true });
  assert.deepEqual(magnetometerStepState(true, true), { valid: true, enabled: true });
  assert.deepEqual(magnetometerStepState(false, false), {
    valid: false,
    enabled: false,
  });
});

test('the step goes before Stay Aligned, or last without it', () => {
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

test('the permanent mute adds the step to the ignored steps once', () => {
  assert.deepEqual(withMagnetometerMute([3, 10], true), [3, 10, MAGNETOMETER_STEP_ID]);
  assert.deepEqual(withMagnetometerMute([3, MAGNETOMETER_STEP_ID], true), [
    3,
    MAGNETOMETER_STEP_ID,
  ]);
  assert.deepEqual(withMagnetometerMute([3, 10], false), [3, 10]);
  assert.deepEqual(withMagnetometerMute([3, MAGNETOMETER_STEP_ID], false), [3]);
  assert.deepEqual(withMagnetometerMute([], false), []);
});
