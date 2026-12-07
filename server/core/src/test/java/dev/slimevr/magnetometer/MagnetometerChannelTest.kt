package dev.slimevr.magnetometer

import dev.slimevr.AppContextProvider
import dev.slimevr.TestAppContext
import dev.slimevr.VRServer
import dev.slimevr.VRServerActions
import dev.slimevr.buildTestAppConfig
import dev.slimevr.buildTestVrServer
import dev.slimevr.config.AppConfig
import dev.slimevr.config.DEVICES_CONFIG_PATH
import dev.slimevr.config.DevicesConfig
import dev.slimevr.config.DevicesConfigActions
import dev.slimevr.config.DevicesConfigState
import dev.slimevr.config.MemoryStorage
import dev.slimevr.config.SettingsActions
import dev.slimevr.config.jsonConfig
import dev.slimevr.context.Context
import dev.slimevr.tracker.Tracker
import dev.slimevr.tracker.TrackerActions
import dev.slimevr.tracker.behaviours.TrackerConfigBehaviour
import dev.slimevr.tracker.behaviours.TrackerMagnetometerBehaviour
import dev.slimevr.tracker.dispatchImuSample
import dev.slimevr.tracker.magnetometer.GuidedCalibrationResult
import dev.slimevr.tracker.magnetometer.HostMagPhase
import dev.slimevr.tracker.magnetometer.MagCalibration
import dev.slimevr.tracker.magnetometer.MagFitProblem
import dev.slimevr.tracker.magnetometer.SimulatedTracker
import dev.slimevr.tracker.magnetometer.SimulationRunner
import dev.slimevr.tracker.magnetometer.TrackerMagnetometer
import dev.slimevr.tracker.reduce
import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.consumeAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import solarxr_protocol.datatypes.DeviceOrigin
import solarxr_protocol.datatypes.MagnetometerStatus
import solarxr_protocol.datatypes.hardware_info.ImuType
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

private val CALIBRATION = MagCalibration(
	matrix = listOf(0.0021, 0.0, 0.0, 0.0, 0.0019, 0.0, 0.0, 0.0, 0.002),
	offset = listOf(0.1, -1.6, 3.7),
	dip = 1.15,
	residual = 0.045,
)

private fun hardwareIdOf(id: Int) = "hid:00000000000$id"

private fun buildAppContext(server: VRServer, config: AppConfig): AppContextProvider = object : TestAppContext() {
	override val server = server
	override val config = config
}

/**
 * A HID tracker as [Tracker.create] builds it, with only the behaviours that matter here: its
 * configuration is restored from and saved to the devices config, and its fusion follows the
 * settings.
 */
private fun buildTracker(
	scope: CoroutineScope,
	appContext: AppContextProvider,
	id: Int,
	firmwareMag: MagnetometerStatus,
	imuType: ImuType? = ImuType.ICM45686,
): Tracker {
	val config = appContext.config
	val hardwareId = hardwareIdOf(id)
	val base = Tracker.DEFAULT_STATE.copy(
		id = id,
		deviceId = id,
		origin = DeviceOrigin.HID,
		hardwareId = hardwareId,
		name = "Tracker $id",
		imuType = imuType,
		globalMagEnabled = config.settings.context.state.value.data.trackersConfig.globalMagEnabled,
	)
	val saved = config.devices.context.state.value.trackers[hardwareId]
	val state = saved?.let { TrackerConfigBehaviour.restoreFromConfig(base, it, saveMountingReset = false) } ?: base
	val context = Context.create(
		initialState = state,
		scope = scope,
		reducer = ::reduce,
		behaviours = listOf(TrackerConfigBehaviour(config.devices, hardwareId), TrackerMagnetometerBehaviour(config.settings)),
		name = "MagTracker[$id]",
	)
	val tracker = Tracker(context, appContext, config.settings, TrackerMagnetometer(initialCalibration = state.hostMag.calibration))
	tracker.startObserving()
	tracker.context.dispatch(TrackerActions.SetFirmwareMagStatus(firmwareMag))
	appContext.server.context.dispatch(VRServerActions.NewTracker(id, tracker))
	return tracker
}

private fun MagnetometerChannelSession.trackerStatus(id: Int) = assertNotNull(status().trackers.find { it.trackerId == id })

@OptIn(ExperimentalCoroutinesApi::class)
class MagnetometerChannelTest {
	@Test
	fun statusDescribesEveryKindOfTracker() = runTest {
		val config = buildTestAppConfig(backgroundScope)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		val raw = buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.DISABLED)
		buildTracker(backgroundScope, appContext, 2, MagnetometerStatus.ENABLED)
		buildTracker(backgroundScope, appContext, 3, MagnetometerStatus.NOT_SUPPORTED)
		val switchedOff = buildTracker(backgroundScope, appContext, 4, MagnetometerStatus.DISABLED)
		switchedOff.context.dispatch(TrackerActions.SetHostMagChoice(false))
		// Not an IMU tracker (a VR controller): not reported
		buildTracker(backgroundScope, appContext, 5, MagnetometerStatus.NOT_SUPPORTED, imuType = null)
		runCurrent()

		val session = MagnetometerChannelSession(appContext)
		val status = session.status()
		assertTrue(status.globalEnabled)
		assertEquals(0.5, status.sensitivity)
		assertEquals(listOf(1, 2, 3, 4), status.trackers.map { it.trackerId })
		assertEquals(MagUiState.WAITING, session.trackerStatus(1).state)
		assertEquals(MagUiState.ON_TRACKER, session.trackerStatus(2).state)
		assertEquals(MagUiState.NONE, session.trackerStatus(3).state)
		assertEquals(MagUiState.OFF, session.trackerStatus(4).state)
		assertEquals(MagOffReason.TRACKER, session.trackerStatus(4).offReason)
		assertTrue(session.trackerStatus(1).serverFused)
		assertTrue(!session.trackerStatus(2).serverFused)

		// Samples arrive: no calibration yet, the coverage grows
		raw.dispatchImuSample(rotation = Quaternion.IDENTITY, magnetometer = Vector3(100f, 200f, 300f))
		assertEquals(MagUiState.UNCALIBRATED, session.trackerStatus(1).state)
		assertNull(session.trackerStatus(1).detail)

		// The global setting off: every magnetometer is off, and says why
		config.settings.context.dispatch(SettingsActions.Update { copy(trackersConfig = trackersConfig.copy(globalMagEnabled = false)) })
		runCurrent()
		assertEquals(MagUiState.OFF, session.trackerStatus(1).state)
		assertEquals(MagOffReason.GLOBAL, session.trackerStatus(1).offReason)

		// The JSON the GUI reads
		val json = channelJson.parseToJsonElement(session.statusJson()).jsonObject
		assertEquals("status", json["type"]?.jsonPrimitive?.content)
		val hello = channelJson.parseToJsonElement(session.helloJson()).jsonObject
		assertEquals("hello", hello["type"]?.jsonPrimitive?.content)
		assertEquals(26, session.hello().binDirections.size)
		assertEquals(2, session.hello().protocol)
		assertEquals(900.0, session.hello().guidedTimeout)
	}

	@Test
	fun uiStatesFollowTheFusionPhase() {
		val fused = Tracker.DEFAULT_STATE.copy(origin = DeviceOrigin.HID).let {
			reduce(reduce(it, TrackerActions.SetGlobalMagEnabled(true)), TrackerActions.SetFirmwareMagStatus(MagnetometerStatus.DISABLED))
		}
		val expected = mapOf(
			HostMagPhase.OFF to MagUiState.WAITING,
			HostMagPhase.WAITING_FOR_DATA to MagUiState.WAITING,
			HostMagPhase.UNCALIBRATED to MagUiState.UNCALIBRATED,
			HostMagPhase.CALIBRATING to MagUiState.CALIBRATING,
			HostMagPhase.ACQUIRING to MagUiState.ACQUIRING,
			HostMagPhase.LOCKED to MagUiState.LOCKED,
			HostMagPhase.DISTURBED to MagUiState.DISTURBED,
		)
		expected.forEach { (phase, state) -> assertEquals(state to null, magUiState(fused, phase), "phase $phase") }

		// A WiFi tracker that fuses its magnetometer itself, switched off by the global setting
		val udp = Tracker.DEFAULT_STATE.copy(origin = DeviceOrigin.UDP, magStatus = MagnetometerStatus.DISABLED, globalMagEnabled = false)
		assertEquals(MagUiState.OFF to MagOffReason.GLOBAL, magUiState(udp, HostMagPhase.OFF))
	}

	@Test
	fun guidedCalibrationStartsAndCancelsThroughTheChannel() = runTest {
		val config = buildTestAppConfig(backgroundScope)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		val raw = buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.DISABLED)
		val fusedOnTracker = buildTracker(backgroundScope, appContext, 2, MagnetometerStatus.ENABLED)
		val switchedOff = buildTracker(backgroundScope, appContext, 3, MagnetometerStatus.DISABLED)
		switchedOff.context.dispatch(TrackerActions.SetHostMagChoice(false))
		runCurrent()
		val session = MagnetometerChannelSession(appContext)

		suspend fun command(text: String) = assertNotNull(session.handle(text))

		val started = command("""{"type":"start-calibration","trackerId":1,"id":7}""")
		assertTrue(started.ok, "start: ${started.error}")
		assertEquals(7, started.id)
		assertEquals("start-calibration", started.command)
		assertEquals(GuidedCalibrationResult.RUNNING, session.trackerStatus(1).guided)
		raw.dispatchImuSample(rotation = Quaternion.IDENTITY, magnetometer = Vector3(100f, 200f, 300f))
		assertEquals(MagUiState.CALIBRATING, session.trackerStatus(1).state)
		assertEquals(HostMagPhase.CALIBRATING, raw.context.state.value.hostMag.phase)

		val cancelled = command("""{"type":"cancel-calibration","trackerId":1}""")
		assertTrue(cancelled.ok)
		assertEquals(GuidedCalibrationResult.CANCELLED, session.trackerStatus(1).guided)
		assertEquals(HostMagPhase.UNCALIBRATED, raw.context.state.value.hostMag.phase)

		assertEquals("NOT_CALIBRATING", command("""{"type":"cancel-calibration","trackerId":1}""").error)
		assertEquals("NOT_SERVER_FUSED", command("""{"type":"start-calibration","trackerId":${fusedOnTracker.context.state.value.id}}""").error)
		assertEquals("NOT_RUNNING", command("""{"type":"start-calibration","trackerId":3}""").error)
		assertEquals("UNKNOWN_TRACKER", command("""{"type":"start-calibration","trackerId":99}""").error)
		assertEquals("BAD_REQUEST", command("""{"type":"start-calibration"}""").error)
		assertEquals("BAD_REQUEST", command("""{"type":"launch-rocket"}""").error)
		assertEquals("BAD_REQUEST", command("""not json""").error)
	}

	@Test
	fun doneWithoutASaneFitFailsThroughTheChannel() = runTest {
		val config = buildTestAppConfig(backgroundScope)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		val raw = buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.DISABLED)
		buildTracker(backgroundScope, appContext, 2, MagnetometerStatus.ENABLED)
		runCurrent()
		val session = MagnetometerChannelSession(appContext)

		suspend fun command(text: String) = assertNotNull(session.handle(text))

		assertTrue(command("""{"type":"start-calibration","trackerId":1}""").ok)
		raw.dispatchImuSample(rotation = Quaternion.IDENTITY, magnetometer = Vector3(100f, 200f, 300f))
		val running = session.trackerStatus(1)
		assertEquals(GuidedCalibrationResult.RUNNING, running.guided)
		// The preview: one orientation is far too few
		val preview = assertNotNull(running.guidedFit)
		assertFalse(preview.ok)
		assertEquals(MagFitProblem.TOO_FEW_ORIENTATIONS, preview.problem)
		// No orientation has its 3 samples yet
		assertEquals(0.0, running.calibrationProgress)

		// Done answers ok: the calibration ended, the status says how
		val finished = command("""{"type":"finish-calibration","trackerId":1,"id":4}""")
		assertTrue(finished.ok, "finish: ${finished.error}")
		assertEquals(4, finished.id)
		assertEquals("finish-calibration", finished.command)
		val failed = session.trackerStatus(1)
		assertEquals(GuidedCalibrationResult.FAILED, failed.guided)
		assertEquals(MagFitProblem.TOO_FEW_ORIENTATIONS, failed.guidedFit?.problem)
		assertNull(failed.calibration)
		assertEquals(MagUiState.UNCALIBRATED, failed.state)
		assertTrue("\"guidedFit\":{\"ok\":false,\"residual\":null,\"problem\":\"TOO_FEW_ORIENTATIONS\"}" in session.statusJson(), session.statusJson())

		assertEquals("NOT_CALIBRATING", command("""{"type":"finish-calibration","trackerId":1}""").error)
		assertEquals("NOT_SERVER_FUSED", command("""{"type":"finish-calibration","trackerId":2}""").error)
		assertEquals("UNKNOWN_TRACKER", command("""{"type":"finish-calibration","trackerId":99}""").error)
		assertEquals("BAD_REQUEST", command("""{"type":"finish-calibration"}""").error)
	}

	@Test
	fun doneSavesTheCalibrationToDevicesConfig() = runTest {
		val config = buildTestAppConfig(backgroundScope)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		val tracker = buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.DISABLED)
		runCurrent()
		val session = MagnetometerChannelSession(appContext)
		assertTrue(assertNotNull(session.handle("""{"type":"start-calibration","trackerId":1}""")).ok)

		// The user turns the tracker in hand (simulated time) until the preview is sane
		val runner = SimulationRunner(SimulatedTracker(seed = 31), tracker.magnetometer)
		while (session.trackerStatus(1).guidedFit?.ok != true) {
			runner.run(1.0)
			assertTrue(runner.tracker.time < 60.0, "no sane fit")
		}
		val running = session.trackerStatus(1)
		assertEquals(GuidedCalibrationResult.RUNNING, running.guided)
		assertTrue(assertNotNull(running.guidedFit?.residual) < 0.05)
		assertNull(running.calibration)

		assertTrue(assertNotNull(session.handle("""{"type":"finish-calibration","trackerId":1}""")).ok)
		runCurrent()
		val done = session.trackerStatus(1)
		assertEquals(GuidedCalibrationResult.SUCCEEDED, done.guided)
		val saved = assertNotNull(tracker.context.state.value.hostMag.calibration)
		assertEquals(saved.residual, assertNotNull(done.calibration).residual, 1e-4)
		assertEquals(saved, config.devices.context.state.value.trackers[hardwareIdOf(1)]?.magCalibration)
	}

	@Test
	fun clearedCalibrationIsRemovedFromDevicesConfig() = runTest {
		val storage = MemoryStorage()
		val devices = DevicesConfig.create(backgroundScope, storage)
		devices.context.dispatch(DevicesConfigActions.UpdateTracker(hardwareIdOf(1)) { copy(magCalibration = CALIBRATION, hostMagEnabled = true) })
		devices.flush()
		assertNotNull(jsonConfig.decodeFromString(DevicesConfigState.serializer(), storage.files.getValue(DEVICES_CONFIG_PATH)).trackers[hardwareIdOf(1)]?.magCalibration)

		val base = buildTestAppConfig(backgroundScope)
		val config = AppConfig(base.globalConfig, base.userConfig, base.settings, devices, storage)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		val tracker = buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.DISABLED)
		runCurrent()
		// Restored from the config into the state and the fusion
		assertEquals(CALIBRATION, tracker.context.state.value.hostMag.calibration)
		val session = MagnetometerChannelSession(appContext)
		assertEquals(CALIBRATION.residual, session.trackerStatus(1).calibration?.residual)

		val cleared = assertNotNull(session.handle("""{"type":"clear-calibration","trackerId":1}"""))
		assertTrue(cleared.ok)
		runCurrent()
		assertNull(tracker.context.state.value.hostMag.calibration)
		assertNull(tracker.magnetometer.status.calibration)
		assertNull(session.trackerStatus(1).calibration)
		assertNull(devices.context.state.value.trackers[hardwareIdOf(1)]?.magCalibration)
		// The tracker's other settings stay
		assertEquals(true, devices.context.state.value.trackers[hardwareIdOf(1)]?.hostMagEnabled)

		devices.flush()
		val file = storage.files.getValue(DEVICES_CONFIG_PATH)
		val stored = jsonConfig.decodeFromString(DevicesConfigState.serializer(), file).trackers[hardwareIdOf(1)]
		assertNotNull(stored)
		assertNull(stored.magCalibration)
		assertTrue("\"magCalibration\": null" in file, file)
	}

	@Test
	fun calibrationOfANonStreamingTrackerCanBeCleared() = runTest {
		// A tracker whose magnetometer was not found this time: reports none, still has a calibration
		val config = buildTestAppConfig(backgroundScope)
		config.devices.context.dispatch(DevicesConfigActions.UpdateTracker(hardwareIdOf(1)) { copy(magCalibration = CALIBRATION) })
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.NOT_SUPPORTED)
		runCurrent()
		val session = MagnetometerChannelSession(appContext)
		assertTrue(assertNotNull(session.handle("""{"type":"clear-calibration","trackerId":1}""")).ok)
		runCurrent()
		assertNull(config.devices.context.state.value.trackers[hardwareIdOf(1)]?.magCalibration)
		assertEquals("NOT_SERVER_FUSED", session.handle("""{"type":"clear-calibration","trackerId":1}""")?.error)
	}

	@Test
	fun sensitivityIsStoredAndAppliedToEveryTrackerLive() = runTest {
		val config = buildTestAppConfig(backgroundScope)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		val trackers = (1..3).map { buildTracker(backgroundScope, appContext, it, MagnetometerStatus.DISABLED) }
		runCurrent()
		trackers.forEach { assertEquals(0.5, it.magnetometer.settings.sensitivity) }
		val session = MagnetometerChannelSession(appContext)

		assertTrue(assertNotNull(session.handle("""{"type":"set-sensitivity","value":0.8}""")).ok)
		runCurrent()
		assertEquals(0.8f, config.settings.context.state.value.data.trackersConfig.magSensitivity)
		assertEquals(0.8, session.status().sensitivity, 1e-6)
		trackers.forEach { assertEquals(0.8, it.magnetometer.settings.sensitivity, 1e-6) }

		// Clamped to the range; garbage refused
		assertTrue(assertNotNull(session.handle("""{"type":"set-sensitivity","value":3}""")).ok)
		runCurrent()
		trackers.forEach { assertEquals(1.0, it.magnetometer.settings.sensitivity) }
		assertEquals("BAD_REQUEST", session.handle("""{"type":"set-sensitivity","value":"high"}""")?.error)

		// A tracker connecting later starts with the stored value
		val late = buildTracker(backgroundScope, appContext, 4, MagnetometerStatus.DISABLED)
		runCurrent()
		assertEquals(1.0, late.magnetometer.settings.sensitivity)
	}

	@Test
	fun subscribedTrackersGetCalibrationDetail() = runTest {
		val config = buildTestAppConfig(backgroundScope)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		val raw = buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.DISABLED)
		buildTracker(backgroundScope, appContext, 2, MagnetometerStatus.DISABLED)
		runCurrent()
		raw.dispatchImuSample(rotation = Quaternion.rotationAroundXAxis(0.5f), magnetometer = Vector3(100f, 200f, 300f))
		val session = MagnetometerChannelSession(appContext)
		assertNull(session.handle("""{"type":"subscribe","trackerIds":[1]}"""))
		val detail = assertNotNull(session.trackerStatus(1).detail)
		assertEquals(26, detail.bins.size)
		assertEquals(detail.samples, detail.bins.sum())
		assertEquals(3, assertNotNull(detail.up).size)
		assertNull(session.trackerStatus(2).detail)
		assertNull(session.handle("""{"type":"subscribe","trackerIds":[]}"""))
		assertNull(session.trackerStatus(1).detail)
	}

	@Test
	fun channelSendsHelloStatusAndAnswers() = runTest {
		val config = buildTestAppConfig(backgroundScope)
		val appContext = buildAppContext(buildTestVrServer(backgroundScope), config)
		buildTracker(backgroundScope, appContext, 1, MagnetometerStatus.DISABLED)
		runCurrent()
		val incoming = Channel<String>(Channel.UNLIMITED)
		val sent = mutableListOf<String>()
		val job = launch { runMagnetometerChannel(appContext, incoming.consumeAsFlow(), send = { sent += it }) }
		runCurrent()
		fun types() = sent.map { channelJson.parseToJsonElement(it).jsonObject["type"]?.jsonPrimitive?.content }
		assertEquals(listOf("hello", "status"), types())

		// Unchanged: nothing more until the keepalive
		testScheduler.advanceTimeBy(1000)
		runCurrent()
		assertEquals(2, sent.size)

		// A command is answered, and the changed status follows at once
		incoming.send("""{"type":"set-sensitivity","value":0.25,"id":3}""")
		runCurrent()
		assertEquals(listOf("hello", "status", "result", "status"), types())
		assertTrue("\"sensitivity\":0.25" in sent.last(), sent.last())

		incoming.close()
		job.join()
	}
}
