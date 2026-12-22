import CoreGraphics
import Foundation

/// Another computer's screen (or any area) that Sightline should recognize but never act on, calibrated blind
/// because Sightline cannot draw on it.
public struct ForeignZoneSpec: Codable, Sendable, Equatable, Hashable {
    public enum Direction: String, Codable, Sendable, CaseIterable {
        case above, below, left, right
    }

    /// Stable identifier, e.g. "other-mac".
    public var id: String
    /// Name shown to the user, e.g. "other Mac's screen".
    public var name: String
    /// The local display it sits next to, and on which side.
    public var neighbor: DisplayKey?
    public var direction: Direction

    public init(id: String, name: String, neighbor: DisplayKey?, direction: Direction) {
        self.id = id
        self.name = name
        self.neighbor = neighbor
        self.direction = direction
    }

    public var zone: ZoneID { .foreign(id) }
}

/// Where to look during calibration.
public struct CalibrationTarget: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// Dot on a display's interior grid.
        case grid
        /// Dot next to a boundary with another zone (edge ping-pong).
        case edge
        /// Instruction to look at part of another computer's screen (no dot can be drawn there).
        case blind
        /// Instruction to look at the keyboard/desk (an off-screen reference).
        case reject
    }

    public var id: Int
    public var zone: ZoneID
    public var zoneKind: ZoneKind
    public var kind: Kind
    /// Unit point on the zone (for displays: relative to the display's full frame, origin top-left).
    public var unit: CGPoint
    /// Where the dot is drawn (desktop space), for display targets.
    public var desktopPoint: CGPoint?
    /// For edge targets: the zone on the other side of the boundary.
    public var edgePartner: ZoneID?
    /// For blind and reject targets: what to look at, e.g. "the top-left corner of your other Mac's screen".
    public var instruction: String?
}

public enum CalibrationPlan {
    public static let deskZone = ZoneID.foreign("desk")

    /// Staggered 3-4-3-4 grid (research: Blignaut 2014), unit coordinates inside the inset rect.
    /// The tuple type is spelled out: without it Swift 6.4 gives up with "unable to type-check in reasonable time".
    private static let gridUnits: [(Double, Double)] = [
        (0.25, 0.0), (0.5, 0.0), (0.75, 0.0),
        (1.0, 1.0 / 3), (2.0 / 3, 1.0 / 3), (1.0 / 3, 1.0 / 3), (0.0, 1.0 / 3),
        (0.25, 2.0 / 3), (0.5, 2.0 / 3), (0.75, 2.0 / 3),
        (1.0, 1.0), (2.0 / 3, 1.0), (1.0 / 3, 1.0), (0.0, 1.0),
    ]  // Snake order: rows alternate direction to keep travel short.
    static let gridLayout: [CGPoint] = gridUnits.map { CGPoint(x: $0.0, y: $0.1) }

    /// The full calibration: every display's grid, edge ping-pong across shared edges, the boundary rows and
    /// blind targets for each foreign zone, and (optionally) a desk step.
    public static func targets(layout: DisplayLayout, foreignZones: [ForeignZoneSpec], includeDesk: Bool = true) -> [CalibrationTarget] {
        var out: [CalibrationTarget] = []
        func add(_ zone: ZoneID, _ zoneKind: ZoneKind, _ kind: CalibrationTarget.Kind, unit: CGPoint, desktop: CGPoint?,
                 partner: ZoneID? = nil, instruction: String? = nil) {
            out.append(CalibrationTarget(id: out.count + 1, zone: zone, zoneKind: zoneKind, kind: kind, unit: unit,
                                         desktopPoint: desktop, edgePartner: partner, instruction: instruction))
        }
        // Start on the main display, then left to right.
        let ordered = layout.displays.sorted { ($0.isMain ? 0 : 1, $0.frame.minX) < ($1.isMain ? 0 : 1, $1.frame.minX) }
        for display in ordered {
            let inset = insetRect(for: display)
            for g in gridLayout {
                let p = inset.point(atUnit: g)
                add(.display(display.key), .display, .grid, unit: display.frame.unitPoint(of: p), desktop: p)
            }
        }
        // Edge ping-pong across every shared edge (each pair once).
        var done = Set<[DisplayKey]>()
        for display in ordered {
            for edge in layout.sharedEdges(of: display.key) {
                let pair = [display.key, edge.neighbor].sorted()
                guard !done.contains(pair), let neighbor = layout.display(edge.neighbor) else { continue }
                done.insert(pair)
                for fraction in [0.2, 0.5, 0.8] {
                    let along = CGPoint(x: edge.start.x + (edge.end.x - edge.start.x) * fraction,
                                        y: edge.start.y + (edge.end.y - edge.start.y) * fraction)
                    let mine = offset(along, into: display, side: edge.side)
                    let theirs = offset(along, into: neighbor, side: opposite(edge.side))
                    add(.display(display.key), .display, .edge, unit: display.frame.unitPoint(of: mine), desktop: mine, partner: .display(neighbor.key))
                    add(.display(neighbor.key), .display, .edge, unit: neighbor.frame.unitPoint(of: theirs), desktop: theirs, partner: .display(display.key))
                }
            }
        }
        // Foreign zones: a boundary row on the neighbouring display, then blind targets.
        for foreign in foreignZones {
            if let key = foreign.neighbor, let display = layout.display(key) {
                let v = display.visibleFrame
                for fraction in [0.2, 0.5, 0.8] {
                    let p: CGPoint
                    switch foreign.direction {
                    case .above: p = CGPoint(x: v.minX + v.width * fraction, y: v.minY + max(v.height * 0.04, 24))
                    case .below: p = CGPoint(x: v.minX + v.width * fraction, y: v.maxY - max(v.height * 0.04, 24))
                    case .left: p = CGPoint(x: v.minX + max(v.width * 0.04, 24), y: v.minY + v.height * fraction)
                    case .right: p = CGPoint(x: v.maxX - max(v.width * 0.04, 24), y: v.minY + v.height * fraction)
                    }
                    add(.display(key), .display, .edge, unit: display.frame.unitPoint(of: p), desktop: p, partner: foreign.zone)
                }
            }
            let near: (CGPoint) -> Bool = { u in
                switch foreign.direction {
                case .above: return u.y > 0.9   // bottom of a screen that sits above
                case .below: return u.y < 0.1
                case .left: return u.x > 0.9
                case .right: return u.x < 0.1
                }
            }
            let blind: [(CGPoint, String)] = [
                (CGPoint(x: 0.5, y: 0.5), "the centre"),
                (CGPoint(x: 0.05, y: 0.05), "the top-left corner"),
                (CGPoint(x: 0.95, y: 0.05), "the top-right corner"),
                (CGPoint(x: 0.95, y: 0.95), "the bottom-right corner"),
                (CGPoint(x: 0.05, y: 0.95), "the bottom-left corner"),
                (CGPoint(x: 0.5, y: 0.95), "the middle of the bottom edge"),
            ]
            for (unit, place) in blind {
                let partner: ZoneID? = near(unit) ? foreign.neighbor.map { .display($0) } : nil
                add(foreign.zone, .otherComputer, .blind, unit: unit, desktop: nil, partner: partner,
                    instruction: "Look at \(place) of your \(foreign.name)")
            }
        }
        if includeDesk {
            for (x, place) in [(0.2, "the left side"), (0.5, "the middle"), (0.8, "the right side")] {
                add(deskZone, .reject, .reject, unit: CGPoint(x: x, y: 0.5), desktop: nil,
                    instruction: "Look down at \(place) of your keyboard")
            }
        }
        return out
    }

    /// Display frame minus menu bar/Dock, inset by 8% (at least 40 pt) so dots stay clear of the notch,
    /// menu bar and hot corners.
    public static func insetRect(for display: DisplayDescriptor) -> CGRect {
        let v = display.visibleFrame.isEmpty ? display.frame : display.visibleFrame
        let dx = max(v.width * 0.08, 40), dy = max(v.height * 0.08, 40)
        return v.insetBy(dx: dx, dy: dy)
    }

    static func offset(_ p: CGPoint, into display: DisplayDescriptor, side: SharedEdge.Side) -> CGPoint {
        let f = display.frame
        let dx = max(f.width * 0.04, 30), dy = max(f.height * 0.04, 30)
        var q = p
        switch side {
        case .left: q.x = f.minX + dx
        case .right: q.x = f.maxX - dx
        case .top: q.y = max(f.minY, display.visibleFrame.minY) + dy
        case .bottom: q.y = min(f.maxY, display.visibleFrame.maxY) - dy
        }
        q.y = min(max(q.y, f.minY + dy), f.maxY - dy)
        q.x = min(max(q.x, f.minX + dx), f.maxX - dx)
        return q
    }

    static func opposite(_ side: SharedEdge.Side) -> SharedEdge.Side {
        switch side {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }
}
