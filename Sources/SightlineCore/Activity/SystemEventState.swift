import Foundation

/// A system notification that stops or resumes tracking.
public enum SystemEvent: String, Sendable, CaseIterable {
    case screenLocked
    case screenUnlocked
    case screensaverStarted
    case screensaverStopped
    case displaysSlept
    case displaysWoke
    case systemWillSleep
    case systemDidWake
    /// Fast user switching moved this login session off the console.
    case sessionResigned
    case sessionBecameActive
}

/// Lock, screensaver, sleep and login-session conditions of this Mac. Tracking (and the camera) must stop
/// whenever any of them blocks.
public struct SystemEventState: Sendable, Equatable, Codable {
    /// The screen is locked (the login window covers the session).
    public var screenLocked = false
    /// The screensaver is running.
    public var screensaverActive = false
    /// The displays are asleep (system-wide display sleep).
    public var displaysAsleep = false
    /// The system is going to sleep or asleep (set on will-sleep, cleared on wake).
    public var systemSleeping = false
    /// This login session is the one on the console (false after fast user switching away).
    public var sessionActive = true

    public init(screenLocked: Bool = false, screensaverActive: Bool = false, displaysAsleep: Bool = false,
                systemSleeping: Bool = false, sessionActive: Bool = true) {
        self.screenLocked = screenLocked
        self.screensaverActive = screensaverActive
        self.displaysAsleep = displaysAsleep
        self.systemSleeping = systemSleeping
        self.sessionActive = sessionActive
    }

    /// True when nothing here stops tracking, so the camera may run.
    public var allowsTracking: Bool {
        !screenLocked && !screensaverActive && !displaysAsleep && !systemSleeping && sessionActive
    }

    /// Copies these conditions into the engine's system snapshot (other fields are left alone).
    public func apply(to snapshot: inout SystemSnapshot) {
        snapshot.screenLocked = screenLocked
        snapshot.screensaverActive = screensaverActive
        snapshot.displaysAsleep = displaysAsleep
        snapshot.systemSleeping = systemSleeping
        snapshot.sessionActive = sessionActive
    }
}

/// Maintains `SystemEventState` from notifications plus periodic ground-truth checks, so a missed
/// notification can never leave tracking stopped for good. Pure: every time is injected.
///
/// Backstops:
/// - `reconcile(sessionLocked:onConsole:at:)` applies the login session's own flags. The console flag is
///   documented; the lock flag is undocumented, so its absence only counts as "unlocked" after it has been
///   seen set at least once (proving it works on this macOS). A lock or session notification takes
///   precedence over the flags for `notificationPrecedence` seconds, because the flags may be updated a
///   moment after the notification is posted.
/// - `noteUserInput(at:)`: real keyboard or pointer input more than `inputProofGrace` after the screensaver
///   started, the displays slept or the system began to sleep proves that condition is over (input stops the
///   screensaver and wakes the displays). It never clears a lock, since the password is typed while locked.
public struct SystemEventTracker: Sendable, Equatable {
    /// Input this long after a condition began proves the condition is over.
    public static let inputProofGrace: Double = 2
    /// How long a lock or session notification overrides the session flags.
    public static let notificationPrecedence: Double = 3

    /// Current conditions.
    public private(set) var state: SystemEventState
    /// The session lock flag has been seen set, so its absence can be trusted to mean "unlocked".
    public private(set) var lockFlagTrusted = false
    private var screensaverSince: Timestamp?
    private var displaysAsleepSince: Timestamp?
    private var sleepingSince: Timestamp?
    private var lockNotifiedAt: Timestamp?
    private var sessionNotifiedAt: Timestamp?

    public init(state: SystemEventState = SystemEventState()) {
        self.state = state
    }

    /// Applies a notification. Returns true when the state changed.
    @discardableResult
    public mutating func apply(_ event: SystemEvent, at t: Timestamp) -> Bool {
        let before = state
        switch event {
        case .screenLocked:
            state.screenLocked = true
            lockNotifiedAt = t
        case .screenUnlocked:
            // Unlocking needs an awake Mac with its displays on and the screensaver dismissed.
            state.screenLocked = false
            lockNotifiedAt = t
            setScreensaver(false, at: t)
            setDisplaysAsleep(false, at: t)
            setSleeping(false, at: t)
        case .screensaverStarted:
            setScreensaver(true, at: t)
        case .screensaverStopped:
            setScreensaver(false, at: t)
        case .displaysSlept:
            setDisplaysAsleep(true, at: t)
        case .displaysWoke:
            setDisplaysAsleep(false, at: t)
            setSleeping(false, at: t)
        case .systemWillSleep:
            setSleeping(true, at: t)
        case .systemDidWake:
            setSleeping(false, at: t)
        case .sessionResigned:
            state.sessionActive = false
            sessionNotifiedAt = t
        case .sessionBecameActive:
            state.sessionActive = true
            sessionNotifiedAt = t
        }
        return state != before
    }

    /// Applies the login session's flags (nil = could not be read). Returns true when the state changed.
    ///
    /// - Parameters:
    ///   - sessionLocked: The session's screen-is-locked flag: true when present and set, false when absent.
    ///   - onConsole: The session's on-console flag.
    @discardableResult
    public mutating func reconcile(sessionLocked: Bool?, onConsole: Bool?, at t: Timestamp) -> Bool {
        let before = state
        if sessionLocked == true { lockFlagTrusted = true }
        if Self.settled(since: lockNotifiedAt, at: t) {
            if sessionLocked == true {
                state.screenLocked = true
            } else if sessionLocked == false && lockFlagTrusted {
                state.screenLocked = false
            }
        }
        if let onConsole, Self.settled(since: sessionNotifiedAt, at: t) {
            state.sessionActive = onConsole
        }
        return state != before
    }

    private static func settled(since notified: Timestamp?, at t: Timestamp) -> Bool {
        guard let notified else { return true }
        return t - notified >= notificationPrecedence
    }

    /// Real (hardware) keyboard or pointer input happened at `t`. Returns true when the state changed.
    @discardableResult
    public mutating func noteUserInput(at t: Timestamp) -> Bool {
        let before = state
        if state.screensaverActive, let since = screensaverSince, t > since + Self.inputProofGrace {
            setScreensaver(false, at: t)
        }
        if state.displaysAsleep, let since = displaysAsleepSince, t > since + Self.inputProofGrace {
            setDisplaysAsleep(false, at: t)
        }
        if state.systemSleeping, let since = sleepingSince, t > since + Self.inputProofGrace {
            setSleeping(false, at: t)
        }
        return state != before
    }

    private mutating func setScreensaver(_ on: Bool, at t: Timestamp) {
        if on && !state.screensaverActive { screensaverSince = t }
        if !on { screensaverSince = nil }
        state.screensaverActive = on
    }

    private mutating func setDisplaysAsleep(_ asleep: Bool, at t: Timestamp) {
        if asleep && !state.displaysAsleep { displaysAsleepSince = t }
        if !asleep { displaysAsleepSince = nil }
        state.displaysAsleep = asleep
    }

    private mutating func setSleeping(_ sleeping: Bool, at t: Timestamp) {
        if sleeping && !state.systemSleeping { sleepingSince = t }
        if !sleeping { sleepingSince = nil }
        state.systemSleeping = sleeping
    }
}
