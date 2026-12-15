import CoreGraphics
import Foundation

/// What the pane resolver reads from one Accessibility element. Never titles or values.
public struct AXNodeInfo: Sendable, Equatable {
    /// kAXRoleAttribute, e.g. "AXSplitGroup".
    public var role: String
    /// kAXSubroleAttribute, when present.
    public var subrole: String?
    /// Desktop-space frame (kAXPosition + kAXSize), when the element has one.
    public var frame: CGRect?
    /// kAXFocusedAttribute is settable, so the element can take keyboard focus.
    public var canFocus: Bool

    public init(role: String, subrole: String? = nil, frame: CGRect? = nil, canFocus: Bool = false) {
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.canFocus = canFocus
    }
}

/// Electron apps on the pane allowlist. Their Accessibility tree is only built after `AXManualAccessibility` is set
/// on the app element. In Chromium that has the same effect as `AXEnhancedUserInterface` (about 2 s later the app runs
/// in complete accessibility mode flagged as a screen reader, and it emits accessibility-support-changed, which VS Code
/// under its default "auto" setting turns into Screen Reader Optimized mode); it only avoids that attribute's window
/// animation side effect. So these apps get pane focus only when the user sets them to Pane.
public enum ElectronApps {
    /// VS Code, Cursor, Windsurf, VSCodium and Hyper.
    public static let bundleIDs: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",  // VS Code
        "com.todesktop.230313mzl4w4u92",                         // Cursor
        "com.exafunction.windsurf",                              // Windsurf
        "com.vscodium", "com.vscodium.VSCodiumInsiders",         // VSCodium
        "co.zeit.hyper",                                         // Hyper
    ]

    /// Whether the app is one of these Electron apps.
    public static func contains(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIDs.contains(bundleID)
    }
}

/// How the generic Accessibility pane resolver recognizes split panes. Pure; the platform walks the tree and feeds
/// these rules with `AXNodeInfo` values.
public enum PaneRules {
    /// Role of window elements (the top of every chain).
    public static let windowRole = "AXWindow"
    /// Role of native split views (NSSplitView, JSplitPane).
    public static let splitGroupRole = "AXSplitGroup"
    /// Role of the dividers between split panes.
    public static let splitterRole = "AXSplitter"
    /// Panes smaller than this (points) in either dimension are ignored.
    public static let minimumPaneSide: Double = 60
    /// Minimum side of the children of an inferred (Electron) split container.
    public static let minimumInferredPaneSide: Double = 100

    /// Index in `chain` (the element at the gaze point first, then its ancestors, the window last) of the nearest
    /// split container: an AXSplitGroup, or, in Electron apps, an element whose children tile it like panes (see
    /// `isSplitLike`). The window itself never counts. `children(i)` returns the children of `chain[i]`; it is only
    /// called for Electron apps.
    public static func splitContainerIndex(in chain: [AXNodeInfo], electron: Bool,
                                           children: (Int) -> [AXNodeInfo]?) -> Int? {
        guard chain.count >= 2 else { return nil }
        let windowFrame = chain[chain.count - 1].frame
        for i in 0..<(chain.count - 1) {
            let node = chain[i]
            if node.role == splitGroupRole { return i }
            if electron, let kids = children(i), isSplitLike(node, children: kids, windowFrame: windowFrame) { return i }
        }
        return nil
    }

    /// Index in `chain` of the outermost AXSplitGroup below the window, whose (recursively flattened) children are all
    /// the native split panes of the window, or nil.
    public static func outermostSplitGroupIndex(in chain: [AXNodeInfo]) -> Int? {
        guard chain.count >= 2 else { return nil }
        return chain[0..<(chain.count - 1)].lastIndex { $0.role == splitGroupRole }
    }

    /// Whether `container` looks like a split view: at least two large children that do not overlap each other and
    /// together cover most of it, in a container that is a sizeable part of the window. Used for Electron apps, whose
    /// editor groups and panels are plain AXGroups.
    public static func isSplitLike(_ container: AXNodeInfo, children: [AXNodeInfo], windowFrame: CGRect?) -> Bool {
        guard let frame = container.frame, frame.width > 0, frame.height > 0 else { return false }
        let area = Double(frame.width * frame.height)
        if let w = windowFrame, w.width > 0, w.height > 0, area < 0.25 * Double(w.width * w.height) { return false }
        let panes = children.filter { isPaneCandidate($0, inferred: true) }.compactMap(\.frame)
            .filter { $0.overlapArea(with: frame) > 0 }
        guard panes.count >= 2 else { return false }
        for i in panes.indices {
            for j in panes.indices where j > i {
                let smaller = min(Double(panes[i].width * panes[i].height), Double(panes[j].width * panes[j].height))
                if panes[i].overlapArea(with: panes[j]) > 0.05 * smaller { return false }
            }
        }
        let covered = panes.reduce(0.0) { $0 + $1.overlapArea(with: frame) }
        return covered >= 0.6 * area
    }

    /// Whether a child of a split container is a pane (not a splitter, has a frame, large enough).
    public static func isPaneCandidate(_ node: AXNodeInfo, inferred: Bool) -> Bool {
        guard node.role != splitterRole, let f = node.frame else { return false }
        let side = inferred ? minimumInferredPaneSide : minimumPaneSide
        return Double(f.width) >= side && Double(f.height) >= side
    }

    /// Rank of an element as the one to receive keyboard focus inside a pane (lower is better); nil when it cannot
    /// take focus or is not a sensible pane target (buttons, text fields in a toolbar).
    public static func focusRank(_ node: AXNodeInfo) -> Int? {
        guard node.canFocus else { return nil }
        switch node.role {
        case "AXTextArea": return 0
        case "AXWebArea": return 1
        case "AXGroup": return 2
        case "AXScrollArea": return 3
        case "AXOutline", "AXList", "AXTable", "AXBrowser": return 4
        default: return nil
        }
    }

    /// Stable pane id: the child-index path from the window element, e.g. "ax:0.2.1". Stable while the window's
    /// split structure does not change.
    public static func paneID(path: [Int]) -> String { "ax:" + path.map(String.init).joined(separator: ".") }

    /// Inverse of `paneID(path:)`.
    public static func path(fromPaneID id: String) -> [Int]? {
        guard id.hasPrefix("ax:") else { return nil }
        let body = id.dropFirst(3)
        if body.isEmpty { return [] }
        var path: [Int] = []
        for part in body.split(separator: ".", omittingEmptySubsequences: false) {
            guard let index = Int(part), index >= 0 else { return nil }
            path.append(index)
        }
        return path
    }
}

/// Where the click fallback clicks inside a pane.
public enum PaneClickPoint {
    /// A point inside `pane` (inset by `inset` from its edges, and inside `window`) that none of `occluders` (frames of
    /// windows in front of the pane's window) covers. Prefers the centre, then points around it. Nil when no
    /// candidate is uncovered, in which case the click must not happen.
    public static func choose(pane: CGRect, window: CGRect, occluders: [CGRect], inset: Double = 16) -> CGPoint? {
        let area = pane.intersection(window).insetBy(dx: inset, dy: inset)
        guard !area.isNull, area.width > 0, area.height > 0 else { return nil }
        let fractions: [(Double, Double)] = [
            (0.5, 0.5), (0.5, 0.3), (0.5, 0.7), (0.3, 0.5), (0.7, 0.5),
            (0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75),
        ]
        for (fx, fy) in fractions {
            let p = area.point(atUnit: CGPoint(x: fx, y: fy))
            if !occluders.contains(where: { $0.contains(p) }) { return p }
        }
        return nil
    }
}

/// Pane layouts per window, valid for `lifetime` seconds and only while the window keeps its frame (a move or resize
/// changes pane geometry). Pure: time is injected.
public struct PaneLayoutCache: Sendable, Equatable {
    /// Seconds a layout stays valid.
    public var lifetime: Double
    /// Layouts by `WindowRef.key`.
    public private(set) var entries: [String: PaneLayout] = [:]

    /// An empty cache whose layouts stay valid for `lifetime` seconds.
    public init(lifetime: Double = 1.0) {
        self.lifetime = lifetime
    }

    /// The cached layout of `window` if it is younger than `lifetime` at `now` and the window has not moved or
    /// resized since it was resolved.
    public func layout(for window: WindowRef, now: Timestamp) -> PaneLayout? {
        guard let layout = entries[window.key], now - layout.resolvedAt <= lifetime, now >= layout.resolvedAt - 0.001,
              WindowMatching.framesMatch(layout.window.frame, window.frame) else { return nil }
        return layout
    }

    /// Stores (or replaces) the layout of its window.
    public mutating func store(_ layout: PaneLayout) { entries[layout.window.key] = layout }

    /// Drops the layout stored under a window key.
    public mutating func invalidate(windowKey: String) { entries[windowKey] = nil }

    /// Drops the layout of a window that moved, resized or closed.
    public mutating func invalidate(pid: Int32, windowID: UInt32) {
        entries = entries.filter { !($0.value.window.pid == pid && $0.value.window.windowID == windowID) }
    }

    /// Drops every layout of a process.
    public mutating func invalidateAll(pid: Int32) {
        entries = entries.filter { $0.value.window.pid != pid }
    }

    /// Drops entries far past their lifetime so the cache does not grow without bound.
    public mutating func prune(now: Timestamp) {
        entries = entries.filter { now - $0.value.resolvedAt <= 5 * lifetime }
    }
}
