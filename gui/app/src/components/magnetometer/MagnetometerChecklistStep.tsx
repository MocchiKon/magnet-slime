import { useEffect, useMemo, useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { useLocalization } from '@fluent/react';
import { useAtomValue } from 'jotai';
import { selectAtom } from 'jotai/utils';
import {
  ChangeMagToggleRequestT,
  RpcMessage,
  TrackerInfoT,
  TrackingChecklistNeedCalibrationT,
} from 'solarxr-protocol';
import { Button } from '@/components/commons/Button';
import { Typography } from '@/components/commons/Typography';
import { useWebsocketAPI } from '@/hooks/websocket-api';
import {
  TrackingChecklistContext,
  TrackingChecklistStep,
} from '@/hooks/tracking-checklist';
import { getLocalizedTrackerName } from '@/hooks/tracker';
import { flatTrackersAtom } from '@/store/app-store';
import { MagnetometerCalibrateRequest } from './TrackerMagnetometerSection';

/** How long the button waits for the setting to change before it can be pressed again. */
const ENABLE_TIMEOUT_MS = 5000;

/**
 * magnet-slime: the tracking checklist's "Turn on the magnetometer" step (see
 * hooks/magnetometer-checklist.ts). Its button turns on Settings > Trackers > "Use magnetometer
 * on all IMU trackers that support it", as that toggle does; the step goes away once the server
 * reports the setting on.
 */
export function MagnetometerChecklistStep({
  step,
  toggleSession,
}: {
  step: TrackingChecklistStep;
  toggleSession: TrackingChecklistContext['toggleSession'];
}) {
  const { sendRPCPacket } = useWebsocketAPI();
  const [waiting, setWaiting] = useState(false);

  useEffect(() => {
    if (!waiting) return;
    const timer = setTimeout(() => setWaiting(false), ENABLE_TIMEOUT_MS);
    return () => clearTimeout(timer);
  }, [waiting]);

  const enable = () => {
    // Tracker id 0: the global setting
    const req = new ChangeMagToggleRequestT();
    req.enable = true;
    sendRPCPacket(RpcMessage.ChangeMagToggleRequest, req);
    setWaiting(true);
  };

  return (
    <div className="space-y-2.5">
      <Typography
        id="tracking_checklist-MAGNETOMETER_DISABLED-desc"
        elems={{
          magSetting: <Link to="/settings/trackers" className="underline" />,
        }}
        whitespace="whitespace-pre-wrap"
      />
      <div className="flex justify-between sm:items-center gap-1 flex-col sm:flex-row">
        <Button
          id="tracking_checklist-MAGNETOMETER_DISABLED-enable"
          variant="primary"
          loading={waiting}
          disabled={waiting}
          onClick={enable}
        />
        {step.ignorable && (
          <Button
            id="tracking_checklist-ignore"
            variant="secondary"
            onClick={() => toggleSession(step.id)}
          />
        )}
      </div>
    </div>
  );
}

interface CalibrationRow {
  trackerId: number;
  deviceId: number;
  info: TrackerInfoT | null;
}

/** Same rows as far as the list shows them (the data feed replaces the objects every frame). */
function sameRows(a: CalibrationRow[], b: CalibrationRow[]) {
  return (
    a.length === b.length &&
    a.every((row, i) => {
      const other = b[i];
      return (
        row.trackerId === other.trackerId &&
        row.deviceId === other.deviceId &&
        row.info?.customName === other.info?.customName &&
        row.info?.bodyPart === other.info?.bodyPart &&
        row.info?.displayName === other.info?.displayName
      );
    })
  );
}

/**
 * magnet-slime: the tracking checklist's "Calibrate the magnetometers" step (see
 * hooks/magnetometer-checklist.ts): the connected trackers whose magnetometer has no calibration
 * yet, each with a button that opens its page and starts the guided calibration there.
 */
export function MagnetometerCalibrationChecklistStep({
  step,
  toggleSession,
}: {
  step: TrackingChecklistStep;
  toggleSession: TrackingChecklistContext['toggleSession'];
}) {
  const { l10n } = useLocalization();
  const navigate = useNavigate();
  const ids =
    (step.extraData as TrackingChecklistNeedCalibrationT | null)?.trackersId ??
    [];
  const idsKey = ids.join(',');

  const rowsAtom = useMemo(
    () =>
      selectAtom(
        flatTrackersAtom,
        (trackers): CalibrationRow[] =>
          ids.flatMap((id) => {
            const found = trackers.find(
              ({ tracker }) => tracker.trackerId === id
            );
            if (!found) return [];
            return [
              {
                trackerId: id,
                deviceId: found.tracker.deviceId,
                info: found.tracker.info,
              },
            ];
          }),
        sameRows
      ),
    [idsKey]
  );
  const rows = useAtomValue(rowsAtom);

  const calibrate = (row: CalibrationRow) => {
    const state: MagnetometerCalibrateRequest = {
      magnetometerCalibrate: row.trackerId,
    };
    navigate(`/tracker/${row.trackerId}/${row.deviceId}`, { state });
  };

  return (
    <div className="space-y-2.5">
      <Typography
        id="tracking_checklist-MAGNETOMETER_CALIBRATION-desc"
        whitespace="whitespace-pre-wrap"
      />
      <div className="flex flex-col gap-1.5">
        {rows.map((row) => (
          <div
            key={row.trackerId}
            className="flex items-center justify-between gap-2 bg-background-70 rounded-md pl-3 pr-1.5 py-1.5"
          >
            <Typography truncate>
              {getLocalizedTrackerName(l10n, row.info)}
            </Typography>
            <Button
              id="tracking_checklist-MAGNETOMETER_CALIBRATION-calibrate"
              variant="primary"
              size="small"
              onClick={() => calibrate(row)}
            />
          </div>
        ))}
      </div>
      {step.ignorable && (
        <div className="flex justify-end">
          <Button
            id="tracking_checklist-ignore"
            variant="secondary"
            onClick={() => toggleSession(step.id)}
          />
        </div>
      )}
    </div>
  );
}
