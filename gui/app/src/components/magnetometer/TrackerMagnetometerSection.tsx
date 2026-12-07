import classNames from 'classnames';
import { ReactNode, useEffect, useState } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import { Localized } from '@fluent/react';
import { MagnetometerStatus } from 'solarxr-protocol';
import { Button } from '@/components/commons/Button';
import { ButtonConfirmModal } from '@/components/commons/ButtonConfirmModal';
import { CompassIcon } from '@/components/commons/icon/CompassIcon';
import { ProgressBar } from '@/components/commons/ProgressBar';
import { Typography } from '@/components/commons/Typography';
import { MagnetometerToggleSetting } from '@/components/settings/pages/components/MagnetometerToggleSetting';
import {
  MagCommand,
  MagTrackerStatus,
  sendMagnetometerCommand,
  useMagnetometerGlobal,
  useTrackerMagnetometer,
  useTrackerMagnetometerDetail,
} from '@/hooks/magnetometer';
import { MagnetometerCoverageSphere } from './MagnetometerCoverageSphere';
import {
  magStateFillClass,
  magStateLabelId,
  magStateTextClass,
} from './magnetometer-state';

function InfoRow({
  labelId,
  children,
}: {
  labelId: string;
  children: ReactNode;
}) {
  return (
    <div className="flex justify-between gap-3">
      <Typography color="secondary" id={labelId} />
      <div className="text-end">{children}</div>
    </div>
  );
}

function Value({
  id,
  vars,
}: {
  id: string;
  vars?: Record<string, number | string>;
}) {
  return <Typography whitespace="whitespace-nowrap" id={id} vars={vars} />;
}

/** The fusion runs for this tracker, so it can be calibrated. */
const RUNNING_STATES = new Set([
  'WAITING',
  'UNCALIBRATED',
  'CALIBRATING',
  'ACQUIRING',
  'LOCKED',
  'DISTURBED',
]);

/** Fit errors below this are good (green), above it usable (orange). */
const GOOD_FIT_ERROR = 0.08;

/** A fit error, colored by how good it is; "--" when none could be computed. */
function FitErrorValue({
  residual,
  sane,
}: {
  residual: number | null;
  /** The fit is a sane calibration. */
  sane: boolean;
}) {
  if (residual === null) return <Typography>--</Typography>;
  return (
    <Typography
      whitespace="whitespace-nowrap"
      color={
        !sane
          ? 'text-status-critical'
          : residual < GOOD_FIT_ERROR
            ? 'text-status-success'
            : 'text-orange-400'
      }
      id="tracker-settings-magnetometer-percent-precise"
      vars={{ value: residual * 100 }}
    />
  );
}

/** Router state of a link to a tracker page that starts its guided calibration. */
export interface MagnetometerCalibrateRequest {
  /** The tracker to calibrate (the page's tracker, or nothing happens). */
  magnetometerCalibrate: number;
}

/**
 * The guided calibration: the user turns the tracker in every direction while the server refits
 * the samples every 2 s, and ends it with Done once the fit is sane (or it ends by itself with all
 * 26 orientations covered). The sphere and the result stay until Close.
 */
function GuidedCalibration({
  trackerId,
  mag,
  connected,
}: {
  trackerId: number;
  mag: MagTrackerStatus;
  connected: boolean;
}) {
  const { hello } = useMagnetometerGlobal();
  const [sawGuided, setSawGuided] = useState(false);
  const [busy, setBusy] = useState<MagCommand['type'] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const running = mag.guided === 'RUNNING';
  useEffect(() => {
    if (running) setSawGuided(true);
  }, [running]);

  // Like Slime Motion Tracker: the outcome is shown when this page saw the calibration run
  const finished = sawGuided && !running;
  const succeeded = finished && mag.guided === 'SUCCEEDED';
  const failed = finished && mag.guided === 'FAILED';
  const timedOut = finished && mag.guided === 'TIMED_OUT';
  const fit = mag.guidedFit;
  const canFinish = running && connected && !!fit?.ok;

  const run = async (command: MagCommand) => {
    setBusy(command.type);
    setError(null);
    const result = await sendMagnetometerCommand(command);
    setBusy(null);
    // Done just as it ended by itself (every orientation covered): the status shows the result
    const endedAlready =
      command.type === 'finish-calibration' &&
      result.error === 'NOT_CALIBRATING';
    if (!result.ok && !endedAlready) setError(result.error ?? 'UNKNOWN');
    return result.ok;
  };

  // The outcome of an earlier run is hidden until the new one shows as running
  const start = () => {
    setSawGuided(false);
    return run({ type: 'start-calibration', trackerId });
  };

  // The checklist's "Calibrate" opens this page asking to start (MagnetometerChecklistStep.tsx)
  const location = useLocation();
  const navigate = useNavigate();
  const startRequested =
    (location.state as Partial<MagnetometerCalibrateRequest> | null)
      ?.magnetometerCalibrate === trackerId;
  useEffect(() => {
    if (!startRequested) return;
    // Once: the request leaves the history entry, so coming back here starts nothing
    navigate(location.pathname, { replace: true, state: null });
    if (!running && connected && RUNNING_STATES.has(mag.state)) start();
  }, [startRequested]);

  const close = () => {
    setSawGuided(false);
    setError(null);
  };

  const detail = mag.detail;
  const total = hello?.binDirections.length ?? 26;
  const covered = detail
    ? detail.bins.filter((n) => n >= (hello?.binTarget ?? 3)).length
    : Math.round(mag.calibrationProgress * total);
  const progress = covered / total;
  const shown = running || finished;

  const title = running
    ? 'tracker-settings-magnetometer-guided-title-running'
    : succeeded
      ? 'tracker-settings-magnetometer-guided-title-succeeded'
      : failed
        ? 'tracker-settings-magnetometer-guided-title-failed'
        : finished
          ? 'tracker-settings-magnetometer-guided-title-stopped'
          : 'tracker-settings-magnetometer-guided-title-ready';
  const help = running
    ? 'tracker-settings-magnetometer-guided-help-running'
    : succeeded
      ? 'tracker-settings-magnetometer-guided-help-succeeded'
      : failed
        ? 'tracker-settings-magnetometer-guided-help-failed'
        : timedOut
          ? 'tracker-settings-magnetometer-guided-help-timed_out'
          : finished
            ? 'tracker-settings-magnetometer-guided-help-stopped'
            : 'tracker-settings-magnetometer-guided-help-ready';
  // Why Done is not possible yet, or why it failed
  const problem = (running || failed) && fit && !fit.ok ? fit.problem : null;

  return (
    <div className="flex flex-col gap-3 bg-background-70 rounded-lg p-3">
      <div className="flex justify-between items-center gap-2">
        <Typography
          bold
          color={
            succeeded
              ? 'text-status-success'
              : failed
                ? 'text-status-critical'
                : undefined
          }
          id={title}
        />
        {shown && (
          <Typography
            bold
            color={
              succeeded ? 'text-status-success' : 'text-accent-background-10'
            }
            id="tracker-settings-magnetometer-percent"
            vars={{ value: progress * 100 }}
          />
        )}
      </div>
      {shown && (
        <ProgressBar
          progress={progress}
          height={8}
          animated
          colorClass={
            succeeded ? 'bg-status-success' : 'bg-accent-background-20'
          }
        />
      )}
      {/* From the start until Close, also after the end: the user checks what was covered */}
      {shown && hello && (
        <div className="flex justify-center">
          <MagnetometerCoverageSphere
            directions={hello.binDirections}
            bins={detail?.bins ?? []}
            target={hello.binTarget}
            up={detail?.up ?? null}
          />
        </div>
      )}
      {shown && (
        <div className="flex flex-col gap-1">
          <InfoRow labelId="tracker-settings-magnetometer-orientations">
            <Value
              id="tracker-settings-magnetometer-orientations-value"
              vars={{ covered, total }}
            />
          </InfoRow>
          <InfoRow labelId="tracker-settings-magnetometer-samples">
            <Value
              id="tracker-settings-magnetometer-number"
              vars={{ value: detail?.samples ?? 0 }}
            />
          </InfoRow>
          {(running || failed) && (
            <InfoRow labelId="tracker-settings-magnetometer-fit_error">
              <FitErrorValue
                residual={fit?.residual ?? null}
                sane={!!fit?.ok}
              />
            </InfoRow>
          )}
          {succeeded && mag.calibration && (
            <InfoRow labelId="tracker-settings-magnetometer-fit_error">
              <FitErrorValue residual={mag.calibration.residual} sane />
            </InfoRow>
          )}
        </div>
      )}
      {problem && (
        <Typography
          color={
            failed
              ? 'text-status-critical'
              : problem === 'TOO_FEW_ORIENTATIONS'
                ? 'secondary'
                : 'text-orange-400'
          }
          id="tracker-settings-magnetometer-fit_problem"
          vars={{ problem }}
        />
      )}
      <Typography color="secondary" id={help} />
      {error && (
        <Typography
          color="text-status-critical"
          id="tracker-settings-magnetometer-error"
          vars={{ error }}
        />
      )}
      <div className="flex flex-wrap gap-2">
        {running && (
          <>
            <Button
              variant="primary"
              loading={busy === 'finish-calibration'}
              disabled={!canFinish || busy !== null}
              id="tracker-settings-magnetometer-done"
              onClick={() => run({ type: 'finish-calibration', trackerId })}
            />
            <Button
              variant="secondary"
              loading={busy === 'cancel-calibration'}
              disabled={busy !== null}
              id="tracker-settings-magnetometer-cancel"
              onClick={() => run({ type: 'cancel-calibration', trackerId })}
            />
          </>
        )}
        {finished && (
          <>
            <Button
              variant="primary"
              id="tracker-settings-magnetometer-close"
              onClick={close}
            />
            <Button
              variant="secondary"
              loading={busy === 'start-calibration'}
              disabled={!connected || !RUNNING_STATES.has(mag.state)}
              id="tracker-settings-magnetometer-recalibrate"
              onClick={start}
            />
          </>
        )}
        {!shown && (
          <Button
            variant="primary"
            loading={busy === 'start-calibration'}
            disabled={!connected || !RUNNING_STATES.has(mag.state)}
            id="tracker-settings-magnetometer-calibrate"
            onClick={start}
          />
        )}
        {!running && mag.calibration && (
          <ButtonConfirmModal
            variant="danger"
            id="tracker-settings-magnetometer-clear"
            cancelLabel="tracker-settings-magnetometer-clear-modal-cancel"
            confirmLabel="tracker-settings-magnetometer-clear-modal-confirm"
            onCancel={() => {}}
            onConfirm={() => {
              setSawGuided(false);
              run({ type: 'clear-calibration', trackerId });
            }}
          >
            <Typography
              variant="main-title"
              id="tracker-settings-magnetometer-clear-modal-title"
            />
            <Typography id="tracker-settings-magnetometer-clear-modal-description" />
          </ButtonConfirmModal>
        )}
      </div>
    </div>
  );
}

function ServerFusionInfo({ mag }: { mag: MagTrackerStatus }) {
  const dash = <Typography>--</Typography>;
  return (
    <div className="flex flex-col gap-1">
      <InfoRow labelId="tracker-settings-magnetometer-calibration">
        {mag.calibration ? (
          <Value
            id="tracker-settings-magnetometer-calibration-value"
            vars={{
              residual: mag.calibration.residual * 100,
              dip: mag.calibration.dipDeg,
            }}
          />
        ) : (
          <Value
            id="tracker-settings-magnetometer-calibration-none"
            vars={{ coverage: mag.coverage * 100 }}
          />
        )}
      </InfoRow>
      <InfoRow labelId="tracker-settings-magnetometer-drift">
        {mag.driftDegPerMin !== null ? (
          <Value
            id="tracker-settings-magnetometer-drift-value"
            vars={{ value: mag.driftDegPerMin }}
          />
        ) : (
          dash
        )}
      </InfoRow>
      <InfoRow labelId="tracker-settings-magnetometer-correction">
        {mag.headingCorrectionDeg !== null ? (
          <Value
            id="tracker-settings-magnetometer-degrees"
            vars={{ value: mag.headingCorrectionDeg }}
          />
        ) : (
          dash
        )}
      </InfoRow>
      <InfoRow labelId="tracker-settings-magnetometer-field">
        {mag.fieldStrength !== null && mag.fieldDipDeg !== null ? (
          <Value
            id="tracker-settings-magnetometer-field-value"
            vars={{
              strength: mag.fieldStrength * 100,
              dip: mag.fieldDipDeg,
            }}
          />
        ) : (
          dash
        )}
      </InfoRow>
    </div>
  );
}

/**
 * The tracker page's magnetometer section: state, the tracker's own toggle, and for trackers
 * whose magnetometer the server fuses the calibration details and the guided calibration.
 * Without the magnet-slime server it is just the toggle, as upstream.
 */
export function TrackerMagnetometerSection({
  trackerId,
  firmwareMagnetometer,
  connected,
}: {
  trackerId: number;
  /** The magnetometer status of the SolarXR data feed. */
  firmwareMagnetometer: MagnetometerStatus | undefined;
  /** The tracker is connected. */
  connected: boolean;
}) {
  const mag = useTrackerMagnetometer(trackerId);
  useTrackerMagnetometerDetail(mag?.serverFused ? trackerId : undefined);

  const hasMagnetometer = mag
    ? mag.state !== 'NONE'
    : firmwareMagnetometer !== undefined &&
      firmwareMagnetometer !== MagnetometerStatus.NOT_SUPPORTED;
  if (!hasMagnetometer) return null;

  const descriptionId = !mag
    ? null
    : mag.state === 'OFF'
      ? mag.offReason === 'GLOBAL'
        ? 'tracker-settings-magnetometer-state-off-global'
        : 'tracker-settings-magnetometer-state-off-tracker'
      : `tracker-settings-magnetometer-state-${mag.state.toLowerCase()}`;

  return (
    <div className="flex flex-col gap-2 w-full">
      <Typography variant="section-title" id="tracker-settings-magnetometer" />
      <div className="flex flex-col gap-3 bg-background-80 w-full p-3 rounded-lg">
        {mag && (
          <div className="flex gap-3 items-start">
            <CompassIcon
              size={28}
              className={classNames(
                'shrink-0',
                connected ? 'text-background-30' : 'text-background-40'
              )}
              needleClassName={
                connected ? magStateFillClass[mag.state] : 'fill-background-40'
              }
            />
            <div className="flex flex-col gap-0.5 min-w-0">
              <Typography
                bold
                color={
                  connected
                    ? magStateTextClass[mag.state]
                    : 'text-background-40'
                }
                id={magStateLabelId[mag.state]}
                vars={{
                  progress:
                    (mag.state === 'CALIBRATING'
                      ? mag.calibrationProgress
                      : mag.coverage) * 100,
                }}
              />
              {descriptionId && (
                <Localized
                  id={descriptionId}
                  elems={{
                    magSetting: (
                      <Link to="/settings/trackers" className="underline" />
                    ),
                  }}
                >
                  <Typography color="secondary" />
                </Localized>
              )}
            </div>
          </div>
        )}
        <MagnetometerToggleSetting
          settingType="tracker"
          trackerId={trackerId}
          embedded={mag?.serverFused ? 'toggle' : 'with-description'}
        />
        {mag?.serverFused && (
          <>
            <ServerFusionInfo mag={mag} />
            <GuidedCalibration
              trackerId={trackerId}
              mag={mag}
              connected={connected}
            />
          </>
        )}
      </div>
    </div>
  );
}
