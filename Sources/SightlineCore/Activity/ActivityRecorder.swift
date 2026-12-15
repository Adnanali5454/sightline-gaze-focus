import CoreGraphics
import Foundation

/// A user mouse or trackpad event as the activity monitor classifies it. Keyboard input never arrives as
/// events: it is polled as "seconds since the last key press", so no key data ever reaches Sightline.
public enum PointerActivity: Sendable, Equatable {
    /// The pointer moved, with or without a button held (mouseMoved and every drag event).
    case moved
    /// A mouse button went down: 0 = left, 1 = right, 2+ = other buttons.
    case buttonDown(Int)
    /// A mouse button went up.
    case buttonUp(Int)
    /// Scroll wheel or two-finger scroll.
    case scroll
    /// Trackpad gesture: magnify, rotate, swipe or smart magnify.
    case gesture
}

/// Remembers when the user last used the mouse or trackpad, where the pointer was, and the last click, and
/// builds the `ActivitySnapshot` the decision engine consumes. Pure: every time comes from the caller.
///
/// Events Sightline generated itself (tagged with `SyntheticEventTag`) are counted but otherwise ignored,
/// so Sightline's own click fallback never looks like the user using the mouse.
public struct ActivityRecorder: Sendable, Equatable {
    /// Event timestamps further than this from the time the event was received are not trusted (some
    /// synthesized events carry 0 or a stale time); the receive time is used instead.
    public static let maximumTimestampSkew: Double = 5

    /// Last user mouse or trackpad movement, click, scroll or gesture.
    public private(set) var lastUserMouseActivity: Timestamp?
    /// Last user mouse-button press.
    public private(set) var lastUserClick: Timestamp?
    /// Last user mouse-button press with a known location.
    public private(set) var lastClick: ClickEvent?
    /// Pointer position (desktop space) from the most recent user pointer event that carried one.
    public private(set) var lastPointerLocation: CGPoint?
    /// When `lastPointerLocation` was recorded.
    public private(set) var lastPointerLocationTime: Timestamp?
    /// Number of user events recorded (diagnostics).
    public private(set) var userEventCount = 0
    /// Number of Sightline-generated events ignored (diagnostics).
    public private(set) var syntheticEventCount = 0

    public init() {}

    /// Records one pointer event and returns the click to report when it is a user button press with a
    /// location.
    ///
    /// - Parameters:
    ///   - eventTime: The event's own timestamp (NSEvent.timestamp, uptime seconds).
    ///   - receivedAt: Uptime when the event was handled, used when `eventTime` is implausible.
    ///   - location: Desktop-space pointer position carried by the event, if any.
    ///   - synthetic: The event carries Sightline's own tag and must not count as user activity.
    @discardableResult
    public mutating func record(_ activity: PointerActivity, eventTime: Timestamp, receivedAt: Timestamp,
                                location: CGPoint?, synthetic: Bool) -> ClickEvent? {
        if synthetic {
            syntheticEventCount += 1
            return nil
        }
        userEventCount += 1
        let t = Self.trustedTime(eventTime, receivedAt: receivedAt)
        lastUserMouseActivity = Swift.max(lastUserMouseActivity ?? t, t)
        let point = location.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
        if let point, activity != .gesture, t >= (lastPointerLocationTime ?? -.infinity) {
            lastPointerLocation = point
            lastPointerLocationTime = t
        }
        guard case .buttonDown(let button) = activity else { return nil }
        lastUserClick = Swift.max(lastUserClick ?? t, t)
        guard let point else { return nil }
        let click = ClickEvent(t: t, location: point, button: Swift.max(button, 0))
        lastClick = click
        return click
    }

    /// The activity snapshot for the decision engine.
    ///
    /// - Parameters:
    ///   - lastKeyActivity: Last key press or modifier change, polled by the caller.
    ///   - buttonHeldAt: Set to the current time while a mouse button is held down (a drag paused mid-way
    ///     produces no events, yet the user is still using the mouse).
    ///   - remote: Universal Control routing to pass through.
    public func snapshot(lastKeyActivity: Timestamp?, buttonHeldAt: Timestamp? = nil,
                         remote: RemoteInputState) -> ActivitySnapshot {
        ActivitySnapshot(lastKeyActivity: lastKeyActivity,
                         lastUserMouseActivity: IdleTime.mostRecent(lastUserMouseActivity, buttonHeldAt),
                         lastUserClick: lastUserClick, remoteInput: remote)
    }

    /// The event's own timestamp when it is plausible, else the time it was received.
    public static func trustedTime(_ eventTime: Timestamp, receivedAt: Timestamp) -> Timestamp {
        guard eventTime.isFinite, eventTime > 0, abs(eventTime - receivedAt) <= maximumTimestampSkew else {
            return receivedAt
        }
        return eventTime
    }
}

/// Converts CoreGraphics "seconds since the last event" readings into timestamps.
public enum IdleTime {
    /// Timestamp of the last event, given "seconds since the last event of this kind" read at uptime `now`.
    /// Nil when the reading is invalid or no such event happened since boot (CoreGraphics then reports
    /// roughly the whole uptime).
    public static func lastEventTime(secondsSince: Double, now: Timestamp) -> Timestamp? {
        guard secondsSince.isFinite, now.isFinite else { return nil }
        let seconds = Swift.max(secondsSince, 0)
        guard seconds < now - 1 else { return nil }
        return now - seconds
    }

    /// The latest of the given times, ignoring nils.
    public static func mostRecent(_ times: Timestamp?...) -> Timestamp? {
        times.compactMap { $0 }.max()
    }
}
