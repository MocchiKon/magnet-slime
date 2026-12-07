import { useMemo } from 'react';
import { useAtomValue } from 'jotai';
import { selectAtom } from 'jotai/utils';
import {
  TrackingChecklistExtraData,
  TrackingChecklistNeedCalibrationT,
  TrackingChecklistStepId,
  TrackingChecklistStepT,
  TrackingChecklistStepVisibility,
} from 'solarxr-protocol';
import { flatTrackersAtom } from '@/store/app-store';
import { trackerInactive } from '@/components/magnetometer/magnetometer-state';
import { useConfig } from './config';
import {
  useAnyTrackerMagnetometer,
  useMagnetometerGlobal,
  useMagnetometerTrackers,
} from './magnetometer';
import {
  MAGNETOMETER_CALIBRATION_STEP_ID,
  MAGNETOMETER_STEP_ID,
  MAGNETOMETER_STEP_NAMES,
  calibrationStepState,
  insertStepBefore,
  magnetometerStepState,
  setMagnetometerMute,
  trackersToCalibrate,
} from '@/utils/magnetometer-checklist';

/*
 * magnet-slime: the tracking checklist steps "Turn on the magnetometer" and "Calibrate the
 * magnetometers", added by the GUI to the server's steps (see utils/magnetometer-checklist.ts for
 * why).
 */

/** The step ids, typed as the SolarXR step ids they sit among. */
export const MAGNETOMETER_CHECKLIST_STEP =
  MAGNETOMETER_STEP_ID as TrackingChecklistStepId;
export const MAGNETOMETER_CALIBRATION_CHECKLIST_STEP =
  MAGNETOMETER_CALIBRATION_STEP_ID as TrackingChecklistStepId;

/** The enum name of a step, for the magnetometer steps their own. */
export function checklistStepName(id: TrackingChecklistStepId): string {
  return MAGNETOMETER_STEP_NAMES[id] ?? TrackingChecklistStepId[id];
}

export interface MagnetometerChecklistSteps {
  enable: TrackingChecklistStepT | null;
  calibration: TrackingChecklistStepT | null;
}

/** [steps] (the server's) with the magnetometer steps in place. */
export function withMagnetometerSteps(
  steps: TrackingChecklistStepT[],
  { enable, calibration }: MagnetometerChecklistSteps
): TrackingChecklistStepT[] {
  let all = steps;
  // After "Calibrate your trackers" (the gyroscopes), before the full reset
  if (calibration)
    all = insertStepBefore(all, calibration, TrackingChecklistStepId.FULL_RESET);
  // Before Stay Aligned: both are about heading drift
  if (enable)
    all = insertStepBefore(
      all,
      enable,
      TrackingChecklistStepId.STAY_ALIGNED_CONFIGURED
    );
  return all;
}

/**
 * Ids of the connected trackers, as a string so that it changes only when the set does: the data
 * feed replaces the trackers many times a second.
 */
const activeTrackerIdsAtom = selectAtom(flatTrackersAtom, (trackers) =>
  trackers
    .filter(({ tracker }) => !trackerInactive(tracker.status))
    .map(({ tracker }) => tracker.trackerId)
    .sort((a, b) => a - b)
    .join(',')
);

/**
 * The magnetometer steps (null without the magnet-slime server) and their permanent mutes, which
 * the GUI config keeps: the server stores mutes only for SolarXR steps.
 */
export function useMagnetometerChecklist() {
  const { globalEnabled } = useMagnetometerGlobal();
  const hasMagnetometer = useAnyTrackerMagnetometer();
  const magTrackers = useMagnetometerTrackers();
  const activeKey = useAtomValue(activeTrackerIdsAtom);
  const { config, setConfig } = useConfig();
  const mutedNames = config?.magnetometerChecklistMutedSteps;

  const enable = useMemo(() => {
    const state = magnetometerStepState(globalEnabled, hasMagnetometer);
    if (!state) return null;
    return new TrackingChecklistStepT(
      MAGNETOMETER_CHECKLIST_STEP,
      state.valid,
      state.enabled,
      TrackingChecklistStepVisibility.WHEN_INVALID,
      // A warning like Stay Aligned's: it does not hold up the steps after it
      true,
      true
    );
  }, [globalEnabled, hasMagnetometer]);

  // The tracker statuses change every second (drift, field...): the step only when its answer does
  const calibrationKey = useMemo(() => {
    const activeIds = new Set(activeKey.split(',').filter(Boolean).map(Number));
    const state = calibrationStepState(globalEnabled, magTrackers, activeIds);
    if (!state) return null;
    const ids = trackersToCalibrate(magTrackers, activeIds).map((t) => t.trackerId);
    return JSON.stringify({ ...state, ids });
  }, [globalEnabled, magTrackers, activeKey]);

  const calibration = useMemo(() => {
    if (calibrationKey === null) return null;
    const { valid, enabled, ids } = JSON.parse(calibrationKey) as {
      valid: boolean;
      enabled: boolean;
      ids: number[];
    };
    return new TrackingChecklistStepT(
      MAGNETOMETER_CALIBRATION_CHECKLIST_STEP,
      valid,
      enabled,
      // Shown done once calibrated, like "Calibrate your trackers"
      TrackingChecklistStepVisibility.ALWAYS,
      // Recommended, not required: the trackers also calibrate while worn
      true,
      true,
      ids.length > 0
        ? TrackingChecklistExtraData.TrackingChecklistNeedCalibration
        : TrackingChecklistExtraData.NONE,
      ids.length > 0 ? new TrackingChecklistNeedCalibrationT(ids) : null
    );
  }, [calibrationKey]);

  const steps = useMemo<MagnetometerChecklistSteps>(
    () => ({ enable, calibration }),
    [enable, calibration]
  );

  return {
    steps,
    mutedNames: mutedNames ?? NO_MUTES,
    setMuted: (id: TrackingChecklistStepId, muted: boolean) =>
      setConfig({
        magnetometerChecklistMutedSteps: setMagnetometerMute(
          mutedNames ?? NO_MUTES,
          id,
          muted
        ),
      }),
  };
}

/** The same empty list every time, so that the checklist is not recomputed for nothing. */
const NO_MUTES: string[] = [];
