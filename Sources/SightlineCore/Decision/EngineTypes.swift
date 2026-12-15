import CoreGraphics
import Foundation

/// A window of another app, as far as focus decisions need to know it.
public struct WindowRef: Hashable, Codable, Sendable {
    public var pid: Int32
    /// CGWindowID, or 0 when unknown.
    public var windowID: UInt32
    public var bundleID: String?
    /// Desktop-space frame.
    public var frame: CGRect
    public var display: DisplayKey?

    public init(pid: Int32, windowID: UInt32, bundleID: String? = nil, frame: CGRect, display: DisplayKey? = nil) {
        self.pid = pid
        self.windowID = windowID
        self.bundleID = bundleID
        self.frame = frame
        self.display = display
    }

    /// Identity used for dwell tracking and failure backoff.
    public var key: String { windowID != 0 ? "w:\(pid):\(windowID)" : "w:\(pid):\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))" }

    /// Whether two references denote the same window (by id when both have one, else by frame).
    public func isSameWindow(as other: WindowRef) -> Bool {
        guard pid == other.pid else { return false }
        if windowID != 0 && other.windowID != 0 { return windowID == other.windowID }
        return abs(frame.minX - other.frame.minX) < 2 && abs(frame.minY - other.frame.minY) < 2
            && abs(frame.width - other.frame.width) < 2 && abs(frame.height - other.frame.height) < 2
    }
}

/// A split pane inside a window of an allowlisted terminal or editor.
public struct PaneRef: Hashable, Codable, Sendable {
    public var window: WindowRef
    /// Adapter-specific identifier, stable while the pane exists (for example an AX element path).
    public var paneID: String
    /// Desktop-space frame of the pane.
    public var frame: CGRect

    public init(window: WindowRef, paneID: String, frame: CGRect) {
        self.window = window
        self.paneID = paneID
        self.frame = frame
    }

    public var key: String { "p:\(window.key):\(paneID)" }
}

/// Output of the per-frame gaze pipeline, consumed by the decision engine.
public struct GazeSample: Sendable, Equatable {
    public var t: Timestamp
    public var faceFound: Bool
    /// Zone the user is facing after classification, boundary position and hysteresis; nil when off-screen,
    /// uncertain, uncalibrated, or no face.
    public var facing: ZoneID?
    /// Classifier posterior of `facing` (0–1).
    public var zoneConfidence: Double
    /// The pose is far from every calibrated zone (desk, phone, ceiling, window).
    public var offScreen: Bool
    /// Estimated gaze point in desktop space, when facing a display with a gaze model.
    public var point: CGPoint?
    /// Expected 1-sigma error radius of `point`, in points.
    public var pointSigma: Double?
    /// False when eye landmarks are unreliable (glasses glare, low light, blink); window/pane focus is then off.
    public var landmarksReliable: Bool

    public init(
        t: Timestamp, faceFound: Bool, facing: ZoneID? = nil, zoneConfidence: Double = 0, offScreen: Bool = false,
        point: CGPoint? = nil, pointSigma: Double? = nil, landmarksReliable: Bool = true
    ) {
        self.t = t
        self.faceFound = faceFound
        self.facing = facing
        self.zoneConfidence = zoneConfidence
        self.offScreen = offScreen
        self.point = point
        self.pointSigma = pointSigma
        self.landmarksReliable = landmarksReliable
    }

    public static func noFace(at t: Timestamp) -> GazeSample { GazeSample(t: t, faceFound: false) }
}

/// Recent user input, as timestamps only (never which keys or where, except that clicks are handled elsewhere).
public struct ActivitySnapshot: Sendable, Equatable {
    /// Last key press or modifier change on this Mac.
    public var lastKeyActivity: Timestamp?
    /// Last user (not Sightline-generated) mouse/trackpad movement, click, scroll or gesture on this Mac.
    public var lastUserMouseActivity: Timestamp?
    /// Last user mouse-button press (a subset of `lastUserMouseActivity`). A click can move focus to
    /// another pane, so it invalidates what Sightline remembers about pane focus.
    public var lastUserClick: Timestamp?
    /// Universal Control routing: bit 0 = keyboard on another Mac, bit 1 = pointer on another Mac.
    /// While any bit is set Sightline must not act at all (the keyboard only returns on a local click, and
    /// activating a local window would make it look focused while keystrokes still go to the other Mac).
    public var remoteInput: RemoteInputState

    public init(
        lastKeyActivity: Timestamp? = nil, lastUserMouseActivity: Timestamp? = nil,
        lastUserClick: Timestamp? = nil, remoteInput: RemoteInputState = .local
    ) {
        self.lastKeyActivity = lastKeyActivity
        self.lastUserMouseActivity = lastUserMouseActivity
        self.lastUserClick = lastUserClick
        self.remoteInput = remoteInput
    }
}

/// Where Universal Control is sending this Mac's keyboard and pointer.
public struct RemoteInputState: Sendable, Equatable {
    public var keyboardRemote: Bool
    public var pointerRemote: Bool
    /// When the routing last changed (uptime), if known.
    public var changedAt: Timestamp?

    public init(keyboardRemote: Bool = false, pointerRemote: Bool = false, changedAt: Timestamp? = nil) {
        self.keyboardRemote = keyboardRemote
        self.pointerRemote = pointerRemote
        self.changedAt = changedAt
    }

    public static let local = RemoteInputState()

    public var isRemote: Bool { keyboardRemote || pointerRemote }

    /// Decodes the Universal Control notify state (bit 0 keyboard, bit 1 pointer).
    public init(bits: UInt64, changedAt: Timestamp?) {
        self.init(keyboardRemote: bits & 1 != 0, pointerRemote: bits & 2 != 0, changedAt: changedAt)
    }
}

/// Conditions under which Sightline must not act at all.
public struct SystemSnapshot: Sendable, Equatable {
    public var paused = false
    public var screenLocked = false
    public var screensaverActive = false
    public var displaysAsleep = false
    public var systemSleeping = false
    public var sessionActive = true
    /// A password field (or similar) has secure keyboard entry on.
    public var secureInputActive = false
    /// One of Sightline's own windows (settings, calibration, onboarding) is active.
    public var sightlineWindowActive = false
    public var accessibilityTrusted = true
    /// Calibration covers every display currently attached.
    public var calibrationUsable = true

    public init() {}

    public static let ready = SystemSnapshot()
}

/// Where keyboard focus and the pointer are right now.
public struct FocusSnapshot: Sendable, Equatable {
    /// Display of the key window of the frontmost app (or of the pointer when there is no key window).
    public var focusedDisplay: DisplayKey?
    public var focusedWindow: WindowRef?
    /// Pane id (as reported by the pane adapter) that currently has focus inside `focusedWindow`, if known.
    public var focusedPaneID: String?
    public var pointer: CGPoint?

    public init(focusedDisplay: DisplayKey? = nil, focusedWindow: WindowRef? = nil, focusedPaneID: String? = nil, pointer: CGPoint? = nil) {
        self.focusedDisplay = focusedDisplay
        self.focusedWindow = focusedWindow
        self.focusedPaneID = focusedPaneID
        self.pointer = pointer
    }
}

/// The window or pane under the gaze point, resolved by the platform layer with the pure pickers.
public struct TargetCandidate: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case window(WindowRef)
        case pane(PaneRef)
    }

    public var kind: Kind
    /// Fraction of the gaze distribution that falls on the target's visible area.
    public var probability: Double

    public init(kind: Kind, probability: Double) {
        self.kind = kind
        self.probability = probability
    }

    public var window: WindowRef {
        switch kind {
        case .window(let w): return w
        case .pane(let p): return p.window
        }
    }

    public var key: String {
        switch kind {
        case .window(let w): return w.key
        case .pane(let p): return p.key
        }
    }
}

/// What Sightline asks the platform to do.
public enum FocusCommand: Sendable, Equatable, CustomStringConvertible {
    /// Move focus to a display: the preferred window if given, else the last window used there, else the
    /// frontmost window there; and move the pointer onto that display.
    case focusDisplay(DisplayKey, preferredWindow: WindowRef?)
    /// Focus another window on the same display.
    case focusWindow(WindowRef)
    /// Focus a pane inside a window.
    case focusPane(PaneRef)

    public var targetKey: String {
        switch self {
        case .focusDisplay(let d, _): return "d:\(d.uuid)"
        case .focusWindow(let w): return w.key
        case .focusPane(let p): return p.key
        }
    }

    public var description: String {
        switch self {
        case .focusDisplay(let d, let w): return "focusDisplay(\(d.uuid)\(w.map { ", preferred \($0.key)" } ?? ""))"
        case .focusWindow(let w): return "focusWindow(\(w.key))"
        case .focusPane(let p): return "focusPane(\(p.key))"
        }
    }
}

/// Result of executing a command, fed back into the engine once.
public struct ExecutionFeedback: Sendable, Equatable {
    public var command: FocusCommand
    public var succeeded: Bool
    public var finishedAt: Timestamp

    public init(command: FocusCommand, succeeded: Bool, finishedAt: Timestamp) {
        self.command = command
        self.succeeded = succeeded
        self.finishedAt = finishedAt
    }
}

/// Machine-readable reason for every decision (logged at debug level to diagnose misfires).
public enum DecisionReason: Sendable, Equatable, CustomStringConvertible {
    case paused
    case systemInactive
    case permissionsMissing
    case notCalibrated
    case sightlineWindowActive
    case secureInput
    case mouseActive(until: Timestamp)
    case noFace
    case lowConfidence
    case offScreen
    case facingOtherComputer(String)
    case inputOnOtherComputer
    case dwellingOnDisplay(DisplayKey, elapsed: Double, needed: Double)
    case cooldown(until: Timestamp)
    case backoff(until: Timestamp)
    case alreadyFocused
    case windowPaneFocusOff
    case typingHold
    case noConfidentTarget
    case dwellingOnTarget(String, elapsed: Double, needed: Double)
    case switchDisplay(DisplayKey)
    case switchWindow(String)
    case switchPane(String)

    /// Short stable label (no numbers) for change detection and logs.
    public var label: String {
        switch self {
        case .paused: return "paused"
        case .systemInactive: return "systemInactive"
        case .permissionsMissing: return "permissionsMissing"
        case .notCalibrated: return "notCalibrated"
        case .sightlineWindowActive: return "sightlineWindowActive"
        case .secureInput: return "secureInput"
        case .mouseActive: return "mouseActive"
        case .noFace: return "noFace"
        case .lowConfidence: return "lowConfidence"
        case .offScreen: return "offScreen"
        case .facingOtherComputer: return "facingOtherComputer"
        case .inputOnOtherComputer: return "inputOnOtherComputer"
        case .dwellingOnDisplay: return "dwellingOnDisplay"
        case .cooldown: return "cooldown"
        case .backoff: return "backoff"
        case .alreadyFocused: return "alreadyFocused"
        case .windowPaneFocusOff: return "windowPaneFocusOff"
        case .typingHold: return "typingHold"
        case .noConfidentTarget: return "noConfidentTarget"
        case .dwellingOnTarget: return "dwellingOnTarget"
        case .switchDisplay: return "switchDisplay"
        case .switchWindow: return "switchWindow"
        case .switchPane: return "switchPane"
        }
    }

    public var description: String {
        switch self {
        case .mouseActive(let until): return "mouseActive(until: \(String(format: "%.2f", until)))"
        case .facingOtherComputer(let id): return "facingOtherComputer(\(id))"
        case .dwellingOnDisplay(let d, let e, let n): return "dwellingOnDisplay(\(d.uuid), \(String(format: "%.2f/%.2f", e, n)))"
        case .cooldown(let until): return "cooldown(until: \(String(format: "%.2f", until)))"
        case .backoff(let until): return "backoff(until: \(String(format: "%.2f", until)))"
        case .dwellingOnTarget(let k, let e, let n): return "dwellingOnTarget(\(k), \(String(format: "%.2f/%.2f", e, n)))"
        case .switchDisplay(let d): return "switchDisplay(\(d.uuid))"
        case .switchWindow(let k): return "switchWindow(\(k))"
        case .switchPane(let k): return "switchPane(\(k))"
        default: return label
        }
    }
}

public struct Decision: Sendable, Equatable {
    public var command: FocusCommand?
    public var reason: DecisionReason

    public init(_ reason: DecisionReason, command: FocusCommand? = nil) {
        self.reason = reason
        self.command = command
    }
}

/// Everything the engine looks at for one step.
public struct EngineInput: Sendable {
    public var now: Timestamp
    /// Latest gaze sample, or nil if the camera produced nothing this step.
    public var gaze: GazeSample?
    public var activity: ActivitySnapshot
    public var system: SystemSnapshot
    public var focus: FocusSnapshot
    /// Window or pane under the gaze point (already filtered by the app's focus mode).
    public var target: TargetCandidate?
    /// Result of the previous command, delivered exactly once.
    public var feedback: ExecutionFeedback?

    public init(
        now: Timestamp, gaze: GazeSample?, activity: ActivitySnapshot = .init(), system: SystemSnapshot = .ready,
        focus: FocusSnapshot = .init(), target: TargetCandidate? = nil, feedback: ExecutionFeedback? = nil
    ) {
        self.now = now
        self.gaze = gaze
        self.activity = activity
        self.system = system
        self.focus = focus
        self.target = target
        self.feedback = feedback
    }
}
