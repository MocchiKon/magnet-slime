/*
 * magnet-slime: the tracking checklist step "Turn on the magnetometer". The server's steps are a
 * fixed SolarXR enum, so the GUI adds this one itself, from the magnetometer channel
 * (hooks/magnetometer.ts), and keeps its permanent mute in the GUI config. The parts that do not
 * need React or SolarXR are here, so that test/magnetometer-checklist.test.ts can run them.
 */

/** The step's id: outside SolarXR's TrackingChecklistStepId, far above its ids (a uint8). */
export const MAGNETOMETER_STEP_ID = 200;
/** Its name where SolarXR steps use their enum name (settings rows, usage events). */
export const MAGNETOMETER_STEP_NAME = 'MAGNETOMETER_DISABLED';

export interface MagnetometerStepState {
  /** Done: the magnetometer is on for all trackers. */
  valid: boolean;
  /** Shown at all: a tracker has a magnetometer. */
  enabled: boolean;
}

/**
 * Whether a tracker has a magnetometer, from the states the channel reports per tracker: 'NONE'
 * is a tracker without one; with the global setting off the others read 'OFF' (or 'ON_TRACKER'
 * while firmware that fuses it itself has not switched yet).
 */
export function anyTrackerHasMagnetometer(trackerStates: readonly string[]): boolean {
  return trackerStates.some((state) => state !== 'NONE');
}

/**
 * The step for the global magnetometer setting; null while the channel has not sent it (an
 * upstream server has no such channel).
 */
export function magnetometerStepState(
  globalEnabled: boolean | null,
  hasMagnetometer: boolean
): MagnetometerStepState | null {
  if (globalEnabled === null) return null;
  return { valid: globalEnabled, enabled: hasMagnetometer };
}

/** [steps] with [step] before the step [beforeId], or at the end without one. */
export function insertStepBefore<T extends { id: number }>(
  steps: readonly T[],
  step: T,
  beforeId: number
): T[] {
  const index = steps.findIndex((s) => s.id === beforeId);
  if (index === -1) return [...steps, step];
  return [...steps.slice(0, index), step, ...steps.slice(index)];
}

/** [ignored] with or without the magnetometer step, as [muted] says. */
export function withMagnetometerMute<T extends number>(
  ignored: readonly T[],
  muted: boolean
): T[] {
  const others = ignored.filter((id) => id !== MAGNETOMETER_STEP_ID);
  return muted ? [...others, MAGNETOMETER_STEP_ID as T] : others;
}
