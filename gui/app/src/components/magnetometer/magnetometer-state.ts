import { TrackerStatus } from 'solarxr-protocol';
import { MagUiState } from '@/hooks/magnetometer';

/** Text colour of each state: OK green, disturbed orange, acquiring cyan, calibrating accent. */
export const magStateTextClass: Record<MagUiState, string> = {
  NONE: 'text-background-40',
  OFF: 'text-background-30',
  ON_TRACKER: 'text-background-30',
  WAITING: 'text-background-30',
  UNCALIBRATED: 'text-background-30',
  CALIBRATING: 'text-accent-background-10',
  ACQUIRING: 'text-cyan-400',
  LOCKED: 'text-status-success',
  DISTURBED: 'text-orange-400',
};

/** The same colours for the compass needle. */
export const magStateFillClass: Record<MagUiState, string> = {
  NONE: 'fill-background-40',
  OFF: 'fill-background-30',
  ON_TRACKER: 'fill-background-30',
  WAITING: 'fill-background-30',
  UNCALIBRATED: 'fill-background-30',
  CALIBRATING: 'fill-accent-background-10',
  ACQUIRING: 'fill-cyan-400',
  LOCKED: 'fill-status-success',
  DISTURBED: 'fill-orange-400',
};

/** Fluent id of the short label of a state (variable `progress` 0..100 is used for CALIBRATING). */
export const magStateLabelId: Record<MagUiState, string> = {
  NONE: 'magnetometer-state-none',
  OFF: 'magnetometer-state-off',
  ON_TRACKER: 'magnetometer-state-on_tracker',
  WAITING: 'magnetometer-state-waiting',
  UNCALIBRATED: 'magnetometer-state-uncalibrated',
  CALIBRATING: 'magnetometer-state-calibrating',
  ACQUIRING: 'magnetometer-state-acquiring',
  LOCKED: 'magnetometer-state-locked',
  DISTURBED: 'magnetometer-state-disturbed',
};

/** The tracker is not sending: its magnetometer state is stale. */
export function trackerInactive(status: TrackerStatus) {
  return (
    status === TrackerStatus.DISCONNECTED ||
    status === TrackerStatus.TIMED_OUT ||
    status === TrackerStatus.NONE
  );
}
