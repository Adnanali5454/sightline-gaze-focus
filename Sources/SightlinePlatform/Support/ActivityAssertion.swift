import Foundation
import os

/// Keeps App Nap from throttling tracking. Hold it while tracking (camera running) and end it when paused, so
/// Sightline naps normally when idle. Uses `.userInitiatedAllowingIdleSystemSleep`: timers and the camera
/// queue run at full priority, but the Mac can still sleep when idle.
///
/// Threading: any thread; `begin()` and `end()` are idempotent. The activity token is created, read and ended
/// only inside the lock (the unchecked lock accessors are needed because the token is not Sendable).
public final class ActivityAssertion: Sendable {
    private let token = OSAllocatedUnfairLock<(any NSObjectProtocol)?>(uncheckedState: nil)
    private let reason: String

    /// - Parameter reason: Describes the activity to debugging tools.
    public init(reason: String = "Sightline is tracking which display you are looking at") {
        self.reason = reason
    }

    deinit {
        end()
    }

    /// Whether the activity is currently held.
    public var isHeld: Bool {
        token.withLockUnchecked { $0 != nil }
    }

    /// Starts the activity if it is not already held.
    public func begin() {
        let started = token.withLockUnchecked { current -> Bool in
            guard current == nil else { return false }
            current = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: reason)
            return true
        }
        if started { Log.system.info("Tracking activity began (App Nap off)") }
    }

    /// Ends the activity if it is held.
    public func end() {
        let ended = token.withLockUnchecked { current -> Bool in
            guard let activity = current else { return false }
            ProcessInfo.processInfo.endActivity(activity)
            current = nil
            return true
        }
        if ended { Log.system.info("Tracking activity ended (App Nap allowed)") }
    }
}
