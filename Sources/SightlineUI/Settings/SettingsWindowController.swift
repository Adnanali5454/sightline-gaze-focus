import AppKit
import Observation
import SwiftUI

/// UI state of the Settings window that its views react to.
@MainActor
@Observable
final class SettingsWindowState {
    var selectedPane: SettingsPane = .switchingScreens
    /// The window is on screen and not covered, minimized or on another Space. The camera preview is attached
    /// only while this is true and the Camera pane is showing.
    var isWindowVisible = false
}

/// Owns the "Sightline Settings" window; creates it on first use and reuses it.
@MainActor
final class SettingsWindowController {
    private let env: UIEnvironment
    let state = SettingsWindowState()
    private var host: HostedWindow?

    init(env: UIEnvironment) {
        self.env = env
    }

    var isVisible: Bool { host?.isVisible ?? false }

    func show(pane: SettingsPane?) {
        if let pane {
            state.selectedPane = pane
        }
        hostedWindow().show()
    }

    func refocusIfVisible() -> Bool {
        host?.refocusIfVisible() ?? false
    }

    private func hostedWindow() -> HostedWindow {
        if let host { return host }
        let root = SettingsRootView(env: env, state: state)
        let window = HostedWindow(title: "Sightline Settings", contentSize: NSSize(width: 780, height: 580),
                                  resizable: true, rootView: root)
        window.onVisibilityChange = { [weak self] visible in
            self?.state.isWindowVisible = visible
        }
        host = window
        return window
    }
}
