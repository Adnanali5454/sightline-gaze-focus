import Foundation

/// Watches, per display, how often the display Sightline believed you were facing disagrees with the display
/// you click on, and raises an alert when that rate jumps (monitor moved, camera moved, lid angle changed).
///
/// Research methods-16: only confidently predicted clicks count; at most one counted click per 2 s per display
/// (bursts are correlated); a window of the last 40 (at most 7 days old), evaluated from 25; the threshold adapts
/// to the display's baseline mismatch rate (12/40 at ≤ 8% baseline, rising to 17/40 at 15%); at most one alert
/// per display per 24 h; re-armed after recalibration or 40 clicks below 15%.
public struct DriftDetector: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public struct Outcome: Codable, Sendable, Equatable {
        public var date: Date
        public var mismatch: Bool
    }

    public struct DisplayState: Codable, Sendable, Equatable {
        public var window: [Outcome] = []
        /// Outcomes since calibration used to estimate the baseline (first 40).
        public var baselineCount = 0
        public var baselineMismatches = 0
        public var lastCountedUptime: Timestamp?
        public var lastAlert: Date?
        public var armed = true
        public var healthyStreak = 0
    }

    public var version = DriftDetector.currentVersion
    public var displays: [DisplayKey: DisplayState] = [:]

    public var windowSize = 40
    public var minimumToEvaluate = 25
    public var maxAge: Double = 7 * 24 * 3600
    public var minimumInterval: Double = 2
    public var alertInterval: Double = 24 * 3600

    public init() {}

    public struct Alert: Sendable, Equatable {
        public var display: DisplayKey
        public var mismatches: Int
        public var count: Int
    }

    /// Baseline-adaptive threshold for a full window of 40.
    public static func threshold(baselineRate: Double) -> Int {
        switch baselineRate {
        case ..<0.081: return 12
        case ..<0.101: return 13
        case ..<0.121: return 15
        default: return 17
        }
    }

    /// Records one confidently predicted click. Returns an alert when drift is detected.
    public mutating func record(display: DisplayKey, mismatch: Bool, date: Date, uptime: Timestamp) -> Alert? {
        var s = displays[display] ?? DisplayState()
        if let last = s.lastCountedUptime, uptime - last < minimumInterval, uptime >= last {
            return nil
        }
        s.lastCountedUptime = uptime
        s.window.append(Outcome(date: date, mismatch: mismatch))
        s.window.removeAll { date.timeIntervalSince($0.date) > maxAge }
        if s.window.count > windowSize { s.window.removeFirst(s.window.count - windowSize) }
        if s.baselineCount < windowSize {
            s.baselineCount += 1
            if mismatch { s.baselineMismatches += 1 }
        }
        defer { displays[display] = s }

        let n = s.window.count
        let mismatches = s.window.filter(\.mismatch).count
        let rate = Double(mismatches) / Double(max(n, 1))
        if !s.armed {
            s.healthyStreak = rate < 0.15 ? s.healthyStreak + 1 : 0
            if s.healthyStreak >= windowSize { s.armed = true; s.healthyStreak = 0 }
            return nil
        }
        guard n >= minimumToEvaluate else { return nil }
        let baseline = s.baselineCount >= windowSize ? Double(s.baselineMismatches) / Double(s.baselineCount) : 0.05
        let needed = Int((Double(Self.threshold(baselineRate: baseline)) * Double(n) / Double(windowSize)).rounded(.up))
        guard mismatches >= needed else { return nil }
        if let last = s.lastAlert, date.timeIntervalSince(last) < alertInterval { return nil }
        s.lastAlert = date
        s.armed = false
        s.healthyStreak = 0
        return Alert(display: display, mismatches: mismatches, count: n)
    }

    /// Forgets history (after recalibration).
    public mutating func reset() { displays = [:] }
}
