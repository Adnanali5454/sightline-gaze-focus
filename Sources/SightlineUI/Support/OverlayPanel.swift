import AppKit
import QuartzCore

/// Window setup shared by the calibration overlay and the gaze dot (research displays-17): a borderless,
/// non-activating panel at screen-saver level that joins every Space, including other apps' full-screen Spaces,
/// stays put in Mission Control and is skipped by window cycling. One panel per screen, because with separate
/// Spaces a window spanning two displays is clipped.
@MainActor
enum OverlayPanelStyle {
    static let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]

    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle,
    ]

    /// The content rect for the four-argument initializer. The frame is set in `configure` afterwards: the
    /// `screen:` initializer treats the rect as screen-relative and would offset a global frame twice.
    static func contentRect(for screen: NSScreen) -> NSRect {
        NSRect(origin: .zero, size: screen.frame.size)
    }

    /// Applies the overlay recipe to a panel created with `styleMask` and places it over `screen`.
    static func configure(_ panel: NSPanel, covering screen: NSScreen, ignoresMouse: Bool) {
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.collectionBehavior = collectionBehavior
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = ignoresMouse
        panel.setFrame(screen.frame, display: false)
    }
}

/// Target for a `CADisplayLink` (which retains its target): forwards ticks to a closure that holds its owner
/// weakly, so the owner only has to invalidate the link when done.
@MainActor
final class DisplayLinkTarget: NSObject {
    var onTick: (@MainActor () -> Void)?

    @objc func tick(_ link: CADisplayLink) {
        onTick?()
    }
}
