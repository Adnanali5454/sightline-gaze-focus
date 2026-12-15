import CoreGraphics
import Foundation

/// Stable identity of a physical display: the CoreGraphics display UUID
/// (`CGDisplayCreateUUIDFromDisplayID`). `CGDirectDisplayID` is runtime-only and can change.
public struct DisplayKey: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let uuid: String

    public init(_ uuid: String) { self.uuid = uuid }

    public var description: String { uuid }

    public static func < (a: DisplayKey, b: DisplayKey) -> Bool { a.uuid < b.uuid }
}

// Encodes as a plain string, so dictionaries keyed by display become JSON objects.
extension DisplayKey {
    public init(from decoder: any Decoder) throws {
        self.uuid = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uuid)
    }
}

extension DisplayKey: CodingKeyRepresentable {
    public var codingKey: any CodingKey { StringKey(stringValue: uuid) }

    public init?<T: CodingKey>(codingKey: T) { self.init(codingKey.stringValue) }

    private struct StringKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

/// One display of this Mac as seen at a moment in time. Frames are in desktop space (points, origin at the
/// top-left of the main display, y down).
public struct DisplayDescriptor: Hashable, Codable, Sendable, Identifiable {
    public var key: DisplayKey
    /// Runtime-only CoreGraphics id; used to call display APIs, never persisted as an identity.
    public var displayID: UInt32
    public var name: String
    public var frame: CGRect
    /// Frame minus the menu bar and Dock.
    public var visibleFrame: CGRect
    public var scale: Double
    public var isBuiltin: Bool
    /// True for the main display (menu bar display, desktop-space origin).
    public var isMain: Bool
    public var vendorID: UInt32
    public var modelID: UInt32
    public var serialNumber: UInt32

    public var id: DisplayKey { key }

    public init(
        key: DisplayKey, displayID: UInt32, name: String, frame: CGRect, visibleFrame: CGRect? = nil,
        scale: Double = 1, isBuiltin: Bool = false, isMain: Bool = false,
        vendorID: UInt32 = 0, modelID: UInt32 = 0, serialNumber: UInt32 = 0
    ) {
        self.key = key
        self.displayID = displayID
        self.name = name
        self.frame = frame
        self.visibleFrame = visibleFrame ?? frame
        self.scale = scale
        self.isBuiltin = isBuiltin
        self.isMain = isMain
        self.vendorID = vendorID
        self.modelID = modelID
        self.serialNumber = serialNumber
    }
}

/// A stretch of a display's side that touches a neighbouring display in the arrangement.
public struct SharedEdge: Hashable, Codable, Sendable {
    public enum Side: String, Codable, Sendable, CaseIterable {
        case left, right, top, bottom
    }

    /// Side of the display (not the neighbour) that the edge lies on.
    public var side: Side
    public var neighbor: DisplayKey
    /// Endpoints of the shared segment in desktop space (on the display's side).
    public var start: CGPoint
    public var end: CGPoint

    public var length: Double { start.distance(to: end) }
}

/// The arrangement of this Mac's displays.
public struct DisplayLayout: Hashable, Codable, Sendable {
    /// Displays sorted left-to-right, then top-to-bottom.
    public private(set) var displays: [DisplayDescriptor]
    /// "Displays have separate Spaces" (NSScreen.screensHaveSeparateSpaces).
    public var separateSpaces: Bool

    public init(displays: [DisplayDescriptor], separateSpaces: Bool) {
        self.displays = displays.sorted {
            ($0.frame.minX, $0.frame.minY, $0.key.uuid) < ($1.frame.minX, $1.frame.minY, $1.key.uuid)
        }
        self.separateSpaces = separateSpaces
    }

    public static let empty = DisplayLayout(displays: [], separateSpaces: true)

    public var keys: [DisplayKey] { displays.map(\.key) }

    public var mainDisplay: DisplayDescriptor? { displays.first(where: \.isMain) ?? displays.first }

    public var boundingBox: CGRect { displays.reduce(CGRect.null) { $0.union($1.frame) } }

    public func display(_ key: DisplayKey) -> DisplayDescriptor? { displays.first { $0.key == key } }

    /// Display whose frame contains the point (max edges exclusive).
    public func display(containing p: CGPoint) -> DisplayDescriptor? {
        displays.first { $0.frame.contains(p) }
    }

    /// Display containing the point, or else the one whose frame is closest to it.
    public func nearestDisplay(to p: CGPoint) -> DisplayDescriptor? {
        if let d = display(containing: p) { return d }
        return displays.min { distance(from: p, to: $0.frame) < distance(from: p, to: $1.frame) }
    }

    /// Display with the largest overlap with `rect` (for deciding which display a window is on).
    public func display(bestOverlapping rect: CGRect) -> DisplayDescriptor? {
        let scored = displays.map { ($0, $0.frame.overlapArea(with: rect)) }.filter { $0.1 > 0 }
        if let best = scored.max(by: { $0.1 < $1.1 }) { return best.0 }
        return nearestDisplay(to: rect.center)
    }

    /// Edges of `key`'s display that touch another display. Two sides count as touching when they are within
    /// `tolerance` points of each other and overlap along the side by at least `minimumOverlap` points, so
    /// corner-only contacts are ignored.
    public func sharedEdges(of key: DisplayKey, tolerance: Double = 2, minimumOverlap: Double = 40) -> [SharedEdge] {
        guard let a = display(key)?.frame else { return [] }
        var edges: [SharedEdge] = []
        for other in displays where other.key != key {
            let b = other.frame
            // Vertical contacts: a's right side against b's left side, or a's left against b's right.
            let y0 = max(a.minY, b.minY), y1 = min(a.maxY, b.maxY)
            if y1 - y0 >= minimumOverlap {
                if abs(a.maxX - b.minX) <= tolerance {
                    edges.append(SharedEdge(side: .right, neighbor: other.key,
                                            start: CGPoint(x: a.maxX, y: y0), end: CGPoint(x: a.maxX, y: y1)))
                }
                if abs(a.minX - b.maxX) <= tolerance {
                    edges.append(SharedEdge(side: .left, neighbor: other.key,
                                            start: CGPoint(x: a.minX, y: y0), end: CGPoint(x: a.minX, y: y1)))
                }
            }
            // Horizontal contacts (desktop y grows downward, so "bottom" is maxY).
            let x0 = max(a.minX, b.minX), x1 = min(a.maxX, b.maxX)
            if x1 - x0 >= minimumOverlap {
                if abs(a.maxY - b.minY) <= tolerance {
                    edges.append(SharedEdge(side: .bottom, neighbor: other.key,
                                            start: CGPoint(x: x0, y: a.maxY), end: CGPoint(x: x1, y: a.maxY)))
                }
                if abs(a.minY - b.maxY) <= tolerance {
                    edges.append(SharedEdge(side: .top, neighbor: other.key,
                                            start: CGPoint(x: x0, y: a.minY), end: CGPoint(x: x1, y: a.minY)))
                }
            }
        }
        return edges.sorted { ($0.side.rawValue, $0.neighbor.uuid) < ($1.side.rawValue, $1.neighbor.uuid) }
    }

    /// Displays that share an edge with `key`'s display.
    public func neighbors(of key: DisplayKey) -> Set<DisplayKey> { Set(sharedEdges(of: key).map(\.neighbor)) }

    private func distance(from p: CGPoint, to r: CGRect) -> Double {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return (Double(dx * dx + dy * dy)).squareRoot()
    }
}
