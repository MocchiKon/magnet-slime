package dev.slimevr.tracker

import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3

/** Monotonic time in seconds, for the magnetometer fusion. */
private fun monotonicSeconds() = System.nanoTime() / 1e9

/**
 * Dispatches an IMU sample as received from the tracker (any of the three may be missing), after
 * the server-side magnetometer fusion has seen it: the rotation is dispatched with its heading
 * corrected when the fusion runs for this tracker, unchanged otherwise.
 *
 * Inputs that receive orientation and magnetometer data from a tracker should use this rather
 * than dispatching [TrackerActions.SetRotation] themselves.
 */
fun Tracker.dispatchImuSample(rotation: Quaternion? = null, acceleration: Vector3? = null, magnetometer: Vector3? = null) {
	val time = monotonicSeconds()
	if (rotation != null) this.magnetometer.onRotation(rotation, time)
	val hostStatus = magnetometer?.let { this.magnetometer.onMagnetometer(it, time, context.state.value.imuTemp) }
	val corrected = rotation?.let { this.magnetometer.correct(it) }
	val setRotation = TrackerActions.SetRotation(rotation = corrected, acceleration = acceleration, magnetometer = magnetometer)
	if (hostStatus == null) {
		context.dispatch(setRotation)
	} else {
		context.dispatchAll(listOf(setRotation, TrackerActions.SetHostMagStatus(hostStatus)))
	}
}
