package dev.slimevr.tracker.magnetometer

import kotlinx.serialization.Serializable

/**
 * Maps a raw magnetometer reading to the earth field expressed in the IMU frame, scaled to unit
 * length: `field = matrix * raw + offset`.
 *
 * The matrix absorbs everything linear between the two: gain, soft iron, and how the
 * magnetometer chip is mounted relative to the IMU (axis order, signs, small rotations). The
 * offset is the hard iron. Because the fit uses the IMU orientation, no per-board axis table is
 * needed: any tracker that sends raw magnetometer samples next to its orientation can be
 * calibrated.
 *
 * Stored per tracker in the devices config, in the units the tracker's samples arrive in
 * (milligauss for HID trackers).
 */
@Serializable
data class MagCalibration(
	/** 3x3, row-major. */
	val matrix: List<Double>,
	val offset: List<Double>,
	/** Inclination of the field below the horizontal at the place of the fit, in radians. */
	val dip: Double,
	/** RMS fit error, as a fraction of the field strength. */
	val residual: Double,
	/**
	 * Added to the measured heading so that a calibration replacing another one keeps the
	 * heading where the previous one had it, in radians.
	 */
	val headingOffset: Double = 0.0,
) {
	/** False for a stored calibration that is damaged (wrong sizes, NaN). */
	val isUsable: Boolean
		get() = matrix.size == 9 &&
			offset.size == 3 &&
			matrix.all { it.isFinite() } &&
			offset.all { it.isFinite() } &&
			dip.isFinite() &&
			headingOffset.isFinite()

	internal fun mat() = Mat3d(matrix.toDoubleArray())

	internal fun offsetVec() = Vec3d(offset[0], offset[1], offset[2])

	/** Calibrated field in the IMU frame (unit length when the calibration fits). */
	internal fun apply(raw: Vec3d): Vec3d = mat() * raw + offsetVec()
}
