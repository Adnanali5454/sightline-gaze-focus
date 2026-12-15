import AppKit
import CoreGraphics
import os
import SightlineCore

/// Watches the user's mouse and trackpad and polls keyboard idle time, so the decision engine knows when the
/// user is typing or using the pointer (typing hold, mouse priority) and the click learner gets every user
/// click.
///
/// - Mouse and trackpad: NSEvent global monitors (events going to other apps) plus local monitors (events in
///   Sightline's own windows) for movement, drags, clicks, button releases, scrolling and trackpad gestures.
///   Mouse monitors need no permission. Events Sightline posted itself (`SyntheticEventTag` in
///   `eventSourceUserData`) are ignored. Times are `NSEvent.timestamp` (uptime base); locations come from
///   `event.cgEvent?.location`, already in desktop space.
/// - Keyboard: never observed as events. `snapshot(now:remote:)` polls the HID system state for "seconds
///   since the last key-down / modifier change", so no key code or character ever reaches Sightline.
///
/// Threading: `start()` and `stop()` run on the main actor. `snapshot(now:remote:)`, `lastPointer`,
/// `lastClick` and `counters` are safe on any thread and never block (a lock-protected read plus a few
/// shared-memory idle-time reads), so the per-frame pipeline can call them on the video queue. `onClick` is
/// called on the main thread, synchronously from the event monitor: keep it short.
public final class ActivityMonitor: Sendable {
    /// Receives each user mouse-button press (never a Sightline-generated one).
    public typealias ClickHandler = @Sendable (ClickEvent) -> Void

    /// Diagnostics counters.
    public struct Counters: Sendable, Equatable {
        /// User pointer events recorded.
        public var userEvents: Int
        /// Sightline-generated events ignored.
        public var syntheticEvents: Int
    }

    static let eventMask: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp,
        .scrollWheel, .magnify, .rotate, .swipe, .smartMagnify,
    ]

    private let recorder = OSAllocatedUnfairLock(initialState: ActivityRecorder())
    private let clickHandler = OSAllocatedUnfairLock<ClickHandler?>(initialState: nil)
    @MainActor private var monitors: [Any] = []

    /// Creates a stopped monitor; call `start()` on the main actor.
    public init() {}

    /// Called for every user mouse-button press, on the main thread. May be set at any time.
    public var onClick: ClickHandler? {
        get { clickHandler.withLock { $0 } }
        set { clickHandler.withLock { $0 = newValue } }
    }

    /// Whether the event monitors are installed.
    @MainActor public var isRunning: Bool { !monitors.isEmpty }

    /// Installs the event monitors. Idempotent.
    @MainActor public func start() {
        guard monitors.isEmpty else { return }
        LocalInput.warmUp()
        if let global = NSEvent.addGlobalMonitorForEvents(matching: Self.eventMask, handler: { [weak self] event in
            self?.handle(event)
        }) {
            monitors.append(global)
        } else {
            Log.activity.error("Could not install the global mouse monitor; mouse priority and click learning are off")
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: Self.eventMask, handler: { [weak self] event in
            self?.handle(event)
            return event
        }) {
            monitors.append(local)
        }
        Log.activity.info("Activity monitor started (\(self.monitors.count) event monitors)")
    }

    /// Removes the event monitors. Call before releasing the monitor. Idempotent.
    @MainActor public func stop() {
        guard !monitors.isEmpty else { return }
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        Log.activity.info("Activity monitor stopped")
    }

    /// Recent user activity for the decision engine. Any thread; non-blocking.
    ///
    /// - Parameters:
    ///   - now: The pipeline's current time; a mouse button held down right now counts as mouse activity at
    ///     `now` (or the current uptime, whichever is later).
    ///   - remote: Universal Control routing to include (from `RemoteInputMonitor.currentState()`).
    public func snapshot(now: Timestamp, remote: RemoteInputState) -> ActivitySnapshot {
        let uptime = LocalInput.now
        let key = LocalInput.lastKeyboardActivity(now: uptime)
        let held = LocalInput.anyButtonHeld() ? Swift.max(now, uptime) : nil
        return recorder.withLock { $0.snapshot(lastKeyActivity: key, buttonHeldAt: held, remote: remote) }
    }

    /// The last user pointer position seen in an event (desktop space) and when. Any thread.
    public var lastPointer: (location: CGPoint, at: Timestamp)? {
        recorder.withLock { r in
            guard let location = r.lastPointerLocation, let at = r.lastPointerLocationTime else { return nil }
            return (location, at)
        }
    }

    /// The last user click with a known location. Any thread.
    public var lastClick: ClickEvent? { recorder.withLock { $0.lastClick } }

    /// Diagnostics counters. Any thread.
    public var counters: Counters {
        recorder.withLock { Counters(userEvents: $0.userEventCount, syntheticEvents: $0.syntheticEventCount) }
    }

    // Runs on the main thread (NSEvent monitors are called there). Only Sendable values enter the lock.
    private func handle(_ event: NSEvent) {
        guard let activity = Self.activity(for: event) else { return }
        let cgEvent = event.cgEvent
        let synthetic = cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticEventTag.value
        let location = cgEvent?.location
        let eventTime = event.timestamp
        let receivedAt = LocalInput.now
        let click = recorder.withLock {
            $0.record(activity, eventTime: eventTime, receivedAt: receivedAt, location: location, synthetic: synthetic)
        }
        if let click, let handler = onClick {
            handler(click)
        }
    }

    private static func activity(for event: NSEvent) -> PointerActivity? {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return .moved
        case .leftMouseDown: return .buttonDown(0)
        case .rightMouseDown: return .buttonDown(1)
        case .otherMouseDown: return .buttonDown(Swift.max(2, event.buttonNumber))
        case .leftMouseUp: return .buttonUp(0)
        case .rightMouseUp: return .buttonUp(1)
        case .otherMouseUp: return .buttonUp(Swift.max(2, event.buttonNumber))
        case .scrollWheel: return .scroll
        case .magnify, .rotate, .swipe, .smartMagnify: return .gesture
        default: return nil
        }
    }
}
