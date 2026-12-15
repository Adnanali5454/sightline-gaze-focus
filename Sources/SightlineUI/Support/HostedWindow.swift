import AppKit
import SwiftUI

/// A titled window hosting a SwiftUI view through `NSHostingController`. Created once, kept alive, and reused
/// (closing only orders it out). It appears on the current Space, including over a full-screen app.
@MainActor
final class HostedWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    /// Reports whether the window is actually visible on screen: false once it is closed, minimized, fully
    /// covered or on another Space.
    var onVisibilityChange: ((Bool) -> Void)?

    init<Content: View>(title: String, contentSize: NSSize, resizable: Bool, rootView: Content) {
        let controller = NSHostingController(rootView: rootView)
        // The window size is ours; SwiftUI only supplies the minimum (and, for fixed windows, the maximum).
        controller.sizingOptions = resizable ? [.minSize] : [.minSize, .maxSize]
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if resizable {
            style.insert(.resizable)
        }
        window = NSWindow(contentRect: NSRect(origin: .zero, size: contentSize), styleMask: style,
                          backing: .buffered, defer: true)
        super.init()
        window.title = title
        window.contentViewController = controller
        window.setContentSize(contentSize)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        // Join whichever Space is active when shown (also another app's full-screen Space), as an auxiliary
        // window like other Settings windows.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .auxiliary]
        window.delegate = self
    }

    var isVisible: Bool { window.isVisible && !window.isMiniaturized }

    /// Brings the window to the front. A window that was closed reopens centered on the screen with the pointer.
    func show() {
        if !window.isVisible {
            WindowPresenter.center(window, on: ScreenGeometry.screenWithMouse)
        }
        WindowPresenter.present(window)
        reportVisibility()
    }

    /// Makes the window key again if it is open (after the calibration overlay, which covers it, goes away).
    func refocusIfVisible() -> Bool {
        guard isVisible else { return false }
        WindowPresenter.present(window)
        return true
    }

    func close() {
        window.close()
    }

    private func reportVisibility() {
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        onVisibilityChange?(visible)
    }

    // MARK: NSWindowDelegate

    func windowDidChangeOcclusionState(_ notification: Notification) {
        reportVisibility()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        reportVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        reportVisibility()
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChange?(false)
        Task { @MainActor in
            WindowPresenter.handBackIfIdle()
        }
    }
}
