package dev.slimevr.tracker.magnetometer

import dev.slimevr.config.jsonConfig
import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3
import kotlin.math.abs
import kotlin.math.acos
import kotlin.math.max
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

private fun deg(rad: Double) = Math.toDegrees(rad)

class MagnetometerTest {
	@Test
	fun symmetricEigenSolvesRandomMatrix() {
		val random = Random(3)
		val n = 6
		val b = DoubleArray(n * n) { random.nextDouble(-1.0, 1.0) }
		// a = b^T b is symmetric positive semi-definite
		val a = DoubleArray(n * n) { idx ->
			val i = idx / n
			val j = idx % n
			(0 until n).sumOf { k -> b[k * n + i] * b[k * n + j] }
		}
		val (values, vectors) = symmetricEigen(n, a)
		for (e in 0 until n) {
			if (e > 0) assertTrue(values[e] >= values[e - 1], "ascending")
			for (i in 0 until n) {
				val av = (0 until n).sumOf { j -> a[i * n + j] * vectors[e][j] }
				assertEquals(values[e] * vectors[e][i], av, 1e-9)
			}
		}
	}

	@Test
	fun headingConventionMatchesRotationAroundY() {
		val q = Quaternion.rotationAroundYAxis(Math.toRadians(30.0).toFloat())
		val v = q.toMat3d() * Vec3d(0.0, 0.0, 1.0)
		assertEquals(30.0, deg(headingOf(v)), 1e-4)
		assertEquals(30.0, deg(TrackerMagnetometer.yawBetween(Quaternion.IDENTITY, q)), 1e-3)
	}

	@Test
	fun calibrationRecoversFieldFromRawSamples() {
		val sim = SimulatedTracker(seed = 2, driftDegPerMin = 0.0)
		val calibrator = MagCalibrator()
		repeat(30_000) {
			sim.step(0.01)
			if (it % 2 == 0) {
				calibrator.add(sim.truth.toMat3d(), Vec3d.of(sim.rawMagnetometer()), 0.5, sim.time)
			}
		}
		assertTrue(calibrator.coveredBins() >= 16, "orientations covered ${calibrator.coveredBins()}")
		val cal = assertNotNull(calibrator.fit())
		assertTrue(cal.residual < 0.03, "residual ${cal.residual}")
		assertEquals(66.0, deg(cal.dip), 0.5)

		// The calibrated field, turned into the world frame, is the earth field in any orientation
		val expected = sim.earthField / sim.earthField.norm()
		var worst = 0.0
		repeat(200) {
			sim.step(0.05)
			val world = sim.truth.toMat3d() * cal.apply(Vec3d.of(sim.rawMagnetometer()))
			val cosAngle = (world.dot(expected) / world.norm()).coerceIn(-1.0, 1.0)
			worst = max(worst, deg(acos(cosAngle)))
			assertEquals(1.0, world.norm(), 0.03)
		}
		assertTrue(worst < 1.5, "worst direction error $worst deg")
	}

	@Test
	fun calibrationNeedsOrientationCoverage() {
		val sim = SimulatedTracker(seed = 4, upright = true, motionSpeed = 0.2)
		val calibrator = MagCalibrator()
		repeat(3000) {
			sim.step(0.01)
			calibrator.add(sim.truth.toMat3d(), Vec3d.of(sim.rawMagnetometer()), 0.2, sim.time)
		}
		assertTrue(calibrator.coverage() < MagCalibrator.MIN_COVERAGE_TO_FIT)
		assertNull(calibrator.fit())
		val attempt = calibrator.tryFit()
		assertEquals(MagFitProblem.TOO_FEW_ORIENTATIONS, attempt.problem)
		assertNull(attempt.residual)
	}

	@Test
	fun calibrationIsRefusedNearAMagneticPoleAndSaysWhy() {
		val sim = SimulatedTracker(seed = 5, dipDegrees = 88.0, driftDegPerMin = 0.0)
		val calibrator = MagCalibrator()
		repeat(30_000) {
			sim.step(0.01)
			if (it % 2 == 0) calibrator.add(sim.truth.toMat3d(), Vec3d.of(sim.rawMagnetometer()), 0.5, sim.time)
		}
		assertTrue(calibrator.coverage() >= MagCalibrator.MIN_COVERAGE_TO_FIT)
		val attempt = calibrator.tryFit()
		assertNull(attempt.calibration)
		assertFalse(attempt.ok)
		assertEquals(MagFitProblem.NEAR_POLE, attempt.problem)
		// The fit itself is fine: only the field is too steep for a heading
		assertTrue(assertNotNull(attempt.residual) < 0.05, "residual ${attempt.residual}")
		assertNull(calibrator.fit())
	}

	/** A tracker calibrated with the guided calibration, then worn. */
	private fun calibratedRunner(seed: Int, drift: Double = 2.0): SimulationRunner {
		val sim = SimulatedTracker(seed = seed, driftDegPerMin = drift)
		val runner = SimulationRunner(sim, TrackerMagnetometer())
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
	fun doesNotCalibrateAutomatically() {
		val sim = SimulatedTracker(seed = 5)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		runner.run(180.0)
		assertEquals(HostMagPhase.UNCALIBRATED, fusion.status.phase)
		assertNull(fusion.status.calibration)
		assertEquals(0f, fusion.status.calibrationProgress)
		assertEquals(0, fusion.snapshot().sampleCount)
		assertEquals(0.0, fusion.headingCorrection)
	}

	@Test
	fun existingCalibrationIsNotReplacedAutomatically() {
		val sim = SimulatedTracker(seed = 11, driftDegPerMin = 0.0)
		val calibrator = MagCalibrator()
		repeat(20_000) {
			sim.step(0.01)
			if (it % 2 == 0) calibrator.add(sim.truth.toMat3d(), Vec3d.of(sim.rawMagnetometer()), 0.5, sim.time)
		}
		val good = assertNotNull(calibrator.fit())
		val poor = good.copy(offset = listOf(good.offset[0] + 0.3, good.offset[1] - 0.2, good.offset[2]), headingOffset = 0.4)
		val fusion = TrackerMagnetometer(initialCalibration = poor)
		fusion.setEnabled(true)
		SimulationRunner(SimulatedTracker(seed = 11), fusion).run(120.0)
		assertSame(poor, fusion.status.calibration)
		assertEquals(0, fusion.snapshot().sampleCount)
	}

	@Test
	fun guidedCalibrationLocksWithoutJump() {
		val sim = SimulatedTracker(seed = 5)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		assertTrue(fusion.startGuidedCalibration())
		while (fusion.snapshot().guidedResult == GuidedCalibrationResult.RUNNING && fusion.snapshot().guidedFit?.ok != true) {
			runner.run(1.0)
			assertTrue(sim.time < 120.0, "no sane fit")
		}
		if (fusion.snapshot().guidedResult == GuidedCalibrationResult.RUNNING) {
			assertNotNull(fusion.finishGuidedCalibration()?.calibration)
		}
		var lockedAt = -1.0
		var correctionAtLock = Double.NaN
		runner.run(10.0) {
			if (lockedAt < 0 && fusion.status.phase == HostMagPhase.LOCKED) {
				lockedAt = sim.time
				correctionAtLock = fusion.headingCorrection
			}
		}
		assertTrue(lockedAt > 0, "never locked")
		assertNotNull(fusion.status.calibration)
		// The correction starts from zero: the output does not jump when the heading is taken
		assertEquals(0.0, deg(correctionAtLock), 1e-6)
	}

	@Test
	fun headingDriftIsRemoved() {
		val runner = calibratedRunner(seed = 6, drift = 3.0)
		val start = runner.headingError
		var worst = 0.0
		// Worn for 30 minutes: 90 degrees of raw drift
		runner.run(1800.0) { worst = max(worst, abs(deg(wrapAngle(it.headingError - start)))) }
		val rawDrift = deg(runner.tracker.reportedHeadingError())
		assertTrue(rawDrift > 80, "raw drift $rawDrift")
		assertTrue(worst < 4.0, "corrected heading moved by $worst deg")
		// The drift rate was learnt
		assertEquals(3.0, deg(runner.fusion.driftRate) * 60, 1.0)
	}

	@Test
	fun disturbanceMovingWithTrackerIsRejected() {
		val runner = calibratedRunner(seed = 7)
		val start = runner.headingError
		var sawDisturbed = false
		var worst = 0.0
		// A phone or a magnet next to the tracker for 60 s: it turns with the tracker, so the
		// heading it gives changes with the orientation and never looks consistent
		runner.tracker.sensorDisturbance = Vec3d(150.0, -60.0, 90.0)
		runner.run(60.0) {
			if (it.fusion.status.phase == HostMagPhase.DISTURBED) sawDisturbed = true
			worst = max(worst, abs(deg(wrapAngle(it.headingError - start))))
		}
		runner.tracker.sensorDisturbance = Vec3d.ZERO
		runner.run(10.0) { worst = max(worst, abs(deg(wrapAngle(it.headingError - start)))) }
		assertTrue(sawDisturbed, "never flagged the disturbance")
		assertTrue(worst < 4.0, "heading followed the disturbance by $worst deg")
		assertEquals(HostMagPhase.LOCKED, runner.fusion.status.phase)
	}

	@Test
	fun passingDisturbanceIsRejected() {
		val runner = calibratedRunner(seed = 12)
		val start = runner.headingError
		var sawDisturbed = false
		var worst = 0.0
		// Walking past a speaker: a strong field fixed in the room for 3 s
		runner.tracker.disturbance = Vec3d(250.0, 50.0, -100.0)
		runner.run(3.0) {
			if (it.fusion.status.phase == HostMagPhase.DISTURBED) sawDisturbed = true
			worst = max(worst, abs(deg(wrapAngle(it.headingError - start))))
		}
		runner.tracker.disturbance = Vec3d.ZERO
		runner.run(10.0) { worst = max(worst, abs(deg(wrapAngle(it.headingError - start)))) }
		assertTrue(sawDisturbed, "never flagged the disturbance")
		assertTrue(worst < 4.0, "heading followed the disturbance by $worst deg")
		assertEquals(HostMagPhase.LOCKED, runner.fusion.status.phase)
	}

	@Test
	fun uniformFieldChangeIsAdoptedAsLocalField() {
		// A field that is the same in every orientation (another room, a building's steel) cannot
		// be told apart from the earth field: after a while it is taken as the local field
		val runner = calibratedRunner(seed = 13)
		runner.tracker.disturbance = Vec3d(60.0, 0.0, 0.0)
		runner.run(60.0)
		assertEquals(HostMagPhase.LOCKED, runner.fusion.status.phase)
	}

	@Test
	fun fusionRestartIsUndone() {
		val runner = calibratedRunner(seed = 8)
		val start = runner.headingError
		// The tracker reboots: a silence, then its heading restarts somewhere else
		runner.silence(0.3)
		runner.tracker.headingOffset += Math.toRadians(120.0)
		runner.run(5.0)
		val error = abs(deg(wrapAngle(runner.headingError - start)))
		assertTrue(error < 4.0, "heading after restart off by $error deg")
	}

	@Test
	fun radioGapWhileTurningIsNotARestart() {
		val sim = SimulatedTracker(seed = 14, motionSpeed = 2.5)
		val runner = SimulationRunner(sim, TrackerMagnetometer())
		runner.fusion.setEnabled(true)
		assertTrue(runner.fusion.startGuidedCalibration())
		runner.run(60.0)
		if (runner.fusion.snapshot().guidedResult == GuidedCalibrationResult.RUNNING) {
			assertNotNull(runner.fusion.finishGuidedCalibration()?.calibration)
		}
		runner.run(5.0)
		assertEquals(HostMagPhase.LOCKED, runner.fusion.status.phase)
		val start = runner.headingError
		var worst = 0.0
		repeat(20) {
			// 150 ms without packets while the tracker keeps turning
			runner.silence(0.15)
			runner.run(3.0) { worst = max(worst, abs(deg(wrapAngle(it.headingError - start)))) }
		}
		assertTrue(worst < 4.0, "heading moved by $worst deg across radio gaps")
	}

	@Test
	fun restartDuringGuidedCalibrationDoesNotSpoilIt() {
		val sim = SimulatedTracker(seed = 15)
		val fusion = TrackerMagnetometer()
		fusion.setEnabled(true)
		val runner = SimulationRunner(sim, fusion)
		assertTrue(fusion.startGuidedCalibration())
		runner.run(15.0)
		// The tracker reboots while it is still being turned for its guided calibration
		runner.silence(0.3)
		sim.headingOffset += Math.toRadians(90.0)
		runner.run(120.0)
		if (fusion.snapshot().guidedResult == GuidedCalibrationResult.RUNNING) {
			assertNotNull(fusion.finishGuidedCalibration()?.calibration)
		}
		val cal = assertNotNull(fusion.status.calibration)
		assertTrue(cal.residual < 0.05, "residual ${cal.residual}")
		assertEquals(66.0, deg(cal.dip), 1.0)
	}

	@Test
	fun wakeFromSleepKeepsHeading() {
		val runner = calibratedRunner(seed = 9)
		val start = runner.headingError
		var worst = 0.0
		// Asleep for 15 minutes: nothing sent, nothing moves, the tracker's fusion state is kept
		runner.silence(900.0, asleep = true)
		runner.run(10.0) { worst = max(worst, abs(deg(wrapAngle(it.headingError - start)))) }
		assertTrue(worst < 4.0, "heading after sleep off by $worst deg")
	}

	@Test
	fun disablingKeepsOutputContinuous() {
		val runner = calibratedRunner(seed = 10)
		runner.run(60.0)
		val before = runner.corrected
		runner.fusion.setEnabled(false)
		val after = runner.fusion.correct(runner.tracker.reported)
		assertTrue(deg(TrackerMagnetometer.angleBetween(before, after)) < 0.5)
		assertEquals(HostMagPhase.OFF, runner.fusion.status.phase)
	}

	@Test
	fun calibrationSurvivesConfigRoundTrip() {
		val cal = MagCalibration(
			matrix = listOf(0.0021, 0.0, 0.0, 0.0, 0.0019, 0.0, 0.0, 0.0, 0.002),
			offset = listOf(0.1, -1.6, 3.7),
			dip = 1.15,
			residual = 0.045,
			headingOffset = -0.2,
		)
		val json = jsonConfig.encodeToString(MagCalibration.serializer(), cal)
		assertEquals(cal, jsonConfig.decodeFromString(MagCalibration.serializer(), json))
		assertTrue(cal.isUsable)
		assertTrue(!cal.copy(matrix = listOf(1.0)).isUsable)
	}

	@Test
	fun disabledFusionPassesRotationThrough() {
		val fusion = TrackerMagnetometer()
		val q = Quaternion.rotationAroundXAxis(0.3f) * Quaternion.rotationAroundYAxis(1.2f)
		assertEquals(q, fusion.onRotation(q, 0.0))
		assertNull(fusion.onMagnetometer(Vector3(100f, 200f, 300f), 0.01))
		assertEquals(HostMagPhase.OFF, fusion.status.phase)
	}
}
