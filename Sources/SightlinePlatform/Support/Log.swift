import os

/// Unified-log categories. Decisions are logged at debug level with their reason, never with window
/// titles, key data or image data. Stream them with:
///   /usr/bin/log stream --level debug --predicate 'subsystem == "dev.sightline.app"'
public enum Log {
    public static let subsystem = "dev.sightline.app"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let camera = Logger(subsystem: subsystem, category: "camera")
    public static let vision = Logger(subsystem: subsystem, category: "vision")
    public static let pipeline = Logger(subsystem: subsystem, category: "pipeline")
    public static let decision = Logger(subsystem: subsystem, category: "decision")
    public static let focus = Logger(subsystem: subsystem, category: "focus")
    public static let panes = Logger(subsystem: subsystem, category: "panes")
    public static let activity = Logger(subsystem: subsystem, category: "activity")
    public static let system = Logger(subsystem: subsystem, category: "system")
    public static let displays = Logger(subsystem: subsystem, category: "displays")
    public static let calibration = Logger(subsystem: subsystem, category: "calibration")
    public static let learning = Logger(subsystem: subsystem, category: "learning")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
}
