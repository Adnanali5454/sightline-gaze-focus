import Foundation

/// What kind of camera a device is, for labels and for deciding what "built-in" means.
public enum CameraDeviceKind: String, Codable, Sendable, CaseIterable {
    /// The Mac's own FaceTime camera (unusable while a laptop's lid is closed).
    case builtIn
    /// An iPhone used through Continuity Camera.
    case continuity
    /// A USB/Thunderbolt camera, including a display's built-in camera (for example Studio Display).
    case external
    case other
}

/// A camera as the rest of Sightline sees it: identity and labels only, safe to keep and pass anywhere.
///
/// `uniqueID` is AVCaptureDevice.uniqueID. It is stable for the built-in camera; for USB (UVC) cameras it
/// encodes the USB port, so the same webcam on another port gets a different id (Apple DTS). Calibrations
/// keyed by camera should also remember `modelID` and `name`.
public struct CameraDeviceInfo: Codable, Sendable, Hashable, Identifiable {
    /// AVCaptureDevice.uniqueID.
    public var uniqueID: String
    /// AVCaptureDevice.modelID (for example "FaceTime HD Camera"); stable across USB ports.
    public var modelID: String
    /// AVCaptureDevice.localizedName, for display.
    public var name: String
    public var kind: CameraDeviceKind

    /// `uniqueID`, for SwiftUI lists.
    public var id: String { uniqueID }

    public init(uniqueID: String, modelID: String, name: String, kind: CameraDeviceKind) {
        self.uniqueID = uniqueID
        self.modelID = modelID
        self.name = name
        self.kind = kind
    }
}

/// Camera permission (TCC) state, mirroring AVAuthorizationStatus.
public enum CameraAuthorization: String, Codable, Sendable, CaseIterable {
    /// The user has not been asked yet. Sightline never opens the camera in this state (opening it would
    /// show the prompt outside onboarding).
    case notDetermined
    case authorized
    case denied
    /// Blocked by a device-management profile or parental controls.
    case restricted
}

/// Why a camera that Sightline wants to use cannot run.
public enum CameraUnavailableReason: String, Codable, Sendable, CaseIterable {
    /// The device reports it is suspended (for example a privacy shutter).
    case suspended
    /// The chosen camera is not connected.
    case disconnected
    /// The laptop lid is closed, so the built-in camera cannot see the user.
    case lidClosed
    /// Another app or process is holding the camera.
    case lockedByOther
}

/// Why Sightline itself keeps a wanted camera off. Declared in display priority order: when several apply,
/// the status shows the first one.
public enum CameraStopReason: String, Codable, Sendable, CaseIterable {
    /// The system is going to sleep, or the displays are asleep.
    case sleep
    /// The screen is locked, the screensaver runs, or the login session is inactive.
    case lock
    /// The user paused tracking.
    case pause
    /// Keyboard and pointer are on another Mac (Universal Control); Sightline cannot act, so the camera rests.
    case remote
}

/// What went wrong the last time the camera failed, used for status and diagnostics.
public enum CameraFailure: String, Codable, Sendable, CaseIterable {
    /// Configuring the session or `startRunning` failed.
    case startFailed
    /// The session started but no frame arrived within the first-frame timeout.
    case noFirstFrame
    /// Frames stopped arriving while running.
    case stalled
    /// The system stopped the session without Sightline asking.
    case stoppedUnexpectedly
    /// AVCaptureSession posted a runtime error.
    case runtimeError
    /// Another app or process holds the device (or the error codes say so).
    case lockedByOther
    /// The session stayed interrupted longer than the interruption timeout.
    case interruptedTooLong
    /// The image stayed black; the camera was restarted once.
    case blackImage
}

/// The camera's availability as shown to the user and used by the runtime.
public enum CameraState: Sendable, Equatable, CustomStringConvertible {
    /// Not requested (tracking not started).
    case off
    /// Camera permission is missing (see `CameraStatus.authorization`).
    case unauthorized
    /// This Mac has no camera at all right now.
    case noDevice
    case unavailable(CameraUnavailableReason)
    /// Starting, or waiting to retry after a start error; `attempt` counts consecutive tries (1 = first).
    case starting(attempt: Int)
    /// Frames are arriving.
    case running
    /// The camera stopped delivering frames; a restart is scheduled (see `CameraStatus.retryAt`).
    case stalled
    /// Frames arrive but the image is black (lens covered, shutter closed, or a broken stream).
    case black
    /// Sightline stopped the camera on purpose.
    case stoppedBySystem(CameraStopReason)

    /// True when frames are flowing (running or black): the camera light is on.
    public var isDeliveringFrames: Bool {
        switch self {
        case .running, .black: return true
        default: return false
        }
    }

    public var description: String {
        switch self {
        case .off: return "off"
        case .unauthorized: return "unauthorized"
        case .noDevice: return "noDevice"
        case .unavailable(let reason): return "unavailable(\(reason.rawValue))"
        case .starting(let attempt): return "starting(\(attempt))"
        case .running: return "running"
        case .stalled: return "stalled"
        case .black: return "black"
        case .stoppedBySystem(let reason): return "stoppedBySystem(\(reason.rawValue))"
        }
    }
}

/// Snapshot of the camera for the runtime and the UI. A value: read it from any thread.
public struct CameraStatus: Sendable, Equatable {
    /// What to show: off, running, unavailable and why, retrying...
    public var state: CameraState
    /// Camera permission.
    public var authorization: CameraAuthorization
    /// The camera Sightline is using or trying to use, if one was resolved.
    public var device: CameraDeviceInfo?
    /// The uniqueID the runtime asked for (nil = the built-in camera).
    public var preferredUniqueID: String?
    /// `device` is the built-in camera standing in for a preferred camera that is not connected. Calibrations
    /// are per camera, so the runtime should select the calibration by `device`, not by the preference.
    public var isUsingFallbackDevice: Bool
    /// AVCaptureSession.isRunning: the camera (and its green light) is on.
    public var isSessionRunning: Bool
    /// When the next automatic restart is due (uptime), while waiting after a failure.
    public var retryAt: Timestamp?
    /// Failures since the camera last ran healthily for 10 s.
    public var consecutiveFailures: Int
    /// The most recent failure, for diagnostics.
    public var lastFailure: CameraFailure?
    /// Center Stage is reframing the image (it is forced off at startup; this should stay false).
    public var centerStageActive: Bool
    /// A Reactions effect is being rendered into the stream; frames are skipped meanwhile.
    public var reactionEffectInProgress: Bool
    /// Another app is using the same camera (macOS cameras are shared; this alone is not an error).
    public var inUseByAnotherApplication: Bool
    /// The software frame-rate target (15 normally, 5 when idle).
    public var targetFPS: Double

    public init(
        state: CameraState = .off, authorization: CameraAuthorization = .notDetermined, device: CameraDeviceInfo? = nil,
        preferredUniqueID: String? = nil, isUsingFallbackDevice: Bool = false, isSessionRunning: Bool = false,
        retryAt: Timestamp? = nil, consecutiveFailures: Int = 0, lastFailure: CameraFailure? = nil,
        centerStageActive: Bool = false, reactionEffectInProgress: Bool = false,
        inUseByAnotherApplication: Bool = false, targetFPS: Double = 15
    ) {
        self.state = state
        self.authorization = authorization
        self.device = device
        self.preferredUniqueID = preferredUniqueID
        self.isUsingFallbackDevice = isUsingFallbackDevice
        self.isSessionRunning = isSessionRunning
        self.retryAt = retryAt
        self.consecutiveFailures = consecutiveFailures
        self.lastFailure = lastFailure
        self.centerStageActive = centerStageActive
        self.reactionEffectInProgress = reactionEffectInProgress
        self.inUseByAnotherApplication = inUseByAnotherApplication
        self.targetFPS = targetFPS
    }
}

/// The capture format in use, for diagnostics and for pinning capture geometry to a calibration.
public struct CaptureFormatInfo: Codable, Sendable, Equatable {
    /// Device format dimensions (buffers may differ if another app changes the shared format; every
    /// FrameObservation carries the real buffer size).
    public var width: Int
    /// See `width`.
    public var height: Int
    /// FourCC of the device format, e.g. "420v".
    public var devicePixelFormat: String
    /// FourCC requested from the video data output, e.g. "420v"; nil when the default was kept.
    public var outputPixelFormat: String?
    /// Frame-rate range of the device format that was chosen.
    public var minFPS: Double
    /// See `minFPS`.
    public var maxFPS: Double
    /// Rate requested from the hardware (connection-level minimum frame duration).
    public var captureFPS: Double
    /// Which FormatSelector rule picked the format ("kept" when the device's own format was kept).
    public var selection: String
    /// The analysed buffers are mirrored (should always be false: mirroring is pinned off).
    public var videoMirrored: Bool

    public init(width: Int, height: Int, devicePixelFormat: String, outputPixelFormat: String?, minFPS: Double,
                maxFPS: Double, captureFPS: Double, selection: String, videoMirrored: Bool = false) {
        self.width = width
        self.height = height
        self.devicePixelFormat = devicePixelFormat
        self.outputPixelFormat = outputPixelFormat
        self.minFPS = minFPS
        self.maxFPS = maxFPS
        self.captureFPS = captureFPS
        self.selection = selection
        self.videoMirrored = videoMirrored
    }
}

/// Running capture statistics. A value: read it from any thread.
public struct CaptureStats: Sendable, Equatable {
    /// Frames per second arriving from the camera (after drops), over the last couple of seconds.
    public var deliveredFPS: Double = 0
    /// Frames per second accepted by the frame gate and analysed.
    public var processedFPS: Double = 0
    /// Frames received from the camera since launch.
    public var deliveredFrames = 0
    /// Frames the gate accepted since launch (analysed, or skipped as effect/dark frames).
    public var processedFrames = 0
    /// Frames AVFoundation dropped because the previous one was still being processed.
    public var droppedFrames = 0
    /// Warm-up frames discarded after each start.
    public var warmupFrames = 0
    /// Accepted frames not analysed because a video effect was active.
    public var effectFrames = 0
    /// Accepted frames not analysed because the image was black.
    public var darkFrames = 0
    /// Frames on which a Vision request failed.
    public var visionErrors = 0
    /// Average time spent per analysed frame (luma probe + Vision), milliseconds.
    public var averageProcessingMs: Double = 0
    /// Average time spent in the `onObservation` callback, milliseconds.
    public var averageCallbackMs: Double = 0
    /// Average delay from capture (PTS) to the delegate callback, milliseconds.
    public var averageLatencyMs: Double = 0
    /// Mean luma of the last analysed frame, 0 (black) to 1 (white).
    public var meanLuma: Double?
    /// The capture format in use, once the session has started.
    public var format: CaptureFormatInfo?
    /// The frame gate's current target.
    public var targetFPS: Double = 15

    /// Empty statistics.
    public init() {}
}
