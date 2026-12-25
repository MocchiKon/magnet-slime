package dev.slimevr.tracker.magnetometer

import io.github.axisangles.ktmath.Vector3
import kotlin.math.abs
import kotlin.random.Random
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
		assertTrue(runner.fusion.startGuidedCalibration())
		runner.run(60.0)
		if (runner.fusion.snapshot().guidedResult == GuidedCalibrationResult.RUNNING) {
			assertNotNull(runner.fusion.finishGuidedCalibration()?.calibration)
		}
		assertNotNull(runner.fusion.status.calibration)
		runner.run(5.0)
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
		assertNull(fusion.finishGuidedCalibration())
	}

	@Test
	fun guidedCalibrationRunsUntilTheUserEndsIt() {
		val sim = SimulatedTracker(seed = 22)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		assertTrue(fusion.startGuidedCalibration())
		assertEquals(GuidedCalibrationResult.RUNNING, fusion.snapshot().guidedResult)
		assertNull(fusion.snapshot().guidedFit)

		// The preview is refitted about every 2 s while it runs
		var calibrating = false
		val refits = mutableListOf<Double>()
		var lastFit: MagFit? = null
		runner.run(10.0) {
			val snapshot = it.fusion.snapshot()
			if (snapshot.status.phase == HostMagPhase.CALIBRATING) calibrating = true
			if (snapshot.guidedFit !== lastFit) {
				refits += sim.time
				lastFit = snapshot.guidedFit
			}
		}
		assertTrue(calibrating, "never reported calibrating")
		val gaps = refits.zipWithNext { a, b -> b - a }
		assertTrue(gaps.size >= 4 && gaps.all { it in 1.999..2.05 }, "refits at $refits")

		// It no longer ends by itself at 16 orientations: only the user, or all 26, end it
		while (fusion.snapshot().coveredBins < 16) {
			runner.run(1.0)
			assertTrue(sim.time < 120.0, "never covered 16 orientations")
		}
		val running = fusion.snapshot()
		assertEquals(GuidedCalibrationResult.RUNNING, running.guidedResult)
		assertTrue(running.coveredBins < MagCalibrator.BIN_COUNT, "covered ${running.coveredBins}")
		assertEquals(running.coveredBins.toFloat() / MagCalibrator.BIN_COUNT, running.status.calibrationProgress, 1e-6f)
		val preview = assertNotNull(running.guidedFit)
		assertTrue(preview.ok, "preview $preview")
		assertNull(running.status.calibration, "saved before the user ended it")

		// Done: refitted now, saved
		val fit = assertNotNull(fusion.finishGuidedCalibration())
		val done = fusion.snapshot()
		assertEquals(GuidedCalibrationResult.SUCCEEDED, done.guidedResult)
		val cal = assertNotNull(fit.calibration)
		assertSame(cal, done.status.calibration)
		assertSame(fit, done.guidedFit)
		assertTrue(cal.residual < 0.05, "residual ${cal.residual}")
		assertEquals(cal.residual, fit.residual)
		assertNull(fusion.finishGuidedCalibration(), "ended twice")

		runner.run(60.0)
		assertTrue(fusion.status.phase.locksHeading, "phase ${fusion.status.phase}")
		assertSame(cal, fusion.status.calibration)
	}

	@Test
	fun guidedCalibrationEndsByItselfOnceEveryOrientationIsCovered() {
		val sim = SimulatedTracker(seed = 27)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		assertTrue(fusion.startGuidedCalibration())
		var endedAt = -1.0
		var binsAtEnd = 0
		runner.run(300.0) {
			val snapshot = it.fusion.snapshot()
			if (endedAt < 0 && snapshot.guidedResult != GuidedCalibrationResult.RUNNING) {
				endedAt = sim.time
				binsAtEnd = snapshot.coveredBins
			}
		}
		assertTrue(endedAt > 0, "never ended")
		assertEquals(MagCalibrator.BIN_COUNT, binsAtEnd)
		val snapshot = fusion.snapshot()
		assertEquals(GuidedCalibrationResult.SUCCEEDED, snapshot.guidedResult)
		val cal = assertNotNull(fusion.status.calibration)
		assertSame(cal, assertNotNull(snapshot.guidedFit).calibration)
		assertTrue(cal.residual < 0.05, "residual ${cal.residual}")
		assertTrue(fusion.status.phase.locksHeading, "phase ${fusion.status.phase}")
	}

	@Test
	fun doneWithoutASaneFitFailsAndKeepsTheCalibration() {
		val runner = calibratedRunner(seed = 23)
		val fusion = runner.fusion
		val calibration = assertNotNull(fusion.status.calibration)
		assertTrue(fusion.startGuidedCalibration())
		runner.run(1.0)
		val preview = assertNotNull(fusion.snapshot().guidedFit)
		assertFalse(preview.ok)
		assertEquals(MagFitProblem.TOO_FEW_ORIENTATIONS, preview.problem)

		val fit = assertNotNull(fusion.finishGuidedCalibration())
		assertFalse(fit.ok)
		assertNull(fit.calibration)
		assertEquals(MagFitProblem.TOO_FEW_ORIENTATIONS, fit.problem)
		val after = fusion.snapshot()
		assertEquals(GuidedCalibrationResult.FAILED, after.guidedResult)
		assertSame(fit, after.guidedFit)
		assertSame(calibration, after.status.calibration)
		runner.run(2.0)
		assertTrue(fusion.status.phase.locksHeading, "phase ${fusion.status.phase}")
		assertSame(calibration, fusion.status.calibration)
	}

	@Test
	fun guidedCalibrationInADisturbedFieldFailsWithTheReason() {
		// A phone waved around the tracker the whole time: no calibration explains the samples
		val sim = SimulatedTracker(seed = 28)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		val random = Random(28)
		assertTrue(fusion.startGuidedCalibration())
		var endedAt = -1.0
		var steps = 0
		runner.run(400.0) {
			if (steps++ % 50 == 0) {
				it.tracker.sensorDisturbance = Vec3d(random.nextDouble(-1.0, 1.0), random.nextDouble(-1.0, 1.0), random.nextDouble(-1.0, 1.0)) * 300.0
			}
			if (endedAt < 0 && it.fusion.snapshot().guidedResult != GuidedCalibrationResult.RUNNING) endedAt = sim.time
		}
		assertTrue(endedAt > 0, "never ended")
		val snapshot = fusion.snapshot()
		assertEquals(MagCalibrator.BIN_COUNT, snapshot.coveredBins)
		assertEquals(GuidedCalibrationResult.FAILED, snapshot.guidedResult)
		val fit = assertNotNull(snapshot.guidedFit)
		assertEquals(MagFitProblem.HIGH_FIT_ERROR, fit.problem)
		assertTrue(assertNotNull(fit.residual) > MagCalibrator.MAX_RESIDUAL, "residual ${fit.residual}")
		assertNull(fusion.status.calibration)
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
		assertTrue(during.coveredBins < MagCalibrator.BIN_COUNT)

		assertTrue(fusion.cancelGuidedCalibration())
		assertFalse(fusion.cancelGuidedCalibration())
		assertNull(fusion.finishGuidedCalibration())
		runner.run(1.0)
		val after = fusion.snapshot()
		assertEquals(GuidedCalibrationResult.CANCELLED, after.guidedResult)
		assertTrue(after.status.phase.locksHeading, "phase ${after.status.phase}")
		assertSame(calibration, after.status.calibration)
	}

	@Test
	fun forgottenGuidedCalibrationStopsAfterTheSafetyTimeoutWithoutSaving() {
		// Worn on a leg: it stays upright, so most orientations are never reached, and nobody ends it
		val sim = SimulatedTracker(seed = 24, upright = true)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		assertTrue(fusion.startGuidedCalibration())
		runner.run(TrackerMagnetometer.GUIDED_TIMEOUT - 1.0)
		val before = fusion.snapshot()
		assertEquals(GuidedCalibrationResult.RUNNING, before.guidedResult)
		assertTrue(before.guidedElapsed > TrackerMagnetometer.GUIDED_TIMEOUT - 2.0, "elapsed ${before.guidedElapsed}")
		// The orientations reached allow a sane fit, but nobody pressed Done
		assertTrue(assertNotNull(before.guidedFit).ok, "preview ${before.guidedFit}")

		var timedOutAt = -1.0
		var atTimeout: MagnetometerSnapshot? = null
		runner.run(5.0) {
			val snapshot = it.fusion.snapshot()
			if (timedOutAt < 0 && snapshot.guidedResult == GuidedCalibrationResult.TIMED_OUT) {
				timedOutAt = sim.time
				atTimeout = snapshot
			}
		}
		assertEquals(TrackerMagnetometer.GUIDED_TIMEOUT, timedOutAt, 0.1)
		val stopped = assertNotNull(atTimeout)
		assertEquals(HostMagPhase.UNCALIBRATED, stopped.status.phase)
		assertNull(stopped.status.calibration)
		// Its samples are discarded
		assertEquals(0, stopped.sampleCount)
		assertEquals(0, fusion.snapshot().sampleCount)
		assertNull(fusion.status.calibration)
		assertEquals(GuidedCalibrationResult.TIMED_OUT, fusion.snapshot().guidedResult)
		assertNull(fusion.finishGuidedCalibration())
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
		assertTrue(fusion.startGuidedCalibration())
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
