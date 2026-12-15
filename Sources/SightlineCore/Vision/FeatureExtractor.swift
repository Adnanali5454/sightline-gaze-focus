import CoreGraphics
import Foundation

/// Turns one face observation (Vision output) into `FaceFeatures`.
///
/// Eye features use a frame aligned to the eye corners (canthi): origin at the midpoint of the two corners,
/// x along the corner line (pointing image-right), y perpendicular (pointing image-down), both scaled by the
/// corner distance. That makes them independent of head roll and camera distance. The vertical pupil
/// offset is deliberately NOT divided by eye height, because the eyelid follows vertical gaze and would
/// cancel part of the signal. Both eyes are averaged, weighted by apparent width (foreshortening at large
/// yaw) and quality.
public enum FeatureExtractor {
    /// One eye's measurement in the canthus frame.
    public struct EyeMeasure: Sendable, Equatable {
        /// Pupil offset along the corner line, in corner-distance units (0 = midpoint, roughly −0.5…0.5).
        public var h: Double
        /// Pupil offset perpendicular to the corner line (positive = down), in corner-distance units.
        public var v: Double
        /// Eye aperture: contour extent perpendicular to the corner line / corner distance.
        public var openness: Double
        /// Corner distance in pixels.
        public var widthPixels: Double
        /// 0–1.
        public var quality: Double
    }

    /// Eyes narrower than this many pixels are too small to measure the pupil reliably.
    public static let minimumEyeWidthPixels = 10.0

    /// Features for `face`, or nil when Vision gave no head pose.
    public static func features(
        for face: FaceObservationData, t: Timestamp, imageWidth: Int, imageHeight: Int
    ) -> FaceFeatures? {
        guard let yaw = face.yaw, let pitch = face.pitch else { return nil }
        let w = Double(max(imageWidth, 1)), h = Double(max(imageHeight, 1))
        let box = face.boundingBox
        var features = FaceFeatures(
            t: t, yaw: yaw, pitch: pitch, roll: face.roll ?? 0,
            faceX: Double(box.midX), faceY: Double(box.midY), faceWidth: Double(box.width),
            ipd: 0, eyeH: 0, eyeV: 0, eyeOpenness: 0, eyeQuality: 0,
            faceConfidence: face.confidence, landmarkConfidence: 0, isBlink: false
        )
        guard let lm = face.landmarks else { return features }
        features.landmarkConfidence = lm.confidence

        let left = measureEye(contour: lm.leftEye, pupil: lm.leftPupil, imageWidth: w, imageHeight: h, precision: lm.leftEyePrecision)
        let right = measureEye(contour: lm.rightEye, pupil: lm.rightPupil, imageWidth: w, imageHeight: h, precision: lm.rightEyePrecision)
        let eyes = [left, right].compactMap { $0 }
        if let lp = lm.leftPupil, let rp = lm.rightPupil {
            let dx = Double(lp.x - rp.x) * w, dy = Double(lp.y - rp.y) * h
            features.ipd = (dx * dx + dy * dy).squareRoot() / w
        }
        guard !eyes.isEmpty else { return features }
        let weights = eyes.map { $0.widthPixels * max($0.quality, 0.05) }
        let total = weights.reduce(0, +)
        features.eyeH = zip(eyes, weights).reduce(0) { $0 + $1.0.h * $1.1 } / total
        features.eyeV = zip(eyes, weights).reduce(0) { $0 + $1.0.v * $1.1 } / total
        features.eyeOpenness = eyes.map(\.openness).reduce(0, +) / Double(eyes.count)
        var quality = eyes.map(\.quality).reduce(0, +) / Double(eyes.count)
        if eyes.count == 1 { quality *= 0.6 }  // One eye occluded or unreadable.
        if eyes.count == 2 {
            // Both eyes look the same way; a large disagreement means at least one reading is wrong.
            let disagreement = abs(eyes[0].h - eyes[1].h) + abs(eyes[0].v - eyes[1].v)
            quality *= max(0, 1 - max(0, disagreement - 0.08) * 4)
        }
        features.eyeQuality = min(max(quality * lm.confidence.clamped(0.3, 1), 0), 1)
        return features
    }

    /// Measures one eye in its canthus frame. Points are normalized (top-left origin); computation happens in
    /// pixels so the image aspect ratio does not distort angles.
    public static func measureEye(
        contour: [CGPoint], pupil: CGPoint?, imageWidth w: Double, imageHeight h: Double, precision: Double? = nil
    ) -> EyeMeasure? {
        guard contour.count >= 4, let pupil else { return nil }
        let pts = contour.map { (Double($0.x) * w, Double($0.y) * h) }
        // Corners: the two contour points farthest apart (robust to Vision's point ordering).
        var best = (0, 1, -1.0)
        for i in 0..<pts.count {
            for j in (i + 1)..<pts.count {
                let dx = pts[i].0 - pts[j].0, dy = pts[i].1 - pts[j].1
                let d2 = dx * dx + dy * dy
                if d2 > best.2 { best = (i, j, d2) }
            }
        }
        var c1 = pts[best.0], c2 = pts[best.1]
        if c1.0 > c2.0 { swap(&c1, &c2) }
        let width = best.2.squareRoot()
        guard width >= 1 else { return nil }
        let ux = (c2.0 - c1.0) / width, uy = (c2.1 - c1.1) / width  // x axis (image-right)
        let vx = -uy, vy = ux                                      // y axis (image-down)
        let mx = (c1.0 + c2.0) / 2, my = (c1.1 + c2.1) / 2
        let px = Double(pupil.x) * w - mx, py = Double(pupil.y) * h - my
        let along = (px * ux + py * uy) / width
        let across = (px * vx + py * vy) / width
        let offsets = pts.map { ($0.0 - mx) * vx + ($0.1 - my) * vy }
        let openness = ((offsets.max() ?? 0) - (offsets.min() ?? 0)) / width

        // Quality: enough pixels across the eye, open lids, pupil inside the eye, optional Vision precision.
        var quality = ((width - minimumEyeWidthPixels) / 14).clamped(0, 1)
        quality *= (openness / 0.18).clamped(0, 1)
        if abs(along) > 0.6 || abs(across) > 0.4 { quality *= 0.2 }
        if let precision, precision.isFinite, precision > 0 {
            quality *= (1 / (1 + precision * 40)).clamped(0.2, 1)
        }
        return EyeMeasure(h: along, v: across, openness: openness, widthPixels: width, quality: quality)
    }
}

/// Detects blinks from eye aperture relative to the user's own open-eye baseline.
public struct BlinkDetector: Sendable {
    /// Blink when openness drops below this fraction of the baseline (research: 0.7).
    public var ratio: Double = 0.7
    /// Before a baseline exists, openness below this counts as closed.
    public var absoluteThreshold: Double = 0.12

    private var recentOpen: [Double] = []
    private var holdFrames = 0

    public init() {}

    public var baseline: Double? {
        recentOpen.count >= 10 ? Stats.median(recentOpen) : nil
    }

    /// Returns true when the frame should be treated as a blink (including one frame after the eyes reopen,
    /// since landmarks lag the lids).
    public mutating func update(openness: Double, eyesMeasured: Bool) -> Bool {
        guard eyesMeasured, openness.isFinite else { return false }
        let closed: Bool
        if let baseline {
            closed = openness < ratio * baseline
        } else {
            closed = openness < absoluteThreshold
        }
        if closed {
            holdFrames = 1
            return true
        }
        recentOpen.append(openness)
        if recentOpen.count > 90 { recentOpen.removeFirst(recentOpen.count - 90) }
        if holdFrames > 0 {
            holdFrames -= 1
            return true
        }
        return false
    }
}
