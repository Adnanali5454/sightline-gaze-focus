import CoreGraphics
import Foundation

/// A side of a local display through which Universal Control hands the pointer to another computer.
public struct LinkedEdge: Sendable, Codable, Equatable, Hashable {
    /// Display whose side is linked.
    public var display: DisplayKey
    /// The linked side of that display.
    public var side: SharedEdge.Side
    /// Pointer exits observed through this edge.
    public var count: Int
    /// Decayed evidence: +1 for each exit through this edge, multiplied by `LinkedEdgeLearner.decayPerExit`
    /// for each exit through another edge.
    public var weight: Double

    public init(display: DisplayKey, side: SharedEdge.Side, count: Int = 1, weight: Double = 1) {
        self.display = display
        self.side = side
        self.count = count
        self.weight = weight
    }
}

/// Learns which display edges Universal Control links to another Mac, from where the pointer leaves.
///
/// When the pointer crosses to another Mac, Universal Control hides the local cursor and parks it at the
/// exit point on the linked edge (observed at y = 0 on the built-in display's top edge). At each such
/// transition the caller passes that position; it is snapped to the nearest display side within
/// `snapTolerance` points, skipping sides (or parts of sides) shared with another local display, since the
/// pointer would move into that display instead. Evidence decays with exits through other edges, so an edge
/// the user re-arranged away eventually stops counting. Pure and `Codable`, so the runtime can persist it.
///
/// The focus layer uses `keepingClear(_:layout:margin:)` to keep pointer warps away from linked edges: a
/// warp that lands next to one is a small upward flick away from handing the pointer to the other Mac.
public struct LinkedEdgeLearner: Sendable, Codable, Equatable {
    /// How close (points) the exit position must be to a display side.
    public static let snapTolerance: Double = 3
    /// Two sides within this many points of each other (a corner) make the observation ambiguous.
    public static let ambiguityMargin: Double = 0.5
    /// Weight multiplier applied to every other edge when an exit is recorded.
    public static let decayPerExit: Double = 0.9
    /// Minimum weight for an edge to count as linked (one observation is enough).
    public static let linkThreshold: Double = 0.5
    /// Weight cap, so an edge used for months can still be unlearned in a reasonable number of exits.
    public static let maximumWeight: Double = 20
    /// Edges below this weight are forgotten.
    public static let pruneThreshold: Double = 0.05
    /// Default distance (points) pointer warps keep from a linked edge.
    public static let defaultWarpMargin: Double = 64

    /// Every remembered edge, strongest first.
    public private(set) var edges: [LinkedEdge]

    /// - Parameter edges: Edges restored from persistence (normally decoded instead).
    public init(edges: [LinkedEdge] = []) {
        self.edges = edges.sorted { $0.weight > $1.weight }
    }

    /// Edges currently considered linked.
    public var linkedEdges: [(display: DisplayKey, side: SharedEdge.Side)] {
        edges.filter { $0.weight >= Self.linkThreshold }.map { ($0.display, $0.side) }
    }

    /// Whether the given side of the display is currently considered linked.
    public func isLinked(display: DisplayKey, side: SharedEdge.Side) -> Bool {
        edges.contains { $0.display == display && $0.side == side && $0.weight >= Self.linkThreshold }
    }

    /// Records a pointer exit at `point` (desktop space).
    /// - Returns: The updated edge, or nil when the point is not within `snapTolerance` of exactly one free
    ///   display side (nothing is recorded then).
    @discardableResult
    public mutating func recordPointerExit(at point: CGPoint, layout: DisplayLayout) -> LinkedEdge? {
        guard let snap = Self.snapToEdge(point, layout: layout) else { return nil }
        var updated: LinkedEdge?
        for i in edges.indices {
            if edges[i].display == snap.display && edges[i].side == snap.side {
                edges[i].count += 1
                edges[i].weight = Swift.min(edges[i].weight + 1, Self.maximumWeight)
                updated = edges[i]
            } else {
                edges[i].weight *= Self.decayPerExit
            }
        }
        if updated == nil {
            let edge = LinkedEdge(display: snap.display, side: snap.side)
            edges.append(edge)
            updated = edge
        }
        edges.removeAll { $0.weight < Self.pruneThreshold }
        edges.sort { $0.weight > $1.weight }
        return updated
    }

    /// Forgets every learned edge ("Reset learned data").
    public mutating func reset() {
        edges = []
    }

    /// The display side within `tolerance` points of `point`, excluding stretches shared with another local
    /// display. Nil when there is none, or when two different sides are about equally close (a corner).
    public static func snapToEdge(_ point: CGPoint, layout: DisplayLayout,
                                  tolerance: Double = snapTolerance) -> (display: DisplayKey, side: SharedEdge.Side)? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        var candidates: [(display: DisplayKey, side: SharedEdge.Side, distance: Double)] = []
        for display in layout.displays {
            let frame = display.frame
            guard frame.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { continue }
            let shared = layout.sharedEdges(of: display.key)
            let distances: [(SharedEdge.Side, Double)] = [
                (.top, abs(Double(point.y - frame.minY))), (.bottom, abs(Double(point.y - frame.maxY))),
                (.left, abs(Double(point.x - frame.minX))), (.right, abs(Double(point.x - frame.maxX))),
            ]
            for (side, distance) in distances where distance <= tolerance {
                if shared.contains(where: { $0.side == side && $0.covers(point) }) { continue }
                candidates.append((display.key, side, distance))
            }
        }
        guard let best = candidates.min(by: { $0.distance < $1.distance }) else { return nil }
        let rivals = candidates.filter {
            ($0.display != best.display || $0.side != best.side) && $0.distance - best.distance < ambiguityMargin
        }
        return rivals.isEmpty ? (best.display, best.side) : nil
    }

    /// Distance (points) from `point` to the nearest linked edge of the display that contains it (or is
    /// nearest to it); nil when that display has no linked edge.
    public func distanceToLinkedEdge(from point: CGPoint, layout: DisplayLayout) -> Double? {
        guard let display = layout.nearestDisplay(to: point) else { return nil }
        let frame = display.frame
        let distances = edges.filter { $0.display == display.key && $0.weight >= Self.linkThreshold }.map { edge -> Double in
            switch edge.side {
            case .top: return Double(point.y - frame.minY)
            case .bottom: return Double(frame.maxY - point.y)
            case .left: return Double(point.x - frame.minX)
            case .right: return Double(frame.maxX - point.x)
            }
        }
        return distances.min()
    }

    /// `point` moved (only as far as needed) to at least `margin` points from every linked edge of the display
    /// containing it, or nearest to it. On a display too small for the margin on both opposite sides the
    /// point ends up midway between them.
    public func keepingClear(_ point: CGPoint, layout: DisplayLayout, margin: Double = defaultWarpMargin) -> CGPoint {
        guard let display = layout.nearestDisplay(to: point) else { return point }
        let frame = display.frame
        let xMargin = Swift.min(margin, Double(frame.width) / 2)
        let yMargin = Swift.min(margin, Double(frame.height) / 2)
        var p = point
        for edge in edges where edge.display == display.key && edge.weight >= Self.linkThreshold {
            switch edge.side {
            case .top: p.y = Swift.max(p.y, frame.minY + yMargin)
            case .bottom: p.y = Swift.min(p.y, frame.maxY - yMargin)
            case .left: p.x = Swift.max(p.x, frame.minX + xMargin)
            case .right: p.x = Swift.min(p.x, frame.maxX - xMargin)
            }
        }
        return p
    }
}

extension SharedEdge {
    /// Whether `point` lies along this shared segment (inclusive of its ends), measured along the side.
    func covers(_ point: CGPoint) -> Bool {
        switch side {
        case .top, .bottom:
            return point.x >= Swift.min(start.x, end.x) && point.x <= Swift.max(start.x, end.x)
        case .left, .right:
            return point.y >= Swift.min(start.y, end.y) && point.y <= Swift.max(start.y, end.y)
        }
    }
}
