package dev.slimevr.magnetometer

import dev.slimevr.AppContextProvider
import dev.slimevr.config.DEFAULT_MAG_SENSITIVITY
import dev.slimevr.config.SettingsActions
import dev.slimevr.logging.AppLogger
import dev.slimevr.tracker.MagCommandError
import dev.slimevr.tracker.Tracker
import dev.slimevr.tracker.cancelMagCalibration
import dev.slimevr.tracker.clearMagCalibration
import dev.slimevr.tracker.finishMagCalibration
import dev.slimevr.tracker.startMagCalibration
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.math.roundToLong
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TimeSource

/*
 * A small JSON side channel for this fork's magnetometer user interface. The SolarXR protocol
 * has no messages for it, and extending it would mean forking the protocol repository and
 * regenerating its bindings at every upstream update. The channel is served by the SolarXR
 * WebSocket server itself (port 21110, path MAGNETOMETER_CHANNEL_PATH), so the GUI reaches it
 * wherever it reaches the server. Messages: messages.kt; documentation: docs/fork/MAGNETOMETER.md.
 */

/** Path of the channel on the SolarXR WebSocket server. */
const val MAGNETOMETER_CHANNEL_PATH = "/magnet-slime/magnetometer"

/** How often the status is checked for changes... */
private val STATUS_INTERVAL = 250.milliseconds

/** ...and while the client watches a tracker's calibration (the orientation sphere moves). */
private val DETAIL_INTERVAL = 100.milliseconds

/** An unchanged status is sent again after this long. */
private val KEEPALIVE = 2.seconds

/**
 * One client of the channel: builds its status messages and runs its commands. Transport
 * agnostic, see [runMagnetometerChannel].
 */
class MagnetometerChannelSession(private val appContext: AppContextProvider) {
	/** Trackers the client shows the calibration details of. */
	@Volatile
	var subscribed: Set<Int> = emptySet()
		private set

	fun hello(): MagHelloMessage = helloMessage(DEFAULT_MAG_SENSITIVITY.toDouble())

	fun status(): MagStatusMessage {
		val trackersConfig = appContext.config.settings.context.state.value.data.trackersConfig
		val detail = subscribed
		val trackers = appContext.server.context.state.value.trackers.values
			.filter { reportsMagnetometer(it.context.state.value) }
			.sortedBy { it.context.state.value.id }
			.map { trackerMagStatus(it, detail = it.context.state.value.id in detail) }
		return MagStatusMessage(
			globalEnabled = trackersConfig.globalMagEnabled,
			// Stored as a float: 0.55f would read 0.550000011920929
			sensitivity = (trackersConfig.magSensitivity.toDouble() * 1000).roundToLong() / 1000.0,
			trackers = trackers,
		)
	}

	fun helloJson(): String = channelJson.encodeToString(MagHelloMessage.serializer(), hello())

	fun statusJson(): String = channelJson.encodeToString(MagStatusMessage.serializer(), status())

	/** Runs one client message; returns the answer to send, if any. */
	suspend fun handle(text: String): MagResultMessage? {
		val message = try {
			channelJson.parseToJsonElement(text).jsonObject
		} catch (_: IllegalArgumentException) {
			return MagResultMessage(id = null, command = "", trackerId = null, ok = false, error = BAD_REQUEST)
		}
		val type = message.string("type") ?: ""
		val id = message.int("id")
		val trackerId = message.int("trackerId")
		fun result(error: String?) = MagResultMessage(id = id, command = type, trackerId = trackerId, ok = error == null, error = error)

		suspend fun onTracker(command: suspend (Tracker) -> MagCommandError?): MagResultMessage {
			if (trackerId == null) return result(BAD_REQUEST)
			val tracker = appContext.server.getTracker(trackerId) ?: return result(UNKNOWN_TRACKER)
			return result(command(tracker)?.name)
		}

		return when (type) {
			"subscribe" -> {
				subscribed = try {
					message["trackerIds"]?.jsonArray?.mapNotNull { it.jsonPrimitive.intOrNull }?.toSet() ?: emptySet()
				} catch (_: IllegalArgumentException) {
					return result(BAD_REQUEST)
				}
				null
			}

			"start-calibration" -> onTracker { it.startMagCalibration() }

			"finish-calibration" -> onTracker { it.finishMagCalibration() }

			"cancel-calibration" -> onTracker { it.cancelMagCalibration() }

			"clear-calibration" -> onTracker { it.clearMagCalibration() }

			"set-sensitivity" -> {
				val value = message.double("value")?.takeIf { it.isFinite() } ?: return result(BAD_REQUEST)
				val sensitivity = value.coerceIn(0.0, 1.0).toFloat()
				appContext.config.settings.context.dispatch(
					SettingsActions.Update { copy(trackersConfig = trackersConfig.copy(magSensitivity = sensitivity)) },
				)
				result(null)
			}

			else -> result(BAD_REQUEST)
		}
	}

	private fun JsonObject.string(key: String) = try {
		get(key)?.jsonPrimitive?.contentOrNull
	} catch (_: IllegalArgumentException) {
		null
	}

	private fun JsonObject.int(key: String) = try {
		get(key)?.jsonPrimitive?.intOrNull
	} catch (_: IllegalArgumentException) {
		null
	}

	private fun JsonObject.double(key: String) = try {
		get(key)?.jsonPrimitive?.doubleOrNull
	} catch (_: IllegalArgumentException) {
		null
	}

	companion object {
		const val BAD_REQUEST = "BAD_REQUEST"
		const val UNKNOWN_TRACKER = "UNKNOWN_TRACKER"
	}
}

/**
 * Serves one client of the magnetometer channel until [incoming] ends: sends the hello, then the
 * status whenever it changes (checked a few times per second) and the answers to the commands.
 */
suspend fun runMagnetometerChannel(
	appContext: AppContextProvider,
	incoming: Flow<String>,
	send: suspend (String) -> Unit,
	statusInterval: Duration = STATUS_INTERVAL,
	detailInterval: Duration = DETAIL_INTERVAL,
) = coroutineScope {
	val session = MagnetometerChannelSession(appContext)
	val sendLock = Mutex()
	// Wakes the status sender at once after a command
	val wake = Channel<Unit>(Channel.CONFLATED)

	suspend fun emit(text: String) = sendLock.withLock { send(text) }

	AppLogger.ipc.info("[Magnetometer channel] Connected")
	emit(session.helloJson())
	val sender = launch {
		var last = ""
		var lastSent = TimeSource.Monotonic.markNow()
		while (true) {
			val text = session.statusJson()
			if (text != last || lastSent.elapsedNow() >= KEEPALIVE) {
				try {
					emit(text)
				} catch (e: CancellationException) {
					throw e
				} catch (_: Exception) {
					// The connection is closing: incoming ends too
					break
				}
				last = text
				lastSent = TimeSource.Monotonic.markNow()
			}
			withTimeoutOrNull(if (session.subscribed.isEmpty()) statusInterval else detailInterval) { wake.receive() }
		}
	}
	try {
		incoming.collect { text ->
			session.handle(text)?.let { emit(channelJson.encodeToString(MagResultMessage.serializer(), it)) }
			wake.trySend(Unit)
		}
	} finally {
		sender.cancel()
		withContext(NonCancellable) { AppLogger.ipc.info("[Magnetometer channel] Disconnected") }
	}
}
