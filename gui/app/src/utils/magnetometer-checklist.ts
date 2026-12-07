/*
 * magnet-slime: the tracking checklist's magnetometer steps, "Turn on the magnetometer" and
 * "Calibrate the magnetometers". The server's steps are a fixed SolarXR enum, so the GUI adds
 * these itself, from the magnetometer channel (hooks/magnetometer.ts), and keeps their permanent
 * mutes in the GUI config. The parts that need neither React nor SolarXR are here, so that
 * test/magnetometer-checklist.test.ts can run them.
 */

/** "Turn on the magnetometer". Ids outside SolarXR's TrackingChecklistStepId (a uint8), far above its own. */
export const MAGNETOMETER_STEP_ID = 200;
/** "Calibrate the magnetometers". */
export const MAGNETOMETER_CALIBRATION_STEP_ID = 201;

/** The GUI's steps by id, with the names used where SolarXR steps use their enum name. */
export const MAGNETOMETER_STEP_NAMES: Readonly<Record<number, string>> = {
  [MAGNETOMETER_STEP_ID]: 'MAGNETOMETER_DISABLED',
  [MAGNETOMETER_CALIBRATION_STEP_ID]: 'MAGNETOMETER_CALIBRATION',
};

export function isMagnetometerStep(id: number): boolean {
  return id in MAGNETOMETER_STEP_NAMES;
}

export interface MagnetometerStepState {
  /** Done. */
  valid: boolean;
  /** Applies at all. */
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
 * "Turn on the magnetometer": done while the global setting is on, shown only with a
 * magnetometer; null while the channel has not sent the setting (an upstream server has no such
 * channel).
 */
export function magnetometerStepState(
  globalEnabled: boolean | null,
  hasMagnetometer: boolean
): MagnetometerStepState | null {
  if (globalEnabled === null) return null;
  return { valid: globalEnabled, enabled: hasMagnetometer };
}

/** What "Calibrate the magnetometers" needs of a tracker the channel reports. */
export interface MagCalibrationTracker {
  trackerId: number;
  /** The server fuses its magnetometer (the tracker streams raw samples). */
  serverFused: boolean;
  state: string;
  calibration: object | null;
}

/**
 * The trackers to calibrate: connected ([activeIds]), their magnetometer fused by the server and
 * turned on (not 'OFF'), and without a calibration. Trackers that fuse it themselves calibrate it
 * themselves; a disconnected tracker cannot be calibrated now.
 */
export function trackersToCalibrate<T extends MagCalibrationTracker>(
  trackers: readonly T[],
  activeIds: ReadonlySet<number>
): T[] {
  return trackers.filter(
    (t) =>
      activeIds.has(t.trackerId) &&
      t.serverFused &&
      t.state !== 'OFF' &&
      t.calibration === null
  );
}

/**
 * "Calibrate the magnetometers": applies while the global setting is on and a connected tracker
 * has its magnetometer fused by the server, done once all of them are calibrated; null while the
 * channel has not sent the setting.
 */
export function calibrationStepState(
  globalEnabled: boolean | null,
  trackers: readonly MagCalibrationTracker[],
  activeIds: ReadonlySet<number>
): MagnetometerStepState | null {
  if (globalEnabled === null) return null;
  const fused = trackers.filter(
    (t) => activeIds.has(t.trackerId) && t.serverFused && t.state !== 'OFF'
  );
  return {
    valid: trackersToCalibrate(trackers, activeIds).length === 0,
    enabled: globalEnabled && fused.length > 0,
  };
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

/**
 * [ignored] (the server's muted steps) with the GUI's steps muted for good, the config's
 * [mutedNames]; each once.
 */
export function withMagnetometerMutes<T extends number>(
  ignored: readonly T[],
  mutedNames: readonly string[]
): T[] {
  const ids = Object.keys(MAGNETOMETER_STEP_NAMES).map(Number);
  const others = ignored.filter((id) => !ids.includes(id));
  const muted = ids.filter((id) => mutedNames.includes(MAGNETOMETER_STEP_NAMES[id]));
  return [...others, ...(muted as T[])];
}

/** The config's [mutedNames] with the step [id] muted or not. */
export function setMagnetometerMute(
  mutedNames: readonly string[],
  id: number,
  muted: boolean
): string[] {
  const name = MAGNETOMETER_STEP_NAMES[id];
  if (!name) return [...mutedNames];
  const others = mutedNames.filter((n) => n !== name);
  return muted ? [...others, name] : others;
}
