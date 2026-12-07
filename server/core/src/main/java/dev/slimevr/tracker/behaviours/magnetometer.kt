package dev.slimevr.tracker.behaviours

import dev.slimevr.config.Settings
import dev.slimevr.logging.AppLogger
import dev.slimevr.tracker.Tracker
import dev.slimevr.tracker.TrackerActions
import dev.slimevr.tracker.TrackerBehaviour
import dev.slimevr.tracker.TrackerState
import dev.slimevr.tracker.magnetometer.HostMagPhase
import dev.slimevr.tracker.magnetometer.HostMagStatus
import dev.slimevr.util.timeSource
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlin.time.Duration.Companion.seconds

/** Disturbances come and go while walking around furniture: report them at most this often. */
private val DISTURBANCE_LOG_INTERVAL = 30.seconds

/**
 * Runs the server-side magnetometer fusion of a tracker when it is enabled for it and its firmware
 * streams raw samples, and logs what the fusion does.
 */
class TrackerMagnetometerBehaviour(private val settings: Settings) : TrackerBehaviour {
	override fun observe(receiver: Tracker) {
		settings.context.state
			.map { it.data.trackersConfig.globalMagEnabled }
			.distinctUntilChanged()
			.onEach { receiver.context.dispatch(TrackerActions.SetGlobalMagEnabled(it)) }
			.launchIn(receiver.context.scope)

		// Applied live: the fusion keeps its state
		settings.context.state
			.map { it.data.trackersConfig.magSensitivity }
			.distinctUntilChanged()
			.onEach { receiver.magnetometer.setSensitivity(it.toDouble()) }
			.launchIn(receiver.context.scope)

		receiver.context.state
			.map { it.hostMagEnabled }
			.distinctUntilChanged()
			.onEach { enabled ->
				receiver.magnetometer.setEnabled(enabled)
				receiver.context.dispatch(TrackerActions.SetHostMagStatus(receiver.magnetometer.publishStatus()))
			}
			.launchIn(receiver.context.scope)

		var last = receiver.context.state.value.hostMag
		var lastDisturbanceLog = timeSource.markNow() - DISTURBANCE_LOG_INTERVAL
		var unreportedDisturbances = 0
		receiver.context.state
			.distinctUntilChangedBy { logKey(it.hostMag) }
			.onEach { state ->
				val now = state.hostMag
				val previous = last
				last = now
				if (now.calibration !== previous.calibration) logCalibration(state)
				if (now.phase != previous.phase) {
					val flapping = now.phase.locksHeading && previous.phase.locksHeading
					if (flapping && lastDisturbanceLog.elapsedNow() < DISTURBANCE_LOG_INTERVAL) {
						if (now.phase == HostMagPhase.DISTURBED) unreportedDisturbances++
					} else {
						if (flapping) lastDisturbanceLog = timeSource.markNow()
						logPhase(receiver, state, unreportedDisturbances)
						unreportedDisturbances = 0
					}
				} else if (now.calibration == null && now.phase == HostMagPhase.UNCALIBRATED) {
					AppLogger.tracker.info("Magnetometer of ${label(state)}: ${progressQuarter(now) * 25} % of the orientations covered")
				}
			}
			.launchIn(receiver.context.scope)
	}

	private fun progressQuarter(status: HostMagStatus) = (status.calibrationProgress * 4).toInt().coerceIn(0, 4)

	/** What is worth a log line: phase, calibration, and calibration progress in quarters. */
	private fun logKey(status: HostMagStatus) = Triple(status.phase, System.identityHashCode(status.calibration), progressQuarter(status))

	private suspend fun logPhase(receiver: Tracker, state: TrackerState, skipped: Int) {
		val detail = when (state.hostMag.phase) {
			HostMagPhase.LOCKED -> ", heading correction %.1f deg, learnt drift %.2f deg/min".format(
				Math.toDegrees(receiver.magnetometer.headingCorrection),
				Math.toDegrees(receiver.magnetometer.driftRate) * 60,
			)

			HostMagPhase.UNCALIBRATED -> ", turn the tracker slowly in every direction to calibrate it"

			else -> ""
		}
		val skippedNote = if (skipped > 0) " ($skipped more disturbances since the last report)" else ""
		AppLogger.tracker.info("Magnetometer of ${label(state)}: ${state.hostMag.phase.name.lowercase()}$detail$skippedNote")
	}

	private suspend fun logCalibration(state: TrackerState) {
		val cal = state.hostMag.calibration
		if (cal == null) {
			AppLogger.tracker.info("Magnetometer calibration of ${label(state)} cleared")
			return
		}
		AppLogger.tracker.info(
			"Magnetometer of ${label(state)} calibrated: fit error %.1f %%, inclination %.1f deg, heading offset %.1f deg".format(
				cal.residual * 100,
				Math.toDegrees(cal.dip),
				Math.toDegrees(cal.headingOffset),
			),
		)
	}

	private fun label(state: TrackerState) = "${state.customName ?: state.name} (${state.hardwareId})"
}
