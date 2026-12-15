import AppKit
import SightlineCore
import SightlineRuntime

/// Sections of the Settings window (spec §1.2 F).
public enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case switchingScreens
    case sameScreen
    case whileTyping
    case camera
    case otherMac
    case extras
    case diagnostics

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .switchingScreens: return "Switching screens"
        case .sameScreen: return "Within the same screen"
        case .whileTyping: return "While typing"
        case .camera: return "Camera"
        case .otherMac: return "Other Mac"
        case .extras: return "Extras"
        case .diagnostics: return "Diagnostics"
        }
    }

    var symbolName: String {
        switch self {
        case .switchingScreens: return "display.2"
        case .sameScreen: return "rectangle.split.2x1"
        case .whileTyping: return "keyboard"
        case .camera: return "video"
        case .otherMac: return "desktopcomputer"
        case .extras: return "slider.horizontal.3"
        case .diagnostics: return "stethoscope"
        }
    }
}

/// Steps of the welcome guide (spec §1.2 H).
enum OnboardingStep: Int, CaseIterable, Sendable {
    case welcome
    case camera
    case accessibility
    case calibrate
    case tryIt
}

/// Opens Sightline's own windows. Implemented by `SightlineUIController`.
@MainActor
protocol UIRouting: AnyObject {
    func showSettings(pane: SettingsPane?)
    func showDiagnostics()
    func showOnboarding(step: OnboardingStep?)
}

/// What every piece of UI shares: the model, plus the few commands that go beyond `model.actions`
/// (opening our own windows, and starting calibration with a consistent "include the other Mac" choice).
@MainActor
final class UIEnvironment {
    let model: AppModel
    weak var router: (any UIRouting)?

    /// `includeOtherMac` of the last calibration this UI started. "Calibrate again" repeats it.
    private(set) var lastIncludeOtherMac: Bool?

    init(model: AppModel) {
        self.model = model
    }

    /// The user has another Mac next to this one: Universal Control has linked to it, or its screen is calibrated.
    var hasOtherMac: Bool { model.otherMacZone != nil || model.otherMacLinked }

    var isCalibrating: Bool { model.calibration.stage != .idle }

    var pauseShortcutText: String { model.settings.pauseShortcut.displayString }

    func startCalibration(includeOtherMac: Bool) {
        lastIncludeOtherMac = includeOtherMac
        model.actions.startCalibration(includeOtherMac)
    }

    /// "Recalibrate…" from the menu or Settings: includes the other Mac's screen when there is one.
    func recalibrate() {
        startCalibration(includeOtherMac: hasOtherMac)
    }

    /// "Calibrate again" and "Try again" in the overlay: repeats the last choice, or the full calibration
    /// (with the other Mac) when the runtime started this calibration itself.
    func calibrateAgain() {
        startCalibration(includeOtherMac: lastIncludeOtherMac ?? true)
    }

    func showSettings(_ pane: SettingsPane? = nil) { router?.showSettings(pane: pane) }
    func showDiagnostics() { router?.showDiagnostics() }
    func showOnboarding(step: OnboardingStep? = nil) { router?.showOnboarding(step: step) }
}
