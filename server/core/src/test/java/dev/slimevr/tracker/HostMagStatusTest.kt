package dev.slimevr.tracker

import dev.slimevr.tracker.magnetometer.HostMagPhase
import dev.slimevr.tracker.magnetometer.HostMagStatus
import solarxr_protocol.datatypes.MagnetometerStatus
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class HostMagStatusTest {
	private val base = Tracker.DEFAULT_STATE

	@Test
	fun rawStreamingFirmwareFollowsTheGlobalDefaultOnce() {
		val on = reduce(base, TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED, defaultEnabled = true))
		assertEquals(MagnetometerStatus.ENABLED, on.magStatus)
		assertTrue(on.hostMagEnabled)

		val off = reduce(base, TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED, defaultEnabled = false))
		assertEquals(MagnetometerStatus.DISABLED, off.magStatus)
		assertFalse(off.hostMagEnabled)

		// Later device info packets keep the user's choice
		val chosen = reduce(off, TrackerActions.SetMagStatus(MagnetometerStatus.ENABLED))
		val again = reduce(chosen, TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED, defaultEnabled = false))
		assertEquals(MagnetometerStatus.ENABLED, again.magStatus)
	}

	@Test
	fun firmwareFusionAndNoMagnetometerAreReportedAsIs() {
		val fused = reduce(base, TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.ENABLED, defaultEnabled = false))
		assertEquals(MagnetometerStatus.ENABLED, fused.magStatus)
		assertFalse(fused.hostMagEnabled)
		assertTrue(fused.headingFromMagnetometer)

		val none = reduce(base, TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.NOT_SUPPORTED, defaultEnabled = true))
		assertEquals(MagnetometerStatus.NOT_SUPPORTED, none.magStatus)
		assertFalse(none.headingFromMagnetometer)
	}

	@Test
	fun hostFusedHeadingCountsOnlyOnceLocked() {
		val enabled = reduce(base, TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED, defaultEnabled = true))
		// Not calibrated yet: Stay Aligned must keep running for this tracker
		val uncalibrated = reduce(enabled, TrackerActions.SetHostMagStatus(HostMagStatus(HostMagPhase.UNCALIBRATED)))
		assertFalse(uncalibrated.headingFromMagnetometer)
		val locked = reduce(enabled, TrackerActions.SetHostMagStatus(HostMagStatus(HostMagPhase.LOCKED)))
		assertTrue(locked.headingFromMagnetometer)
		val disturbed = reduce(enabled, TrackerActions.SetHostMagStatus(HostMagStatus(HostMagPhase.DISTURBED)))
		assertTrue(disturbed.headingFromMagnetometer)
	}
}
