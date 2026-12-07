package dev.slimevr.tracker.magnetometer

import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sqrt

/*
 * Small double-precision helpers for the magnetometer code. The shared ktmath types are Float,
 * which is not enough for the calibration fit: it sums products of raw readings in the thousands
 * over hundreds of samples.
 */

internal data class Vec3d(val x: Double, val y: Double, val z: Double) {
	operator fun plus(o: Vec3d) = Vec3d(x + o.x, y + o.y, z + o.z)
	operator fun minus(o: Vec3d) = Vec3d(x - o.x, y - o.y, z - o.z)
	operator fun times(s: Double) = Vec3d(x * s, y * s, z * s)
	operator fun div(s: Double) = Vec3d(x / s, y / s, z / s)
	operator fun unaryMinus() = Vec3d(-x, -y, -z)
	operator fun get(i: Int) = when (i) {
		0 -> x
		1 -> y
		2 -> z
		else -> throw IndexOutOfBoundsException(i)
	}
	fun dot(o: Vec3d) = x * o.x + y * o.y + z * o.z
	fun norm() = sqrt(dot(this))

	companion object {
		val ZERO = Vec3d(0.0, 0.0, 0.0)
		val UP = Vec3d(0.0, 1.0, 0.0)
		fun of(v: Vector3) = Vec3d(v.x.toDouble(), v.y.toDouble(), v.z.toDouble())
	}
}

/** 3x3 matrix, row-major. */
internal class Mat3d(val a: DoubleArray) {
	init {
		require(a.size == 9)
	}

	operator fun get(r: Int, c: Int) = a[3 * r + c]

	operator fun times(v: Vec3d) = Vec3d(
		a[0] * v.x + a[1] * v.y + a[2] * v.z,
		a[3] * v.x + a[4] * v.y + a[5] * v.z,
		a[6] * v.x + a[7] * v.y + a[8] * v.z,
	)

	operator fun times(o: Mat3d): Mat3d {
		val r = DoubleArray(9)
		for (i in 0 until 3) {
			for (j in 0 until 3) {
				r[3 * i + j] = this[i, 0] * o[0, j] + this[i, 1] * o[1, j] + this[i, 2] * o[2, j]
			}
		}
		return Mat3d(r)
	}

	operator fun times(s: Double) = Mat3d(DoubleArray(9) { a[it] * s })

	fun transposed() = Mat3d(DoubleArray(9) { a[3 * (it % 3) + it / 3] })

	/** Transposed matrix times [v], without building the transpose. */
	fun tTimes(v: Vec3d) = Vec3d(
		a[0] * v.x + a[3] * v.y + a[6] * v.z,
		a[1] * v.x + a[4] * v.y + a[7] * v.z,
		a[2] * v.x + a[5] * v.y + a[8] * v.z,
	)

	fun det() = a[0] *
		(a[4] * a[8] - a[5] * a[7]) -
		a[1] *
		(a[3] * a[8] - a[5] * a[6]) +
		a[2] *
		(a[3] * a[7] - a[4] * a[6])
}

/** Rotation matrix of a quaternion, mapping vectors of the rotated (sensor) frame to the reference frame. */
internal fun Quaternion.toMat3d(): Mat3d {
	var w = w.toDouble()
	var x = x.toDouble()
	var y = y.toDouble()
	var z = z.toDouble()
	val n = sqrt(w * w + x * x + y * y + z * z)
	if (n < 1e-12) return Mat3d(doubleArrayOf(1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0))
	w /= n
	x /= n
	y /= n
	z /= n
	return Mat3d(
		doubleArrayOf(
			1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y),
			2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x),
			2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y),
		),
	)
}

/** Wraps an angle to (-pi, pi]. */
internal fun wrapAngle(angle: Double): Double {
	var a = angle % (2 * PI)
	if (a > PI) a -= 2 * PI
	if (a <= -PI) a += 2 * PI
	return a
}

/**
 * Eigen-decomposition of a symmetric n x n matrix (row-major) by cyclic Jacobi rotations.
 * Returns the eigenvalues in ascending order and the matching unit eigenvectors.
 */
internal fun symmetricEigen(n: Int, input: DoubleArray): Pair<DoubleArray, Array<DoubleArray>> {
	require(input.size == n * n)
	val m = input.copyOf()
	// v holds the eigenvectors as columns
	val v = DoubleArray(n * n) { if (it / n == it % n) 1.0 else 0.0 }
	var scale = 0.0
	for (x in m) scale = maxOf(scale, abs(x))
	if (scale == 0.0) scale = 1.0

	for (sweep in 0 until 100) {
		var off = 0.0
		for (p in 0 until n) {
			for (q in p + 1 until n) off += m[p * n + q] * m[p * n + q]
		}
		if (sqrt(off) <= 1e-15 * scale) break
		for (p in 0 until n) {
			for (q in p + 1 until n) {
				val apq = m[p * n + q]
				if (abs(apq) <= 1e-300) continue
				val app = m[p * n + p]
				val aqq = m[q * n + q]
				val theta = (aqq - app) / (2 * apq)
				val t = (if (theta >= 0) 1.0 else -1.0) / (abs(theta) + sqrt(theta * theta + 1))
				val c = 1 / sqrt(t * t + 1)
				val s = t * c
				for (k in 0 until n) {
					val mkp = m[k * n + p]
					val mkq = m[k * n + q]
					m[k * n + p] = c * mkp - s * mkq
					m[k * n + q] = s * mkp + c * mkq
				}
				for (k in 0 until n) {
					val mpk = m[p * n + k]
					val mqk = m[q * n + k]
					m[p * n + k] = c * mpk - s * mqk
					m[q * n + k] = s * mpk + c * mqk
				}
				for (k in 0 until n) {
					val vkp = v[k * n + p]
					val vkq = v[k * n + q]
					v[k * n + p] = c * vkp - s * vkq
					v[k * n + q] = s * vkp + c * vkq
				}
			}
		}
	}

	val order = (0 until n).sortedBy { m[it * n + it] }
	val values = DoubleArray(n) { m[order[it] * n + order[it]] }
	val vectors = Array(n) { i -> DoubleArray(n) { k -> v[k * n + order[i]] } }
	return values to vectors
}
