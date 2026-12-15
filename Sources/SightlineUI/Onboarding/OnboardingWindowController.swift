import AppKit
import Observation

/// Which step the welcome guide shows.
@MainActor
@Observable
final class OnboardingState {
    var step: OnboardingStep = .welcome
}

/// Owns the welcome guide window; creates it on first use and reuses it.
@MainActor
final class OnboardingWindowController {
    private let env: UIEnvironment
    private let state = OnboardingState()
    private var host: HostedWindow?

    init(env: UIEnvironment) {
        self.env = env
    }

    var isVisible: Bool { host?.isVisible ?? false }

    /// Shows the guide at `step`, or from the beginning when it was closed (an open guide keeps its step).
    func show(step: OnboardingStep?) {
        if let step {
            state.step = step
        } else if !isVisible {
            state.step = .welcome
        }
        hostedWindow().show()
    }

    func refocusIfVisible() -> Bool {
        host?.refocusIfVisible() ?? false
    }

    private func finish() {
        env.model.actions.completeOnboarding()
        host?.close()
    }

    private func hostedWindow() -> HostedWindow {
        if let host { return host }
        let root = OnboardingView(env: env, state: state, onFinish: { [weak self] in self?.finish() })
        let window = HostedWindow(title: "Welcome to Sightline", contentSize: NSSize(width: 600, height: 520),
                                  resizable: false, rootView: root)
        host = window
        return window
    }
}
