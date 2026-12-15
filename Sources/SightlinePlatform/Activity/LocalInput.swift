import CoreGraphics
import Foundation
import SightlineCore

/// When this Mac's own keyboard, mouse and trackpad were last used, read from the HID system state that
/// CoreGraphics keeps for idle timing. No events are received and nothing about keys is read: only
/// "seconds since the last event of this type".
///
/// Every function is safe on any thread and costs well under a microsecond (a shared-memory read) once the
/// process has a window-server connection; the very first call in a process takes about 18 ms, so
/// `warmUp()` is called on the main thread at start-up.
///
/// Input that Universal Control forwards to another Mac is filtered before the window server and never
/// shows up here, which is what makes these readings usable as contradiction checks for its routing state.
public enum LocalInput {
    private static let keyboardTypes: [CGEventType] = [.keyDown, .flagsChanged]
    private static let pointerTypes: [CGEventType] = [
        .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .rightMouseDragged,
        .scrollWheel,
    ]

    /// Current uptime (the `Timestamp` base).
    public static var now: Timestamp { ProcessInfo.processInfo.systemUptime }

    /// Opens the window-server connection so later reads from the video queue are cheap.
    public static func warmUp() {
        _ = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    }

    // VERIFY: whether reading keyboard idle time needs Input Monitoring (kTCCServiceListenEvent) on macOS 14+.
    // Research probes read it without any prompt, but they ran with a terminal as the responsible process.
    /// Last key press on this Mac (key-down only).
    public static func lastKeyPress(now: Timestamp = LocalInput.now) -> Timestamp? {
        lastEvent(of: [.keyDown], now: now)
    }

    /// Last key press or modifier-key change on this Mac.
    public static func lastKeyboardActivity(now: Timestamp = LocalInput.now) -> Timestamp? {
        lastEvent(of: keyboardTypes, now: now)
    }

    /// Last pointer movement, click, drag or scroll on this Mac's own mouse or trackpad.
    public static func lastPointerActivity(now: Timestamp = LocalInput.now) -> Timestamp? {
        lastEvent(of: pointerTypes, now: now)
    }

    /// Last keyboard or pointer input of any kind above.
    public static func lastInput(now: Timestamp = LocalInput.now) -> Timestamp? {
        IdleTime.mostRecent(lastKeyboardActivity(now: now), lastPointerActivity(now: now))
    }

    /// Whether a mouse button is held down right now (a paused drag produces no events).
    public static func anyButtonHeld() -> Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left)
            || CGEventSource.buttonState(.hidSystemState, button: .right)
            || CGEventSource.buttonState(.hidSystemState, button: .center)
    }

    /// Current pointer position in desktop space (Quartz global coordinates). About 15 µs (window-server
    /// round trip); safe on any thread.
    public static func pointerLocation() -> CGPoint? {
        guard let location = CGEvent(source: nil)?.location, location.x.isFinite, location.y.isFinite else { return nil }
        return location
    }

    private static func lastEvent(of types: [CGEventType], now: Timestamp) -> Timestamp? {
        guard let seconds = types.map({ CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }).min() else {
            return nil
        }
        return IdleTime.lastEventTime(secondsSince: seconds, now: now)
    }
}
