package dev.slimevr.tracker.magnetometer

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.asin
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

private fun deg(d: Double) = d * PI / 180.0

/** Tuning of [MagHeadingFilter]. Angles in radians, times in seconds. */
data class MagHeadingSettings(
	/** 0 = tolerant of field disturbances, 1 = rejects small ones. */
	val sensitivity: Double = 0.5,
	/** Clean field needed after a disturbance before the magnetometer is trusted again. */
	val clearTime: Double = 1.0,
	/** Above this angular speed (rad/s) samples are skipped: orientation and field are not simultaneous. */
	val maxAngularSpeed: Double = 6.0,
	/** Extra heading tolerance per rad/s of rotation, for the same reason. */
	val headingTolerancePerSpeed: Double = deg(3.0),

	// Kalman model. Indoors the field direction varies by degrees to tens of degrees across a room
	// while the gyro drifts by about a degree per minute, so the magnetometer heading is treated as
	// a noisy measurement whose errors decorrelate slowly: magSigma per magCorrelationTime of samples.
	val magSigma: Double = deg(8.0),
	val magCorrelationTime: Double = 2.0,
	/** Random walk of the heading (rad/sqrt(s)). */
	val headingWalk: Double = deg(0.5) / sqrt(60.0),
	/** Initial uncertainty of the drift rate (rad/s). */
	val rateInitialSigma: Double = deg(2.0) / 60.0,
	/** Random walk of the drift rate: it changes while the IMU warms up (rad/s/sqrt(s)). */
	val rateWalk: Double = deg(1.0) / 60.0 / sqrt(60.0),
	/** Initial uncertainty of the drift rate's temperature slope (rad/s per degree C). */
	val temperatureSlopeInitialSigma: Double = deg(0.2) / 60.0,
	/** Bound of the learnt drift rate: firmware removes most of the gyro bias. */
	val maxRate: Double = deg(5.0) / 60.0,

	// Field anomaly scales: the measurement is weighted down smoothly with these, and rejected
	// outright at the sensitivity-derived tolerances.
	val normSoft: Double = 0.04,
	val dipSoft: Double = deg(2.5),

	// A still tracker keeps seeing the same local disturbance, so repeated samples carry no new
	// information: the measurement variance grows by one per stillGrowth seconds at rest.
	val stillSpeed: Double = 0.35,
	val stillGrowth: Double = 5.0,
	val stillMaxFactor: Double = 100.0,

	// Local reference: the expected strength and inclination follow the field where the player is
	// (another room, a building's steel) over referenceTime, only while the heading agrees with the
	// gyro, and within these bounds around the calibration's values.
	val adaptiveReference: Boolean = true,
	val referenceTime: Double = 20.0,
	val referenceMaxNorm: Double = 0.4,
	val referenceMaxDip: Double = deg(25.0),

	// Relock while rejected: a disturbance bends the field by an amount that changes with the
	// tracker's orientation, while a drifted gyro heading is off by the same angle in every
	// orientation. A heading offset that stays put (consistentTolerance) for consistentTime while
	// the tracker turns by consistentRotation is therefore the truth.
	val consistentRelock: Boolean = true,
	val consistentTolerance: Double = deg(5.0),
	val consistentTime: Double = 4.0,
	val consistentRotation: Double = deg(90.0),

	// Fast realignment in a clean field: an offset above fastMinimum that stays within fastTolerance
	// for fastTime while the tracker turns by fastRotation is drift, taken at once instead of the
	// slow Kalman pull. Smaller offsets are normal place-to-place variation of indoor fields.
	val fastRealign: Boolean = true,
	val fastMinimum: Double = deg(15.0),
	val fastTolerance: Double = deg(4.0),
	val fastTime: Double = 1.5,
	val fastRotation: Double = deg(30.0),
	val fastFieldTolerance: Double = 1.5,

	/** Heading jumps reach the output with this time constant. */
	val glideTime: Double = 0.3,

	// After the tracker's own fusion may have restarted (see reconnected()): verifyTime of clean
	// field decides, an offset above restartTolerance is a restart. Without a clean field within
	// verifyMaxWait, the heading is kept.
	val verifyTime: Double = 0.5,
	val restartTolerance: Double = deg(25.0),
	val verifyMaxWait: Double = 3.0,
)

/** Time-weighted circular mean of angles. */
private class AngleMean {
	var sin = 0.0
	var cos = 0.0
	var time = 0.0

	fun add(angle: Double, weight: Double) {
		sin += sin(angle) * weight
		cos += cos(angle) * weight
		time += weight
	}

	fun mean() = atan2(sin, cos)

	fun clear() {
		sin = 0.0
		cos = 0.0
		time = 0.0
	}
}

/**
 * A window in which the heading offset (magnetometer heading minus filter heading) has to stay
 * steady while the tracker turns.
 */
private class SteadyOffsetWindow {
	val offset = AngleMean()
	var rotation = 0.0
	var norm = 0.0
	var dip = 0.0

	/** Adds a sample, restarting the window when the offset leaves its running mean by more than [tolerance]. */
	fun add(innovation: Double, angularSpeed: Double, norm: Double, dip: Double, dt: Double, tolerance: Double) {
		if (offset.time > 0.5 && abs(wrapAngle(innovation - offset.mean())) > tolerance) clear()
		offset.add(innovation, dt)
		rotation += angularSpeed * dt
		this.norm += norm * dt
		this.dip += dip * dt
	}

	fun reached(time: Double, rotation: Double) = offset.time >= time && this.rotation >= rotation

	fun clear() {
		offset.clear()
		rotation = 0.0
		norm = 0.0
		dip = 0.0
	}
}

/**
 * Estimates the heading of the earth field in the tracker's drifting world frame, from the IMU
 * orientation and calibrated magnetometer samples.
 *
 * State: the heading h, its drift rate (the residual gyro bias about the vertical) and the drift
 * rate's slope against IMU temperature, in a Kalman filter. The drift rate is learnt while the field
 * is clean, so when the magnetometer has to be ignored the heading keeps drifting much less than
 * the raw IMU heading would.
 *
 * Disturbances ("anti-mag"): samples whose field strength or inclination differ from the expected
 * ones, or whose heading the gyro cannot explain, are rejected; nearby ones are weighted down.
 *
 * Not thread safe: [TrackerMagnetometer] serializes every call.
 */
internal class MagHeadingFilter(settings: MagHeadingSettings = MagHeadingSettings()) {
	enum class State { UNCALIBRATED, ACQUIRING, LOCKED, DISTURBED }

	/** Tuning. May be replaced between samples (a setting changed): the filter state is kept. */
	var settings = settings

	private val s get() = settings

	var calibration: MagCalibration? = null
		private set
	var state = State.UNCALIBRATED
		private set
	var initialized = false
		private set

	private var heading = 0.0
	var rate = 0.0
		private set
	var temperatureSlope = 0.0
		private set

	// Covariance of (heading, rate, temperatureSlope)
	private val p = Array(3) { DoubleArray(3) }
	private var temperatureRef = Double.NaN

	private var stillTime = 0.0
	private var cleanTime = 0.0
	private var rejectRatio = 0.0

	// Heading output offset still to absorb after a jump: output = heading + glide
	private var glide = 0.0

	private var refNorm = 1.0
	private var refDip = 0.0

	private val acquisition = AngleMean()

	private var relocking = false
	private val relock = AngleMean()

	private var verifying = false
	private val verify = AngleMean()
	private var verifyWait = 0.0

	private val consistent = SteadyOffsetWindow()
	private val fast = SteadyOffsetWindow()

	// Last measurement, for diagnostics
	var lastNorm = 0.0
		private set
	var lastDip = 0.0
		private set
	var lastHeading = 0.0
		private set

	/** Heading of the field in the tracker's world frame, as output (glides after jumps). */
	val outputHeading get() = wrapAngle(heading + glide)

	/** The heading is known and not waiting for a restart check. */
	val hasHeading get() = initialized && !verifying

	/** Checking a possible restart or relocking after a glitch: the heading may be off right now. */
	val unsettled get() = verifying || relocking

	val headingSigma get() = sqrt(p[0][0])

	/** Uses a new calibration from scratch: the heading is acquired again. */
	fun setCalibration(cal: MagCalibration?) {
		calibration = cal?.takeIf { it.isUsable }
		reset()
	}

	/**
	 * Uses a calibration that replaces the current one. Its heading offset keeps the heading
	 * continuous, so the filter state stays.
	 */
	fun updateCalibration(cal: MagCalibration) {
		if (!cal.isUsable) return
		if (initialized && calibration != null) {
			calibration = cal
		} else {
			setCalibration(cal)
		}
	}

	fun reset() {
		state = if (calibration != null) State.ACQUIRING else State.UNCALIBRATED
		initialized = false
		heading = 0.0
		rate = 0.0
		temperatureSlope = 0.0
		p.forEach { it.fill(0.0) }
		temperatureRef = Double.NaN
		stillTime = 0.0
		cleanTime = 0.0
		rejectRatio = 0.0
		glide = 0.0
		refNorm = 1.0
		refDip = calibration?.dip ?: 0.0
		acquisition.clear()
		relocking = false
		relock.clear()
		verifying = false
		verify.clear()
		verifyWait = 0.0
		consistent.clear()
		fast.clear()
	}

	/**
	 * The IMU orientation jumped (a glitch): the gyro is wrong this time, so take the heading from
	 * the next clean samples instead of rejecting them.
	 */
	fun gyroGlitch() {
		if (!initialized) return
		relocking = true
		relock.clear()
	}

	/**
	 * The tracker may have restarted its own fusion (silence, then a jump about the vertical). If
	 * it did, its heading restarted anywhere: the next clean samples tell. If it did not (a radio
	 * gap, a wake from sleep), the heading and the learnt drift are kept.
	 */
	fun reconnected() {
		if (!initialized) return
		verifying = true
		verify.clear()
		verifyWait = 0.0
	}

	/**
	 * One magnetometer sample.
	 *
	 * @param sensorToWorld IMU orientation at the sample (world Y up)
	 * @param raw raw reading in the calibration's units
	 * @param angularSpeed rad/s
	 * @param dt time since the previous sample, s
	 * @param temperature IMU temperature in degrees C, NaN if unknown
	 */
	fun update(sensorToWorld: Mat3d, raw: Vec3d, angularSpeed: Double, dt: Double, temperature: Double = Double.NaN) {
		val cal = calibration
		if (cal == null) {
			state = State.UNCALIBRATED
			return
		}
		glide *= exp(-dt / max(1e-3, s.glideTime))

		val v = sensorToWorld * cal.apply(raw)
		val norm = v.norm()
		if (norm < 1e-6) return
		val dip = asin((-v.y / norm).coerceIn(-1.0, 1.0))
		val measured = wrapAngle(headingOf(v) + cal.headingOffset)
		lastNorm = norm
		lastDip = dip
		lastHeading = measured

		val sensitivity = s.sensitivity.coerceIn(0.0, 1.0)
		val normTolerance = lerp(0.35, 0.08, sensitivity)
		val dipTolerance = deg(lerp(16.0, 4.0, sensitivity))
		var headingTolerance = deg(lerp(25.0, 6.0, sensitivity))
		if (!s.adaptiveReference) {
			refNorm = 1.0
			refDip = cal.dip
		}
		val normError = abs(norm / refNorm - 1)
		val dipError = abs(dip - refDip)
		val fieldOk = normError < normTolerance && dipError < dipTolerance

		if (!initialized) {
			acquire(measured, fieldOk, angularSpeed, dt)
			return
		}

		predict(dt, temperature)
		stillTime = if (angularSpeed < s.stillSpeed) stillTime + dt else 0.0
		var innovation = wrapAngle(measured - heading)

		if (verifying) {
			verifyWait += dt
			if (fieldOk && angularSpeed <= s.maxAngularSpeed) verify.add(innovation, dt)
			if (verify.time >= s.verifyTime) {
				val offset = verify.mean()
				// Glided: if this was not a restart but a strongly bent field, the error at least
				// does not arrive as a snap
				if (abs(offset) > s.restartTolerance) jump(offset, s.magSigma)
				verifying = false
			} else if (verifyWait > s.verifyMaxWait) {
				verifying = false
			}
			return
		}

		if (angularSpeed > s.maxAngularSpeed) return

		if (relocking) {
			if (!fieldOk) {
				relock.clear()
				state = State.DISTURBED
				return
			}
			relock.add(innovation, dt)
			if (relock.time >= 0.3) {
				// The orientation itself jumped: no glide, it would only stretch the error out
				jump(relock.mean(), s.magSigma, smooth = false)
				relocking = false
			}
			return
		}

		val clean = normError < s.fastFieldTolerance * s.normSoft && dipError < s.fastFieldTolerance * s.dipSoft
		if (s.fastRealign && fieldOk && clean) {
			fast.add(innovation, angularSpeed, norm, dip, dt, s.fastTolerance)
			if (fast.reached(s.fastTime, s.fastRotation)) {
				val offset = fast.offset.mean()
				if (abs(offset) >= s.fastMinimum) {
					jump(offset, s.fastTolerance)
					innovation = wrapAngle(measured - heading)
				}
				fast.clear()
			}
		} else {
			fast.clear()
		}

		headingTolerance += s.headingTolerancePerSpeed * angularSpeed
		val headingOk = abs(innovation) < headingTolerance + 3 * sqrt(p[0][0])

		// The local reference follows the field while the heading agrees with the gyro. Strictly
		// within the tolerance: the growing prediction uncertainty must not let a long
		// disturbance teach itself.
		if (s.adaptiveReference && abs(innovation) < headingTolerance) {
			val a = min(1.0, dt / s.referenceTime)
			refNorm = (refNorm + (norm - refNorm) * a).coerceIn(1 - s.referenceMaxNorm, 1 + s.referenceMaxNorm)
			refDip = (refDip + (dip - refDip) * a).coerceIn(cal.dip - s.referenceMaxDip, cal.dip + s.referenceMaxDip)
		}
		rejectRatio += ((if (headingOk && fieldOk) 0.0 else 1.0) - rejectRatio) * min(1.0, dt / 0.5)

		if (!fieldOk || !headingOk) {
			// Something distorts the field: trust the gyro and the learnt drift
			state = State.DISTURBED
			cleanTime = 0.0
			if (s.consistentRelock) {
				consistent.add(innovation, angularSpeed, norm, dip, dt, s.consistentTolerance)
				if (consistent.reached(s.consistentTime, s.consistentRotation)) {
					// The gyro heading drifted, or the field here differs uniformly from the one
					// at the calibration: take this heading and this field
					jump(consistent.offset.mean(), s.magSigma)
					if (s.adaptiveReference) {
						val t = consistent.offset.time
						refNorm = (consistent.norm / t).coerceIn(1 - s.referenceMaxNorm, 1 + s.referenceMaxNorm)
						refDip = (consistent.dip / t).coerceIn(cal.dip - s.referenceMaxDip, cal.dip + s.referenceMaxDip)
					}
					consistent.clear()
				}
			}
			return
		}
		consistent.clear()
		if (state == State.DISTURBED) {
			cleanTime += dt
			if (cleanTime < s.clearTime || rejectRatio > 0.3) return
		}
		state = State.LOCKED

		// Measurement variance: magSigma per magCorrelationTime of samples, inflated by field
		// anomalies and by time spent still
		var r = s.magSigma * s.magSigma * s.magCorrelationTime / max(dt, 1e-3)
		val a = normError / s.normSoft
		val b = dipError / s.dipSoft
		r *= 1 + a * a + b * b
		r *= min(s.stillMaxFactor, 1 + stillTime / s.stillGrowth)
		correct(innovation, r)
	}

	private fun acquire(measured: Double, fieldOk: Boolean, angularSpeed: Double, dt: Double) {
		state = State.ACQUIRING
		if (angularSpeed > s.maxAngularSpeed || !fieldOk) {
			acquisition.clear()
			return
		}
		acquisition.add(measured, max(dt, 1e-3))
		if (acquisition.time >= 0.4) {
			heading = acquisition.mean()
			initialized = true
			state = State.LOCKED
			p.forEach { it.fill(0.0) }
			p[0][0] = s.magSigma * s.magSigma
			p[1][1] = s.rateInitialSigma * s.rateInitialSigma
			p[2][2] = s.temperatureSlopeInitialSigma * s.temperatureSlopeInitialSigma
		}
	}

	/** Heading drifts at rate + temperatureSlope * (T - Tref). */
	private fun predict(dt: Double, temperature: Double) {
		var u = 0.0
		if (temperature.isFinite()) {
			if (!temperatureRef.isFinite()) temperatureRef = temperature
			u = temperature - temperatureRef
		}
		heading = wrapAngle(heading + (rate + temperatureSlope * u) * dt)
		// P = F P F^T + Q with F = [[1, dt, dt u], [0, 1, 0], [0, 0, 1]]
		val f = doubleArrayOf(1.0, dt, dt * u)
		val row = DoubleArray(3) { j -> f[0] * p[0][j] + f[1] * p[1][j] + f[2] * p[2][j] }
		p[0][0] = row[0] * f[0] + row[1] * f[1] + row[2] * f[2] + s.headingWalk * s.headingWalk * dt
		p[0][1] = row[1]
		p[1][0] = row[1]
		p[0][2] = row[2]
		p[2][0] = row[2]
		p[1][1] += s.rateWalk * s.rateWalk * dt
	}

	/** Kalman update with H = [1, 0, 0]. */
	private fun correct(innovation: Double, variance: Double) {
		val sInv = 1 / (p[0][0] + variance)
		val g = DoubleArray(3) { p[it][0] * sInv }
		heading = wrapAngle(heading + g[0] * innovation)
		rate += g[1] * innovation
		temperatureSlope += g[2] * innovation
		val p0 = p[0].copyOf()
		for (i in 0 until 3) {
			for (j in 0 until 3) p[i][j] -= g[i] * p0[j]
		}
		rate = rate.coerceIn(-s.maxRate, s.maxRate)
	}

	private fun jump(delta: Double, sigma: Double, smooth: Boolean = true) {
		heading = wrapAngle(heading + delta)
		glide = if (smooth) wrapAngle(glide - delta) else 0.0
		p[0][0] = sigma * sigma
		p[0][1] = 0.0
		p[1][0] = 0.0
		p[0][2] = 0.0
		p[2][0] = 0.0
		rejectRatio = 0.0
		cleanTime = 0.0
		consistent.clear()
		fast.clear()
		state = State.LOCKED
	}

	private fun lerp(a: Double, b: Double, t: Double) = a + (b - a) * t
}
