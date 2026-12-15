import CoreGraphics
import Foundation

/// Where Sightline puts the pointer when it moves focus to a display. Pure; all points are in desktop space.
///
/// `linkedEdges` lists the display sides Universal Control links to another Mac, as (display, side) pairs learned from
/// where the cursor leaves a display. Warps keep clear of them so they never hand the pointer to the other Mac.
public enum PointerPlacement {
    /// Distance kept from every edge of the display's visible area: the menu bar, notch, auto-hiding Dock and
    /// hot corners (research displays-21).
    public static let edgeInset: Double = 24
    /// Distance kept from a Universal Control linked edge (research uc-7: the cursor re-enters within about 20 pt,
    /// and a 1 pt row is the hot zone).
    public static let linkedEdgeClearance: Double = 64

    /// The rectangle warps on `display` are clamped into: its visible frame inset by `edgeInset`, pulled at least
    /// `linkedEdgeClearance` away from each linked edge of that display. Collapses to a line or point, never inverts,
    /// when the display is too small for the margins.
    public static func safeRect(on display: DisplayDescriptor, linkedEdges: [(DisplayKey, SharedEdge.Side)],
                                edgeInset: Double = edgeInset, linkedEdgeClearance: Double = linkedEdgeClearance) -> CGRect {
        let frame = display.frame
        var base = display.visibleFrame.intersection(frame)
        if base.isNull || base.width <= 0 || base.height <= 0 { base = frame }
        var minX = Double(base.minX) + edgeInset, maxX = Double(base.maxX) - edgeInset
        var minY = Double(base.minY) + edgeInset, maxY = Double(base.maxY) - edgeInset
        for (key, side) in linkedEdges where key == display.key {
            switch side {
            case .top: minY = max(minY, Double(frame.minY) + linkedEdgeClearance)
            case .bottom: maxY = min(maxY, Double(frame.maxY) - linkedEdgeClearance)
            case .left: minX = max(minX, Double(frame.minX) + linkedEdgeClearance)
            case .right: maxX = min(maxX, Double(frame.maxX) - linkedEdgeClearance)
            }
        }
        if minX > maxX { minX = (minX + maxX) / 2; maxX = minX }
        if minY > maxY { minY = (minY + maxY) / 2; maxY = minY }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// `point` clamped into `safeRect(on:linkedEdges:)` (edges inclusive). A non-finite point maps to its centre.
    public static func clamp(_ point: CGPoint, on display: DisplayDescriptor, linkedEdges: [(DisplayKey, SharedEdge.Side)],
                             edgeInset: Double = edgeInset, linkedEdgeClearance: Double = linkedEdgeClearance) -> CGPoint {
        let r = safeRect(on: display, linkedEdges: linkedEdges, edgeInset: edgeInset, linkedEdgeClearance: linkedEdgeClearance)
        guard point.x.isFinite, point.y.isFinite else { return CGPoint(x: r.midX, y: r.midY) }
        return CGPoint(x: min(max(point.x, r.minX), r.maxX), y: min(max(point.y, r.minY), r.maxY))
    }

    /// Unclamped target on `display`: the remembered position when it lies inside `window` (or anywhere on the
    /// display when there is no window), else the centre of the window's part on this display, else the centre of
    /// the display's visible frame.
    public static func target(on display: DisplayDescriptor, window: WindowRef?, remembered: CGPoint?) -> CGPoint {
        if let window {
            if let remembered, window.frame.contains(remembered), display.frame.contains(remembered) { return remembered }
            let visible = window.frame.intersection(display.frame)
            if !visible.isNull, visible.width > 0, visible.height > 0 { return visible.center }
        } else if let remembered, display.frame.contains(remembered) {
            return remembered
        }
        let visible = display.visibleFrame.intersection(display.frame)
        return (visible.isNull || visible.isEmpty) ? display.frame.center : visible.center
    }

    /// The point a focus-display warp moves the pointer to: `target` clamped into the safe rect.
    public static func warpTarget(on display: DisplayDescriptor, window: WindowRef?, remembered: CGPoint?,
                                  linkedEdges: [(DisplayKey, SharedEdge.Side)]) -> CGPoint {
        clamp(target(on: display, window: window, remembered: remembered), on: display, linkedEdges: linkedEdges)
    }

    /// Whether `point` on `display` lies within `clearance` of one of its linked Universal Control edges.
    public static func isNearLinkedEdge(_ point: CGPoint, on display: DisplayDescriptor, linkedEdges: [(DisplayKey, SharedEdge.Side)],
                                        clearance: Double = linkedEdgeClearance) -> Bool {
        let f = display.frame
        for (key, side) in linkedEdges where key == display.key {
            switch side {
            case .top: if Double(point.y - f.minY) < clearance { return true }
            case .bottom: if Double(f.maxY - point.y) < clearance { return true }
            case .left: if Double(point.x - f.minX) < clearance { return true }
            case .right: if Double(f.maxX - point.x) < clearance { return true }
            }
        }
        return false
    }
}

/// The last user pointer position on each display, stored display-local and normalized (0…1, origin top-left) so a
/// resolution change or a new main display does not make it stale (research displays-9, -21).
public struct PointerMemory: Sendable, Equatable {
    /// Unit positions (0…1, origin top-left) by display.
    public private(set) var positions: [DisplayKey: CGPoint] = [:]

    /// An empty memory.
    public init() {}

    /// Remembers `point` for the display containing it. Points within `clearance` of a linked Universal Control edge
    /// are not stored: that is where Universal Control parks and re-enters the cursor (research uc-7). Returns
    /// whether the point was stored.
    @discardableResult
    public mutating func record(_ point: CGPoint, layout: DisplayLayout, linkedEdges: [(DisplayKey, SharedEdge.Side)],
                                clearance: Double = PointerPlacement.linkedEdgeClearance) -> Bool {
        guard point.x.isFinite, point.y.isFinite, let display = layout.display(containing: point) else { return false }
        if PointerPlacement.isNearLinkedEdge(point, on: display, linkedEdges: linkedEdges, clearance: clearance) { return false }
        positions[display.key] = display.frame.unitPoint(of: point)
        return true
    }

    /// The remembered position on `display` in current desktop coordinates.
    public func remembered(on display: DisplayKey, layout: DisplayLayout) -> CGPoint? {
        guard let unit = positions[display], let descriptor = layout.display(display) else { return nil }
        return descriptor.frame.point(atUnit: unit)
    }

    /// Forgets the position remembered for `display`.
    public mutating func forget(_ display: DisplayKey) { positions[display] = nil }
}

/// One pointer move Sightline made itself (a warp, or the cursor jump of a synthetic click).
public struct WarpRecord: Sendable, Equatable {
    /// Where the pointer was put (desktop space).
    public var point: CGPoint
    /// When (uptime seconds).
    public var t: Timestamp

    public init(point: CGPoint, t: Timestamp) {
        self.point = point
        self.t = t
    }
}

/// Tells Sightline's own pointer moves apart from the user's, for the activity monitor.
public enum WarpMatcher {
    /// Whether a pointer event at `location` and time `t` is explained by one of `warps`: at (or within `tolerance`
    /// of) a warp point, no more than `window` seconds after it.
    public static func isOwnWarp(location: CGPoint, at t: Timestamp, warps: [WarpRecord],
                                 window: Double = 0.25, tolerance: Double = 3) -> Bool {
        warps.contains { t >= $0.t - 0.005 && t - $0.t <= window && $0.point.distance(to: location) <= tolerance }
    }
}
