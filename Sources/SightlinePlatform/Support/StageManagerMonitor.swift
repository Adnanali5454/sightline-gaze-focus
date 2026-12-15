import Foundation

/// Whether Stage Manager is on. With Stage Manager, only windows on a display's center stage are focus
/// targets: activating a window from the side strip swaps the whole stage.
///
/// There is no public API; this reads the WindowManager preference domain on demand, as Rectangle does
/// (Sightline is not sandboxed, so it can read another domain). Re-read on Space changes and app activation,
/// or every couple of seconds. Any thread; about 1 µs.
public enum StageManagerMonitor {
    /// Stage Manager settings.
    public struct State: Sendable, Equatable {
        /// Stage Manager is on.
        public var enabled: Bool
        /// Raw "Show windows from an application" setting (All at Once / One at a Time; which value means which
        /// is unconfirmed), nil when unset.
        public var appWindowGrouping: Int?

        public init(enabled: Bool, appWindowGrouping: Int?) {
            self.enabled = enabled
            self.appWindowGrouping = appWindowGrouping
        }
    }

    /// Reads the current settings.
    public static func read() -> State {
        let defaults = UserDefaults(suiteName: UndocumentedSystemNames.windowManagerDomain)
        let enabled = defaults?.bool(forKey: UndocumentedSystemNames.stageManagerEnabledKey) ?? false
        let grouping = (defaults?.object(forKey: UndocumentedSystemNames.stageManagerGroupingKey) as? NSNumber)?.intValue
        return State(enabled: enabled, appWindowGrouping: grouping)
    }

    /// Whether Stage Manager is on.
    public static func isEnabled() -> Bool {
        read().enabled
    }
}
