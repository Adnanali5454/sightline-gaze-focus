import AppKit
import Carbon
import os
import SightlineCore

/// Secure event input: a password field (or a terminal's "Secure Keyboard Entry") has asked macOS to hide
/// keystrokes from other processes. While it is on, keyboard monitoring is blind, so Sightline does not move
/// focus (`SystemSnapshot.secureInputActive`).
public enum SecureInput {
    /// Whether any process has secure event input enabled. Carbon documents the call as not thread safe, so
    /// it runs on the main actor; use `SecureInputMonitor` for reads from other threads. Well under 1 µs.
    @MainActor public static func isEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    /// PID of the process that turned secure input on, from the login session's description; nil when secure
    /// input is off or the key is missing. For diagnostics only (for example to tell a password field from a
    /// terminal's Secure Keyboard Entry). Any thread; about 0.2 ms.
    public static func owningProcessID() -> pid_t? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let pid = session[UndocumentedSystemNames.sessionSecureInputPID] as? NSNumber else { return nil }
        return pid.int32Value > 0 ? pid.int32Value : nil
    }
}

/// Polls `SecureInput.isEnabled()` on the main thread and caches it for any-thread reads, so the per-frame
/// pipeline never has to touch the main thread.
///
/// Threading: `start()`/`stop()`/`pollNow()` on the main actor; `isEnabled` from any thread; `onChange` is
/// called on the main thread.
public final class SecureInputMonitor: Sendable {
    /// Receives the new value when secure input turns on or off, on the main thread.
    public typealias ChangeHandler = @Sendable (Bool) -> Void

    private let enabled = OSAllocatedUnfairLock(initialState: false)
    private let handler = OSAllocatedUnfairLock<ChangeHandler?>(initialState: nil)
    private let interval: Double
    @MainActor private var timer: Timer?

    /// - Parameter pollInterval: Seconds between checks (default 0.5 s).
    public init(pollInterval: Double = 0.5) {
        interval = Swift.max(pollInterval, 0.1)
    }

    /// The last polled value. Any thread; non-blocking.
    public var isEnabled: Bool { enabled.withLock { $0 } }

    /// Called when the value changes, on the main thread. May be set at any time.
    public var onChange: ChangeHandler? {
        get { handler.withLock { $0 } }
        set { handler.withLock { $0 = newValue } }
    }

    /// Polls now and then every `pollInterval`. Idempotent.
    @MainActor public func start() {
        guard timer == nil else { return }
        pollNow()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.pollNow() }
        }
        timer.tolerance = interval / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Stops polling; the last value is kept. Idempotent.
    @MainActor public func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// Reads the current value, updates the cache and reports a change.
    @discardableResult
    @MainActor public func pollNow() -> Bool {
        let value = SecureInput.isEnabled()
        let changed = enabled.withLock { current -> Bool in
            defer { current = value }
            return current != value
        }
        if changed {
            Log.activity.info("Secure event input \(value ? "on" : "off", privacy: .public)")
            onChange?(value)
        }
        return value
    }
}
