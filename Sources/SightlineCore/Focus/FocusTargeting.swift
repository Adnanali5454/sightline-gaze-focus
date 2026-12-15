import CoreGraphics
import Foundation

/// Whether a window can be focused right now, and if not, why. Sightline never deminiaturizes, unhides or
/// switches Spaces to reach a window, so only windows already visible on their display's current Space qualify.
public enum WindowEligibility: String, Sendable, Equatable {
    case eligible
    /// Not in the on-screen list: closed, minimized, on another Space, or hidden behind a Stage Manager stage.
    case notOnScreen
    /// Its app is hidden (⌘H).
    case appHidden
    /// One of Sightline's own windows.
    case ownProcess
    /// Universal Control, Stage Manager, the Dock or other system UI.
    case excludedApp
    /// Its app is set to "Ignore".
    case ignoredApp
    /// In a Stage Manager side strip; activating it would swap the stage.
    case stageManagerStrip
    /// On screen, but on another display than the one being focused.
    case otherDisplay
}

/// What the platform knows about the desktop at the moment a command executes.
public struct FocusEnvironment: Sendable, Equatable {
    /// Eligible on-screen windows, front to back, with displays assigned (see `WindowListFilter`).
    public var onScreen: [WindowRef]
    /// Processes whose app is hidden.
    public var hiddenPIDs: Set<Int32>
    /// Sightline's own process.
    public var ownPID: Int32
    /// Windows in a Stage Manager side strip.
    public var stripWindowIDs: Set<UInt32>
    /// Apps the user set to "Ignore" (`SightlineSettings.ignoredBundleIDs`).
    public var ignoredBundleIDs: Set<String>

    public init(onScreen: [WindowRef], hiddenPIDs: Set<Int32> = [], ownPID: Int32, stripWindowIDs: Set<UInt32> = [],
                ignoredBundleIDs: Set<String> = []) {
        self.onScreen = onScreen
        self.hiddenPIDs = hiddenPIDs
        self.ownPID = ownPID
        self.stripWindowIDs = stripWindowIDs
        self.ignoredBundleIDs = ignoredBundleIDs
    }

    /// Whether the app is set to "Ignore".
    func isIgnored(_ bundleID: String?) -> Bool { bundleID.map(ignoredBundleIDs.contains) ?? false }
}

/// Picks focus targets from the live desktop state. Pure.
public enum FocusPlanner {
    /// Where a display command's window came from.
    public enum WindowSource: String, Sendable, Equatable {
        /// The window under the gaze that the decision engine asked for.
        case preferred
        /// The most recently used eligible window on that display.
        case recent
        /// The frontmost eligible window on that display.
        case topmost
    }

    /// What `focusDisplay` should do.
    public enum DisplayTarget: Sendable, Equatable {
        case window(WindowRef, WindowSource)
        /// No eligible window on the display: only move the pointer there.
        case pointerOnly
    }

    /// The live on-screen window that `ref` denotes (fresh frame and display), found by window id when known and by
    /// pid plus frame otherwise.
    public static func live(_ ref: WindowRef, in env: FocusEnvironment) -> WindowRef? {
        if ref.windowID != 0 {
            return env.onScreen.first { $0.windowID == ref.windowID && $0.pid == ref.pid }
        }
        return WindowMatching.uniqueMatch(pid: ref.pid, frame: ref.frame, in: env.onScreen)
    }

    /// Eligibility of `ref` (optionally requiring it to be on `display`), with the live window when eligible.
    public static func eligibility(of ref: WindowRef, on display: DisplayKey? = nil,
                                   in env: FocusEnvironment) -> (WindowEligibility, WindowRef?) {
        if ref.pid == env.ownPID { return (.ownProcess, nil) }
        if FocusExclusions.isExcluded(bundleID: ref.bundleID) { return (.excludedApp, nil) }
        if env.isIgnored(ref.bundleID) { return (.ignoredApp, nil) }
        if env.hiddenPIDs.contains(ref.pid) { return (.appHidden, nil) }
        guard let window = live(ref, in: env) else { return (.notOnScreen, nil) }
        if FocusExclusions.isExcluded(bundleID: window.bundleID) { return (.excludedApp, nil) }
        if env.isIgnored(window.bundleID) { return (.ignoredApp, nil) }
        if env.stripWindowIDs.contains(window.windowID) { return (.stageManagerStrip, nil) }
        if let display, window.display != display { return (.otherDisplay, nil) }
        return (.eligible, window)
    }

    /// The window `focusDisplay` should focus: the preferred window if eligible there, else the first eligible window
    /// in that display's recently-used list, else the frontmost eligible window on the display, else pointer only.
    public static func target(forDisplay display: DisplayKey, preferred: WindowRef?, recentWindowIDs: [UInt32],
                              in env: FocusEnvironment) -> DisplayTarget {
        if let preferred, case (.eligible, let window?) = eligibility(of: preferred, on: display, in: env) {
            return .window(window, .preferred)
        }
        for id in recentWindowIDs {
            guard let candidate = env.onScreen.first(where: { $0.windowID == id }) else { continue }
            if case (.eligible, let window?) = eligibility(of: candidate, on: display, in: env) {
                return .window(window, .recent)
            }
        }
        for candidate in env.onScreen where candidate.display == display {
            if case (.eligible, let window?) = eligibility(of: candidate, on: display, in: env) {
                return .window(window, .topmost)
            }
        }
        return .pointerOnly
    }
}

/// Matching windows without CGWindowIDs (when `_AXUIElementGetWindow` is unavailable). Titles are never used:
/// reading them needs Screen Recording.
public enum WindowMatching {
    /// AX positions and kCGWindowBounds share one coordinate space but can differ by a point or two.
    public static let defaultTolerance: Double = 2

    /// Whether two frames are the same within `tolerance` points on every edge and dimension.
    public static func framesMatch(_ a: CGRect, _ b: CGRect, tolerance: Double = defaultTolerance) -> Bool {
        abs(Double(a.minX - b.minX)) <= tolerance && abs(Double(a.minY - b.minY)) <= tolerance
            && abs(Double(a.width - b.width)) <= tolerance && abs(Double(a.height - b.height)) <= tolerance
    }

    /// The only window of `pid` whose frame matches `frame`; nil when none or several match (native tabs, identical
    /// maximized windows), because guessing would focus the wrong window.
    public static func uniqueMatch(pid: Int32, frame: CGRect, in windows: [WindowRef],
                                   tolerance: Double = defaultTolerance) -> WindowRef? {
        let matches = windows.filter { $0.pid == pid && framesMatch($0.frame, frame, tolerance: tolerance) }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// What the platform read back after trying to focus a window.
public struct FocusObservation: Sendable, Equatable {
    /// Process of the frontmost (key-receiving) app.
    public var frontmostPID: Int32?
    /// CGWindowID of that app's kAXFocusedWindow, when it could be mapped.
    public var focusedWindowID: UInt32?
    /// Desktop-space frame of that window (used when the id is unknown).
    public var focusedWindowFrame: CGRect?

    public init(frontmostPID: Int32?, focusedWindowID: UInt32? = nil, focusedWindowFrame: CGRect? = nil) {
        self.frontmostPID = frontmostPID
        self.focusedWindowID = focusedWindowID
        self.focusedWindowFrame = focusedWindowFrame
    }
}

/// Result of checking a focus attempt against what the system reports.
public enum FocusVerdict: String, Sendable, Equatable {
    case verified
    /// Another app is still frontmost.
    case notFrontmost
    /// The app is frontmost but a different window has focus (the AeroSpace #101 pattern).
    case wrongWindow
    /// The app is frontmost but reports no focused window, or it cannot be identified.
    case noFocusedWindow
}

/// Judges focus attempts from what the system reports afterwards, never from Accessibility return codes (an action
/// can report kAXErrorCannotComplete and still have worked).
public enum FocusVerifier {
    /// Focus is verified when the target's app is frontmost AND its focused window is the target (by window id when
    /// both are known, else by frame).
    public static func verdict(_ observation: FocusObservation, target: WindowRef,
                               frameTolerance: Double = WindowMatching.defaultTolerance) -> FocusVerdict {
        guard observation.frontmostPID == target.pid else { return .notFrontmost }
        if let id = observation.focusedWindowID, id != 0, target.windowID != 0 {
            return id == target.windowID ? .verified : .wrongWindow
        }
        guard let frame = observation.focusedWindowFrame else { return .noFocusedWindow }
        return WindowMatching.framesMatch(frame, target.frame, tolerance: frameTolerance) ? .verified : .wrongWindow
    }
}

/// Machine-readable `ExecutionResult.failureReason` values.
public enum FocusFailureReason {
    /// Universal Control had the keyboard or pointer on another Mac right before a side effect.
    public static let gatedRemoteInput = "gatedRemoteInput"
    /// A newer command started (or the task was cancelled) before this one finished.
    public static let superseded = "superseded"
    /// The user used the mouse or trackpad (or held a button) after the command started; the rest of it was skipped.
    public static let userPointerActive = "userPointerActive"
    /// Sightline is not trusted for Accessibility.
    public static let accessibilityDenied = "accessibilityDenied"
    /// The display is not in the current layout.
    public static let displayNotFound = "displayNotFound"
    /// No eligible window on the target display; only the pointer moved.
    public static let noEligibleWindow = "noEligibleWindow"
    /// The target's app is no longer running.
    public static let appNotRunning = "appNotRunning"
    /// No Accessibility element could be found for the target window.
    public static let windowNotFound = "windowNotFound"
    /// The app never became frontmost.
    public static let notFrontmost = FocusVerdict.notFrontmost.rawValue
    /// The app became frontmost with another of its windows focused.
    public static let wrongWindow = FocusVerdict.wrongWindow.rawValue
    /// The app became frontmost without a focused window Sightline could identify.
    public static let noFocusedWindow = FocusVerdict.noFocusedWindow.rawValue
    /// The pane could not be found in the window's Accessibility tree.
    public static let paneNotFound = "paneNotFound"
    /// The app did not take pane focus through Accessibility, and the click fallback was not allowed.
    public static let paneFocusRefused = "paneFocusRefused"
    /// The click fallback ran but the pane still did not have focus.
    public static let paneFocusFailed = "paneFocusFailed"
    /// No point of the pane was safe to click (covered, or another process under the point).
    public static let clickFallbackUnsafe = "clickFallbackUnsafe"

    /// A target that fails an eligibility rule, e.g. "ineligible.appHidden".
    public static func ineligible(_ eligibility: WindowEligibility) -> String { "ineligible.\(eligibility.rawValue)" }
}

/// Timing parameters of the focus state machine, so runtime experiments can change them without code changes.
public struct FocusTuning: Sendable, Equatable {
    /// How long to wait for an activated app to become frontmost (research focus-5: up to 300 ms).
    public var activationTimeout: Double = 0.30
    /// Poll interval while waiting for activation.
    public var activationPollInterval: Double = 0.015
    /// First check after asserting AXMain + AXRaise.
    public var firstVerifyDelay: Double = 0.05
    /// Second check; focus counts as verified only if it still holds here (the app may restore its own key window
    /// as activation completes).
    public var settleVerifyDelay: Double = 0.15
    /// Re-assertions after the first attempt before giving up (or trying the private backend).
    public var maxReasserts: Int = 3
    /// Also set AXMain (without raising) before activating: for an inactive app AXMain chooses which window becomes
    /// key on activation, which counters the app restoring its previous key window (research focus-5/-6). Nothing is
    /// raised, so a refused activation leaves no window looking focused when it is not.
    public var setMainBeforeActivating: Bool = true
    /// Per-element Accessibility messaging timeout on the focus path, seconds (research focus-12: 0.25–0.3 s).
    public var focusPathTimeout: Double = 0.3
    /// Delay before checking pane focus after setting it.
    public var paneVerifyDelay: Double = 0.06

    /// The defaults from the research (focus-5, -12).
    public init() {}
}
