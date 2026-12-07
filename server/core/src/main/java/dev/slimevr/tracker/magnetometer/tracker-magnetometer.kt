package dev.slimevr.tracker.magnetometer

import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.min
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
	/** Orientation coverage of the collected samples, 0..1. */
	val calibrationProgress: Float = 0f,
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
 *   calibration ([startGuidedCalibration]) only makes this quicker.
 * - The corrected output is continuous: when the heading is first taken, the correction starts at
 *   zero, so turning the feature on or finishing a calibration never makes a tracker jump.
 * - A restart of the tracker's own fusion (its heading restarts from zero) is detected from the
 *   stream (a silence, then a turn about the vertical) and undone from the magnetometer.
 *
 * Thread safety: all methods may be called from different threads.
 */
class TrackerMagnetometer(
	initialCalibration: MagCalibration? = null,
	private val settings: MagHeadingSettings = MagHeadingSettings(),
) {
	private val lock = Any()
	private val calibrator = MagCalibrator()
	private val filter = MagHeadingFilter(settings).also { it.setCalibration(initialCalibration) }

	private var enabled = false
	private var hasSamples = false
	private var guided = false
	private var guidedStart = Double.NaN
	private var lastFitTime = Double.NEGATIVE_INFINITY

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

	val status: HostMagStatus get() = synchronized(lock) { computeStatus() }

	/** Heading correction currently applied, radians about +Y. */
	val headingCorrection: Double get() = synchronized(lock) { correction }

	/** Learnt residual drift of the tracker's heading, rad/s. */
	val driftRate: Double get() = synchronized(lock) { filter.rate }

	fun setEnabled(value: Boolean) = synchronized(lock) {
		if (value == enabled) return@synchronized
		enabled = value
		if (!value) {
			// Keep the correction where it is: the output stays continuous. The heading is acquired
			// again (and re-anchored to this correction) when enabled again.
			guided = false
			anchor = null
			filter.reset()
		}
	}

	/** Starts a guided calibration: collect samples from scratch until every direction is covered. */
	fun startGuidedCalibration() = synchronized(lock) {
		calibrator.clear()
		guided = true
		guidedStart = Double.NaN
	}

	fun cancelGuidedCalibration() = synchronized(lock) {
		guided = false
	}

	/** Forgets the calibration and the collected samples. The current correction is kept. */
	fun clearCalibration() = synchronized(lock) {
		calibrator.clear()
		guided = false
		anchor = null
		filter.setCalibration(null)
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
				// A fusion restart shows as a silence followed by a turn about the vertical
				if (abs(yawBetween(last, sensorRotation)) > RESTART_TWIST) filter.reconnected()
			} else if (gap > 0) {
				val angle = angleBetween(last, sensorRotation)
				if (angle > GLITCH_ANGLE && angle / gap > GLITCH_SPEED) filter.gyroGlitch()
			}
		}
		lastSensor = sensorRotation
		lastSensorTime = time
		updateAngularSpeed(sensorRotation, time)
		applyCorrection(sensorRotation)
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
		val dt = if (lastMagTime.isNaN()) 0.02 else (time - lastMagTime).coerceIn(0.0, MAX_DT)
		lastMagTime = time
		// A change-driven stream sends no orientation while the tracker is still
		val speed = if (time - lastSensorTime > STILL_AFTER) 0.0 else angularSpeed

		if (guided || filter.state != MagHeadingFilter.State.DISTURBED) calibrator.add(rotation, sample, speed, time)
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
			if (calibrator.coverage() >= MagCalibrator.GUIDED_COVERAGE) {
				calibrator.fit()?.let { fit ->
					anchor = null
					filter.setCalibration(fit)
					guided = false
				}
			}
			if (time - guidedStart > GUIDED_TIMEOUT) guided = false
			return
		}
		val current = filter.calibration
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
		val progress = if (filter.calibration != null && !guided) 1f else calibrator.coverage().toFloat()
		return HostMagStatus(phase, filter.calibration, progress)
	}

	private fun statusIfChanged(): HostMagStatus? {
		val now = computeStatus()
		val last = lastStatus
		// Progress is reported in 5 % steps, the rest on every change
		val progressStep = (now.calibrationProgress * 20).toInt() != (last.calibrationProgress * 20).toInt()
		if (now.phase == last.phase && now.calibration === last.calibration && !progressStep) return null
		lastStatus = now
		return now
	}

	companion object {
		/** Silence after which a turn about the vertical counts as a possible fusion restart, s. */
		const val RESTART_SILENCE = 0.08

		/** Turn about the vertical across such a silence that suggests a restart, rad. */
		val RESTART_TWIST = Math.toRadians(10.0)

		/** A jump bigger than this, faster than [GLITCH_SPEED], is an IMU glitch, not a motion. */
		val GLITCH_ANGLE = Math.toRadians(20.0)
		const val GLITCH_SPEED = 40.0

		const val MIN_SPEED_SPAN = 0.004
		const val MAX_SPEED_SPAN = 0.5
		const val SPEED_SMOOTHING = 0.05
		const val STILL_AFTER = 0.25
		const val MAX_DT = 0.2

		const val FIT_INTERVAL_UNCALIBRATED = 2.0
		const val FIT_INTERVAL = 20.0
		const val GUIDED_TIMEOUT = 180.0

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
