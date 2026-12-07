import { useMemo } from 'react';
import {
  TrackingChecklistStepId,
  TrackingChecklistStepT,
  TrackingChecklistStepVisibility,
} from 'solarxr-protocol';
import { useConfig } from './config';
import { useAnyTrackerMagnetometer, useMagnetometerGlobal } from './magnetometer';
import {
  MAGNETOMETER_STEP_ID,
  MAGNETOMETER_STEP_NAME,
  insertStepBefore,
  magnetometerStepState,
} from '@/utils/magnetometer-checklist';

/*
 * magnet-slime: the tracking checklist step "Turn on the magnetometer", added by the GUI to the
 * server's steps (see utils/magnetometer-checklist.ts for why).
 */

/** The magnetometer step's id, typed as the SolarXR step ids it sits among. */
export const MAGNETOMETER_CHECKLIST_STEP =
  MAGNETOMETER_STEP_ID as TrackingChecklistStepId;

/** The enum name of a step, for the magnetometer step its own. */
export function checklistStepName(id: TrackingChecklistStepId): string {
  return id === MAGNETOMETER_CHECKLIST_STEP
    ? MAGNETOMETER_STEP_NAME
    : TrackingChecklistStepId[id];
}

/** [steps] with the magnetometer [step] before Stay Aligned (both are about heading drift). */
export function withMagnetometerStep(
  steps: TrackingChecklistStepT[],
  step: TrackingChecklistStepT | null
): TrackingChecklistStepT[] {
  if (!step) return steps;
  return insertStepBefore(steps, step, TrackingChecklistStepId.STAY_ALIGNED_CONFIGURED);
}

/**
 * The magnetometer step (null without the magnet-slime server) and its permanent mute, which
 * the GUI config keeps: the server stores only SolarXR steps.
 */
export function useMagnetometerChecklist() {
  const { globalEnabled } = useMagnetometerGlobal();
  const hasMagnetometer = useAnyTrackerMagnetometer();
  const { config, setConfig } = useConfig();

  const step = useMemo(() => {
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

  return {
    step,
    muted: config?.magnetometerChecklistMuted === true,
    setMuted: (muted: boolean) => setConfig({ magnetometerChecklistMuted: muted }),
  };
}
