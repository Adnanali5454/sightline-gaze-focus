import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import notify
import os
import SightlineCore

/// Watches where Universal Control sends this Mac's keyboard and pointer, so Sightline never acts while
/// input is on another Mac (the user's other Mac sits above the built-in display, linked at its top edge).
///
/// Universal Control filters redirected input before the window server, so while it is remote this Mac sees
/// nothing: typing on the other Mac looks like an idle user. Its routing is published as the Darwin notify
/// state of a private name (bit 0 = keyboard on another Mac, bit 1 = pointer), read here with the public
/// libnotify API. `RemoteInputTracker` (pure) validates that signal and fails closed:
/// - the signal is `validated` once a non-zero state has been seen;
/// - local hardware input that the routing says cannot happen marks that bit stale;
/// - while not validated, Universal Control's user-activity power assertion (polled every second) counts as
///   "input is remote".
/// At each transition to "pointer remote" the cursor, parked by Universal Control on the linked edge, is
/// snapped to a display side by `LinkedEdgeLearner`, which the focus layer uses to keep pointer warps away
/// from that edge.
///
/// Threading: every method is safe on any thread. `currentState()` is non-blocking (a lock-protected read,
/// plus sub-microsecond idle-time reads while a bit is set), so the per-frame pipeline calls it on the video
/// queue. `checkNow()` re-reads the notify state synchronously (a round trip to notifyd, about 15 µs; plus
/// about 0.1 ms for the power-assertion query while the signal is unvalidated): the focus controller calls
/// it right before every activation, raise, pointer warp or synthetic click. Notifications are handled on a
/// private serial queue. `onChange` is delivered on the main queue, in order.
public final class RemoteInputMonitor: Sendable {
    /// Everything known about the routing signal, for diagnostics and persistence.
    public struct Status: Sendable, Equatable {
        /// Effective routing to gate on.
        public var state: RemoteInputState
        /// Last raw notify state.
        public var rawBits: UInt64
        /// How far the signal can be trusted.
        public var signal: RemoteInputSignal
        /// Bit 0 is set but local key presses proved it stale.
        public var keyboardBitStale: Bool
        /// Bit 1 is set but local pointer input proved it stale.
        public var pointerBitStale: Bool
        /// Universal Control's user-activity power assertion at the last check (only polled while the signal is
        /// not validated; nil = not checked or unreadable).
        public var activityAssertionPresent: Bool?
        /// Learned linked edges, strongest first (persist `RemoteInputMonitor.learnedEdges` when these change).
        public var linkedEdges: [LinkedEdge]
    }

    /// Receives each status change, on the main queue.
    public typealias ChangeHandler = @Sendable (Status) -> Void
    /// Supplies the last known pointer position (desktop space) when the live cursor position is unreadable.
    public typealias PointerLocationProvider = @Sendable () -> CGPoint?

    /// Universal Control's bundle identifier. It can become the frontmost app while input is remote; window
    /// memory and focus targets must ignore it.
    public static let universalControlBundleID = UndocumentedSystemNames.universalControlBundleID

    static let tickInterval: Double = 1

    private struct Shared: Sendable {
        var tracker: RemoteInputTracker
        var learner: LinkedEdgeLearner
        var layout = DisplayLayout.empty
        var token: Int32?
        var running = false
        var generation: UInt64 = 0
        var onChange: ChangeHandler?
        var pointerProvider: PointerLocationProvider?
        var lastEmitted: Status?

        var status: Status {
            Status(state: tracker.state, rawBits: tracker.rawBits, signal: tracker.signal,
                   keyboardBitStale: tracker.keyboardStaleSince != nil, pointerBitStale: tracker.pointerStaleSince != nil,
                   activityAssertionPresent: tracker.activityAssertionPresent, linkedEdges: learner.edges)
        }
    }

    private let queue = DispatchQueue(label: "dev.sightline.app.remote-input", qos: .userInitiated)
    private let shared: OSAllocatedUnfairLock<Shared>

    /// - Parameters:
    ///   - learnedEdges: Linked edges persisted from an earlier session.
    ///   - previouslyValidated: The signal was validated on this Mac and macOS version in an earlier session
    ///     (skips the power-assertion fallback until then).
    public init(learnedEdges: LinkedEdgeLearner = LinkedEdgeLearner(), previouslyValidated: Bool = false) {
        let tracker = RemoteInputTracker(signal: previouslyValidated ? .validated : .unvalidated)
        shared = OSAllocatedUnfairLock(initialState: Shared(tracker: tracker, learner: learnedEdges))
    }

    deinit {
        if let token = shared.withLock({ $0.token }) {
            notify_cancel(token)
        }
    }

    /// Called with every status change, on the main queue. May be set at any time.
    public var onChange: ChangeHandler? {
        get { shared.withLock { $0.onChange } }
        set { shared.withLock { $0.onChange = newValue } }
    }

    /// Fallback source of the pointer position for edge learning (for example `ActivityMonitor.lastPointer`).
    public var pointerLocationProvider: PointerLocationProvider? {
        get { shared.withLock { $0.pointerProvider } }
        set { shared.withLock { $0.pointerProvider = newValue } }
    }

    /// Current status. Any thread.
    public var status: Status { shared.withLock { $0.status } }

    /// Learned linked edges, for persistence. Any thread.
    public var learnedEdges: LinkedEdgeLearner { shared.withLock { $0.learner } }

    /// Display sides currently considered linked to another Mac (pointer memory and warps must keep clear of
    /// them). Any thread.
    public func linkedEdges() -> [(display: DisplayKey, side: SharedEdge.Side)] {
        shared.withLock { $0.learner.linkedEdges }
    }

    /// Supplies the current display arrangement for edge learning; call on every topology change.
    public func setDisplayLayout(_ layout: DisplayLayout) {
        shared.withLock { $0.layout = layout }
    }

    /// Forgets the learned edges ("Reset learned data").
    public func resetLearnedEdges() {
        update { $0.learner.reset() }
    }

    /// Subscribes to the routing notification and reads the current state. Idempotent; any thread.
    public func start() {
        let isNew = shared.withLock { s -> Bool in
            guard !s.running else { return false }
            s.running = true
            s.generation &+= 1
            return true
        }
        guard isNew else { return }
        let name = UndocumentedSystemNames.universalControlInputState(uid: getuid())
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, queue) { [weak self] token in
            self?.published(token: token)
        }
        let now = LocalInput.now
        if status == NOTIFY_STATUS_OK {
            let registered = token
            let kept = shared.withLock { s -> Bool in
                guard s.running else { return false }  // stop() ran meanwhile
                s.token = registered
                return true
            }
            guard kept else {
                notify_cancel(registered)
                return
            }
            var bits: UInt64 = 0
            if notify_get_state(registered, &bits) == NOTIFY_STATUS_OK {
                // Not an observed crossing: the cursor may not be on the exit edge, so nothing is learned.
                apply(bits: bits, published: false, at: now, learnEdges: false)
            }
            Log.activity.info("Universal Control routing monitor started (state \(bits))")
        } else {
            update { $0.tracker.markUnavailable(at: now) }
            Log.activity.error("Universal Control routing unavailable (notify status \(status)); failing closed on its activity assertion")
        }
        let generation = shared.withLock { $0.generation }
        scheduleTick(generation: generation)
    }

    /// Cancels the subscription. The last state is kept (fail closed if it was remote). Idempotent; any thread.
    public func stop() {
        let token = shared.withLock { s -> Int32? in
            s.running = false
            s.generation &+= 1
            let token = s.token
            s.token = nil
            return token
        }
        if let token {
            notify_cancel(token)
            Log.activity.info("Universal Control routing monitor stopped")
        }
    }

    /// The routing to gate on right now. Non-blocking; call per frame from any thread.
    public func currentState() -> RemoteInputState {
        let (state, keyboard, pointer) = shared.withLock {
            ($0.tracker.state, $0.tracker.awaitsKeyboardContradiction, $0.tracker.awaitsPointerContradiction)
        }
        guard keyboard || pointer else { return state }
        return checkContradictions()
    }

    /// Re-reads the routing synchronously; call right before acting, and do not act unless the result is
    /// local. Fails closed (reports both inputs remote) when the state cannot be read.
    public func checkNow() -> RemoteInputState {
        let token = shared.withLock { $0.token }
        let now = LocalInput.now
        if let token {
            var bits: UInt64 = 0
            let status = notify_get_state(token, &bits)
            guard status == NOTIFY_STATUS_OK else {
                Log.activity.error("Reading the Universal Control routing failed (notify status \(status)); not acting")
                return RemoteInputState(keyboardRemote: true, pointerRemote: true, changedAt: now)
            }
            apply(bits: bits, published: false, at: now)
        } else if let bits = Self.readOnce() {
            apply(bits: bits, published: false, at: now, learnEdges: false)
        }
        if shared.withLock({ $0.tracker.signal != .validated }) {
            let present = Self.activityAssertionPresent()
            update { $0.tracker.noteActivityAssertion(present, at: now) }
        }
        return checkContradictions()
    }

    // MARK: - Internals

    /// A notify callback: Universal Control just published a state. Runs on `queue`.
    private func published(token: Int32) {
        var bits: UInt64 = 0
        let status = notify_get_state(token, &bits)
        guard status == NOTIFY_STATUS_OK else {
            Log.activity.error("Universal Control routing callback could not read the state (notify status \(status))")
            return
        }
        apply(bits: bits, published: true, at: LocalInput.now)
    }

    @discardableResult
    private func apply(bits: UInt64, published: Bool, at now: Timestamp, learnEdges: Bool = true) -> RemoteInputState {
        let (previous, provider) = shared.withLock { ($0.tracker.rawBits, $0.pointerProvider) }
        // When the pointer is leaving, Universal Control parks the cursor on the linked edge. Read it outside
        // the lock (a window-server round trip).
        var exitPoint: CGPoint?
        if learnEdges && bits & 2 != 0 && previous & 2 == 0 {
            exitPoint = LocalInput.pointerLocation() ?? provider?()
        }
        let (state, outcome) = update { s -> (RemoteInputTransition?, LinkedEdge?) in
            guard let transition = s.tracker.observe(bits: bits, at: now, published: published) else { return (nil, nil) }
            var edge: LinkedEdge?
            if transition.pointerLeft, let exitPoint {
                edge = s.learner.recordPointerExit(at: exitPoint, layout: s.layout)
            }
            return (transition, edge)
        }
        if let transition = outcome.0 {
            Log.activity.info("Universal Control routing \(transition.from) -> \(transition.to) (published: \(published))")
        }
        if let edge = outcome.1 {
            Log.activity.info("Universal Control edge: \(edge.display.uuid) \(edge.side.rawValue, privacy: .public) (exits: \(edge.count))")
        }
        return state
    }

    /// Checks local hardware input against the set bits (the tracker ignores bits that are clear).
    private func checkContradictions() -> RemoteInputState {
        let now = LocalInput.now
        let key = LocalInput.lastKeyPress(now: now)
        let pointer = LocalInput.lastPointerActivity(now: now)
        let (state, marked) = update { $0.tracker.noteLocalInput(keyboard: key, pointer: pointer, at: now) }
        if marked {
            Log.activity.notice("Local input contradicts the Universal Control routing; treating the stale bit as local")
        }
        return state
    }

    /// Applies `body` under the lock and queues `onChange` (inside the lock, so notifications keep their order)
    /// when the status changed. The unchecked accessor only lets `body` return non-Sendable results; all state
    /// stays inside the lock.
    @discardableResult
    private func update<T>(_ body: (inout Shared) -> T) -> (RemoteInputState, T) {
        shared.withLockUnchecked { s in
            let result = body(&s)
            let status = s.status
            if status != s.lastEmitted {
                s.lastEmitted = status
                if let handler = s.onChange {
                    DispatchQueue.main.async { handler(status) }
                }
            }
            return (s.tracker.state, result)
        }
    }

    /// Once a second while started: polls the activity assertion while the signal is not validated, and
    /// checks for contradictions while a bit is set (so a stale bit is noticed even when nobody polls).
    private func scheduleTick(generation: UInt64) {
        queue.asyncAfter(deadline: .now() + Self.tickInterval) { [weak self] in
            guard let self, self.shared.withLock({ $0.running && $0.generation == generation }) else { return }
            let (validated, bits) = self.shared.withLock { ($0.tracker.signal == .validated, $0.tracker.rawBits) }
            if !validated {
                let present = Self.activityAssertionPresent()
                let now = LocalInput.now
                self.update { $0.tracker.noteActivityAssertion(present, at: now) }
            }
            if bits != 0 {
                _ = self.currentState()
            }
            self.scheduleTick(generation: generation)
        }
    }

    /// One-off read when not subscribed (start() not called or it failed).
    private static func readOnce() -> UInt64? {
        var token: Int32 = 0
        guard notify_register_check(UndocumentedSystemNames.universalControlInputState(uid: getuid()), &token) == NOTIFY_STATUS_OK else {
            return nil
        }
        defer { notify_cancel(token) }
        var bits: UInt64 = 0
        guard notify_get_state(token, &bits) == NOTIFY_STATUS_OK else { return nil }
        return bits
    }

    /// Whether Universal Control's user-activity power assertion is held (nil = the query failed). About 0.1 ms.
    static func activityAssertionPresent() -> Bool? {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
              let byProcess = unmanaged?.takeRetainedValue() as NSDictionary? else { return nil }
        for case let assertions as [NSDictionary] in byProcess.allValues {
            // "AssertName" is kIOPMAssertionNameKey (IOPMLib.h).
            if assertions.contains(where: { ($0["AssertName"] as? String) == UndocumentedSystemNames.universalControlActivityAssertion }) {
                return true
            }
        }
        return false
    }
}
