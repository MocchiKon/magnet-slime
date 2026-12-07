import { useEffect, useState } from 'react';
import { Link } from 'react-router-dom';
import { ChangeMagToggleRequestT, RpcMessage } from 'solarxr-protocol';
import { Button } from '@/components/commons/Button';
import { Typography } from '@/components/commons/Typography';
import { useWebsocketAPI } from '@/hooks/websocket-api';
import {
  TrackingChecklistContext,
  TrackingChecklistStep,
} from '@/hooks/tracking-checklist';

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
