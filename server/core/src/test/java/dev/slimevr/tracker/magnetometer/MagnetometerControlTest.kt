package dev.slimevr.tracker.magnetometer

import io.github.axisangles.ktmath.Vector3
import kotlin.math.abs
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

/** What the user interface drives: live settings, guided calibration, clearing, snapshots. */
class MagnetometerControlTest {
	private fun calibratedRunner(seed: Int): SimulationRunner {
		val runner = SimulationRunner(SimulatedTracker(seed = seed), TrackerMagnetometer())
		runner.fusion.setEnabled(true)
		runner.run(120.0)
		assertEquals(HostMagPhase.LOCKED, runner.fusion.status.phase)
		return runner
	}

	@Test
	fun sensitivityChangesLiveWithoutResettingTheFusion() {
		val runner = calibratedRunner(seed = 21)
		val fusion = runner.fusion
		val calibration = fusion.status.calibration
		fusion.setSensitivity(1.0)
		assertEquals(1.0, fusion.settings.sensitivity)

		// The field gets 15 % stronger everywhere (same direction): too much for the strict setting
		runner.tracker.disturbance = runner.tracker.earthField * 0.15
		var reacquired = false
		runner.run(1.0) { if (it.fusion.status.phase == HostMagPhase.ACQUIRING) reacquired = true }
		assertEquals(HostMagPhase.DISTURBED, fusion.status.phase)

		// Tolerant: the same field is accepted, and the fusion goes on where it was
		fusion.setSensitivity(0.0)
		runner.run(2.5) { if (it.fusion.status.phase == HostMagPhase.ACQUIRING) reacquired = true }
		assertEquals(HostMagPhase.LOCKED, fusion.status.phase)
		assertFalse(reacquired, "the setting change restarted the heading")
		assertSame(calibration, fusion.status.calibration)

		// Out of range and invalid values
		fusion.setSensitivity(7.0)
		assertEquals(1.0, fusion.settings.sensitivity)
		fusion.setSensitivity(Double.NaN)
		assertEquals(1.0, fusion.settings.sensitivity)
	}

	@Test
	fun guidedCalibrationNeedsTheFusionRunning() {
		val fusion = TrackerMagnetometer()
		assertFalse(fusion.startGuidedCalibration())
		assertEquals(GuidedCalibrationResult.NONE, fusion.snapshot().guidedResult)
	}

	@Test
	fun guidedCalibrationCompletes() {
		val sim = SimulatedTracker(seed = 22)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		assertTrue(fusion.startGuidedCalibration())
		assertEquals(GuidedCalibrationResult.RUNNING, fusion.snapshot().guidedResult)

		var calibrating = false
		var doneAt = -1.0
		var coverageAtEnd = 0.0
		runner.run(120.0) {
			val snapshot = it.fusion.snapshot()
			if (snapshot.status.phase == HostMagPhase.CALIBRATING) calibrating = true
			if (doneAt < 0 && snapshot.guidedResult == GuidedCalibrationResult.SUCCEEDED) {
				doneAt = sim.time
				coverageAtEnd = snapshot.coverage
			}
		}
		assertTrue(calibrating, "never reported calibrating")
		assertTrue(doneAt > 0, "never completed")
		assertTrue(coverageAtEnd >= MagCalibrator.GUIDED_COVERAGE, "completed at coverage $coverageAtEnd")
		val cal = assertNotNull(fusion.status.calibration)
		assertTrue(cal.residual < 0.05, "residual ${cal.residual}")
		assertTrue(fusion.status.phase.locksHeading, "phase ${fusion.status.phase}")
	}

	@Test
	fun cancelStopsGuidedCalibrationAndKeepsTheCalibration() {
		val runner = calibratedRunner(seed = 23)
		val fusion = runner.fusion
		val calibration = fusion.status.calibration
		assertTrue(fusion.startGuidedCalibration())
		runner.run(3.0)
		val during = fusion.snapshot()
		assertEquals(HostMagPhase.CALIBRATING, during.status.phase)
		assertTrue(during.guidedElapsed in 2.5..3.5, "elapsed ${during.guidedElapsed}")
		// Samples are collected from scratch
		assertTrue(during.coverage < MagCalibrator.GUIDED_COVERAGE)

		assertTrue(fusion.cancelGuidedCalibration())
		assertFalse(fusion.cancelGuidedCalibration())
		runner.run(1.0)
		val after = fusion.snapshot()
		assertEquals(GuidedCalibrationResult.CANCELLED, after.guidedResult)
		assertTrue(after.status.phase.locksHeading, "phase ${after.status.phase}")
		assertSame(calibration, after.status.calibration)
	}

	@Test
	fun guidedCalibrationTimesOutWithoutEnoughOrientations() {
		// Worn on a leg: it stays upright, so most orientations are never reached
		val sim = SimulatedTracker(seed = 24, upright = true)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		assertTrue(fusion.startGuidedCalibration())
		var timedOutAt = -1.0
		var phaseAtTimeout: HostMagPhase? = null
		runner.run(TrackerMagnetometer.GUIDED_TIMEOUT + 5.0) {
			val snapshot = it.fusion.snapshot()
			if (timedOutAt < 0 && snapshot.guidedResult == GuidedCalibrationResult.TIMED_OUT) {
				timedOutAt = sim.time
				phaseAtTimeout = snapshot.status.phase
				assertNull(snapshot.status.calibration)
			}
		}
		assertEquals(TrackerMagnetometer.GUIDED_TIMEOUT, timedOutAt, 1.0)
		assertEquals(HostMagPhase.UNCALIBRATED, phaseAtTimeout)
		// The automatic calibration goes on from the samples collected meanwhile
		assertEquals(GuidedCalibrationResult.TIMED_OUT, fusion.snapshot().guidedResult)
	}

	@Test
	fun switchingTheFusionOffInterruptsGuidedCalibration() {
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		assertTrue(fusion.startGuidedCalibration())
		fusion.setEnabled(false)
		assertEquals(GuidedCalibrationResult.INTERRUPTED, fusion.snapshot().guidedResult)
		assertEquals(HostMagPhase.OFF, fusion.status.phase)
	}

	@Test
	fun clearingForgetsCalibrationWithoutJump() {
		val runner = calibratedRunner(seed = 25)
		val fusion = runner.fusion
		runner.run(30.0)
		val before = runner.corrected
		assertTrue(fusion.startGuidedCalibration())
		fusion.clearCalibration()
		val snapshot = fusion.snapshot()
		assertNull(snapshot.status.calibration)
		assertEquals(GuidedCalibrationResult.CANCELLED, snapshot.guidedResult)
		assertEquals(0, snapshot.sampleCount)
		val after = fusion.correct(runner.tracker.reported)
		assertTrue(Math.toDegrees(TrackerMagnetometer.angleBetween(before, after)) < 0.5)
	}

	@Test
	fun snapshotReportsBinsAndTheDirectionOfUp() {
		val sim = SimulatedTracker(seed = 26)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		SimulationRunner(sim, fusion).run(20.0)
		val snapshot = fusion.snapshot()
		assertEquals(MagCalibrator.BIN_COUNT, snapshot.binCounts.size)
		assertEquals(snapshot.sampleCount, snapshot.binCounts.sum())
		assertTrue(snapshot.binCounts.all { it <= MagCalibrator.PER_BIN })
		assertTrue(snapshot.sampleCount > 0)

		// "Up" in the sensor frame of the last orientation, which picks the bin being filled
		val up = assertNotNull(snapshot.upInSensor)
		val expected = sim.reported.inv().sandwich(Vector3(0f, 1f, 0f))
		assertEquals(expected.x, up.x, 1e-4f)
		assertEquals(expected.y, up.y, 1e-4f)
		assertEquals(expected.z, up.z, 1e-4f)
		assertEquals(1f, up.len(), 1e-4f)
		assertEquals(MagCalibrator.BIN_COUNT, MagCalibrator.binDirections.size)
		assertTrue(MagCalibrator.binDirections.all { abs(it.norm() - 1) < 1e-12 })
	}

	@Test
	fun publishedStatusesAreOrdered() {
		val fusion = TrackerMagnetometer()
		val first = fusion.publishStatus()
		val second = fusion.publishStatus()
		assertTrue(second.revision > first.revision)
		// Reading the status does not publish it
		assertEquals(second.revision, fusion.status.revision)
		fusion.setEnabled(true)
		val sample = assertNotNull(fusion.onMagnetometer(Vector3(1f, 2f, 3f), 0.0))
		assertTrue(sample.revision > second.revision)
	}
}
