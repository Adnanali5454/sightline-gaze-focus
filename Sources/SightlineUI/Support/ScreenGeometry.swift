import AppKit
import SightlineCore

/// The AppKit side of Sightline's coordinate rules (see `DesktopGeometry`). Desktop space is Quartz global points:
/// origin at the top-left of the menu-bar display, y down. AppKit's global space has its origin at the bottom-left
/// of `NSScreen.screens[0]`, y up. `NSScreen.main` (the key window's screen) is never used as the reference.
@MainActor
enum ScreenGeometry {
    /// Height of the menu-bar display, the pivot between the two spaces.
    static var primaryHeight: Double {
        Double(NSScreen.screens.first?.frame.height ?? 0)
    }

    /// A screen's frame in desktop space.
    static func desktopFrame(of screen: NSScreen) -> CGRect {
        DesktopGeometry.desktopRect(fromAppKit: screen.frame, primaryHeight: primaryHeight)
    }

    /// The runtime CoreGraphics display id of a screen.
    static func displayID(of screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// The layout entry for a screen: the same CoreGraphics display id, else the same desktop frame.
    static func descriptor(for screen: NSScreen, in layout: DisplayLayout) -> DisplayDescriptor? {
        if let id = displayID(of: screen), let match = layout.displays.first(where: { $0.displayID == id }) {
            return match
        }
        let frame = desktopFrame(of: screen)
        return layout.displays.first { nearlyEqual($0.frame, frame) }
    }

    /// The screen showing a display of the layout.
    static func screen(for key: DisplayKey, in layout: DisplayLayout) -> NSScreen? {
        guard let display = layout.display(key) else { return nil }
        return NSScreen.screens.first { displayID(of: $0) == display.displayID }
            ?? NSScreen.screens.first { nearlyEqual(desktopFrame(of: $0), display.frame) }
    }

    /// The screen under the mouse pointer: where the user just clicked the menu bar item.
    static var screenWithMouse: NSScreen? {
        let location = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(location, $0.frame, false) } ?? NSScreen.screens.first
    }

    /// A desktop point in the coordinates of a view that exactly covers the screen with `desktopFrame`:
    /// AppKit view coordinates (origin bottom-left, y up).
    static func viewPoint(_ desktop: CGPoint, inScreenWithDesktopFrame frame: CGRect) -> CGPoint {
        CGPoint(x: desktop.x - frame.minX, y: frame.maxY - desktop.y)
    }

    /// A desktop point in SwiftUI coordinates of a view that exactly covers the screen (origin top-left, y down).
    static func swiftUIPoint(_ desktop: CGPoint, inScreenWithDesktopFrame frame: CGRect) -> CGPoint {
        CGPoint(x: desktop.x - frame.minX, y: desktop.y - frame.minY)
    }

    private static func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
    }
}
