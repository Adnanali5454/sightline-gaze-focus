import Foundation

/// Software frame-rate limiter keyed by capture timestamps: passes frames at `targetFPS` (15 normally, 5
/// when idle) whatever rate the camera delivers.
///
/// The camera's own rate cannot go low enough (the built-in FaceTime camera's formats all run at 15-30 fps,
/// so 5 fps is only possible in software), and other apps sharing the camera can change it. The gate keeps a
/// schedule of due times exactly one target interval apart and passes the first frame that arrives at or
/// after `due - tolerance`. Because the schedule advances by the interval rather than restarting at each
/// accepted frame, a 25 or 24 fps source still yields 15 fps on average (a naive "at least 1/15 s since the
/// last frame" rule gives 12.5 fps from 25 fps). After a gap, or when the source is slower than the target,
/// the schedule re-anchors on the accepted frame so no burst follows. Changing the target takes effect on
/// the next frame.
public struct FrameGate: Sendable, Equatable {
    /// Frames per second the gate lets through (1-60).
    public private(set) var targetFPS: Double
    /// How early, as a fraction of the target interval, a frame may arrive and still count as on time. Absorbs
    /// timestamp jitter; must stay below 0.5 so a frame can never be accepted twice in one interval.
    public var tolerance: Double = 0.25

    private var nextDue: Timestamp?
    private var lastAccepted: Timestamp?
    /// Frames accepted and rejected since creation (never reset; for diagnostics).
    public private(set) var acceptedCount = 0
    /// See `acceptedCount`.
    public private(set) var rejectedCount = 0

    /// A backwards jump larger than this (seconds) is treated as a new timeline instead of a stale frame.
    public static let timelineResetThreshold: Double = 1.0

    /// A gate passing `targetFPS` (clamped to 1-60); its first frame is always accepted.
    public init(targetFPS: Double = 15) {
        self.targetFPS = Self.clamp(targetFPS)
    }

    /// Target interval between accepted frames, seconds.
    public var interval: Double { 1 / targetFPS }

    /// Changes the target rate. The schedule re-anchors on the last accepted frame, so raising the rate lets
    /// the very next frame through if a full new interval has already passed.
    public mutating func setTargetFPS(_ fps: Double) {
        let clamped = Self.clamp(fps)
        guard clamped != targetFPS else { return }
        targetFPS = clamped
        if let last = lastAccepted { nextDue = last + interval }
    }

    /// Decides whether the frame captured at `t` (uptime seconds) is processed. Call once per delivered frame,
    /// in capture order.
    public mutating func shouldAccept(_ t: Timestamp) -> Bool {
        guard t.isFinite else {
            rejectedCount += 1
            return false
        }
        if let last = lastAccepted, t < last {
            if last - t > Self.timelineResetThreshold {
                reset()
            } else {
                rejectedCount += 1
                return false
            }
        }
        let early = tolerance * interval
        if let due = nextDue, t < due - early {
            rejectedCount += 1
            return false
        }
        var due = (nextDue ?? t) + interval
        // Behind schedule (a gap, or a source slower than the target): the next frame would pass however soon
        // it came, so restart the schedule from this frame.
        if due - early <= t { due = t + interval }
        nextDue = due
        lastAccepted = t
        acceptedCount += 1
        return true
    }

    /// Forgets the schedule (after a session restart); the next frame is accepted.
    public mutating func reset() {
        nextDue = nil
        lastAccepted = nil
    }

    /// A frame rate forced into the supported 1-60 fps (15 for non-finite input).
    public static func clamp(_ fps: Double) -> Double {
        guard fps.isFinite else { return 15 }
        return Swift.min(Swift.max(fps, 1), 60)
    }
}

/// Events per second over a sliding window, from event timestamps (for delivered/processed fps readouts).
public struct RateMeter: Sendable, Equatable {
    /// Length of the averaging window, seconds.
    public var window: Double
    private var times: [Timestamp] = []
    private let capacity: Int

    /// - Parameters:
    ///   - window: averaging window in seconds.
    ///   - capacity: most timestamps kept (bounds memory; enough for 60 fps over `window` by default).
    public init(window: Double = 2, capacity: Int = 128) {
        self.window = window
        self.capacity = max(capacity, 2)
    }

    /// Records one event at `t`.
    public mutating func record(_ t: Timestamp) {
        guard t.isFinite else { return }
        times.append(t)
        let cutoff = t - window
        if let firstKept = times.firstIndex(where: { $0 >= cutoff }), firstKept > 0 {
            times.removeFirst(firstKept)
        }
        if times.count > capacity { times.removeFirst(times.count - capacity) }
    }

    /// Rate over the window ending at `now`; 0 when fewer than two events fall inside it.
    public func rate(at now: Timestamp) -> Double {
        let recent = times.filter { $0 > now - window && $0 <= now }
        guard recent.count >= 2, let first = recent.first, let last = recent.last, last > first else { return 0 }
        return Double(recent.count - 1) / (last - first)
    }

    /// Forgets all events.
    public mutating func reset() { times.removeAll(keepingCapacity: true) }
}
