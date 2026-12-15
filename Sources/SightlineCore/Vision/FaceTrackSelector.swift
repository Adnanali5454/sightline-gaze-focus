import CoreGraphics
import Foundation

/// Keeps following the same person when several faces are in view, so someone walking behind the user
/// never takes control. Vision gives no persistent face identity, so identity is kept by box continuity
/// (research methods-17): IoU ≥ 0.3, else centre distance ≤ 0.6 × width with a plausible size ratio; the
/// track coasts for 1 s through brief occlusions; a new track needs 3 consistent frames when more than one
/// face is visible.
public struct FaceTrackSelector: Sendable {
    public var minimumConfidence = 0.5
    /// When known (from calibration), faces narrower than `minimumWidthFraction` of the calibrated face width are
    /// ignored (people far behind the user).
    public var calibratedFaceWidth: Double?
    /// Real recordings showed one user's face width ranging 0.12–0.40 of the image around a calibrated median of 0.20
    /// (leaning in to lying back), so the gate sits well below the calibrated width.
    public var minimumWidthFraction = 0.4
    public var coastDuration: Double = 1.0
    public var acquireFrames = 3

    private var track: CGRect?
    private var lastSeen: Timestamp = -.infinity
    private var candidate: CGRect?
    private var candidateCount = 0

    public init() {}

    public var isTracking: Bool { track != nil }

    /// The tracked face's last box (normalized, top-left origin).
    public var trackedBox: CGRect? { track }

    public mutating func reset() {
        track = nil
        candidate = nil
        candidateCount = 0
    }

    /// The tracked user's face in this frame, or nil (no face, occluded, or not yet acquired).
    public mutating func select(_ faces: [FaceObservationData], at t: Timestamp) -> FaceObservationData? {
        let usable = faces.filter { face in
            face.confidence >= minimumConfidence && face.boundingBox.width > 0
                && (calibratedFaceWidth.map { Double(face.boundingBox.width) >= minimumWidthFraction * $0 } ?? true)
        }
        if let current = track {
            if t - lastSeen > coastDuration {
                track = nil
            } else if let match = bestMatch(for: current, in: usable) {
                track = match.boundingBox
                lastSeen = t
                return match
            } else {
                return nil  // Coasting: the user is briefly hidden; do not jump to someone else.
            }
        }
        // Acquire a new track: the most prominent face (large and central).
        guard let best = usable.max(by: { prominence($0.boundingBox) < prominence($1.boundingBox) }) else {
            candidate = nil
            candidateCount = 0
            return nil
        }
        if usable.count == 1 {
            track = best.boundingBox
            lastSeen = t
            candidate = nil
            candidateCount = 0
            return best
        }
        if let c = candidate, iou(c, best.boundingBox) >= 0.3 {
            candidateCount += 1
        } else {
            candidateCount = 1
        }
        candidate = best.boundingBox
        if candidateCount >= acquireFrames {
            track = best.boundingBox
            lastSeen = t
            candidate = nil
            candidateCount = 0
            return best
        }
        return nil
    }

    private func bestMatch(for box: CGRect, in faces: [FaceObservationData]) -> FaceObservationData? {
        let byIoU = faces.map { ($0, iou(box, $0.boundingBox)) }.filter { $0.1 >= 0.3 }.max { $0.1 < $1.1 }
        if let byIoU { return byIoU.0 }
        let width = Double(box.width)
        return faces.filter { face in
            let ratio = Double(face.boundingBox.width) / max(width, 1e-6)
            return ratio >= 0.7 && ratio <= 1.4 && face.boundingBox.center.distance(to: box.center) <= 0.6 * width
        }.min { $0.boundingBox.center.distance(to: box.center) < $1.boundingBox.center.distance(to: box.center) }
    }

    private func prominence(_ box: CGRect) -> Double {
        let area = Double(box.width * box.height)
        let centrality = 1 - min(1, box.center.distance(to: CGPoint(x: 0.5, y: 0.5)) / 0.7071)
        return area * (0.5 + 0.5 * centrality)
    }

    private func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let inter = Double(i.width * i.height)
        let union = Double(a.width * a.height + b.width * b.height) - inter
        return union > 0 ? inter / union : 0
    }
}
