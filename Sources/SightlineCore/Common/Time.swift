import Foundation

/// Seconds on the monotonic uptime clock: the base of `ProcessInfo.systemUptime`, `NSEvent.timestamp`,
/// and CGEvent timestamps (nanoseconds / 1e9). Every in-memory decision uses this timebase so that
/// camera frames, key/mouse activity and focus commands are directly comparable.
///
/// Never persisted: uptime restarts at boot. Anything saved to disk uses `Date`.
public typealias Timestamp = Double
