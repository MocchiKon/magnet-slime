package dev.slimevr.tracker

import dev.slimevr.logging.AppLogger

/*
 * User commands for the server-side magnetometer fusion of a tracker. Each publishes the new
 * status into the tracker state right away, so the user interface and the devices config follow
 * without waiting for the next magnetometer sample (the tracker may be still or offline).
 */

/** Why a magnetometer command was refused. */
enum class MagCommandError {
	/** The tracker does not stream raw magnetometer samples: the server does not fuse them. */
	NOT_SERVER_FUSED,

	/** The fusion is off for this tracker (global setting or the tracker's own toggle). */
	NOT_RUNNING,

	/** No guided calibration is running. */
	NOT_CALIBRATING,
}

private fun Tracker.publishMagStatus() {
	context.dispatch(TrackerActions.SetHostMagStatus(magnetometer.publishStatus()))
}

private fun Tracker.magLabel() = context.state.value.let { "${it.customName ?: it.name} (${it.hardwareId})" }

/** Starts a guided calibration of the tracker's magnetometer; null when started. */
suspend fun Tracker.startMagCalibration(): MagCommandError? {
	val state = context.state.value
	if (!state.hostMagCapable) return MagCommandError.NOT_SERVER_FUSED
	if (!state.hostMagEnabled || !magnetometer.startGuidedCalibration()) return MagCommandError.NOT_RUNNING
	publishMagStatus()
	AppLogger.tracker.info("Magnetometer of ${magLabel()}: guided calibration started")
	return null
}

/**
 * Ends a running guided calibration (the user's Done) with a fit of the samples collected so
 * far; null when it ended. Whether it was saved shows in the status: SUCCEEDED with the new
 * calibration in use, or FAILED (the fit says why) with the calibration in use kept.
 */
suspend fun Tracker.finishMagCalibration(): MagCommandError? {
	if (!context.state.value.hostMagCapable) return MagCommandError.NOT_SERVER_FUSED
	val fit = magnetometer.finishGuidedCalibration() ?: return MagCommandError.NOT_CALIBRATING
	publishMagStatus()
	if (fit.ok) {
		AppLogger.tracker.info("Magnetometer of ${magLabel()}: guided calibration done")
	} else {
		val residual = fit.residual?.let { ", fit error %.1f %%".format(it * 100) } ?: ""
		AppLogger.tracker.info("Magnetometer of ${magLabel()}: guided calibration failed (${fit.problem}$residual), the calibration in use is kept")
	}
	return null
}

/** Cancels a running guided calibration; null when cancelled. The calibration in use stays. */
suspend fun Tracker.cancelMagCalibration(): MagCommandError? {
	if (!context.state.value.hostMagCapable) return MagCommandError.NOT_SERVER_FUSED
	if (!magnetometer.cancelGuidedCalibration()) return MagCommandError.NOT_CALIBRATING
	publishMagStatus()
	AppLogger.tracker.info("Magnetometer of ${magLabel()}: guided calibration cancelled")
	return null
}

/**
 * Forgets the tracker's magnetometer calibration, in the fusion and (through the tracker state)
 * in the devices config; null when done. The heading correction applied so far is kept.
 */
fun Tracker.clearMagCalibration(): MagCommandError? {
	val state = context.state.value
	// A stored calibration can be cleared while the tracker does not stream (yet)
	if (!state.hostMagCapable && state.hostMag.calibration == null) return MagCommandError.NOT_SERVER_FUSED
	magnetometer.clearCalibration()
	publishMagStatus()
	return null
}
