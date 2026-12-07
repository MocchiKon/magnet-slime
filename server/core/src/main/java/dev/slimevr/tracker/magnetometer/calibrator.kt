package dev.slimevr.tracker.magnetometer

import kotlin.math.abs
import kotlin.math.asin
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Collects magnetometer samples with the IMU orientation they were taken at, and fits a
 * [MagCalibration] to them.
 *
 * The fit is "orientation aided": for every sample k with sensor-to-world rotation R_k, the
 * calibrated reading must equal the (unknown, constant) earth field e seen from the sensor:
 *
 *     K * m_k + c = R_k^T * e
 *
 * This is linear in the 15 unknowns (K: 9, c: 3, e: 3), so the least-squares solution is the
 * eigenvector of the smallest eigenvalue of the normal matrix, scaled so that |e| = 1. Unlike a
 * plain ellipsoid fit, it also finds how the magnetometer axes map onto the IMU axes, and the
 * field's inclination comes out of the fit.
 *
 * Samples are binned by the direction of "up" in the sensor frame (26 directions: the faces,
 * edges and corners of a cube) so that a tracker resting in one orientation for hours cannot
 * crowd out the others. Each bin keeps its most recent samples.
 */
internal class MagCalibrator {
	private class Sample(val rotation: Mat3d, val raw: Vec3d, val time: Double)

	private val bins = Array(BIN_COUNT) { ArrayDeque<Sample>() }
	private val lastAdded = DoubleArray(BIN_COUNT) { Double.NEGATIVE_INFINITY }

	fun add(rotation: Mat3d, raw: Vec3d, angularSpeed: Double, time: Double) {
		// Orientation and magnetometer are not sampled at exactly the same instant
		if (angularSpeed > MAX_ANGULAR_SPEED) return
		val bin = binOf(rotation.tTimes(Vec3d.UP))
		if (time - lastAdded[bin] < MIN_SPACING) return
		lastAdded[bin] = time
		val samples = bins[bin]
		samples.addLast(Sample(rotation, raw, time))
		while (samples.size > PER_BIN) samples.removeFirst()
	}

	/** Forgets samples taken before [time]. */
	fun dropOlderThan(time: Double) {
		for (samples in bins) {
			while (samples.isNotEmpty() && samples.first().time < time) samples.removeFirst()
		}
	}

	fun clear() {
		bins.forEach { it.clear() }
		lastAdded.fill(Double.NEGATIVE_INFINITY)
	}

	fun sampleCount() = bins.sumOf { it.size }

	/** Samples per orientation bin, in the order of [binDirections]. */
	fun binCounts() = IntArray(BIN_COUNT) { bins[it].size }

	/** How much of the orientation range is covered, 0..1. Not every orientation is easy to reach. */
	fun coverage(): Double = min(1.0, bins.count { it.size >= MIN_PER_BIN } / BINS_FOR_FULL_COVERAGE)

	private fun samples() = bins.flatMap { it }

	/** Fits a calibration to the collected samples, or null if they do not allow a sane one. */
	fun fit(): MagCalibration? {
		if (coverage() < MIN_COVERAGE_TO_FIT) return null
		return fitSamples(samples().map { it.rotation to it.raw })
	}

	/**
	 * A new calibration to use instead of [current]: any sane fit when there is none, otherwise
	 * only one that clearly explains the samples better, with the heading offset that keeps the
	 * heading continuous.
	 *
	 * The fits are compared on the field strength and inclination, which do not depend on the
	 * IMU heading. The IMU heading drifts while the samples are collected (they can be hours
	 * apart), so the fit residual itself, measured in that drifting frame, would favour fits that
	 * bend to absorb the drift.
	 */
	fun proposeReplacement(current: MagCalibration?): MagCalibration? {
		val candidate = fit() ?: return null
		if (current == null) return candidate
		if (candidate.residual >= MAX_REPLACING_RESIDUAL) return null
		val currentError = yawFreeError(current) ?: return null
		val candidateError = yawFreeError(candidate) ?: return null
		if (candidateError >= REPLACING_RATIO * currentError) return null
		val offset = headingOffsetBetween(current, candidate) ?: return null
		return candidate.copy(headingOffset = offset)
	}

	/** RMS over the samples of the field strength error and the inclination error. */
	fun yawFreeError(cal: MagCalibration): Double? {
		val all = samples()
		if (all.size < MIN_SAMPLES) return null
		var sum = 0.0
		for (s in all) {
			val v = cal.apply(s.raw)
			val n = v.norm()
			if (n < 1e-9) return null
			val upInSensor = s.rotation.tTimes(Vec3d.UP)
			val dip = asin((-upInSensor.dot(v) / n).coerceIn(-1.0, 1.0))
			sum += (n - 1) * (n - 1) + (dip - cal.dip) * (dip - cal.dip)
		}
		return sqrt(sum / all.size)
	}

	/** The heading offset for [to] that makes it read, on average over the samples, what [from] reads. */
	fun headingOffsetBetween(from: MagCalibration, to: MagCalibration): Double? {
		val all = samples()
		if (all.size < MIN_SAMPLES) return null
		var sn = 0.0
		var cs = 0.0
		for (s in all) {
			val d = headingOf(s.rotation * from.apply(s.raw)) + from.headingOffset - headingOf(s.rotation * to.apply(s.raw))
			sn += sin(d)
			cs += cos(d)
		}
		return atan2(sn, cs)
	}

	companion object {
		const val BIN_COUNT = 26
		const val PER_BIN = 20
		const val MIN_PER_BIN = 3
		const val BINS_FOR_FULL_COVERAGE = 18.0
		const val MIN_SPACING = 0.05
		const val MAX_ANGULAR_SPEED = 3.0
		const val MIN_SAMPLES = 30
		const val MIN_COVERAGE_TO_FIT = 0.45

		/** Coverage at which a guided calibration (the user turning the tracker in hand) is finished. */
		const val GUIDED_COVERAGE = 0.85

		/** A replacement must fit at least this well (good fits are around 0.05)... */
		const val MAX_REPLACING_RESIDUAL = 0.065

		/** ...and cut the yaw-free error of the current calibration by this factor. */
		const val REPLACING_RATIO = 0.7

		// Sanity limits of a fit
		const val MAX_RESIDUAL = 0.15
		const val MAX_ANISOTROPY = 2.5

		/** Near the magnetic poles the horizontal field is too weak to give a heading. */
		val MAX_DIP = Math.toRadians(85.0)

		/** Raw readings are in the hundreds to thousands, the other unknowns around 1. */
		private const val RAW_SCALE = 1e-3

		/**
		 * The direction of "up" in the sensor frame that each bin collects, unit vectors: the
		 * faces, edges and corners of a cube, x then y then z running from -1 to 1.
		 */
		val binDirections: List<Vec3d> get() = directions.asList()

		private val directions: Array<Vec3d> = buildList {
			for (x in -1..1) {
				for (y in -1..1) {
					for (z in -1..1) {
						if (x != 0 || y != 0 || z != 0) {
							val v = Vec3d(x.toDouble(), y.toDouble(), z.toDouble())
							add(v / v.norm())
						}
					}
				}
			}
		}.toTypedArray()

		fun binOf(upInSensor: Vec3d): Int = directions.indices.maxBy { directions[it].dot(upInSensor) }

		/** Fits a calibration to (sensor-to-world rotation, raw reading) pairs. */
		fun fitSamples(samples: List<Pair<Mat3d, Vec3d>>): MagCalibration? {
			if (samples.size < MIN_SAMPLES) return null

			// Unknowns: x = [K row-major (9), c (3), e (3)]. Each sample gives three rows:
			// sum_j K_ij m_j + c_i - sum_j R_ji e_j = 0
			val n = 15
			val normal = DoubleArray(n * n)
			val row = DoubleArray(n)
			for ((r, m) in samples) {
				for (i in 0 until 3) {
					row.fill(0.0)
					for (j in 0 until 3) row[3 * i + j] = m[j] * RAW_SCALE
					row[9 + i] = 1.0
					for (j in 0 until 3) row[12 + j] = -r[j, i]
					for (a in 0 until n) {
						val ra = row[a]
						if (ra == 0.0) continue
						for (b in 0 until n) normal[a * n + b] += ra * row[b]
					}
				}
			}
			val (values, vectors) = symmetricEigen(n, normal)
			// A well-posed problem has exactly one (near) zero eigenvalue
			if (values[1] <= 0 || values[0] / values[1] > 0.25) return null

			val x = vectors[0]
			var k = Mat3d(DoubleArray(9) { x[it] * RAW_SCALE })
			var c = Vec3d(x[9], x[10], x[11])
			var e = Vec3d(x[12], x[13], x[14])
			val en = e.norm()
			if (en < 1e-9) return null
			k = k * (1 / en)
			c /= en
			e /= en
			// The eigenvector's sign is arbitrary. Both chips are right-handed, so K keeps handedness.
			if (k.det() < 0) {
				k = k * -1.0
				c = -c
				e = -e
			}
			val dip = asin((-e.y).coerceIn(-1.0, 1.0))

			var sq = 0.0
			for ((r, m) in samples) {
				val d = k * m + c - r.tTimes(e)
				sq += d.dot(d)
			}
			val residual = sqrt(sq / samples.size)

			// Soft iron stretches the field by at most this much along one axis
			val (kk, _) = symmetricEigen(3, (k.transposed() * k).a)
			val anisotropy = sqrt(kk[2] / max(kk[0], 1e-30))
			if (residual > MAX_RESIDUAL || anisotropy > MAX_ANISOTROPY || abs(dip) > MAX_DIP) return null

			return MagCalibration(
				matrix = k.a.toList(),
				offset = listOf(c.x, c.y, c.z),
				dip = dip,
				residual = residual,
			)
		}
	}
}

/** Heading of the horizontal part of a world vector, growing with rotations about +Y. */
internal fun headingOf(v: Vec3d) = atan2(v.x, v.z)
