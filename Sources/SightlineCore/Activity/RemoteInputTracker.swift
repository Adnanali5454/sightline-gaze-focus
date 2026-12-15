import Foundation

/// How far Sightline can trust the Universal Control routing signal.
public enum RemoteInputSignal: String, Sendable, Codable, CaseIterable {
    /// The routing notification could not be subscribed to; routing is unknown.
    case unavailable
    /// Subscribed, but no non-zero state has been seen yet. The notification state defaults to 0, so a 0
    /// may equally mean "all input local" or "never published" (Universal Control off, or the name no
    /// longer exists on this macOS).
    case unvalidated
    /// A non-zero state has been seen at least once, so the signal is known to work on this Mac.
    case validated
}

/// A change of the raw Universal Control routing bits (bit 0 = keyboard, bit 1 = pointer on another Mac).
public struct RemoteInputTransition: Sendable, Equatable {
    /// Raw bits before the change.
    public var from: UInt64
    /// Raw bits after the change.
    public var to: UInt64
    /// When the change was observed (uptime).
    public var at: Timestamp

    public init(from: UInt64, to: UInt64, at: Timestamp) {
        self.from = from
        self.to = to
        self.at = at
    }

    /// The pointer just crossed to another Mac (bit 1 rose): the cursor sits parked on the linked edge.
    public var pointerLeft: Bool { from & 2 == 0 && to & 2 != 0 }
    /// The pointer came back to this Mac.
    public var pointerReturned: Bool { from & 2 != 0 && to & 2 == 0 }
    /// The keyboard moved to another Mac (bit 0 rose).
    public var keyboardLeft: Bool { from & 1 == 0 && to & 1 != 0 }
    /// The keyboard came back to this Mac.
    public var keyboardReturned: Bool { from & 1 != 0 && to & 1 == 0 }
}

/// Turns the raw Universal Control routing bits into the `RemoteInputState` the decision engine and the
/// focus controller gate on, failing closed where the signal cannot be trusted. Pure: all times injected.
///
/// Rules:
/// - **Validation.** The signal becomes `validated` once any non-zero state is seen.
/// - **Contradictions.** While Universal Control routes an input away it filters that input before the
///   window server, so this Mac cannot see it. A local key press more than `contradictionMargin` after
///   bit 0 was set, or local pointer input that long after bit 1 was set, proves that bit stale (for example
///   Universal Control exited while input was remote and the last state lingered). A stale bit counts as
///   local until Universal Control publishes again or the bits change.
/// - **Fail closed.** While the signal is not validated and Universal Control's user-activity power
///   assertion is present (input is being forwarded right now), both inputs count as remote.
///
/// `state.changedAt` is the time the *effective* routing last changed, so the engine's grace period after
/// returning also covers transitions that only a staleness verdict or the fallback produced.
public struct RemoteInputTracker: Sendable, Equatable {
    /// Local input within this long after a bit was set is not a contradiction: publishing the state and
    /// filtering the input are not atomic, and events already in flight still arrive.
    public static let contradictionMargin: Double = 0.25

    /// How far the signal can be trusted.
    public private(set) var signal: RemoteInputSignal
    /// Last raw state read from the notification (all bits, including any unknown ones).
    public private(set) var rawBits: UInt64 = 0
    /// When the raw bits last changed.
    public private(set) var rawChangedAt: Timestamp?
    /// When bit 0 was last set or re-asserted by a publish; nil while clear.
    public private(set) var keyboardSetAt: Timestamp?
    /// When bit 1 was last set or re-asserted by a publish; nil while clear.
    public private(set) var pointerSetAt: Timestamp?
    /// When bit 0 was proven stale; nil while it is trusted (or clear).
    public private(set) var keyboardStaleSince: Timestamp?
    /// When bit 1 was proven stale; nil while it is trusted (or clear).
    public private(set) var pointerStaleSince: Timestamp?
    /// Whether Universal Control's user-activity power assertion was present at the last check (nil = unknown).
    public private(set) var activityAssertionPresent: Bool?
    /// The effective routing to gate on.
    public private(set) var state = RemoteInputState.local

    /// - Parameter signal: Start as `.validated` if the signal was proven on this Mac in an earlier session.
    public init(signal: RemoteInputSignal = .unvalidated) {
        self.signal = signal
    }

    /// Bit 0 is set and trusted, so local key presses are worth checking for a contradiction.
    public var awaitsKeyboardContradiction: Bool { rawBits & 1 != 0 && keyboardStaleSince == nil }
    /// Bit 1 is set and trusted, so local pointer input is worth checking for a contradiction.
    public var awaitsPointerContradiction: Bool { rawBits & 2 != 0 && pointerStaleSince == nil }

    /// Records a routing state.
    ///
    /// - Parameters:
    ///   - bits: The notification state.
    ///   - published: True when Universal Control just posted the notification (it is actively asserting
    ///     this state, so set bits count as freshly set); false for a read-back (`notify_get_state`).
    /// - Returns: The transition, when the bits changed.
    @discardableResult
    public mutating func observe(bits: UInt64, at t: Timestamp, published: Bool) -> RemoteInputTransition? {
        if signal == .unavailable { signal = .unvalidated }
        if bits & 3 != 0 { signal = .validated }
        let previous = rawBits
        rawBits = bits
        let keyboard = bits & 1 != 0, pointer = bits & 2 != 0
        if !keyboard {
            keyboardSetAt = nil
            keyboardStaleSince = nil
        } else if published || previous & 1 == 0 {
            keyboardSetAt = t
            keyboardStaleSince = nil
        }
        if !pointer {
            pointerSetAt = nil
            pointerStaleSince = nil
        } else if published || previous & 2 == 0 {
            pointerSetAt = t
            pointerStaleSince = nil
        }
        var transition: RemoteInputTransition?
        if bits != previous {
            rawChangedAt = t
            transition = RemoteInputTransition(from: previous, to: bits, at: t)
        }
        refresh(at: t)
        return transition
    }

    /// Checks the latest local (hardware) input against the routing bits.
    ///
    /// - Parameters:
    ///   - keyboard: Time of the last local key press, if known.
    ///   - pointer: Time of the last local pointer movement, click or scroll, if known.
    /// - Returns: True when a bit was newly proven stale.
    @discardableResult
    public mutating func noteLocalInput(keyboard: Timestamp?, pointer: Timestamp?, at t: Timestamp) -> Bool {
        var changed = false
        if awaitsKeyboardContradiction, let setAt = keyboardSetAt, let keyboard,
           keyboard > setAt + Self.contradictionMargin {
            keyboardStaleSince = t
            changed = true
        }
        if awaitsPointerContradiction, let setAt = pointerSetAt, let pointer,
           pointer > setAt + Self.contradictionMargin {
            pointerStaleSince = t
            changed = true
        }
        if changed { refresh(at: t) }
        return changed
    }

    /// Records whether Universal Control's user-activity power assertion is present (nil = could not tell).
    public mutating func noteActivityAssertion(_ present: Bool?, at t: Timestamp) {
        activityAssertionPresent = present
        refresh(at: t)
    }

    /// The routing notification could not be subscribed to (or was cancelled): routing is unknown.
    public mutating func markUnavailable(at t: Timestamp) {
        signal = .unavailable
        rawBits = 0
        keyboardSetAt = nil
        pointerSetAt = nil
        keyboardStaleSince = nil
        pointerStaleSince = nil
        refresh(at: t)
    }

    private mutating func refresh(at t: Timestamp) {
        var keyboard = rawBits & 1 != 0 && keyboardStaleSince == nil
        var pointer = rawBits & 2 != 0 && pointerStaleSince == nil
        if signal != .validated && activityAssertionPresent == true {
            keyboard = true
            pointer = true
        }
        if keyboard != state.keyboardRemote || pointer != state.pointerRemote {
            state = RemoteInputState(keyboardRemote: keyboard, pointerRemote: pointer, changedAt: t)
        }
    }
}
