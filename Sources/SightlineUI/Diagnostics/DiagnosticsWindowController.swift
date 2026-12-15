import AppKit

/// Owns the "Sightline Diagnostics" window; creates it on first use and reuses it.
@MainActor
final class DiagnosticsWindowController {
    private let env: UIEnvironment
    private var host: HostedWindow?

    init(env: UIEnvironment) {
        self.env = env
    }

    var isVisible: Bool { host?.isVisible ?? false }

    func show() {
        hostedWindow().show()
    }

    func refocusIfVisible() -> Bool {
        host?.refocusIfVisible() ?? false
    }

    private func hostedWindow() -> HostedWindow {
        if let host { return host }
        let window = HostedWindow(title: "Sightline Diagnostics", contentSize: NSSize(width: 460, height: 660),
                                  resizable: true, rootView: DiagnosticsWindowView(model: env.model))
        host = window
        return window
    }
}
