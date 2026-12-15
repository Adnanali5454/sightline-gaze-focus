import CoreGraphics
import Foundation
import Observation
import QuartzCore
import SightlineCore

/// What the menu bar shows.
public enum TrackingStatus: Equatable, Sendable {
    case starting
    case needsPermission(PermissionKind)
    case needsCalibration
    case calibrating
    case tracking
    case paused
    case noFace
    /// Keyboard or pointer is on another Mac through Universal Control; Sightline waits.
    case inputOnOtherMac
    /// Screen locked, screensaver, displays or system asleep.
    case systemInactive
    case cameraUnavailable(String)

    /// Short text for the status line.
    public var title: String {
        switch self {
        case .starting: return "Starting"
        case .needsPermission(.camera): return "Needs camera access"
        case .needsPermission(.accessibility): return "Needs Accessibility access"
        case .needsCalibration: return "Needs calibration"
        case .calibrating: return "Calibrating"
        case .tracking: return "Tracking"
        case .paused: return "Paused"
        case .noFace: return "No face in view"
        case .inputOnOtherMac: return "Waiting: input is on your other Mac"
        case .systemInactive: return "Idle (locked or asleep)"
        case .cameraUnavailable(let reason): return "Camera unavailable: \(reason)"
        }
    }

    /// SF Symbol for the menu bar icon.
    public var symbolName: String {
        switch self {
        case .tracking: return "eye"
        case .paused, .systemInactive: return "eye.slash"
        case .noFace: return "eye.trianglebadge.exclamationmark"
        case .inputOnOtherMac: return "macbook.and.ipad"
        case .needsPermission, .needsCalibration, .cameraUnavailable: return "exclamationmark.triangle"
        case .calibrating: return "scope"
        case .starting: return "eye"
        }
    }
}

public enum PermissionKind: String, Sendable {
    case camera
    case accessibility
}

/// A camera the user can pick.
public struct CameraChoice: Identifiable, Equatable, Sendable {
    public var uniqueID: String
    public var name: String
    /// "Built-in", "Continuity Camera", "External".
    public var kind: String
    public var id: String { uniqueID }

    public init(uniqueID: String, name: String, kind: String) {
        self.uniqueID = uniqueID
        self.name = name
        self.kind = kind
    }
}

/// Calibration result as shown to the user.
public struct CalibrationSummary: Equatable, Sendable {
    public struct ZoneScore: Equatable, Sendable, Identifiable {
        public var name: String
        public var score: Double
        public var id: String { name }
        public var label: String { CalibrationQuality.label(for: score) }

        public init(name: String, score: Double) {
            self.name = name
            self.score = score
        }
    }

    public struct DisplayGaze: Equatable, Sendable, Identifiable {
        public var name: String
        public var score: Double
        /// Narrowest pane that can be focused reliably, in points.
        public var reliablePaneWidth: Double
        public var id: String { name }

        public init(name: String, score: Double, reliablePaneWidth: Double) {
            self.name = name
            self.score = score
            self.reliablePaneWidth = reliablePaneWidth
        }
    }

    public var date: Date
    public var cameraName: String
    public var zones: [ZoneScore]
    public var gaze: [DisplayGaze]
    public var overall: Double

    public init(date: Date, cameraName: String, zones: [ZoneScore], gaze: [DisplayGaze], overall: Double) {
        self.date = date
        self.cameraName = cameraName
        self.zones = zones
        self.gaze = gaze
        self.overall = overall
    }
}

/// Live numbers for the Diagnostics view (refreshed ~5 times a second).
public struct DiagnosticsSnapshot: Equatable, Sendable {
    public var cameraName = "—"
    public var cameraFormat = "—"
    public var fps = 0.0
    public var droppedFrames = 0
    public var processingMilliseconds = 0.0
    public var cpuPercent = 0.0
    public var faceCount = 0
    public var faceFound = false
    public var yawDegrees = 0.0
    public var pitchDegrees = 0.0
    public var rollDegrees = 0.0
    public var eyeH = 0.0
    public var eyeV = 0.0
    public var eyeQuality = 0.0
    public var landmarkConfidence = 0.0
    public var blink = false
    public var faceWidth = 0.0
    public var interPupilDistance = 0.0
    public var facing = "—"
    public var confidence = 0.0
    public var offScreen = false
    public var usingEyes = false
    public var gazePoint: CGPoint?
    public var gazeSigma: Double?
    public var decision = "—"
    public var universalControl = "local"
    public var focusedDisplay = "—"
    public var lastCommand = "—"
    public var lastCommandResult = "—"

    public init() {}
}

/// What the calibration overlay draws.
@MainActor
@Observable
public final class CalibrationPresentation {
    public enum Stage: Equatable, Sendable {
        case idle
        /// Intro screen before the dots start.
        case intro
        case running
        case finished(CalibrationSummary)
        case failed(String)
    }

    public var stage: Stage = .idle
    /// Where to draw the dot (desktop space), when a display target is active.
    public var dotPoint: CGPoint?
    /// 0…1 sampling progress of the current dot (drives a shrinking ring).
    public var dotProgress = 0.0
    public var dotIsSampling = false
    /// Instruction for blind targets (other Mac / keyboard), shown on the display nearest to that zone.
    public var instruction: String?
    /// Display on which to show the instruction, and the direction to point an arrow.
    public var instructionDisplay: DisplayKey?
    public var instructionDirection: ForeignZoneSpec.Direction?
    public var secondsLeft: Double?
    public var overallProgress = 0.0
    /// A face is currently visible (so the overlay can warn "can't see you").
    public var faceVisible = true

    public init() {}
}

/// What the gaze-dot debug overlay draws.
@MainActor
@Observable
public final class GazeDotPresentation {
    public var visible = false
    /// Desktop-space point and 1-sigma radius in points.
    public var point: CGPoint?
    public var sigma: Double?
    public var facingName: String?

    public init() {}
}

/// Commands the UI can issue; filled in by the runtime coordinator.
@MainActor
public struct AppActions {
    public var togglePause: () -> Void = {}
    /// Start calibration; `includeOtherMac` adds the blind steps for the other computer's screen.
    public var startCalibration: (_ includeOtherMac: Bool) -> Void = { _ in }
    public var beginCalibrationDots: () -> Void = {}
    public var cancelCalibration: () -> Void = {}
    public var finishCalibration: () -> Void = {}
    public var requestCameraAccess: () -> Void = {}
    public var requestAccessibility: () -> Void = {}
    public var openAccessibilitySettings: () -> Void = {}
    public var openCameraSettings: () -> Void = {}
    public var selectCamera: (_ uniqueID: String?) -> Void = { _ in }
    public var resetLearnedData: () -> Void = {}
    public var deleteAllData: () -> Void = {}
    public var exportCalibrationCSV: () -> Void = {}
    public var setLaunchAtLogin: (_ enabled: Bool) -> Void = { _ in }
    public var setPauseShortcut: (_ shortcut: KeyboardShortcut) -> Void = { _ in }
    /// The shortcut recorder is capturing keys: the global pause hotkey is suspended meanwhile.
    public var setShortcutRecording: (_ active: Bool) -> Void = { _ in }
    /// Debug: focus a display after a delay (seconds), as if gaze had asked for it.
    public var focusDisplayForTesting: (_ display: DisplayKey, _ delay: Double) -> Void = { _, _ in }
    /// Debug: record a numbers-only feature stream for `seconds` into the data folder.
    public var recordFeatures: (_ seconds: Double) -> Void = { _ in }
    public var completeOnboarding: () -> Void = {}
    /// A camera preview layer for the Settings window (nil when unavailable). Attach only while visible.
    public var makePreviewLayer: () -> CALayer? = { nil }
    public var quit: () -> Void = {}

    public init() {}
}

/// Observable state shared by every piece of UI. Owned by the runtime; UI reads it and calls `actions`.
@MainActor
@Observable
public final class AppModel {
    public var status: TrackingStatus = .starting
    /// Name of the zone the user is facing ("Built-in Retina Display", "other Mac's screen", …).
    public var facingName: String?
    public var cameraRunning = false
    public var settings = SightlineSettings()
    public var layout = DisplayLayout.empty
    public var cameras: [CameraChoice] = []
    public var selectedCameraName = "—"
    public var cameraAuthorized = false
    /// Camera access was denied or restricted: macOS will not ask again, only System Settings can change it.
    public var cameraAccessDenied = false
    public var accessibilityTrusted = false
    public var calibrationSummary: CalibrationSummary?
    public var calibrationCoversDisplays = false
    public var diagnostics = DiagnosticsSnapshot()
    public var onboardingComplete = false
    public var launchAtLoginEnabled = false
    public var launchAtLoginNeedsApproval = false
    /// Universal Control is linked to another Mac (an edge has been seen).
    public var otherMacLinked = false
    public var otherMacZone: ForeignZoneSpec?
    public var dataFolderPath = ""
    public var message: String?
    public var actions = AppActions()
    public let calibration = CalibrationPresentation()
    public let gazeDot = GazeDotPresentation()

    public init() {}

    /// One-line status for the menu: "Facing: Built-in Retina Display · Tracking".
    public var statusLine: String {
        if status == .tracking, let facingName { return "Facing: \(facingName) · Tracking" }
        return status.title
    }
}
