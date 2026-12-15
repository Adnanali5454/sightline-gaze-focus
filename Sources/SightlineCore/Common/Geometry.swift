import CoreGraphics
import Foundation

/// Sightline's single coordinate space for everything in the core is the global **desktop space** used
/// by Quartz and Accessibility: points, origin at the top-left corner of the main (menu-bar) display,
/// x to the right, y downward. AppKit's global space (origin at the bottom-left of the primary display,
/// y upward) appears only at the AppKit boundary and is converted with these helpers.
///
/// `primaryHeight` is the height of `NSScreen.screens[0]` (the display with the menu bar, whose AppKit
/// frame origin is (0, 0)). Never use `NSScreen.main`, which is the screen of the key window.
public enum DesktopGeometry {
    public static func desktopRect(fromAppKit r: CGRect, primaryHeight: Double) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    public static func appKitRect(fromDesktop r: CGRect, primaryHeight: Double) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    public static func desktopPoint(fromAppKit p: CGPoint, primaryHeight: Double) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    public static func appKitPoint(fromDesktop p: CGPoint, primaryHeight: Double) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }
}

extension CGRect {
    public var center: CGPoint { CGPoint(x: midX, y: midY) }

    /// Area of the intersection with `other` (0 when disjoint).
    public func overlapArea(with other: CGRect) -> Double {
        let i = intersection(other)
        return i.isNull ? 0 : Double(i.width * i.height)
    }

    /// Point clamped into the rect (inclusive of the min edges, 1 pt inside the max edges).
    public func clamping(_ p: CGPoint) -> CGPoint {
        CGPoint(x: Swift.min(Swift.max(p.x, minX), maxX - 1), y: Swift.min(Swift.max(p.y, minY), maxY - 1))
    }

    /// Maps a point in unit coordinates (0…1, origin top-left) into this rect.
    public func point(atUnit u: CGPoint) -> CGPoint {
        CGPoint(x: minX + u.x * width, y: minY + u.y * height)
    }

    /// Inverse of `point(atUnit:)`.
    public func unitPoint(of p: CGPoint) -> CGPoint {
        CGPoint(x: width > 0 ? (p.x - minX) / width : 0, y: height > 0 ? (p.y - minY) / height : 0)
    }
}

extension CGPoint {
    public func distance(to other: CGPoint) -> Double {
        let dx = Double(x - other.x), dy = Double(y - other.y)
        return (dx * dx + dy * dy).squareRoot()
    }
}
