import AppKit

/// Brings Sightline's windows forward from an accessory (menu bar) app, and hands activation back to the app the
/// user was in once the last of our windows closes (research focus-18).
@MainActor
enum WindowPresenter {
    /// The last app other than Sightline that was active: where focus goes back to.
    private static var previousApp: NSRunningApplication?
    private static var activationObserver: (any NSObjectProtocol)?

    /// Follows app activations so that `previousApp` is always the app the user was last in.
    static func startTrackingActiveApps() {
        guard activationObserver == nil else { return }
        rememberFrontmostApp()
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let pid, pid != ProcessInfo.processInfo.processIdentifier,
                      let app = NSRunningApplication(processIdentifier: pid) else { return }
                previousApp = app
            }
        }
    }

    /// Shows `window` in front and makes it key. Activation is cooperative on macOS 14+ and can be refused or late,
    /// so the window is also ordered front regardless, and activation is retried once.
    static func present(_ window: NSWindow) {
        rememberFrontmostApp()
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard window.isVisible, !NSApp.isActive else { return }
            // VERIFY: menu bar apps report NSApp.activate() leaving windows behind ~20% of the time on macOS 26
            // (forums 832795); one retry after a short delay covers the common case.
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        }
    }

    /// Records the app the user is in, unless it is Sightline itself.
    static func rememberFrontmostApp() {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        previousApp = front
    }

    /// When none of Sightline's titled windows is visible any more and Sightline is still the active app, gives
    /// activation back to the previous app (yield, then activate from us, which AppKit 14 guarantees).
    static func handBackIfIdle() {
        guard NSApp.isActive else { return }
        let ownWindowVisible = NSApp.windows.contains { window in
            window.isVisible && window.styleMask.contains(.titled) && !(window is NSPanel)
        }
        guard !ownWindowVisible, let app = previousApp, !app.isTerminated else { return }
        NSApp.yieldActivation(to: app)
        _ = app.activate(from: NSRunningApplication.current, options: [])
    }

    /// Centers `window` on `screen` (slightly above the middle, like `NSWindow.center()`).
    static func center(_ window: NSWindow, on screen: NSScreen?) {
        guard let screen else {
            window.center()
            return
        }
        let visible = screen.visibleFrame
        let size = window.frame.size
        let x = visible.midX - size.width / 2
        let y = min(visible.midY - size.height / 2 + visible.height / 10, visible.maxY - size.height)
        window.setFrameOrigin(NSPoint(x: x.rounded(), y: max(y, visible.minY).rounded()))
    }
}
