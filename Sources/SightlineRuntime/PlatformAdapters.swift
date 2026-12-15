import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import SightlineCore
import SightlinePlatform

/// CameraPort over the platform's `CameraController`.
final class CameraAdapter: CameraPort {
    let controller: CameraController

    init() {
        controller = CameraController()
        controller.refreshDevices()
    }

    func setObservationHandler(_ handler: @escaping @Sendable (FrameObservation) -> Void) {
        controller.onObservation = handler
    }

    func setStatusHandler(_ handler: @escaping @Sendable (CameraServiceStatus) -> Void) {
        controller.onStatusChange = { handler(Self.map($0)) }
    }

    func start(preferredUniqueID: String?) { controller.start(preferredUniqueID: preferredUniqueID, fallbackToBuiltIn: true) }

    func stop() { controller.stop() }

    func setTargetFrameRate(_ fps: Double) { controller.setTargetFrameRate(fps) }

    func setFaceHint(_ box: CGRect?) { controller.setFaceHint(box) }

    func setLandmarkInterval(_ interval: Int) { controller.setLandmarkInterval(interval) }

    func availableCameras() -> [CameraChoice] {
        controller.devices.map { CameraChoice(uniqueID: $0.uniqueID, name: $0.name, kind: Self.kindName($0.kind)) }
    }

    func stats() -> CameraStats {
        let status = controller.status
        let s = controller.stats
        let device = status.device
        let format = s.format.map { "\($0.width)×\($0.height) \($0.devicePixelFormat) @ \(Int($0.captureFPS)) fps (\($0.selection))" } ?? "—"
        return CameraStats(uniqueID: device?.uniqueID ?? "", modelID: device?.modelID ?? "", name: device?.name ?? "—",
                           width: s.format?.width ?? 0, height: s.format?.height ?? 0, formatDescription: format,
                           deliveredFPS: s.processedFPS, droppedFrames: s.droppedFrames, processingMilliseconds: s.averageProcessingMs)
    }

    @MainActor func makePreviewLayer() -> CALayer? { controller.makePreviewLayer(mirrored: true) }

    static func map(_ status: CameraStatus) -> CameraServiceStatus {
        switch status.state {
        case .off, .stoppedBySystem: return .off
        case .unauthorized: return .unauthorized
        case .noDevice: return .noCamera
        case .starting: return .starting
        case .running: return .running
        case .black: return .unavailable("the image is black (camera covered?)")
        case .stalled: return .unavailable("no frames; retrying")
        case .unavailable(let reason):
            switch reason {
            case .suspended: return .unavailable("camera suspended")
            case .disconnected: return .unavailable("camera disconnected")
            case .lidClosed: return .unavailable("lid closed; choose another camera in Settings")
            case .lockedByOther: return .unavailable("in use by another app")
            }
        }
    }

    static func kindName(_ kind: CameraDeviceKind) -> String {
        switch kind {
        case .builtIn: return "Built-in"
        case .continuity: return "Continuity Camera"
        case .external: return "External"
        case .other: return "Other"
        }
    }
}

/// FocusPort over the platform's `FocusPlatform`, refusing to act while displays are being reconfigured.
final class FocusAdapter: FocusPort {
    let platform: FocusPlatform
    private let isReconfiguring: @Sendable () -> Bool

    init(platform: FocusPlatform, isReconfiguring: @escaping @Sendable () -> Bool) {
        self.platform = platform
        self.isReconfiguring = isReconfiguring
    }

    func start() { platform.start() }
    func focusSnapshot() -> FocusSnapshot { platform.focusSnapshot() }
    func eligibleWindows() -> [SightlineCore.WindowRef] { platform.eligibleWindows() }

    func paneLayout(for window: SightlineCore.WindowRef, near point: CGPoint) -> PaneLayout? {
        platform.paneLayout(for: window, near: point)
    }

    func execute(_ command: FocusCommand, layout: DisplayLayout) async -> ExecutionResult {
        if isReconfiguring() {
            return ExecutionResult(command: command, succeeded: false, backend: .none, attempts: 0, latency: 0,
                                   failureReason: FocusFailureReason.superseded, finishedAt: ProcessInfo.processInfo.systemUptime)
        }
        return await platform.execute(command, layout: layout)
    }

    func cancelInFlight() { platform.cancelInFlight() }
    func setAllowClickFallback(_ allowed: Bool) { platform.setAllowClickFallback(allowed) }
    func setIgnoredBundleIDs(_ ids: Set<String>) { platform.setIgnoredBundleIDs(ids) }
    func setLinkedEdges(_ edges: [(DisplayKey, SharedEdge.Side)]) { platform.setLinkedEdges(edges) }
}

/// Main-actor services: permissions, hotkey, login item, notifications, display topology, App Nap.
@MainActor
final class AppServicesAdapter: AppServicesPort {
    let topology: DisplayTopology
    private let signals: SystemSignalsAdapter
    private let hotkeys = HotkeyCenter()
    private let assertion = ActivityAssertion()

    init(topology: DisplayTopology, signals: SystemSignalsAdapter) {
        self.topology = topology
        self.signals = signals
        Notifier.shared.install()
        signals.setDisplayLayout(topology.layout)
    }

    func accessibilityTrusted() -> Bool { Permissions.accessibilityTrusted() }
    func promptForAccessibility() { _ = Permissions.promptForAccessibility() }
    func openAccessibilitySettings() { _ = Permissions.openAccessibilitySettings() }
    func openCameraSettings() { _ = Permissions.openCameraSettings() }
    func cameraAuthorized() -> Bool { Permissions.cameraAuthorization() == .authorized }
    func requestCameraAccess() async -> Bool { await Permissions.requestCameraAccess() }

    func registerPauseHotkey(_ shortcut: KeyboardShortcut, action: @escaping @MainActor () -> Void) -> Bool {
        hotkeys.register(shortcut, action: action)
    }

    func suspendPauseHotkey() { hotkeys.unregister() }

    func cameraAccessDenied() -> Bool {
        let status = Permissions.cameraAuthorization()
        return status == .denied || status == .restricted
    }

    func setLaunchAtLogin(_ enabled: Bool) -> (enabled: Bool, needsApproval: Bool) {
        let status = LoginItem.setEnabled(enabled)
        return (status.isRegistered, status.needsApproval)
    }

    func launchAtLoginState() -> (enabled: Bool, needsApproval: Bool) {
        let status = LoginItem.status
        return (status.isRegistered, status.needsApproval)
    }

    func postNotification(title: String, body: String, identifier: String) {
        Notifier.shared.post(title: title, body: body, identifier: identifier)
    }

    func requestNotificationPermission() {
        Task { _ = await Notifier.shared.requestAuthorization() }
    }

    func currentLayout() -> DisplayLayout { topology.layout }

    func setLayoutChangeHandler(_ handler: @escaping @MainActor (DisplayLayout) -> Void) {
        let signals = self.signals
        topology.onChange = { layout in
            signals.setDisplayLayout(layout)
            handler(layout)
        }
    }

    func beginTrackingActivity() { assertion.begin() }
    func endTrackingActivity() { assertion.end() }
}
