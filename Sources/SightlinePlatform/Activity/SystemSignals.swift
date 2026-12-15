import Foundation
import SightlineCore

/// The runtime's single entry point for everything that says whether, and how recently, the user is using
/// this Mac: mouse/trackpad and keyboard activity, Universal Control routing, secure input, and lock, sleep
/// and session state.
///
/// Threading rules:
/// - `start()` / `stop()`: main actor.
/// - Per-frame reads (`activitySnapshot(now:)`, `applySystemConditions(to:)`, `systemState`,
///   `allowsTracking`): any thread, non-blocking (lock-protected value reads plus sub-microsecond idle-time
///   reads). They never touch the main thread or Accessibility, so the video queue can call them at 15 fps.
/// - `checkRemoteInputNow()`: any thread, synchronous (about 15 µs); the focus controller calls it right
///   before every activation, raise, pointer warp or synthetic click and does nothing unless it is local.
/// - Callbacks, set on the member monitors: `activity.onClick` (main thread, synchronously from the event
///   monitor), `system.onChange`, `remoteInput.onChange`, `secureInput.onChange` (main queue).
///
/// Persistence: save `remoteInput.learnedEdges` when `remoteInput.onChange` reports new `linkedEdges`, and
/// whether `remoteInput.status.signal` reached `.validated`; pass both back to `init` next launch.
public final class SystemSignals: Sendable {
    /// Mouse, trackpad and keyboard activity; `onClick` feeds click learning.
    public let activity: ActivityMonitor
    /// Lock, screensaver, display sleep, system sleep and fast user switching.
    public let system: SystemEventsMonitor
    /// Universal Control routing and learned linked edges.
    public let remoteInput: RemoteInputMonitor
    /// Secure event input, polled on the main thread.
    public let secureInput: SecureInputMonitor

    /// - Parameters:
    ///   - learnedEdges: Universal Control linked edges saved from an earlier session.
    ///   - remoteSignalPreviouslyValidated: The routing signal was validated on this Mac and macOS version before.
    public init(learnedEdges: LinkedEdgeLearner = LinkedEdgeLearner(), remoteSignalPreviouslyValidated: Bool = false) {
        let activity = ActivityMonitor()
        self.activity = activity
        system = SystemEventsMonitor()
        remoteInput = RemoteInputMonitor(learnedEdges: learnedEdges, previouslyValidated: remoteSignalPreviouslyValidated)
        secureInput = SecureInputMonitor()
        remoteInput.pointerLocationProvider = { activity.lastPointer?.location }
    }

    /// Starts every monitor. Set callbacks first to receive the initial state. Idempotent.
    @MainActor public func start() {
        system.start()
        secureInput.start()
        activity.start()
        remoteInput.start()
    }

    /// Stops every monitor; last known values are kept. Idempotent.
    @MainActor public func stop() {
        remoteInput.stop()
        activity.stop()
        secureInput.stop()
        system.stop()
    }

    /// Recent user activity including the Universal Control routing, for the decision engine. Any thread.
    public func activitySnapshot(now: Timestamp) -> ActivitySnapshot {
        activity.snapshot(now: now, remote: remoteInput.currentState())
    }

    /// Writes the lock, screensaver, sleep, session and secure-input conditions into `snapshot`, leaving the
    /// fields the runtime owns (paused, permissions, calibration, Sightline window) untouched. Any thread.
    public func applySystemConditions(to snapshot: inout SystemSnapshot) {
        system.state.apply(to: &snapshot)
        snapshot.secureInputActive = secureInput.isEnabled
    }

    /// Current lock, sleep and session conditions. Any thread.
    public var systemState: SystemEventState { system.state }

    /// False while the Mac is locked, asleep, showing the screensaver, has its displays off, or this session
    /// is not on the console: the camera should be stopped. Any thread.
    public var allowsTracking: Bool { system.state.allowsTracking }

    /// Re-reads the Universal Control routing synchronously; act only when the result is local. Any thread.
    public func checkRemoteInputNow() -> RemoteInputState {
        remoteInput.checkNow()
    }

    /// Supplies the display arrangement (desktop space) used to learn Universal Control's linked edges. Call
    /// whenever the topology changes.
    public func setDisplayLayout(_ layout: DisplayLayout) {
        remoteInput.setDisplayLayout(layout)
    }

    /// Learned linked edges, for keeping pointer warps clear of them (`keepingClear(_:layout:margin:)`) and for
    /// persistence. Any thread.
    public var linkedEdges: LinkedEdgeLearner { remoteInput.learnedEdges }
}
