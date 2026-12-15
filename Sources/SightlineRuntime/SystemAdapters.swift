import Foundation
import SightlineCore
import SightlinePlatform

/// Universal Control memory kept between runs: learned linked edges and whether the routing signal was
/// validated on this macOS build (an OS update re-arms the conservative fallback).
struct RemoteInputMemory: Codable, Sendable {
    var version = 1
    var learnedEdges = LinkedEdgeLearner()
    var validatedOnBuild: String?

    static let file = "universal-control.json"

    static var currentBuild: String { ProcessInfo.processInfo.operatingSystemVersionString }

    /// macOS builds on which the Universal Control routing signal was verified live (research uc-3: about 20
    /// real transitions matched Universal Control's own log on this Mac). On any other build the monitor stays
    /// in its conservative mode until it sees the signal change for itself.
    static let verifiedBuilds = ["26A428"]

    static var currentBuildVerified: Bool { verifiedBuilds.contains { currentBuild.contains($0) } }
}

/// Activity, system state and Universal Control ports over the platform's `SystemSignals` facade.
final class SystemSignalsAdapter: ActivityPort, SystemStatePort, RemoteInputPort {
    let signals: SystemSignals
    private let data: DataDirectory

    /// Builds the facade with persisted Universal Control memory.
    init(data: DataDirectory) {
        self.data = data
        let memory = data.load(RemoteInputMemory.self, from: RemoteInputMemory.file).value ?? RemoteInputMemory()
        let validated = memory.validatedOnBuild == RemoteInputMemory.currentBuild || RemoteInputMemory.currentBuildVerified
        signals = SystemSignals(learnedEdges: memory.learnedEdges, remoteSignalPreviouslyValidated: validated)
    }

    /// Starts every monitor (idempotent). Must be called on the main thread.
    func start() {
        MainActor.assumeIsolated { signals.start() }
    }

    // MARK: ActivityPort

    func snapshot(now: Timestamp, remote: RemoteInputState) -> ActivitySnapshot {
        signals.activity.snapshot(now: now, remote: remote)
    }

    func setClickHandler(_ handler: @escaping @Sendable (ClickEvent) -> Void) {
        signals.activity.onClick = handler
    }

    // MARK: SystemStatePort

    func state() -> SystemState { Self.map(signals.systemState) }

    func setChangeHandler(_ handler: @escaping @Sendable (SystemState) -> Void) {
        signals.system.onChange = { handler(Self.map($0)) }
    }

    func secureInputActive() -> Bool { signals.secureInput.isEnabled }

    static func map(_ s: SystemEventState) -> SystemState {
        var out = SystemState()
        out.screenLocked = s.screenLocked
        out.screensaverActive = s.screensaverActive
        out.displaysAsleep = s.displaysAsleep
        out.systemSleeping = s.systemSleeping
        out.sessionActive = s.sessionActive
        return out
    }

    // MARK: RemoteInputPort

    func current() -> RemoteInputState { signals.remoteInput.currentState() }

    func checkNow() -> RemoteInputState { signals.remoteInput.checkNow() }

    func setChangeHandler(_ handler: @escaping @Sendable (RemoteInputState) -> Void) {
        let data = self.data
        signals.remoteInput.onChange = { status in
            handler(status.state)
            // Remember learned edges and a validated signal for the next launch.
            var memory = RemoteInputMemory()
            memory.learnedEdges = self.signals.remoteInput.learnedEdges
            if status.signal == .validated { memory.validatedOnBuild = RemoteInputMemory.currentBuild }
            try? data.save(memory, to: RemoteInputMemory.file)
        }
    }

    func linkedEdges() -> [(DisplayKey, SharedEdge.Side)] {
        signals.remoteInput.linkedEdges().map { ($0.display, $0.side) }
    }

    /// Supplies the display arrangement used to learn linked edges.
    func setDisplayLayout(_ layout: DisplayLayout) { signals.setDisplayLayout(layout) }
}
