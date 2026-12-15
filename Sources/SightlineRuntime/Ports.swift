import CoreGraphics
import Foundation
import QuartzCore
import SightlineCore

// The runtime talks to macOS only through these ports. The platform module provides the real
// implementations (see PlatformAdapters.swift); tests or a replay harness can provide fakes.

/// Camera state as the runtime cares about it.
public enum CameraServiceStatus: Sendable, Equatable {
    case off
    case unauthorized
    case noCamera
    case starting
    case running
    /// Temporarily unusable (lid closed, in use elsewhere, disconnected, black image, …).
    case unavailable(String)
}

/// Capture statistics and identity of the running camera.
public struct CameraStats: Sendable, Equatable {
    public var uniqueID: String
    public var modelID: String
    public var name: String
    public var width: Int
    public var height: Int
    public var formatDescription: String
    public var deliveredFPS: Double
    public var droppedFrames: Int
    public var processingMilliseconds: Double

    public init(uniqueID: String = "", modelID: String = "", name: String = "—", width: Int = 0, height: Int = 0,
                formatDescription: String = "—", deliveredFPS: Double = 0, droppedFrames: Int = 0, processingMilliseconds: Double = 0) {
        self.uniqueID = uniqueID
        self.modelID = modelID
        self.name = name
        self.width = width
        self.height = height
        self.formatDescription = formatDescription
        self.deliveredFPS = deliveredFPS
        self.droppedFrames = droppedFrames
        self.processingMilliseconds = processingMilliseconds
    }
}

public protocol CameraPort: AnyObject, Sendable {
    /// Called on the camera's serial video queue for every accepted frame.
    func setObservationHandler(_ handler: @escaping @Sendable (FrameObservation) -> Void)
    /// Called (any queue) when the camera status changes.
    func setStatusHandler(_ handler: @escaping @Sendable (CameraServiceStatus) -> Void)
    func start(preferredUniqueID: String?)
    func stop()
    /// 15 while tracking, 5 when idle.
    func setTargetFrameRate(_ fps: Double)
    /// Normalized (top-left) box of the tracked user's face, so landmark analysis follows them.
    func setFaceHint(_ box: CGRect?)
    /// Eye landmarks on every Nth frame (1 during calibration, 2 while tracking to save CPU).
    func setLandmarkInterval(_ interval: Int)
    func availableCameras() -> [CameraChoice]
    func stats() -> CameraStats
    @MainActor func makePreviewLayer() -> CALayer?
}

public protocol FocusPort: AnyObject, Sendable {
    func start()
    /// Where focus is now (any thread, never blocks).
    func focusSnapshot() -> FocusSnapshot
    /// Eligible on-screen windows, front to back (any thread, cached ~100 ms).
    func eligibleWindows() -> [SightlineCore.WindowRef]
    /// Cached pane layout of an allowlisted app's window around `point`; schedules a refresh when stale.
    func paneLayout(for window: SightlineCore.WindowRef, near point: CGPoint) -> PaneLayout?
    func execute(_ command: FocusCommand, layout: DisplayLayout) async -> ExecutionResult
    /// Makes an in-flight command stop at its next checkpoint, before any further activation, warp or click.
    func cancelInFlight()
    func setAllowClickFallback(_ allowed: Bool)
    /// Apps set to "Ignore": no command focuses their windows, screen switches included.
    func setIgnoredBundleIDs(_ ids: Set<String>)
    /// Pointer memory must never be recorded near these edges (Universal Control links).
    func setLinkedEdges(_ edges: [(DisplayKey, SharedEdge.Side)])
}

public protocol ActivityPort: AnyObject, Sendable {
    func start()
    /// Timestamps of recent user input (any thread).
    func snapshot(now: Timestamp, remote: RemoteInputState) -> ActivitySnapshot
    /// Called for every user (non-synthetic) mouse-button press.
    func setClickHandler(_ handler: @escaping @Sendable (ClickEvent) -> Void)
}

/// Lock, screensaver and sleep state.
public struct SystemState: Sendable, Equatable {
    public var screenLocked = false
    public var screensaverActive = false
    public var displaysAsleep = false
    public var systemSleeping = false
    public var sessionActive = true
    public init() {}

    public var isActive: Bool { !screenLocked && !screensaverActive && !displaysAsleep && !systemSleeping && sessionActive }
}

public protocol SystemStatePort: AnyObject, Sendable {
    func start()
    func state() -> SystemState
    /// Called on the main queue when the state changes.
    func setChangeHandler(_ handler: @escaping @Sendable (SystemState) -> Void)
    /// IsSecureEventInputEnabled().
    func secureInputActive() -> Bool
}

public protocol RemoteInputPort: AnyObject, Sendable {
    func start()
    func current() -> RemoteInputState
    /// Re-reads the Universal Control state synchronously (used right before acting).
    func checkNow() -> RemoteInputState
    func setChangeHandler(_ handler: @escaping @Sendable (RemoteInputState) -> Void)
    /// Display edges where Universal Control hands the pointer to another Mac.
    func linkedEdges() -> [(DisplayKey, SharedEdge.Side)]
}

/// Permissions, login item, hotkey, notifications, display topology and App Nap: main-actor services.
@MainActor
public protocol AppServicesPort: AnyObject {
    func accessibilityTrusted() -> Bool
    func promptForAccessibility()
    func openAccessibilitySettings()
    func openCameraSettings()
    func cameraAuthorized() -> Bool
    func requestCameraAccess() async -> Bool
    func registerPauseHotkey(_ shortcut: KeyboardShortcut, action: @escaping @MainActor () -> Void) -> Bool
    func suspendPauseHotkey()
    func cameraAccessDenied() -> Bool
    func setLaunchAtLogin(_ enabled: Bool) -> (enabled: Bool, needsApproval: Bool)
    func launchAtLoginState() -> (enabled: Bool, needsApproval: Bool)
    func postNotification(title: String, body: String, identifier: String)
    func requestNotificationPermission()
    func currentLayout() -> DisplayLayout
    func setLayoutChangeHandler(_ handler: @escaping @MainActor (DisplayLayout) -> Void)
    func beginTrackingActivity()
    func endTrackingActivity()
}
