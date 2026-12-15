import AppKit
import Foundation
import SightlineCore
import SightlinePlatform

/// Builds the real platform services and the coordinator. Created once, on the main actor, after
/// NSApplication has launched.
@MainActor
public final class AppAssembly {
    public let model = AppModel()
    public let data: DataDirectory
    public let topology: DisplayTopology
    let signals: SystemSignalsAdapter
    let camera: CameraAdapter
    let focus: FocusAdapter
    let services: AppServicesAdapter
    public let coordinator: TrackingCoordinator

    public static let bundleID = "dev.sightline.app"

    public init() {
        data = (try? DataDirectory.applicationSupport(bundleID: Self.bundleID))
            ?? DataDirectory(url: FileManager.default.temporaryDirectory.appendingPathComponent(Self.bundleID))
        topology = DisplayTopology()
        topology.start()
        signals = SystemSignalsAdapter(data: data)
        camera = CameraAdapter()
        let remote = signals
        let activity = signals
        let reconfiguring = topology
        // Mouse priority while a command runs: the decision engine's own source (Sightline's events excluded, a held
        // button counting as now).
        let pointerActivity: @Sendable () -> Timestamp? = {
            activity.snapshot(now: ProcessInfo.processInfo.systemUptime, remote: .local).lastUserMouseActivity
        }
        let platform = FocusPlatform(isInputRemote: { remote.checkNow().isRemote }, layout: topology.layoutProvider,
                                     lastUserPointerActivity: pointerActivity)
        focus = FocusAdapter(platform: platform, isReconfiguring: { reconfiguring.isReconfiguring })
        services = AppServicesAdapter(topology: topology, signals: signals)
        coordinator = TrackingCoordinator(model: model, data: data, camera: camera, focus: focus, activity: signals,
                                          system: signals, remote: signals, services: services)
    }

    public func start() {
        coordinator.start()
    }
}
