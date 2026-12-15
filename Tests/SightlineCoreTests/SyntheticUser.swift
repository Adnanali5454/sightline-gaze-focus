import CoreGraphics
import Foundation
@testable import SightlineCore

/// A simulated user in front of this Mac's setup (built-in display centre-low, external display to the left, other Mac
/// monitor above the laptop, desk below), producing noisy `FaceFeatures` for any gaze target. Angles are
/// radians; positive pitch = looking down (Vision's convention), negative yaw = turned toward the left display.
struct SyntheticUser {
    struct ZoneGeometry {
        var zone: ZoneID
        var kind: ZoneKind
        /// Pose (yaw, pitch) when looking at the zone's centre.
        var center: (Double, Double)
        /// Half extent of the zone in (yaw, pitch) when looking at its edges.
        var halfExtent: (Double, Double)
    }

    static let builtin = DisplayKey("builtin")
    static let external = DisplayKey("external")

    var zones: [ZoneGeometry] = [
        .init(zone: .display(builtin), kind: .display, center: (0.0, 0.22), halfExtent: (0.20, 0.12)),
        .init(zone: .display(external), kind: .display, center: (-0.72, 0.08), halfExtent: (0.30, 0.15)),
        .init(zone: .foreign("other-mac"), kind: .otherComputer, center: (0.0, -0.20), halfExtent: (0.22, 0.12)),
        .init(zone: .foreign("desk"), kind: .reject, center: (0.05, 0.62), halfExtent: (0.20, 0.08)),
    ]
    /// Fraction of a gaze shift made by the head (the rest by the eyes).
    var headGain = 0.7
    var angleNoise = 0.012
    var eyeNoise = 0.012
    var rng = SplitMix64(seed: 42)

    func geometry(_ zone: ZoneID) -> ZoneGeometry { zones.first { $0.zone == zone }! }

    /// Gaze direction (yaw, pitch) for a unit point (0…1, top-left origin) on a zone.
    func gazeDirection(zone: ZoneID, unit: CGPoint) -> (Double, Double) {
        let g = geometry(zone)
        return (g.center.0 + (Double(unit.x) - 0.5) * 2 * g.halfExtent.0,
                g.center.1 + (Double(unit.y) - 0.5) * 2 * g.halfExtent.1)
    }

    /// A noisy frame for a raw gaze direction.
    mutating func features(gazeYaw: Double, gazePitch: Double, t: Timestamp, lean: Double = 0) -> FaceFeatures {
        let headYaw = headGain * gazeYaw + angleNoise * rng.nextGaussian()
        let headPitch = headGain * gazePitch + angleNoise * rng.nextGaussian()
        // Eyes supply the remainder of the gaze shift; ~0.35 corner-distance units per radian of eye rotation.
        let eyeH = 0.35 * (1 - headGain) * gazeYaw + eyeNoise * rng.nextGaussian()
        let eyeV = 0.35 * (1 - headGain) * gazePitch + eyeNoise * rng.nextGaussian()
        return FaceFeatures(t: t, yaw: headYaw, pitch: headPitch, roll: 0.01 * rng.nextGaussian(),
                            faceX: 0.5 + 0.08 * headYaw + lean + 0.003 * rng.nextGaussian(),
                            faceY: 0.45 + 0.05 * headPitch + 0.003 * rng.nextGaussian(),
                            faceWidth: 0.22 + 0.002 * rng.nextGaussian(), ipd: 0.09,
                            eyeH: eyeH, eyeV: eyeV, eyeOpenness: 0.31 + 0.011 * rng.nextGaussian(), eyeQuality: 0.9)
    }

    mutating func features(zone: ZoneID, unit: CGPoint, t: Timestamp) -> FaceFeatures {
        let (y, p) = gazeDirection(zone: zone, unit: unit)
        var f = features(gazeYaw: y, gazePitch: p, t: t)
        if zone == .foreign("desk") { f.eyeOpenness = 0.26 + 0.015 * rng.nextGaussian() }
        return f
    }

    /// Calibration frames: a staggered grid per display, blind corners for the other computer, a desk step,
    /// and edge ping-pong samples across the built-in/external display bezel and along the built-in's top edge.
    mutating func calibrationSamples(framesPerTarget: Int = 10) -> [LabeledPose] {
        var out: [LabeledPose] = []
        var t = 0.0
        var target = 0
        func add(_ zone: ZoneID, _ kind: ZoneKind, _ unit: CGPoint, edge: ZoneID? = nil, into out: inout [LabeledPose], user: inout SyntheticUser) {
            target += 1
            for _ in 0..<framesPerTarget {
                t += 1.0 / 15
                out.append(LabeledPose(zone: zone, kind: kind, targetID: target, edgePartner: edge,
                                       features: user.features(zone: zone, unit: unit, t: t)))
            }
        }
        let grid: [CGPoint] = [(0.25, 0.08), (0.5, 0.08), (0.75, 0.08),
                               (0.08, 0.36), (0.36, 0.36), (0.64, 0.36), (0.92, 0.36),
                               (0.25, 0.64), (0.5, 0.64), (0.75, 0.64),
                               (0.08, 0.92), (0.36, 0.92), (0.64, 0.92), (0.92, 0.92)].map { CGPoint(x: $0.0, y: $0.1) }
        var user = self
        for key in [Self.builtin, Self.external] {
            for p in grid { add(.display(key), .display, p, into: &out, user: &user) }
        }
        for y in [0.2, 0.5, 0.8] {  // Edge ping-pong across the bezel (external display's right edge ↔ built-in's left edge).
            add(.display(Self.external), .display, CGPoint(x: 0.96, y: y), edge: .display(Self.builtin), into: &out, user: &user)
            add(.display(Self.builtin), .display, CGPoint(x: 0.04, y: y), edge: .display(Self.external), into: &out, user: &user)
        }
        for x in [0.2, 0.5, 0.8] {  // Built-in top edge, the boundary with the other Mac above.
            add(.display(Self.builtin), .display, CGPoint(x: x, y: 0.05), edge: .foreign("other-mac"), into: &out, user: &user)
        }
        for p in [(0.5, 0.5), (0.05, 0.05), (0.95, 0.05), (0.05, 0.95), (0.95, 0.95), (0.5, 0.95)] {
            let edge: ZoneID? = p.1 > 0.9 ? .display(Self.builtin) : nil
            add(.foreign("other-mac"), .otherComputer, CGPoint(x: p.0, y: p.1), edge: edge, into: &out, user: &user)
        }
        for p in [(0.3, 0.5), (0.5, 0.5), (0.7, 0.5)] {
            add(.foreign("desk"), .reject, CGPoint(x: p.0, y: p.1), into: &out, user: &user)
        }
        self = user
        return out
    }
}
