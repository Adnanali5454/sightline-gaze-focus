import Foundation

/// How Sightline treats windows of a given app when moving focus within a display.
public enum AppFocusMode: String, Codable, Sendable, CaseIterable {
    /// Focus the split pane under your gaze (terminals and editors on the allowlist).
    case pane
    /// Only switch between whole windows.
    case windowOnly
    /// Never move focus into or within this app's windows because of gaze.
    case ignore
}

/// Modifier keys of a keyboard shortcut, independent of Carbon/AppKit constants.
public struct ShortcutModifiers: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let command = ShortcutModifiers(rawValue: 1 << 0)
    public static let option = ShortcutModifiers(rawValue: 1 << 1)
    public static let control = ShortcutModifiers(rawValue: 1 << 2)
    public static let shift = ShortcutModifiers(rawValue: 1 << 3)

    /// Display form in the conventional macOS order: ⌃⌥⇧⌘.
    public var symbols: String {
        (contains(.control) ? "⌃" : "") + (contains(.option) ? "⌥" : "")
            + (contains(.shift) ? "⇧" : "") + (contains(.command) ? "⌘" : "")
    }
}

/// A global keyboard shortcut: a macOS virtual key code plus modifiers.
public struct KeyboardShortcut: Codable, Sendable, Hashable {
    public var virtualKey: UInt32
    public var modifiers: ShortcutModifiers
    /// Human-readable key name captured when the shortcut was recorded (for display only).
    public var keyName: String

    public init(virtualKey: UInt32, modifiers: ShortcutModifiers, keyName: String) {
        self.virtualKey = virtualKey
        self.modifiers = modifiers
        self.keyName = keyName
    }

    /// ⌃⌥⌘G. The spec suggested ⇧⌘G, but a global hotkey swallows the combination system-wide, and ⇧⌘G is
    /// "Find Previous" in VS Code, Chrome, Safari and most editors (and "Go to Folder" in Finder).
    public static let defaultPause = KeyboardShortcut(virtualKey: 0x05, modifiers: [.control, .option, .command], keyName: "G")

    public var displayString: String { modifiers.symbols + keyName }
}

/// Every user-adjustable setting, with the spec's defaults. Persisted as JSON.
public struct SightlineSettings: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version = SightlineSettings.currentVersion

    // MARK: Switching screens
    /// How long you must keep facing another display before focus moves there (spec: 100–1500 ms).
    public var screenDwell: Double = 0.30
    /// "Head turn needed": how far you turn from the current display toward a neighbour before it counts,
    /// in turn-fraction units (0 = current display's centre, 0.5 = the calibrated bezel, 1 = neighbour's centre).
    public var headTurnNeeded: Double = 0.50
    /// Hysteresis dead band around the boundary (spec: 15%). Switching needs a turn fraction of at least
    /// max(headTurnNeeded + switchBackMargin/2, 0.525), so switching back needs an extra turn of about this much.
    public var switchBackMargin: Double = 0.15

    // MARK: Within the same screen
    public var windowPaneFocusEnabled = true
    public var paneDwell: Double = 0.30
    public var allowClickFallback = true
    /// Per-app overrides keyed by bundle identifier.
    public var appModes: [String: AppFocusMode] = [:]

    // MARK: While typing
    public var typingHoldEnabled = true
    /// Panes stay put for this long after the last keystroke.
    public var typingPause: Double = 3.0
    /// Screen switches during the typing hold need this longer dwell.
    public var typingScreenDwell: Double = 1.0

    // MARK: Mouse
    /// While the mouse/trackpad is in use, and for this long after, Sightline never moves focus or the pointer.
    public var mouseQuietPeriod: Double = 1.5

    // MARK: Camera
    /// AVCaptureDevice.uniqueID of the chosen camera; nil picks the built-in camera automatically.
    public var cameraUniqueID: String?

    // MARK: Other computers (Universal Control)
    /// After Universal Control hands input back to this Mac, wait this long (plus a fresh dwell) before acting.
    public var remoteInputReturnGrace: Double = 1.0

    // MARK: Extras
    public var showGazeDot = false
    public var learnFromClicks = true
    public var launchAtLogin = true
    public var pauseShortcut: KeyboardShortcut = .defaultPause

    // MARK: Advanced (not in the Settings UI)
    /// Minimum gap between focus commands, to prevent oscillation.
    public var cooldown: Double = 0.4
    /// A window is a target only if at least this much of the gaze distribution falls on its visible area.
    public var windowProbabilityThreshold: Double = 0.70
    /// A pane is a target only if at least this much of the gaze distribution falls on it.
    public var paneProbabilityThreshold: Double = 0.80
    /// Minimum confidence for the facing zone (research: gate at 0.7).
    public var minZoneConfidence: Double = 0.70
    /// Gaze may drop out (blinks, brief detection misses) for this long without resetting dwell timers.
    public var gapTolerance: Double = 0.35
    /// Write the numbers-only diagnostics log (see Diagnostics).
    public var diagnosticsLogging = false

    public init() {}

    /// The value with every field forced into its supported range.
    public func clamped() -> SightlineSettings {
        var s = self
        s.screenDwell = s.screenDwell.clamped(0.1, 1.5)
        s.headTurnNeeded = s.headTurnNeeded.clamped(0.4, 0.85)
        s.switchBackMargin = s.switchBackMargin.clamped(0.05, 0.3)
        s.paneDwell = s.paneDwell.clamped(0.1, 1.5)
        s.typingPause = s.typingPause.clamped(0.5, 10)
        s.typingScreenDwell = s.typingScreenDwell.clamped(0.2, 3)
        s.mouseQuietPeriod = s.mouseQuietPeriod.clamped(0.3, 5)
        s.remoteInputReturnGrace = s.remoteInputReturnGrace.clamped(0, 5)
        s.cooldown = s.cooldown.clamped(0.1, 2)
        s.windowProbabilityThreshold = s.windowProbabilityThreshold.clamped(0.5, 0.99)
        s.paneProbabilityThreshold = s.paneProbabilityThreshold.clamped(0.5, 0.99)
        s.minZoneConfidence = s.minZoneConfidence.clamped(0.3, 0.95)
        s.gapTolerance = s.gapTolerance.clamped(0.1, 1)
        return s
    }

    /// Effective focus mode for an app: the user's override, else pane mode for allowlisted
    /// terminals/editors (Electron ones only by override, see `ElectronApps`), else whole windows.
    public func focusMode(forBundleID bundleID: String?) -> AppFocusMode {
        guard let bundleID else { return .windowOnly }
        if let mode = appModes[bundleID] { return mode }
        if ElectronApps.contains(bundleID) { return .windowOnly }  // AXManualAccessibility turns on the app's screen-reader accessibility state
        return PaneAllowlist.contains(bundleID) ? .pane : .windowOnly
    }

    /// Apps set to "Ignore": no focus command ever targets their windows, screen switches included.
    public var ignoredBundleIDs: Set<String> { Set(appModes.filter { $0.value == .ignore }.keys) }

    // Tolerant decoding: missing keys (older files) fall back to defaults instead of failing.
    public init(from decoder: any Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ current: T) -> T { (try? c.decodeIfPresent(T.self, forKey: key)) ?? current }
        version = read(.version, version)
        screenDwell = read(.screenDwell, screenDwell)
        headTurnNeeded = read(.headTurnNeeded, headTurnNeeded)
        switchBackMargin = read(.switchBackMargin, switchBackMargin)
        windowPaneFocusEnabled = read(.windowPaneFocusEnabled, windowPaneFocusEnabled)
        paneDwell = read(.paneDwell, paneDwell)
        allowClickFallback = read(.allowClickFallback, allowClickFallback)
        appModes = read(.appModes, appModes)
        typingHoldEnabled = read(.typingHoldEnabled, typingHoldEnabled)
        typingPause = read(.typingPause, typingPause)
        typingScreenDwell = read(.typingScreenDwell, typingScreenDwell)
        mouseQuietPeriod = read(.mouseQuietPeriod, mouseQuietPeriod)
        cameraUniqueID = read(.cameraUniqueID, cameraUniqueID)
        remoteInputReturnGrace = read(.remoteInputReturnGrace, remoteInputReturnGrace)
        showGazeDot = read(.showGazeDot, showGazeDot)
        learnFromClicks = read(.learnFromClicks, learnFromClicks)
        launchAtLogin = read(.launchAtLogin, launchAtLogin)
        pauseShortcut = read(.pauseShortcut, pauseShortcut)
        cooldown = read(.cooldown, cooldown)
        windowProbabilityThreshold = read(.windowProbabilityThreshold, windowProbabilityThreshold)
        paneProbabilityThreshold = read(.paneProbabilityThreshold, paneProbabilityThreshold)
        minZoneConfidence = read(.minZoneConfidence, minZoneConfidence)
        gapTolerance = read(.gapTolerance, gapTolerance)
        diagnosticsLogging = read(.diagnosticsLogging, diagnosticsLogging)
        self = clamped()
    }
}

/// Terminals and editors that get split-pane focus by default (spec §1.2 B), except the Electron ones (`ElectronApps`),
/// which get it only when the user sets them to Pane.
public enum PaneAllowlist {
    public static let exactBundleIDs: Set<String> = [
        "com.googlecode.iterm2",            // iTerm2
        "com.apple.Terminal",               // Terminal
        "com.mitchellh.ghostty",            // Ghostty
        "dev.warp.Warp-Stable", "dev.warp.Warp-Preview", "dev.warp.Warp",  // Warp
        "net.kovidgoyal.kitty",             // kitty
        "com.github.wez.wezterm",           // WezTerm
        "co.zeit.hyper",                    // Hyper
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",  // VS Code
        "com.todesktop.230313mzl4w4u92",    // Cursor
        "com.exafunction.windsurf",         // Windsurf
        "com.vscodium", "com.vscodium.VSCodiumInsiders",  // VSCodium
        "dev.zed.Zed", "dev.zed.Zed-Preview",  // Zed
        "com.sublimetext.4", "com.sublimetext.3",  // Sublime Text
        "com.apple.dt.Xcode",               // Xcode
        "com.google.android.studio",        // Android Studio
    ]

    /// JetBrains IDEs share a bundle-id prefix (IntelliJ, PyCharm, WebStorm, GoLand, CLion, Rider, ...).
    public static let prefixes = ["com.jetbrains."]

    public static func contains(_ bundleID: String) -> Bool {
        exactBundleIDs.contains(bundleID) || prefixes.contains { bundleID.hasPrefix($0) }
    }
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}
