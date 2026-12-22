// @preconcurrency: older Swift 6 compilers treat AVCaptureSession as non-Sendable and refuse the preview layer below.
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import SightlineCore

/// The camera and face-analysis pipeline behind one small facade.
///
/// Threading:
/// - Every method and property may be called from any thread. Commands (`start`, `stop`, `setSystemStop`, ...)
///   return at once; they run in order on an internal serial session queue, where the blocking AVFoundation
///   calls happen (never on the main thread).
/// - `status`, `stats` and `devices` are Sendable snapshots behind a lock: cheap to read synchronously anywhere,
///   including from `onObservation` on the video queue.
/// - `onObservation` is called on the camera's video queue (serial, userInitiated QoS), once per frame the frame
///   gate accepts (15 or 5 fps), synchronously after Vision. Keep it fast (well under 66 ms) and never block
///   it on the main thread or Accessibility; late frames are dropped by AVFoundation meanwhile.
/// - `onStatusChange` and `onDevicesChange` are called on the session queue; hop to the main actor for UI.
///
/// Behaviour: explicit format choice (1280x720 420v at 15 fps on the built-in camera), connection-level
/// 15 fps cap plus a software frame gate (15 or 5 fps, switchable without restarting), mirroring pinned off,
/// Center Stage forced off, frames skipped while a Reactions effect renders, 4 warm-up frames discarded after
/// each start, first-frame/stall watchdogs, black-image detection, and exponential-backoff restarts
/// (`CameraAvailability`). Camera permission is never requested here, and the camera is never opened
/// unless it is already authorized. Frames are never stored or copied: only numbers leave the video queue.
public final class CameraController: Sendable {
    /// Tunables. Defaults were tuned on real camera sessions.
    public struct Configuration: Sendable {
        /// Rate requested from the hardware through the capture connection.
        public var captureFPS: Double = 15
        /// Initial software frame-gate target (see `setTargetFrameRate`).
        public var initialTargetFPS: Double = 15
        /// Minimum capture size preferred by the format selector.
        public var minimumWidth = 1280
        /// See `minimumWidth`.
        public var minimumHeight = 720
        /// Frames discarded after every start (dark, not yet exposed).
        public var warmupFrames = 4
        /// Also set the device's own frame durations. Off by default: the device and its format are shared
        /// with other apps (FaceTime, Teams), so Sightline only limits its own connection.
        public var applyDeviceFrameDuration = false
        /// Normalized luma below which a frame is dark, and how long dark frames must last to count as a black
        /// image.
        public var blackLumaThreshold = 0.02
        /// See `blackLumaThreshold`.
        public var blackHoldTime: Double = 2
        /// Watchdog, backoff and debounce timings.
        public var availability = CameraAvailability.Configuration()

        /// The defaults.
        public init() {}
    }

    private let shared: CameraSharedState
    /// Owns the capture session; its sample-buffer delegate owns the frame processor.
    private let sessionActor: CameraSession

    /// Creates the controller with the camera off. Nothing touches AVFoundation devices until `start` or
    /// `refreshDevices`.
    public init(configuration: Configuration = Configuration()) {
        let shared = CameraSharedState(targetFPS: FrameGate.clamp(configuration.initialTargetFPS))
        let videoQueue = DispatchSerialQueue(label: "dev.sightline.app.camera.video", qos: .userInitiated, autoreleaseFrequency: .workItem)
        let sessionQueue = DispatchSerialQueue(label: "dev.sightline.app.camera.session", qos: .userInitiated, autoreleaseFrequency: .workItem)
        let processor = FrameProcessor(queue: videoQueue, shared: shared, configuration: configuration)
        self.shared = shared
        sessionActor = CameraSession(queue: sessionQueue, videoQueue: videoQueue, shared: shared, processor: processor, configuration: configuration)
    }

    // MARK: - Callbacks

    /// Called on the video queue for every frame the gate accepts. `faces` is empty when no face was found,
    /// when the image is black, or when `effectActive` (a video effect was rendering; skip such frames).
    public var onObservation: (@Sendable (FrameObservation) -> Void)? {
        get { shared.onObservation }
        set { shared.onObservation = newValue }
    }

    /// Called on the session queue whenever `status` changes.
    public var onStatusChange: (@Sendable (CameraStatus) -> Void)? {
        get { shared.onStatusChange }
        set { shared.onStatusChange = newValue }
    }

    /// Called on the session queue whenever the list of connected cameras changes.
    public var onDevicesChange: (@Sendable ([CameraDeviceInfo]) -> Void)? {
        get { shared.onDevicesChange }
        set { shared.onDevicesChange = newValue }
    }

    // MARK: - Snapshots

    /// Current camera status.
    public var status: CameraStatus { shared.status }

    /// Capture statistics (rates over the last 2 s).
    public var stats: CaptureStats { shared.stats(now: ProcessInfo.processInfo.systemUptime) }

    /// Connected cameras (built-in, external, Continuity), as of the last discovery change. Empty until `start`
    /// or `refreshDevices` has run once; kept up to date afterwards.
    public var devices: [CameraDeviceInfo] { shared.devices }

    // MARK: - Commands

    /// Turns the camera on, using `preferredUniqueID` (nil = the built-in camera). A preferred camera that is not
    /// connected is replaced by the built-in camera when `fallbackToBuiltIn` (see `CameraStatus.device` and
    /// `isUsingFallbackDevice`), and used again as soon as it reconnects. Calling it again with the same
    /// arguments retries at once. Does nothing visible until camera permission is granted.
    public func start(preferredUniqueID: String?, fallbackToBuiltIn: Bool = true) {
        sessionActor.enqueue { $0.start(preferredUniqueID: preferredUniqueID, fallbackToBuiltIn: fallbackToBuiltIn) }
    }

    /// Turns the camera off (the camera light goes off).
    public func stop() {
        sessionActor.enqueue { $0.stop() }
    }

    /// Sets the software frame-rate target, typically 15 while tracking and 5 while idle. Takes effect on the
    /// next frame; the session is not reconfigured.
    public func setTargetFrameRate(_ fps: Double) {
        let fps = FrameGate.clamp(fps)
        shared.targetFPS = fps
        sessionActor.enqueue { $0.setTargetFPS(fps) }
    }

    /// Stops the camera while `reason` holds (lock, sleep, pause, remote input) and restarts it when no reason is
    /// left. Unlock and wake restart after a short debounce.
    public func setSystemStop(_ reason: CameraStopReason, active: Bool) {
        sessionActor.enqueue { $0.setStopReason(reason, active: active) }
    }

    /// Re-reads camera permission; call after onboarding requested access or when the app becomes active.
    public func refreshAuthorization() {
        sessionActor.enqueue { $0.refreshAuthorization() }
    }

    /// Lists the connected cameras without turning the camera on (for the Settings picker; enumeration needs no
    /// permission). Updates `devices` and calls `onDevicesChange`; later changes are tracked automatically.
    public func refreshDevices() {
        sessionActor.enqueue { $0.loadDevices() }
    }

    /// The face the runtime is tracking (normalized, top-left, as in `FrameObservation`), so the landmark pass
    /// follows it; nil lets the analyzer follow its own previous face, or the largest one.
    public func setFaceHint(_ box: CGRect?) {
        shared.faceHint = box
    }

    /// Turns the eye-landmark pass on (default) or off. Off leaves face boxes and head pose only and roughly
    /// halves Vision's cost (measured on this Mac: about 1.8 ms instead of about 4 ms CPU per frame), for when
    /// eye features are not needed (window/pane focus off, idle). Takes effect on the next frame.
    /// Runs the landmark pass on every `interval`-th analysed frame (1 = every frame). Head pose is analysed on
    /// every frame regardless. Takes effect on the next frame.
    public func setLandmarkInterval(_ interval: Int) {
        shared.landmarkInterval = interval
    }

    public func setLandmarksEnabled(_ enabled: Bool) {
        shared.landmarksEnabled = enabled
    }

    // MARK: - Permission and system UI

    /// Camera permission right now.
    public static var authorization: CameraAuthorization {
        CameraDeviceMapping.authorization(AVCaptureDevice.authorizationStatus(for: .video))
    }

    /// Shows the system camera prompt if permission was never asked; returns whether access is granted. For
    /// onboarding only (activate the app first). Call `refreshAuthorization()` afterwards.
    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// Opens the system Video Effects panel (Portrait, Studio Light, Reactions...) for Sightline's camera use.
    @MainActor
    public static func showVideoEffectsPanel() {
        AVCaptureDevice.showSystemUserInterface(.videoEffects)
    }

    /// A live preview of the camera for the Settings window. It renders on screen only; nothing is recorded. The
    /// data Sightline analyses stays unmirrored either way; `mirrored` only affects this preview.
    @MainActor
    public func makePreviewLayer(mirrored: Bool = true) -> AVCaptureVideoPreviewLayer {
        // The session is configured on the session queue; attaching a preview layer from the main thread is
        // supported by AVFoundation (Apple's AVCam sample does it) and is the only use of it outside that queue.
        let layer = AVCaptureVideoPreviewLayer(session: sessionActor.session)
        layer.videoGravity = .resizeAspect
        if let connection = layer.connection { Self.setMirroring(of: connection, to: mirrored) }
        return layer
    }

    /// Pins a connection's mirroring. Auto-adjust must be off before `isVideoMirrored` may be set, and mirroring
    /// must be supported, otherwise AVFoundation throws.
    private static func setMirroring(of connection: AVCaptureConnection, to mirrored: Bool) {
        guard connection.isVideoMirroringSupported else { return }
        AVGuard.perform("preview mirroring") {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }
}
