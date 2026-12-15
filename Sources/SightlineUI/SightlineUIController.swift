import AppKit
import SightlineCore
import SightlineRuntime

/// Sightline's user interface: the menu bar item, Settings, the welcome guide, Diagnostics, the calibration overlay
/// and the gaze dot. It renders `AppModel` and calls `model.actions`; it never touches the camera or its frames.
///
/// The app entry point creates one controller on the main thread after `NSApplication` exists, calls `start()`,
/// and keeps it alive for the life of the app. It is the only UI object the entry point touches.
///
///     let ui = SightlineUIController(model: model)
///     ui.start()
///     ui.showOnboardingIfNeeded()   // once the runtime has loaded saved state
@MainActor
public final class SightlineUIController {
    public let model: AppModel

    private let env: UIEnvironment
    private let mainMenuTarget = MainMenu.Target()
    private var statusMenu: StatusMenuController?
    private var calibrationOverlay: CalibrationOverlayController?
    private var gazeDotOverlay: GazeDotOverlayController?
    private let settingsWindow: SettingsWindowController
    private let onboardingWindow: OnboardingWindowController
    private let diagnosticsWindow: DiagnosticsWindowController
    private var isStarted = false

    public init(model: AppModel) {
        self.model = model
        env = UIEnvironment(model: model)
        settingsWindow = SettingsWindowController(env: env)
        onboardingWindow = OnboardingWindowController(env: env)
        diagnosticsWindow = DiagnosticsWindowController(env: env)
        env.router = self
    }

    /// Creates the menu bar item and the overlay controllers, and installs a hidden main menu (so ⌘W, ⌘Q, ⌘, and
    /// copy/paste work in Sightline's windows) unless the app already has one. Windows are created on first use.
    /// Calling it again does nothing.
    public func start() {
        guard !isStarted else { return }
        isStarted = true

        mainMenuTarget.openSettings = { [weak self] in self?.showSettings() }
        mainMenuTarget.quit = { [weak self] in self?.model.actions.quit() }
        MainMenu.installIfNeeded(target: mainMenuTarget)
        WindowPresenter.startTrackingActiveApps()

        let statusMenu = StatusMenuController(env: env)
        statusMenu.start()
        self.statusMenu = statusMenu

        let calibrationOverlay = CalibrationOverlayController(env: env)
        calibrationOverlay.onDismiss = { [weak self] in
            self?.calibrationOverlayDidClose()
        }
        calibrationOverlay.start()
        self.calibrationOverlay = calibrationOverlay

        let gazeDotOverlay = GazeDotOverlayController(env: env)
        gazeDotOverlay.start()
        self.gazeDotOverlay = gazeDotOverlay
    }

    /// Opens Settings at the last pane shown (brings it forward if already open).
    public func showSettings() {
        showSettings(pane: nil)
    }

    /// Opens Settings at `pane` (nil keeps the last pane).
    public func showSettings(pane: SettingsPane?) {
        settingsWindow.show(pane: pane)
    }

    /// Opens the welcome guide from its first step (an open guide keeps its step).
    public func showOnboarding() {
        showOnboarding(step: nil)
    }

    /// Opens the welcome guide when `model.onboardingComplete` is false. Call after the runtime has loaded state.
    public func showOnboardingIfNeeded() {
        guard !model.onboardingComplete else { return }
        showOnboarding()
    }

    /// Opens the Diagnostics window.
    public func showDiagnostics() {
        diagnosticsWindow.show()
    }

    /// After calibration, return to the window it was started from, or give focus back to the previous app.
    private func calibrationOverlayDidClose() {
        if onboardingWindow.refocusIfVisible() { return }
        if settingsWindow.refocusIfVisible() { return }
        if diagnosticsWindow.refocusIfVisible() { return }
        WindowPresenter.handBackIfIdle()
    }
}

extension SightlineUIController: UIRouting {
    func showOnboarding(step: OnboardingStep?) {
        onboardingWindow.show(step: step)
    }
}
