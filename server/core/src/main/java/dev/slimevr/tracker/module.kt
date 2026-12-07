package dev.slimevr.tracker

import dev.slimevr.AppContextProvider
import dev.slimevr.config.Settings
import dev.slimevr.context.Behaviour
import dev.slimevr.context.Context
import dev.slimevr.context.debug.DiffStyle
import dev.slimevr.context.debug.LoggingMiddleware
import dev.slimevr.math.angle.Angle
import dev.slimevr.tracker.behaviours.TrackerAssignmentConflictBehaviour
import dev.slimevr.tracker.behaviours.TrackerConfigBehaviour
import dev.slimevr.tracker.behaviours.TrackerDefaultMountingOrientationBehaviour
import dev.slimevr.tracker.behaviours.TrackerMagnetometerBehaviour
import dev.slimevr.tracker.behaviours.TrackerMotionDetectionBehaviour
import dev.slimevr.tracker.behaviours.TrackerRotationRefreshBehaviour
import dev.slimevr.tracker.behaviours.TrackerStaleCalibrationBehaviour
import dev.slimevr.tracker.behaviours.TrackerStayAlignedBehaviour
import dev.slimevr.tracker.behaviours.TrackerToSkeletonBehaviour
import dev.slimevr.tracker.behaviours.TrackerTpsBehaviour
import dev.slimevr.tracker.behaviours.TrackerYawResetSmoothingBehaviour
import dev.slimevr.tracker.magnetometer.HostMagStatus
import dev.slimevr.tracker.magnetometer.MagHeadingSettings
import dev.slimevr.tracker.magnetometer.TrackerMagnetometer
import dev.slimevr.util.isActive
import io.github.axisangles.ktmath.Quaternion
import io.github.axisangles.ktmath.Vector3
import kotlinx.coroutines.CoroutineScope
import solarxr_protocol.datatypes.BodyPart
import solarxr_protocol.datatypes.DeviceOrigin
import solarxr_protocol.datatypes.MagnetometerStatus
import solarxr_protocol.datatypes.MountingMethod
import solarxr_protocol.datatypes.TrackerStatus
import solarxr_protocol.datatypes.hardware_info.ImuType
import solarxr_protocol.rpc.ResetType
import kotlin.time.Duration

// A tracker is initialized as ROTATING to prevent Stay Aligned from running immediately.
enum class Motion {
	ROTATING,
	RESTING,
	STARTED_ROTATING,
}

data class YawResetSmoothing(
	val from: HeadingCorrection,
	val to: HeadingCorrection,
	val duration: Duration,
)

data class StayAlignedData(
	// Whether stay aligned is enabled
	val enabled: Boolean = false,
	// Rotation of the tracker when it started resting
	val lockedRotation: Quaternion? = null,
	// Yaw correction to apply to the tracker's rotation
	val yawCorrection: Angle = Angle.ZERO,
)

data class TrackerState(
	val id: Int,
	val deviceId: Int,
	val origin: DeviceOrigin,
	val driverName: String?,
	val hardwareId: String,
	val name: String,
	val imuType: ImuType?,
	val bodyPart: BodyPart?,
	/** The default body part given by e.g. driver, VMC, etc. */
	val intendedBodyPart: BodyPart?,
	val boneOffsets: Map<BodyPart, Vector3>,
	val customName: String?,
	val lastMountingMethod: MountingMethod,
	val mountingOrientation: HeadingAlignment,
	val lastReference: Quaternion?,
	val sessionCalibration: SessionCalibration,
	val rawRotation: RawRotation,
	val rotation: CalibratedRotation,
	val rotationDirty: Boolean,
	val rawAcceleration: RawAcceleration?,
	val acceleration: CalibratedAcceleration?,
	val rawMagnetometer: Vector3,
	val rawPosition: Vector3?,
	val position: Vector3?,
	val imuTemp: Float?,
	val accumulatedTicks: UShort,
	val tps: UShort,
	val status: TrackerStatus,
	val completedRestCalibration: Boolean?,
	val magStatus: MagnetometerStatus,
	val motion: Motion,
	val yawResetSmoothing: YawResetSmoothing?,
	val stayAlignedData: StayAlignedData,
	val pendingSkeletonResets: List<ResetType> = emptyList(),
	val needsFullReset: Boolean = false,
	val needsMountingReset: Boolean = false,
	/**
	 * Magnetometer status as the tracker reports it ([magStatus] is the effective one). DISABLED
	 * means the tracker streams it without using it: the server fuses it ([hostMag]).
	 */
	val firmwareMagStatus: MagnetometerStatus = MagnetometerStatus.NOT_SUPPORTED,
	/** Server-side magnetometer fusion, for trackers that send raw samples without using them. */
	val hostMag: HostMagStatus = HostMagStatus(),
	/** The user's choice for this tracker's server-side fusion; null: not chosen (on). */
	val hostMagChoice: Boolean? = null,
	/** The global magnetometer setting, mirrored here like [StayAlignedData.enabled]. */
	val globalMagEnabled: Boolean = false,
) {
	val fromVR = origin == DeviceOrigin.DRIVER || origin == DeviceOrigin.VRC
	val isHmd = fromVR && intendedBodyPart == BodyPart.HEAD
	val isController = fromVR && (intendedBodyPart == BodyPart.LEFT_HAND || intendedBodyPart == BodyPart.RIGHT_HAND)

	/** Indicates if the tracker is a reliable reference for aligning other trackers. */
	val isReliableReference = isHmd || isController || origin == DeviceOrigin.VMC
	val isAssignedReliableReference = isReliableReference && bodyPart == intendedBodyPart

	/** The firmware streams the magnetometer without using it, so the server can fuse it. */
	val hostMagCapable get() = firmwareMagStatus == MagnetometerStatus.DISABLED

	/** The server fuses this tracker's magnetometer (enabled for it, firmware streams raw samples). */
	val hostMagEnabled get() = hostMagCapable && magStatus == MagnetometerStatus.ENABLED

	/**
	 * The tracker's heading is held by a magnetometer, on the tracker or on the server, so it does
	 * not drift and needs no drift correction of its own (Stay Aligned).
	 */
	val headingFromMagnetometer
		get() = when {
			hostMagCapable -> hostMagEnabled && hostMag.phase.locksHeading

			// Fused on the tracker; unknown until the firmware has reported it
			origin == DeviceOrigin.HID -> firmwareMagStatus == MagnetometerStatus.ENABLED

			else -> magStatus == MagnetometerStatus.ENABLED
		}
}

fun List<TrackerState>.getFirstActiveFor(bodyPart: BodyPart): TrackerState? = this.firstOrNull { it.bodyPart == bodyPart && it.status.isActive() }

fun List<TrackerState>.getAllActiveFor(bodyParts: List<BodyPart>): List<TrackerState> = this.filter { it.bodyPart in bodyParts && it.status.isActive() }

sealed interface TrackerActions {
	data class Update(val transform: TrackerState.() -> TrackerState) : TrackerActions
	data class SetMagStatus(val status: MagnetometerStatus) : TrackerActions

	/**
	 * The firmware reported its magnetometer status (HID), or a tracker started streaming raw
	 * magnetometer samples ([MagnetometerStatus.DISABLED]: present, not used by the tracker).
	 */
	data class SetFirmwareMagStatus(val status: MagnetometerStatus) : TrackerActions
	data class SetHostMagStatus(val status: HostMagStatus) : TrackerActions

	/** The user's per-tracker choice for the server-side fusion. */
	data class SetHostMagChoice(val enabled: Boolean?) : TrackerActions
	data class SetGlobalMagEnabled(val enabled: Boolean) : TrackerActions
	data class SetStatus(val status: TrackerStatus) : TrackerActions
	data class SetDriverName(val driverName: String?) : TrackerActions
	data class SetRotation(val rotation: Quaternion? = null, val acceleration: Vector3? = null, val magnetometer: Vector3? = null, val position: Vector3? = null, val increaseTps: Boolean = true) : TrackerActions
	data class SetMountingOrientation(val mountingOrientation: HeadingAlignment) : TrackerActions
	data class FullReset(val referenceRotation: Quaternion?, val resetHmdAttitude: Boolean = false) : TrackerActions
	data class YawReset(val referenceRotation: Quaternion?, val smoothTime: Duration = Duration.ZERO) : TrackerActions
	data class TickYawResetSmoothing(val heading: HeadingCorrection, val done: Boolean) : TrackerActions
	data class PoseMountingReset(val referenceRotation: Quaternion?, val yawOffset: Float) : TrackerActions
	data object ClearMountingReset : TrackerActions
	data class MarkCalibrationStale(val mounting: Boolean) : TrackerActions
	data class ClearPendingSkeletonResets(val count: Int) : TrackerActions
	data class SetMotion(val motion: Motion) : TrackerActions
	data class SetYawCorrection(val yawCorrection: Angle) : TrackerActions
	data class SetStayAlignedEnabled(val enabled: Boolean) : TrackerActions
	data class SetStepMounting(val headingAlignment: HeadingAlignment) : TrackerActions
}

typealias TrackerContext = Context<TrackerState, TrackerActions>
typealias TrackerBehaviour = Behaviour<Tracker>

class Tracker(
	val context: TrackerContext,
	val appContext: AppContextProvider,
	val settings: Settings,
	/** Server-side magnetometer fusion; fed by the inputs through [dispatchImuSample]. */
	val magnetometer: TrackerMagnetometer = TrackerMagnetometer(),
) {
	fun startObserving() = context.observeAll(this)

	companion object {
		fun create(
			scope: CoroutineScope,
			id: Int,
			name: String = "Tracker #$id",
			bodyPart: BodyPart? = null,
			intendedBodyPart: BodyPart? = null,
			intendedBoneOffset: Vector3? = null,
			deviceId: Int,
			imuType: ImuType? = null,
			hardwareId: String,
			origin: DeviceOrigin,
			driverName: String? = null,
			appContext: AppContextProvider,
		): Tracker {
			val settings = appContext.config.settings
			val devices = appContext.config.devices
			val trackerConfigs = devices.context.state.value.trackers
			val savedConfig = trackerConfigs[hardwareId]
			val baseState = DEFAULT_STATE.copy(
				id = id,
				deviceId = deviceId,
				origin = origin,
				driverName = driverName,
				hardwareId = hardwareId,
				name = name,
				imuType = imuType,
				bodyPart = bodyPart,
				intendedBodyPart = intendedBodyPart,
				boneOffsets = intendedBodyPart?.let { part -> intendedBoneOffset?.let { offset -> mapOf(part to offset) } } ?: emptyMap(),
				stayAlignedData = DEFAULT_STATE.stayAlignedData.copy(enabled = settings.context.state.value.data.stayAlignedConfig.enabled),
				globalMagEnabled = settings.context.state.value.data.trackersConfig.globalMagEnabled,
			)
			val trackerState = if (savedConfig != null) {
				TrackerConfigBehaviour.restoreFromConfig(baseState, savedConfig, settings.context.state.value.data.resetsConfig.saveMountingReset)
			} else {
				baseState
			}

			val behaviours = listOf(
				TrackerRotationRefreshBehaviour(),
				TrackerTpsBehaviour(),
				TrackerAssignmentConflictBehaviour(),
				TrackerYawResetSmoothingBehaviour(),
				TrackerDefaultMountingOrientationBehaviour(),
				TrackerStaleCalibrationBehaviour(),
				TrackerConfigBehaviour(devices, hardwareId),
				TrackerMotionDetectionBehaviour(),
				TrackerToSkeletonBehaviour(),
				TrackerStayAlignedBehaviour(settings, appContext.config.userConfig),
				TrackerMagnetometerBehaviour(settings),
			)
			val context = Context.create(
				initialState = trackerState,
				scope = scope,
				reducer = ::reduce,
				behaviours = behaviours,
				debugMiddleware = LoggingMiddleware(diffStyle = DiffStyle.MULTILINE),
				name = "Tracker[$hardwareId]",
			)
			val magnetometer = TrackerMagnetometer(
				initialCalibration = trackerState.hostMag.calibration,
				settings = MagHeadingSettings(sensitivity = settings.context.state.value.data.trackersConfig.magSensitivity.toDouble()),
			)
			val tracker = Tracker(context = context, appContext, settings, magnetometer)
			tracker.startObserving()
			return tracker
		}

		val DEFAULT_STATE = TrackerState(
			id = 0,
			deviceId = 0,
			origin = DeviceOrigin.UDP,
			driverName = null,
			hardwareId = "defaultHardwareId",
			name = "defaultTracker",
			imuType = null,
			bodyPart = null,
			intendedBodyPart = null,
			boneOffsets = emptyMap(),
			customName = null,
			lastMountingMethod = MountingMethod.MANUAL,
			mountingOrientation = Quaternion.IDENTITY,
			lastReference = Quaternion.IDENTITY,
			sessionCalibration = SessionCalibration(),
			rawRotation = Quaternion.IDENTITY,
			rotation = Quaternion.IDENTITY,
			rotationDirty = false,
			rawAcceleration = null,
			acceleration = null,
			rawMagnetometer = Vector3.ZERO,
			rawPosition = null,
			position = null,
			imuTemp = null,
			accumulatedTicks = 0u,
			tps = 0u,
			status = TrackerStatus.DISCONNECTED,
			completedRestCalibration = null,
			magStatus = MagnetometerStatus.NOT_SUPPORTED,
			motion = Motion.ROTATING,
			yawResetSmoothing = null,
			stayAlignedData = StayAlignedData(),
		)
	}
}
