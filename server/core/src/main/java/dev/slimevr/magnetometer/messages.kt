package dev.slimevr.magnetometer

import dev.slimevr.tracker.Tracker
import dev.slimevr.tracker.TrackerState
import dev.slimevr.tracker.magnetometer.GuidedCalibrationResult
import dev.slimevr.tracker.magnetometer.HostMagPhase
import dev.slimevr.tracker.magnetometer.MagCalibrator
import dev.slimevr.tracker.magnetometer.MagFitProblem
import dev.slimevr.tracker.magnetometer.TrackerMagnetometer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import solarxr_protocol.datatypes.MagnetometerStatus
import kotlin.math.round

/*
 * Messages of the magnetometer side channel (see channel.kt and docs/fork/MAGNETOMETER.md). JSON
 * text frames, each an object with a "type". Angles are in degrees, ratios in 0..1.
 */

/**
 * Bumped when a message changes in a way an older GUI would misread. 2: the guided calibration
 * runs until "finish-calibration" (or every orientation is covered).
 */
const val MAGNETOMETER_CHANNEL_PROTOCOL = 2

internal val channelJson = Json {
	encodeDefaults = true
	explicitNulls = true
	ignoreUnknownKeys = true
}

/** What the user interface shows for a tracker's magnetometer. */
enum class MagUiState {
	/** The tracker has no magnetometer (or reports none). */
	NONE,

	/** It has one, but it is switched off: [MagOffReason] says where. */
	OFF,

	/** The tracker fuses its magnetometer itself (for example BNO08x): nothing to show here. */
	ON_TRACKER,

	/** The server fuses it, but no magnetometer sample has arrived yet. */
	WAITING,

	/** Not calibrated yet: run a guided calibration from the tracker page. */
	UNCALIBRATED,

	/** Guided calibration running. */
	CALIBRATING,

	/** Calibrated, waiting for a clean field to take the heading. */
	ACQUIRING,

	/** The heading follows the magnetometer. */
	LOCKED,

	/** The field is disturbed: the heading follows the gyro and the learnt drift. */
	DISTURBED,
}

enum class MagOffReason {
	/** The global setting "Use magnetometer on all IMU trackers" is off. */
	GLOBAL,

	/** The tracker's own "Allow magnetometer" toggle is off. */
	TRACKER,
}

/** Sent once when the channel opens: the constants the user interface needs. */
@Serializable
data class MagHelloMessage(
	val type: String = "hello",
	val protocol: Int = MAGNETOMETER_CHANNEL_PROTOCOL,
	/** For each orientation bin, the direction of "up" in the sensor frame it collects, unit vectors. */
	val binDirections: List<List<Double>>,
	/** Samples a bin needs to count as covered. */
	val binTarget: Int,
	/** Samples a bin keeps at most. */
	val binCapacity: Int,
	/** Seconds of samples after which a guided calibration nobody ends stops without saving. */
	val guidedTimeout: Double,
	val defaultSensitivity: Double,
)

/** Sent a few times per second while anything changes, and every few seconds anyway. */
@Serializable
data class MagStatusMessage(
	val type: String = "status",
	/** The global magnetometer setting. */
	val globalEnabled: Boolean,
	/** Anti-disturbance sensitivity, 0 tolerant to 1 strict. */
	val sensitivity: Double,
	val trackers: List<MagTrackerStatus>,
)

/** Answer to a command. [error] is one of [dev.slimevr.tracker.MagCommandError], or BAD_REQUEST / UNKNOWN_TRACKER. */
@Serializable
data class MagResultMessage(
	val type: String = "result",
	/** The command's "id", if it had one. */
	val id: Int?,
	val command: String,
	val trackerId: Int?,
	val ok: Boolean,
	val error: String?,
)

@Serializable
data class MagTrackerStatus(
	/** SolarXR tracker id (`TrackerData.trackerId`), as the GUI identifies trackers. */
	val trackerId: Int,
	val deviceId: Int,
	val state: MagUiState,
	val offReason: MagOffReason?,
	/** The server fuses this tracker's magnetometer when enabled: its firmware streams raw samples. */
	val serverFused: Boolean,
	/** The tracker's own magnetometer toggle. */
	val allowed: Boolean,
	/** Orientation coverage of the collected guided calibration samples, 0..1. */
	val coverage: Double,
	/** Progress of a guided calibration, 0..1: the orientations covered out of the 26. */
	val calibrationProgress: Double,
	/** How the last guided calibration went (RUNNING while one runs). */
	val guided: GuidedCalibrationResult,
	/** Seconds the running guided calibration has collected samples for. */
	val guidedElapsed: Double,
	/**
	 * The last fit of the guided calibration's samples: a preview refreshed every 2 s while it runs
	 * (what "finish-calibration" would give), the final fit once it ended. Null before the first.
	 */
	val guidedFit: MagGuidedFit?,
	val calibration: MagCalibrationInfo?,
	/** Heading correction applied to the tracker now. */
	val headingCorrectionDeg: Double?,
	/** Learnt residual drift of the tracker's heading, the correction removes it. */
	val driftDegPerMin: Double?,
	/** Field strength of the last sample relative to the calibration's (1 = as calibrated). */
	val fieldStrength: Double?,
	/** Inclination of the last sample's field. */
	val fieldDipDeg: Double?,
	/** Only for the trackers the client subscribed to. */
	val detail: MagTrackerDetail?,
)

@Serializable
data class MagCalibrationInfo(
	/** RMS fit error, as a fraction of the field strength. */
	val residual: Double,
	/** Inclination of the field where it was fitted. */
	val dipDeg: Double,
	/** Heading offset carried over from the calibration it replaced. */
	val headingOffsetDeg: Double,
)

@Serializable
data class MagGuidedFit(
	/** The fit is a sane calibration: ending the calibration now saves it. */
	val ok: Boolean,
	/** RMS fit error, as a fraction of the field strength; null when no fit could be computed. */
	val residual: Double?,
	/** Why there is no sane calibration, null when [ok]. */
	val problem: MagFitProblem?,
)

@Serializable
data class MagTrackerDetail(
	/** Samples per orientation bin, in the order of [MagHelloMessage.binDirections]. */
	val bins: List<Int>,
	val samples: Int,
	/** Direction of "up" in the sensor frame now, null before the first orientation. */
	val up: List<Double>?,
)

internal fun helloMessage(defaultSensitivity: Double) = MagHelloMessage(
	binDirections = MagCalibrator.binDirections.map { listOf(it.x.rounded(4), it.y.rounded(4), it.z.rounded(4)) },
	binTarget = MagCalibrator.MIN_PER_BIN,
	binCapacity = MagCalibrator.PER_BIN,
	guidedTimeout = TrackerMagnetometer.GUIDED_TIMEOUT,
	defaultSensitivity = defaultSensitivity,
)

/** What the user interface shows for [state], the fusion being in [phase]. */
fun magUiState(state: TrackerState, phase: HostMagPhase): Pair<MagUiState, MagOffReason?> {
	val offReason = if (state.globalMagEnabled) MagOffReason.TRACKER else MagOffReason.GLOBAL
	return when {
		state.hostMagCapable -> if (!state.hostMagEnabled) {
			MagUiState.OFF to offReason
		} else {
			when (phase) {
				// OFF only until the fusion has seen it is enabled
				HostMagPhase.OFF, HostMagPhase.WAITING_FOR_DATA -> MagUiState.WAITING

				HostMagPhase.UNCALIBRATED -> MagUiState.UNCALIBRATED

				HostMagPhase.CALIBRATING -> MagUiState.CALIBRATING

				HostMagPhase.ACQUIRING -> MagUiState.ACQUIRING

				HostMagPhase.LOCKED -> MagUiState.LOCKED

				HostMagPhase.DISTURBED -> MagUiState.DISTURBED
			} to null
		}

		state.magStatus == MagnetometerStatus.ENABLED || state.firmwareMagStatus == MagnetometerStatus.ENABLED -> MagUiState.ON_TRACKER to null

		state.magStatus == MagnetometerStatus.DISABLED -> MagUiState.OFF to offReason

		else -> MagUiState.NONE to null
	}
}

/** Trackers the channel reports: IMU trackers, and any tracker with a magnetometer. */
internal fun reportsMagnetometer(state: TrackerState) = state.imuType != null || state.hostMagCapable || state.magStatus != MagnetometerStatus.NOT_SUPPORTED

/** The status of [tracker]'s magnetometer, with the bins and "up" if [detail]. */
fun trackerMagStatus(tracker: Tracker, detail: Boolean): MagTrackerStatus {
	val state = tracker.context.state.value
	val snapshot = tracker.magnetometer.snapshot()
	val (uiState, offReason) = magUiState(state, snapshot.status.phase)
	val fused = state.hostMagCapable
	val calibration = snapshot.status.calibration
	val locks = snapshot.status.phase.locksHeading && snapshot.enabled
	return MagTrackerStatus(
		trackerId = state.id,
		deviceId = state.deviceId,
		state = uiState,
		offReason = offReason,
		serverFused = fused,
		allowed = if (fused) state.hostMagChoice != false else state.magStatus == MagnetometerStatus.ENABLED,
		coverage = snapshot.coverage.rounded(3),
		calibrationProgress = (snapshot.coveredBins.toDouble() / MagCalibrator.BIN_COUNT).rounded(3),
		guided = snapshot.guidedResult,
		guidedElapsed = snapshot.guidedElapsed.rounded(1),
		guidedFit = snapshot.guidedFit?.let { MagGuidedFit(ok = it.ok, residual = it.residual?.finiteOrNull(4), problem = it.problem) },
		calibration = calibration?.let {
			MagCalibrationInfo(
				residual = it.residual.rounded(4),
				dipDeg = Math.toDegrees(it.dip).rounded(1),
				headingOffsetDeg = Math.toDegrees(it.headingOffset).rounded(1),
			)
		},
		headingCorrectionDeg = if (fused) Math.toDegrees(snapshot.headingCorrection).finiteOrNull(1) else null,
		driftDegPerMin = if (locks) (Math.toDegrees(snapshot.driftRate) * 60).finiteOrNull(2) else null,
		// The last sample's field is stale once the fusion is off
		fieldStrength = if (fused && snapshot.enabled) snapshot.fieldStrength.finiteOrNull(3) else null,
		fieldDipDeg = if (fused && snapshot.enabled) Math.toDegrees(snapshot.fieldDip).finiteOrNull(1) else null,
		detail = if (detail && fused) {
			MagTrackerDetail(
				bins = snapshot.binCounts.toList(),
				samples = snapshot.sampleCount,
				up = snapshot.upInSensor?.let { listOf(it.x.toDouble().rounded(3), it.y.toDouble().rounded(3), it.z.toDouble().rounded(3)) },
			)
		} else {
			null
		},
	)
}

private fun Double.rounded(digits: Int): Double {
	if (!isFinite()) return 0.0
	var scale = 1.0
	repeat(digits) { scale *= 10 }
	return round(this * scale) / scale
}

private fun Double.finiteOrNull(digits: Int): Double? = if (isFinite()) rounded(digits) else null
