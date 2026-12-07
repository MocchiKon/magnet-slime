package dev.slimevr.tracker.magnetometer

import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.random.Random

/**
 * A simulated tracker for the magnetometer tests: a true orientation that moves, the orientation
 * the tracker reports (the true one with a drifting heading, like a 6-axis fusion), and raw
 * magnetometer readings from a chip mounted with its own axes, gain errors, soft and hard iron.
 */
internal class SimulatedTracker(
	seed: Int = 1,
	/** Field strength, mG. */
	val fieldStrength: Double = 480.0,
	/** Inclination of the field, degrees (positive: points down, northern hemisphere). */
	dipDegrees: Double = 66.0,
	/** Heading drift of the reported orientation, degrees per minute. */
	val driftDegPerMin: Double = 2.0,
	/** Noise of a raw reading, mG. */
	val noise: Double = 3.0,
	/** Typical angular speed of the motion, rad/s. */
	val motionSpeed: Double = 1.0,
	/** Keep the tracker roughly upright (worn on a leg) instead of turning it every way. */
	val upright: Boolean = false,
) {
	private val random = Random(seed)

	/** Earth field in the true world frame (Y up), mG. */
	val earthField: Vec3d = run {
		val d = Math.toRadians(dipDegrees)
		Vec3d(0.3 * cos(d), -sin(d), cos(d) * sqrt(1 - 0.09)) * fieldStrength
	}

	/** Chip axes, gain and soft iron: raw = s * fieldInImuFrame + hardIron. */
	private val s = Mat3d(
		doubleArrayOf(
			// Axis swap and sign flip as a mag chip mounted differently from the IMU, 10 % gain errors
			0.0, 1.05, 0.03,
			-0.95, 0.02, 0.0,
			0.01, 0.0, 1.1,
		),
	)

	/** Hard iron, mG (of the size seen on real trackers). */
	val hardIron = Vec3d(107.0, -806.0, -1811.0)

	var truth: Quaternion = Quaternion.IDENTITY
		private set
	var time = 0.0
		private set

	/** Extra heading of the reported frame on top of the drift (a fusion restart), rad. */
	var headingOffset = 0.0

	/** Disturbance fixed in the room (a speaker the tracker passes), added in the true world frame, mG. */
	var disturbance: Vec3d = Vec3d.ZERO

	/** Disturbance that moves with the tracker (a phone next to it), added in the IMU frame, mG. */
	var sensorDisturbance: Vec3d = Vec3d.ZERO

	/** Heading drift accumulated by the reported orientation, rad. */
	private var drift = 0.0

	private var omega = Vec3d.ZERO

	/** Reported orientation: the truth seen from a world frame that turned about +Y. */
	val reported: Quaternion
		get() = Quaternion.rotationAroundYAxis(reportedHeadingError().toFloat()) * truth

	fun reportedHeadingError() = drift + headingOffset

	/**
	 * Advances by [dt]. [moving]: the true orientation moves. [drifting]: the tracker's fusion runs
	 * and its heading drifts (not while it sleeps).
	 */
	fun step(dt: Double, moving: Boolean = true, drifting: Boolean = true) {
		time += dt
		if (drifting) drift += Math.toRadians(driftDegPerMin) * dt / 60.0
		if (!moving) return
		// Ornstein-Uhlenbeck angular velocity in the body frame
		val k = dt / 0.5
		omega = omega * (1 - k) + Vec3d(gauss(), gauss(), gauss()) * (motionSpeed * sqrt(2 * k))
		var w = omega
		if (upright) w = Vec3d(w.x * 0.3, w.y, w.z * 0.3)
		val rv = Vector3((w.x * dt).toFloat(), (w.y * dt).toFloat(), (w.z * dt).toFloat())
		truth = (truth * Quaternion.fromRotationVector(rv)).unit()
		if (upright) {
			// Pull back towards upright
			val up = truth.sandwich(Vector3(0f, 1f, 0f))
			val fix = Quaternion.fromTo(up, Vector3(0f, 1f, 0f)).pow((dt / 2.0).toFloat())
			truth = (fix * truth).unit()
		}
	}

	fun rawMagnetometer(): Vector3 {
		val r = truth.toMat3d()
		val inImu = r.tTimes(earthField + disturbance) + sensorDisturbance
		val raw = s * inImu + hardIron + Vec3d(gauss(), gauss(), gauss()) * noise
		return Vector3(raw.x.toFloat(), raw.y.toFloat(), raw.z.toFloat())
	}

	/** Yaw of [corrected] relative to the truth, rad (constant when the heading does not drift). */
	fun headingErrorOf(corrected: Quaternion) = TrackerMagnetometer.yawBetween(truth, corrected)

	private fun gauss(): Double {
		// Box-Muller
		val u1 = random.nextDouble().coerceAtLeast(1e-12)
		val u2 = random.nextDouble()
		return sqrt(-2 * kotlin.math.ln(u1)) * cos(2 * Math.PI * u2)
	}
}

/**
 * Drives a [TrackerMagnetometer] with a [SimulatedTracker]: orientation at [rotationRate] Hz,
 * a magnetometer sample every [magEvery] orientations, like the nRF firmware.
 */
internal class SimulationRunner(
	val tracker: SimulatedTracker,
	val fusion: TrackerMagnetometer,
	val rotationRate: Double = 100.0,
	val magEvery: Int = 2,
) {
	var corrected: Quaternion = Quaternion.IDENTITY
		private set
	private var count = 0

	/** Runs for [seconds]; [each] is called after every orientation. */
	fun run(seconds: Double, each: (SimulationRunner) -> Unit = {}) {
		val dt = 1.0 / rotationRate
		val steps = (seconds * rotationRate).toInt()
		repeat(steps) {
			tracker.step(dt)
			val q = tracker.reported
			fusion.onRotation(q, tracker.time)
			if (count++ % magEvery == 0) fusion.onMagnetometer(tracker.rawMagnetometer(), tracker.time, 30f)
			corrected = fusion.correct(q)
			each(this)
		}
	}

	/** Advances the simulated time without sending anything: a radio gap, or sleep ([asleep]). */
	fun silence(seconds: Double, asleep: Boolean = false) {
		val dt = 1.0 / rotationRate
		repeat((seconds * rotationRate).toInt()) { tracker.step(dt, moving = !asleep, drifting = !asleep) }
	}

	val headingError get() = tracker.headingErrorOf(corrected)
}
