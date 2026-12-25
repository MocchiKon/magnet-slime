import { CompassIcon } from '@/components/commons/icon/CompassIcon';
import { Typography } from '@/components/commons/Typography';
import { useTrackerMagnetometer } from '@/hooks/magnetometer';
import {
  magStateFillClass,
  magStateLabelId,
  magStateTextClass,
} from './magnetometer-state';

/**
 * Compass and state of a tracker's magnetometer, for the tracker lists. Nothing when the server
 * does not report the tracker (no magnet-slime server, or not an IMU tracker).
 */
export function MagnetometerIndicator({
  trackerId,
  inactive = false,
}: {
  trackerId: number | undefined;
  /** The tracker is not connected: greyed out. */
  inactive?: boolean;
}) {
  const mag = useTrackerMagnetometer(trackerId);
  if (!mag) return null;

  const state = mag.state;

  return (
    <div className="flex items-center gap-1.5 text-background-30 min-w-0">
      <CompassIcon
        size={14}
        className="shrink-0"
        needleClassName={
          inactive ? 'fill-background-40' : magStateFillClass[state]
        }
      />
      <Typography
        color={inactive ? 'text-background-40' : magStateTextClass[state]}
        whitespace="whitespace-nowrap"
        id={magStateLabelId[state]}
        vars={
          state === 'CALIBRATING'
            ? { progress: mag.calibrationProgress * 100 }
            : undefined
        }
      />
    </div>
  );
}
