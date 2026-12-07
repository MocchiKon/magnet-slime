package dev.slimevr.tracker

import dev.slimevr.tracker.magnetometer.HostMagPhase
import dev.slimevr.tracker.magnetometer.HostMagStatus
import solarxr_protocol.datatypes.DeviceOrigin
import solarxr_protocol.datatypes.MagnetometerStatus
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class HostMagStatusTest {
	private val hid = Tracker.DEFAULT_STATE.copy(origin = DeviceOrigin.HID)

	private fun TrackerState.after(vararg actions: TrackerActions) = actions.fold(this) { s, a -> reduce(s, a) }

	@Test
	fun rawStreamingTrackerFollowsGlobalSettingAndItsOwnChoice() {
		val raw = hid.after(TrackerActions.SetGlobalMagEnabled(true), TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED))
		assertEquals(MagnetometerStatus.ENABLED, raw.magStatus)
		assertTrue(raw.hostMagEnabled)

		// The tracker's own choice
		val off = raw.after(TrackerActions.SetHostMagChoice(false))
		assertEquals(MagnetometerStatus.DISABLED, off.magStatus)
		// Later device info packets keep it
		assertEquals(MagnetometerStatus.DISABLED, off.after(TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED)).magStatus)
	}

	@Test
	fun globalSettingOffWinsOverAStoredChoice() {
		// A tracker restored with "on" connects while the global setting is off
		val restored = hid.copy(hostMagChoice = true, magStatus = MagnetometerStatus.ENABLED, globalMagEnabled = false)
		val connected = restored.after(TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED))
		assertEquals(MagnetometerStatus.DISABLED, connected.magStatus)
		assertFalse(connected.hostMagEnabled)
		// Turning the global setting on brings the choice back
		assertTrue(connected.after(TrackerActions.SetGlobalMagEnabled(true)).hostMagEnabled)
	}

	@Test
	fun firmwareFusionAndNoMagnetometerAreReportedAsIs() {
		val fused = hid.after(TrackerActions.SetGlobalMagEnabled(false), TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.ENABLED))
		assertEquals(MagnetometerStatus.ENABLED, fused.magStatus)
		assertFalse(fused.hostMagEnabled)
		assertTrue(fused.headingFromMagnetometer)

		val none = hid.after(TrackerActions.SetGlobalMagEnabled(true), TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.NOT_SUPPORTED))
		assertEquals(MagnetometerStatus.NOT_SUPPORTED, none.magStatus)
		assertFalse(none.headingFromMagnetometer)
	}

	@Test
	fun hidTrackerIsNotTakenAsMagnetometerLockedBeforeItsFirmwareReports() {
		// magStatus restored from the config, firmware status not received yet
		val restored = hid.copy(magStatus = MagnetometerStatus.ENABLED)
		assertFalse(restored.headingFromMagnetometer)
	}

	@Test
	fun udpTrackersAreLeftToTheirOwnLogic() {
		val udp = Tracker.DEFAULT_STATE.copy(origin = DeviceOrigin.UDP, magStatus = MagnetometerStatus.ENABLED)
		val after = udp.after(TrackerActions.SetGlobalMagEnabled(false), TrackerActions.SetHostMagChoice(false))
		assertEquals(MagnetometerStatus.ENABLED, after.magStatus)
		assertTrue(after.headingFromMagnetometer)
	}

	@Test
	fun hostFusedHeadingCountsOnlyOnceLocked() {
		val enabled = hid.after(TrackerActions.SetGlobalMagEnabled(true), TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED))
		// Not calibrated yet: Stay Aligned must keep running for this tracker
		assertFalse(enabled.after(TrackerActions.SetHostMagStatus(HostMagStatus(HostMagPhase.UNCALIBRATED))).headingFromMagnetometer)
		assertTrue(enabled.after(TrackerActions.SetHostMagStatus(HostMagStatus(HostMagPhase.LOCKED))).headingFromMagnetometer)
		assertTrue(enabled.after(TrackerActions.SetHostMagStatus(HostMagStatus(HostMagPhase.DISTURBED))).headingFromMagnetometer)
	}

	@Test
	fun lateStatusDoesNotOverwriteANewerOne() {
		// A sample's status computed before a command, dispatched after the command's
		val command = HostMagStatus(HostMagPhase.UNCALIBRATED, calibration = null, revision = 8)
		val late = HostMagStatus(HostMagPhase.LOCKED, calibration = null, revision = 7)
		assertEquals(HostMagPhase.UNCALIBRATED, hid.after(TrackerActions.SetHostMagStatus(command), TrackerActions.SetHostMagStatus(late)).hostMag.phase)
		val newer = HostMagStatus(HostMagPhase.ACQUIRING, calibration = null, revision = 9)
		assertEquals(HostMagPhase.ACQUIRING, hid.after(TrackerActions.SetHostMagStatus(command), TrackerActions.SetHostMagStatus(newer)).hostMag.phase)
	}
}
