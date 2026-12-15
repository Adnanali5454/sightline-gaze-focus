import CoreGraphics
import Foundation

/// One entry of the window server's on-screen window list, reduced to the fields Sightline reads. Window titles
/// and owner names are never read: they need Screen Recording, and titles are private content.
public struct RawWindowInfo: Sendable, Equatable {
    /// CGWindowID (kCGWindowNumber).
    public var windowID: UInt32
    /// Owning process (kCGWindowOwnerPID).
    public var pid: Int32
    /// Desktop-space bounds (kCGWindowBounds).
    public var bounds: CGRect
    /// Window level (kCGWindowLayer); 0 is the normal level of document windows.
    public var layer: Int
    /// kCGWindowAlpha; invisible helper windows use 0.
    public var alpha: Double
    /// kCGWindowIsOnscreen (true when the key is absent, because the list is requested on-screen only).
    public var isOnScreen: Bool

    public init(windowID: UInt32, pid: Int32, bounds: CGRect, layer: Int = 0, alpha: Double = 1, isOnScreen: Bool = true) {
        self.windowID = windowID
        self.pid = pid
        self.bounds = bounds
        self.layer = layer
        self.alpha = alpha
        self.isOnScreen = isOnScreen
    }
}

/// Apps and processes whose windows are never focus targets and whose activations never count as the user
/// moving focus (research uc-12, focus-8).
public enum FocusExclusions {
    /// Universal Control's agent, Stage Manager, the Dock and other system UI.
    public static let bundleIDs: Set<String> = [
        "com.apple.universalcontrol",       // Universal Control agent (activates itself around hand-offs)
        "com.apple.WindowManager",          // Stage Manager strips
        "com.apple.dock",                   // Dock, Mission Control, Launchpad
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.loginwindow",
        "com.apple.Spotlight",
        "com.apple.screencaptureui",
        "com.apple.ScreenSaver.Engine",
    ]

    /// Processes without a bundle, matched by process name.
    public static let processNames: Set<String> = ["WindowServer"]

    /// Whether windows and activations of this app are ignored.
    public static func isExcluded(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIDs.contains(bundleID)
    }
}

/// Which entries of the on-screen window list can be gaze or focus targets, and on which display each one is.
public struct WindowListFilter: Sendable, Equatable {
    /// Windows smaller than this in either dimension (points) are ignored (tooltips, helper strips).
    public var minimumSide: Double

    /// A filter ignoring windows smaller than `minimumSide` points in either dimension.
    public init(minimumSide: Double = 40) {
        self.minimumSide = minimumSide
    }

    /// A normal-level, visible, reasonably sized window. Process exclusions are applied by `windows(from:...)`.
    public func isCandidate(_ info: RawWindowInfo) -> Bool {
        let b = info.bounds
        guard info.windowID != 0, info.layer == 0, info.alpha > 0, info.isOnScreen else { return false }
        guard b.minX.isFinite, b.minY.isFinite, b.width.isFinite, b.height.isFinite else { return false }
        return Double(b.width) >= minimumSide && Double(b.height) >= minimumSide
    }

    /// Candidate windows of non-excluded processes, in the input (front-to-back) order, each assigned to the display
    /// it overlaps most. Windows overlapping no display (off-screen helpers) are dropped; with an empty layout every
    /// candidate is kept with no display.
    public func windows(
        from infos: [RawWindowInfo], excludedPIDs: Set<Int32>, layout: DisplayLayout, bundleID: (Int32) -> String?
    ) -> [WindowRef] {
        var result: [WindowRef] = []
        result.reserveCapacity(infos.count)
        for info in infos where isCandidate(info) && !excludedPIDs.contains(info.pid) {
            let display = Self.display(for: info.bounds, in: layout)
            if display == nil && !layout.displays.isEmpty { continue }
            result.append(WindowRef(pid: info.pid, windowID: info.windowID, bundleID: bundleID(info.pid),
                                    frame: info.bounds, display: display))
        }
        return result
    }

    /// The display with the largest overlap with `rect`, or nil when it overlaps none.
    public static func display(for rect: CGRect, in layout: DisplayLayout) -> DisplayKey? {
        var best: (key: DisplayKey, area: Double)?
        for display in layout.displays {
            let area = display.frame.overlapArea(with: rect)
            if area > 0 && area > (best?.area ?? 0) { best = (display.key, area) }
        }
        return best?.key
    }
}
