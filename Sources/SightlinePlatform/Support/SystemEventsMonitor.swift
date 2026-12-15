import AppKit
import CoreGraphics
import os
import SightlineCore

/// Tracks screen lock, screensaver, display sleep, system sleep and fast user switching, so the runtime can
/// stop the camera and the decision engine whenever the user cannot be at this Mac.
///
/// Sources:
/// - Distributed notifications `com.apple.screenIsLocked` / `screenIsUnlocked` and
///   `com.apple.screensaver.didstart` / `didstop`, registered with `.deliverImmediately`: Sightline is an
///   accessory app that is almost never active, and the default suspension behaviour (coalesce) would hold
///   them until it became active.
/// - `NSWorkspace` screensDidSleep/screensDidWake, willSleep/didWake and
///   sessionDidResignActive/sessionDidBecomeActive.
/// - The login session's description (`CGSessionCopyCurrentDictionary`), read at start, after wake-type
///   notifications and every 5 s, plus local input idle times: `SystemEventTracker` uses them as backstops so a
///   missed notification can never leave tracking stopped.
///
/// Threading: `start()`, `stop()` and `refresh()` on the main actor. `state` is readable from any thread and
/// never blocks. `onChange` is called on the main thread after every change.
public final class SystemEventsMonitor: Sendable {
    /// Receives the new state after every change, on the main thread.
    public typealias ChangeHandler = @Sendable (SystemEventState) -> Void

    static let checkInterval: Double = 5
    /// Documented value of `kCGSessionOnConsoleKey` (CGSession.h); the CFSTR macro is not visible to Swift.
    static let sessionOnConsoleKey = "kCGSSessionOnConsoleKey"

    private let tracker = OSAllocatedUnfairLock(initialState: SystemEventTracker())
    private let handler = OSAllocatedUnfairLock<ChangeHandler?>(initialState: nil)
    @MainActor private var workspaceObservers: [NSObjectProtocol] = []
    @MainActor private var distributedRelay: DistributedNotificationRelay?
    @MainActor private var timer: Timer?

    /// Creates a stopped monitor; call `start()` on the main actor.
    public init() {}

    /// Current conditions. Any thread; non-blocking.
    public var state: SystemEventState { tracker.withLock { $0.state } }

    /// Called after every change, on the main thread. May be set at any time.
    public var onChange: ChangeHandler? {
        get { handler.withLock { $0 } }
        set { handler.withLock { $0 = newValue } }
    }

    /// Reads the initial state and starts observing. Idempotent.
    @MainActor public func start() {
        guard timer == nil else { return }
        let relay = DistributedNotificationRelay { [weak self] name in
            guard let event = Self.distributedEvents[name] else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handle(event) }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
            }
        }
        let distributed = DistributedNotificationCenter.default()
        for name in Self.distributedEvents.keys {
            distributed.addObserver(relay, selector: #selector(DistributedNotificationRelay.received(_:)),
                                    name: NSNotification.Name(name), object: nil, suspensionBehavior: .deliverImmediately)
        }
        distributedRelay = relay

        let workspace = NSWorkspace.shared.notificationCenter
        let workspaceEvents: [(NSNotification.Name, SystemEvent)] = [
            (NSWorkspace.screensDidSleepNotification, .displaysSlept),
            (NSWorkspace.screensDidWakeNotification, .displaysWoke),
            (NSWorkspace.willSleepNotification, .systemWillSleep),
            (NSWorkspace.didWakeNotification, .systemDidWake),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionResigned),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionBecameActive),
        ]
        workspaceObservers = workspaceEvents.map { name, event in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handle(event) }
            }
        }

        refresh()
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Log.system.info("System events monitor started")
    }

    /// Stops observing; the last state is kept. Idempotent.
    @MainActor public func stop() {
        guard timer != nil else { return }
        timer?.invalidate()
        timer = nil
        if let relay = distributedRelay {
            DistributedNotificationCenter.default().removeObserver(relay)
        }
        distributedRelay = nil
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { workspace.removeObserver($0) }
        workspaceObservers.removeAll()
        Log.system.info("System events monitor stopped")
    }

    /// Re-reads the ground truth: the session's lock and console flags, and whether real input happened after
    /// the screensaver started or the displays or system went to sleep.
    @MainActor public func refresh() {
        let now = LocalInput.now
        let session = Self.readSession()
        let lastInput = LocalInput.lastInput(now: now)
        mutate("refresh") { tracker in
            var changed = tracker.reconcile(sessionLocked: session.locked, onConsole: session.onConsole, at: now)
            if let lastInput { changed = tracker.noteUserInput(at: lastInput) || changed }
            return changed
        }
    }

    // MARK: - Internals

    private static let distributedEvents: [String: SystemEvent] = [
        UndocumentedSystemNames.screenIsLocked: .screenLocked,
        UndocumentedSystemNames.screenIsUnlocked: .screenUnlocked,
        UndocumentedSystemNames.screensaverDidStart: .screensaverStarted,
        UndocumentedSystemNames.screensaverDidStop: .screensaverStopped,
    ]

    @MainActor private func handle(_ event: SystemEvent) {
        let now = LocalInput.now
        Log.system.info("System event: \(event.rawValue, privacy: .public)")
        mutate(event.rawValue) { $0.apply(event, at: now) }
        switch event {
        case .screenUnlocked, .displaysWoke, .systemDidWake, .sessionBecameActive:
            refresh()  // e.g. the Mac may have woken to the lock screen.
        default:
            break
        }
    }

    @MainActor private func mutate(_ cause: String, _ body: @Sendable (inout SystemEventTracker) -> Bool) {
        let (changed, state) = tracker.withLock { tracker -> (Bool, SystemEventState) in
            let changed = body(&tracker)
            return (changed, tracker.state)
        }
        guard changed else { return }
        Log.system.info("System state (\(cause, privacy: .public)): locked=\(state.screenLocked) screensaver=\(state.screensaverActive) displaysAsleep=\(state.displaysAsleep) sleeping=\(state.systemSleeping) sessionActive=\(state.sessionActive)")
        onChange?(state)
    }

    /// The session's lock flag (true when present and set, false when absent) and console flag; nil when the
    /// session description cannot be read.
    static func readSession() -> (locked: Bool?, onConsole: Bool?) {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return (nil, nil) }
        let locked = (session[UndocumentedSystemNames.sessionScreenIsLocked] as? NSNumber)?.boolValue ?? false
        let onConsole = (session[sessionOnConsoleKey] as? NSNumber)?.boolValue
        return (locked, onConsole)
    }
}

/// Target for selector-based distributed notification observation: the only registration API that takes a
/// suspension behaviour. Forwards the notification name only (Notification itself is not Sendable).
final class DistributedNotificationRelay: NSObject, Sendable {
    private let handler: @Sendable (String) -> Void

    init(handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    @objc func received(_ notification: Notification) {
        handler(notification.name.rawValue)
    }
}
