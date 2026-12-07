package dev.slimevr.tracker.magnetometer

import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

/** What the server-side magnetometer fusion of one tracker is doing. */
enum class HostMagPhase {
	/** Not enabled for this tracker, or the tracker has no raw magnetometer stream. */
	OFF,

	/** Enabled, but no magnetometer sample has arrived yet. */
	WAITING_FOR_DATA,

	/** No calibration yet: samples are being collected, a fit is tried as orientations add up. */
	UNCALIBRATED,

	/** Guided calibration: the user turns the tracker in every direction. */
	CALIBRATING,

	/** Calibrated, waiting for a clean field to take the first heading. */
	ACQUIRING,

	/** The heading follows the magnetometer. */
	LOCKED,

	/** The field is disturbed: the heading follows the gyro and the learnt drift. */
	DISTURBED,
	;

	/** The tracker's heading is held by the magnetometer (also through a disturbance). */
	val locksHeading get() = this == LOCKED || this == DISTURBED
}

/** Snapshot of [TrackerMagnetometer] for the tracker state. */
data class HostMagStatus(
	val phase: HostMagPhase = HostMagPhase.OFF,
	val calibration: MagCalibration? = null,
	/**
	 * Orientation coverage of the collected samples, 0..1. While a guided calibration runs, the
	 * share of the [MagCalibrator.BIN_COUNT] orientations covered.
	 */
	val calibrationProgress: Float = 0f,
	/**
	 * Order of the snapshots of one [TrackerMagnetometer]: statuses are dispatched from the
	 * tracker's input and from user commands, and a late one must not overwrite a newer one.
	 */
	val revision: Long = 0,
)

/** How the last guided calibration ([TrackerMagnetometer.startGuidedCalibration]) ended. */
enum class GuidedCalibrationResult {
	/** None was started since the server started. */
	NONE,

	/**
	 * Running: the user turns the tracker in every direction until they end it
	 * ([TrackerMagnetometer.finishGuidedCalibration]) or every orientation is covered.
	 */
	RUNNING,

	/** Ended with a sane fit of the samples: the new calibration is in use. */
	SUCCEEDED,

	/**
	 * Ended without a sane fit of the samples ([MagnetometerSnapshot.guidedFit] says why): the
	 * calibration in use, if any, is kept.
	 */
	FAILED,

	/** Cancelled by the user, or the calibration was cleared meanwhile. */
	CANCELLED,

	/**
	 * Nobody ended it within [TrackerMagnetometer.GUIDED_TIMEOUT] of samples: stopped without
	 * saving anything, its samples are discarded.
	 */
	TIMED_OUT,

	/** The fusion was switched off or on meanwhile. */
	INTERRUPTED,
}

/** Everything a user interface shows about the fusion of one tracker; see [TrackerMagnetometer.snapshot]. */
class MagnetometerSnapshot(
	val status: HostMagStatus,
	val enabled: Boolean,
	/** Orientation coverage of the collected samples, 0..1. */
	val coverage: Double,
	/** Samples per orientation bin, in the order of [MagCalibrator.binDirections]. */
	val binCounts: IntArray,
	/** Orientation bins with enough samples, out of [MagCalibrator.BIN_COUNT]. */
	val coveredBins: Int,
	val sampleCount: Int,
	val guidedResult: GuidedCalibrationResult,
	/** Seconds since the guided calibration got its first sample, 0 before. */
	val guidedElapsed: Double,
	/**
	 * The last fit of the samples of the guided calibration: refitted every
	 * [TrackerMagnetometer.GUIDED_FIT_INTERVAL] while it runs (a preview of what ending it now
	 * would give), the final one once it ended. Null before the first.
	 */
	val guidedFit: MagFit?,
	/** Heading correction applied, radians about +Y. */
	val headingCorrection: Double,
	/** Learnt residual drift of the tracker's heading, rad/s. */
	val driftRate: Double,
	/** Field strength of the last sample relative to the calibration's, NaN before one. */
	val fieldStrength: Double,
	/** Inclination of the last sample's field, radians, NaN before one. */
	val fieldDip: Double,
	/** Direction of "up" in the sensor frame at the last orientation, null before one. */
	val upInSensor: Vector3?,
	val settings: MagHeadingSettings,
)

/**
 * Server-side magnetometer fusion for one tracker whose firmware sends raw magnetometer samples
 * but fuses only gyro and accelerometer (a "6-axis" orientation with a drifting heading).
 *
 * Feed it every orientation the tracker reports ([onRotation]) and every magnetometer sample
 * ([onMagnetometer]). It returns the orientation with the heading corrected: the drift about the
 * vertical is removed, so yaw resets are rarely needed.
 *
 * - Calibration is automatic: samples are collected during normal use and a fit is made once
 *   enough orientations are covered, then replaced when a clearly better one appears. A guided
 *   calibration ([startGuidedCalibration], ended by [finishGuidedCalibration]) only makes this
 *   quicker.
 * - The corrected output is continuous: when the heading is first taken, the correction starts at
 *   zero, so turning the feature on or finishing a calibration never makes a tracker jump.
 * - A restart of the tracker's own fusion (its heading restarts from zero) is detected from the
 *   stream (a silence, then a turn about the vertical) and undone from the magnetometer.
 *
 * Thread safety: all methods may be called from different threads.
 */
class TrackerMagnetometer(
	initialCalibration: MagCalibration? = null,
	settings: MagHeadingSettings = MagHeadingSettings(),
) {
	private val lock = Any()
	private val calibrator = MagCalibrator()
	private val filter = MagHeadingFilter(settings).also { it.setCalibration(initialCalibration) }

	private var enabled = false
	private var hasSamples = false
	private var guided = false
	private var guidedStart = Double.NaN
	private var guidedResult = GuidedCalibrationResult.NONE
	private var guidedFit: MagFit? = null
	private var lastGuidedFitTime = Double.NEGATIVE_INFINITY
	private var lastFitTime = Double.NEGATIVE_INFINITY
	private var revision = 0L

	// Orientation stream
	private var lastSensor: Quaternion? = null
	private var lastSensorTime = Double.NaN
	private var speedRef: Quaternion? = null
	private var speedRefTime = Double.NaN
	private var angularSpeed = 0.0
	private var lastMagTime = Double.NaN

	// Output: corrected = Ry(correction) * sensor, with correction = anchor - filter heading
	private var anchor: Double? = null
	private var correction = 0.0
	private var correctionQuat = Quaternion.IDENTITY

	private var lastStatus = HostMagStatus()

	/** The current status, without publishing it (see [publishStatus]). */
	val status: HostMagStatus get() = synchronized(lock) { computeStatus() }

	/**
	 * The current status, to dispatch into the tracker state: it carries a new revision, so that
	 * a status computed earlier on another thread cannot overwrite it.
	 */
	fun publishStatus(): HostMagStatus = synchronized(lock) { nextStatus() }

	/** Heading correction currently applied, radians about +Y. */
	val headingCorrection: Double get() = synchronized(lock) { correction }

	/** Learnt residual drift of the tracker's heading, rad/s. */
	val driftRate: Double get() = synchronized(lock) { filter.rate }

	/** Tuning of the heading filter. A new value takes effect from the next sample; the filter keeps its state. */
	var settings: MagHeadingSettings
		get() = synchronized(lock) { filter.settings }
		set(value) = synchronized(lock) { filter.settings = value }

	/** Sets how strictly field disturbances are rejected, 0 (tolerant) to 1 (strict). */
	fun setSensitivity(sensitivity: Double) = synchronized(lock) {
		val value = sensitivity.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0) ?: return@synchronized
		if (filter.settings.sensitivity != value) filter.settings = filter.settings.copy(sensitivity = value)
	}

	fun setEnabled(value: Boolean) = synchronized(lock) {
		if (value == enabled) return@synchronized
		enabled = value
		stopGuided(GuidedCalibrationResult.INTERRUPTED)
		if (value) {
			// The tracker's heading drifted while the correction was frozen: samples from before
			// are in another frame
			calibrator.clear()
			lastMagTime = Double.NaN
		} else {
			// Keep the correction where it is: the output stays continuous. The heading is acquired
			// again (and re-anchored to this correction) when enabled again.
			anchor = null
			filter.reset()
		}
	}

	/**
	 * Starts a guided calibration: samples are collected from scratch, and refitted every
	 * [GUIDED_FIT_INTERVAL] as a preview, until the user ends it ([finishGuidedCalibration]) or
	 * every orientation is covered. After [GUIDED_TIMEOUT] of samples it stops without saving.
	 * Returns false, doing nothing, while the fusion is off (it takes no samples then).
	 */
	fun startGuidedCalibration(): Boolean = synchronized(lock) {
		if (!enabled) return@synchronized false
		calibrator.clear()
		guided = true
		guidedStart = Double.NaN
		guidedResult = GuidedCalibrationResult.RUNNING
		guidedFit = null
		lastGuidedFitTime = Double.NEGATIVE_INFINITY
		true
	}

	/**
	 * Ends a running guided calibration with a fit of the samples collected so far, made now:
	 * the new calibration is in use when the fit is sane ([GuidedCalibrationResult.SUCCEEDED]),
	 * otherwise nothing changes ([GuidedCalibrationResult.FAILED]). Returns that fit, or null if
	 * no guided calibration was running.
	 */
	fun finishGuidedCalibration(): MagFit? = synchronized(lock) {
		if (!guided) return@synchronized null
		finishGuided()
	}

	/** Stops a running guided calibration; returns false if none was running. */
	fun cancelGuidedCalibration(): Boolean = synchronized(lock) {
		val running = guided
		stopGuided(GuidedCalibrationResult.CANCELLED)
		running
	}

	/** Forgets the calibration and the collected samples. The current correction is kept. */
	fun clearCalibration() = synchronized(lock) {
		calibrator.clear()
		stopGuided(GuidedCalibrationResult.CANCELLED)
		anchor = null
		filter.setCalibration(null)
	}

	private fun stopGuided(result: GuidedCalibrationResult) {
		if (!guided) return
		guided = false
		guidedResult = result
	}

	private fun finishGuided(): MagFit {
		val fit = calibrator.tryFit()
		guidedFit = fit
		val calibration = fit.calibration
		if (calibration != null) {
			// A new heading is taken, anchored to the correction applied now: no jump
			anchor = null
			filter.setCalibration(calibration)
			stopGuided(GuidedCalibrationResult.SUCCEEDED)
		} else {
			stopGuided(GuidedCalibrationResult.FAILED)
		}
		return fit
	}

	/** Everything a user interface shows about this fusion, taken at once. */
	fun snapshot(): MagnetometerSnapshot = synchronized(lock) {
		val up = lastSensor?.let { it.toMat3d().tTimes(Vec3d.UP) }
		MagnetometerSnapshot(
			status = computeStatus(),
			enabled = enabled,
			coverage = calibrator.coverage(),
			binCounts = calibrator.binCounts(),
			coveredBins = calibrator.coveredBins(),
			sampleCount = calibrator.sampleCount(),
			guidedResult = guidedResult,
			guidedElapsed = if (guided && !guidedStart.isNaN() && !lastMagTime.isNaN()) lastMagTime - guidedStart else 0.0,
			guidedFit = guidedFit,
			headingCorrection = correction,
			driftRate = filter.rate,
			fieldStrength = if (filter.calibration != null && filter.lastNorm > 0) filter.lastNorm else Double.NaN,
			fieldDip = if (filter.calibration != null && filter.lastNorm > 0) filter.lastDip else Double.NaN,
			upInSensor = up?.let { Vector3(it.x.toFloat(), it.y.toFloat(), it.z.toFloat()) },
			settings = filter.settings,
		)
	}

	/**
	 * An orientation from the tracker, [time] in seconds on a monotonic clock. Returns it with the
	 * heading corrected.
	 */
	fun onRotation(sensorRotation: Quaternion, time: Double): Quaternion = synchronized(lock) {
		val last = lastSensor
		if (last != null) {
			val gap = time - lastSensorTime
			if (gap >= RESTART_SILENCE) {
				// A fusion restart shows as a silence followed by a turn about the vertical. Radio
				// gaps while turning are common: only a turn the motion before the gap cannot
				// explain counts.
				val explained = RESTART_MOTION_MARGIN * angularSpeed * min(gap, MAX_SPEED_SPAN)
				if (abs(yawBetween(last, sensorRotation)) > RESTART_TWIST + explained) suspectedRestart()
			} else {
				// Packets are timestamped when handled, and HID delivers them in bursts: never
				// divide by less than a few lost packets' worth of time
				val angle = angleBetween(last, sensorRotation)
				if (angle > GLITCH_ANGLE && angle / maxOf(gap, GLITCH_MIN_GAP) > GLITCH_SPEED) filter.gyroGlitch()
			}
		}
		lastSensor = sensorRotation
		lastSensorTime = time
		updateAngularSpeed(sensorRotation, time)
		applyCorrection(sensorRotation)
	}

	private fun suspectedRestart() {
		if (filter.initialized) {
			// The field tells whether the heading restarted; until then no new calibration samples
			filter.reconnected()
		} else {
			// Nothing can tell, and samples from before a restart are in another frame
			calibrator.clear()
		}
	}

	/** [sensorRotation] with the current heading correction, without touching the stream state. */
	fun correct(sensorRotation: Quaternion): Quaternion = synchronized(lock) { applyCorrection(sensorRotation) }

	/**
	 * A raw magnetometer sample, taken with the orientation last given to [onRotation].
	 * Returns the new status when it changed (for the tracker state), null otherwise.
	 *
	 * @param temperature IMU temperature in degrees C, null if unknown
	 */
	fun onMagnetometer(raw: Vector3, time: Double, temperature: Float? = null): HostMagStatus? = synchronized(lock) {
		hasSamples = true
		val sensor = lastSensor
		if (!enabled || sensor == null) return@synchronized statusIfChanged()
		val rotation = sensor.toMat3d()
		val sample = Vec3d.of(raw)
		// The first sample after a gap gets the weight of an ordinary one, not of the whole gap
		val gap = if (lastMagTime.isNaN()) Double.POSITIVE_INFINITY else time - lastMagTime
		val dt = if (gap > MAX_DT) NOMINAL_DT else gap.coerceAtLeast(0.0)
		lastMagTime = time
		// A change-driven stream sends no orientation while the tracker is still
		val speed = if (time - lastSensorTime > STILL_AFTER) 0.0 else angularSpeed

		// Calibration samples are kept in the corrected frame, which does not drift and stays
		// continuous across restarts of the tracker's fusion, so samples hours apart still agree
		val usable = guided || filter.state != MagHeadingFilter.State.DISTURBED
		if (usable && !filter.unsettled) calibrator.add(yawMatrix(correction) * rotation, sample, speed, time)
		updateCalibration(time)
		filter.update(rotation, sample, speed, dt, temperature?.toDouble() ?: Double.NaN)
		if (filter.initialized && anchor == null) {
			// First heading after (re)acquisition: anchor it to the correction already applied
			anchor = filter.outputHeading + correction
		}
		statusIfChanged()
	}

	private fun updateCalibration(time: Double) {
		if (guided) {
			if (guidedStart.isNaN()) guidedStart = time
			when {
				// Nothing left to collect: ends as if the user pressed Done
				calibrator.coveredBins() >= MagCalibrator.BIN_COUNT -> finishGuided()

				time - guidedStart > GUIDED_TIMEOUT -> {
					// Forgotten: nothing of it is saved, not even later by the automatic calibration
					stopGuided(GuidedCalibrationResult.TIMED_OUT)
					calibrator.clear()
				}

				time - lastGuidedFitTime >= GUIDED_FIT_INTERVAL -> {
					lastGuidedFitTime = time
					guidedFit = calibrator.tryFit()
				}
			}
			return
		}
		val current = filter.calibration
		// Without a calibration nothing removes the drift from the samples: keep only recent ones
		if (current == null) calibrator.dropOlderThan(time - UNCALIBRATED_MAX_AGE)
		val interval = if (current == null) FIT_INTERVAL_UNCALIBRATED else FIT_INTERVAL
		if (time - lastFitTime < interval) return
		lastFitTime = time
		val replacement = calibrator.proposeReplacement(current) ?: return
		if (current == null) {
			anchor = null
			filter.setCalibration(replacement)
		} else {
			filter.updateCalibration(replacement)
		}
	}

	private fun updateAngularSpeed(q: Quaternion, time: Double) {
		val ref = speedRef
		if (ref == null) {
			speedRef = q
			speedRefTime = time
			return
		}
		val dt = time - speedRefTime
		// Packets of one tracker can arrive together in one HID report: measure over a longer span
		if (dt < MIN_SPEED_SPAN) return
		if (dt > MAX_SPEED_SPAN) {
			angularSpeed = 0.0
		} else {
			val w = angleBetween(ref, q) / dt
			angularSpeed += (w - angularSpeed) * min(1.0, dt / SPEED_SMOOTHING)
		}
		speedRef = q
		speedRefTime = time
	}

	private fun applyCorrection(sensorRotation: Quaternion): Quaternion {
		val a = anchor
		if (enabled && a != null && filter.initialized) {
			val c = wrapAngle(a - filter.outputHeading)
			if (c != correction) {
				correction = c
				correctionQuat = Quaternion.rotationAroundYAxis(c.toFloat())
			}
		}
		return if (correction == 0.0) sensorRotation else correctionQuat * sensorRotation
	}

	private fun computeStatus(): HostMagStatus {
		val phase = when {
			!enabled -> HostMagPhase.OFF

			!hasSamples -> HostMagPhase.WAITING_FOR_DATA

			guided -> HostMagPhase.CALIBRATING

			else -> when (filter.state) {
				MagHeadingFilter.State.UNCALIBRATED -> HostMagPhase.UNCALIBRATED
				MagHeadingFilter.State.ACQUIRING -> HostMagPhase.ACQUIRING
				MagHeadingFilter.State.LOCKED -> HostMagPhase.LOCKED
				MagHeadingFilter.State.DISTURBED -> HostMagPhase.DISTURBED
			}
		}
		val progress = when {
			guided -> calibrator.coveredBins().toFloat() / MagCalibrator.BIN_COUNT
			filter.calibration != null -> 1f
			else -> calibrator.coverage().toFloat()
		}
		return HostMagStatus(phase, filter.calibration, progress, revision)
	}

	private fun nextStatus(): HostMagStatus {
		revision++
		return computeStatus().also { lastStatus = it }
	}

	private fun statusIfChanged(): HostMagStatus? {
		val now = computeStatus()
		val last = lastStatus
		// Progress is reported in 5 % steps, the rest on every change
		val progressStep = (now.calibrationProgress * 20).toInt() != (last.calibrationProgress * 20).toInt()
		if (now.phase == last.phase && now.calibration === last.calibration && !progressStep) return null
		return nextStatus()
	}

	companion object {
		/** Silence after which a turn about the vertical counts as a possible fusion restart, s. */
		const val RESTART_SILENCE = 0.08

		/** Turn about the vertical across such a silence that suggests a restart, rad... */
		val RESTART_TWIST = Math.toRadians(10.0)

		/** ...on top of this many times what the angular speed before the silence explains. */
		const val RESTART_MOTION_MARGIN = 1.5

		/** A jump bigger than this, faster than [GLITCH_SPEED], is an IMU glitch, not a motion. */
		val GLITCH_ANGLE = Math.toRadians(20.0)
		const val GLITCH_SPEED = 40.0

		/** Shortest time a glitch jump is measured over, s. */
		const val GLITCH_MIN_GAP = 0.03

		const val MIN_SPEED_SPAN = 0.004
		const val MAX_SPEED_SPAN = 0.5
		const val SPEED_SMOOTHING = 0.05
		const val STILL_AFTER = 0.25

		/** Longest gap between magnetometer samples taken as their interval, s... */
		const val MAX_DT = 0.3

		/** ...beyond it a sample counts as one of a 50 Hz stream. */
		const val NOMINAL_DT = 0.02

		/** Age limit of calibration samples while there is no calibration, s. */
		const val UNCALIBRATED_MAX_AGE = 600.0

		const val FIT_INTERVAL_UNCALIBRATED = 2.0
		const val FIT_INTERVAL = 20.0

		/** How often a running guided calibration refits its samples for the preview, s. */
		const val GUIDED_FIT_INTERVAL = 2.0

		/**
		 * Safety limit of a guided calibration nobody ends, s of samples (15 min). Meanwhile the
		 * automatic calibration is paused and samples are taken even in a disturbed field.
		 */
		const val GUIDED_TIMEOUT = 900.0

		/** Rotation about +Y by [angle], as [Quaternion.rotationAroundYAxis]. */
		internal fun yawMatrix(angle: Double): Mat3d {
			val c = cos(angle)
			val s = sin(angle)
			return Mat3d(doubleArrayOf(c, 0.0, s, 0.0, 1.0, 0.0, -s, 0.0, c))
		}

		/** Rotation angle between two orientations, rad. */
		fun angleBetween(a: Quaternion, b: Quaternion): Double {
			val r = a.inv() * b
			val v = sqrt((r.x * r.x + r.y * r.y + r.z * r.z).toDouble())
			return 2 * atan2(v, abs(r.w.toDouble()))
		}

		/** World-frame turn about +Y from [a] to [b], rad. */
		fun yawBetween(a: Quaternion, b: Quaternion): Double {
			val r = b * a.inv()
			val sign = if (r.w < 0) -1.0 else 1.0
			return wrapAngle(2 * atan2(sign * r.y, sign * r.w))
		}
	}
}
