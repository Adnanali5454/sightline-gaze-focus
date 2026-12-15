import CoreGraphics
import Foundation

/// Mean brightness of an 8-bit luma plane from a sparse grid of samples (64 by default). Cheap enough for
/// every frame; reads a handful of bytes and copies nothing.
public enum LumaSampler {
    /// Mean of `grid` x `grid` samples taken at the centres of equal cells of the plane, in raw 8-bit units.
    ///
    /// - Parameters:
    ///   - base: first byte of the plane.
    ///   - width, height: plane size in pixels.
    ///   - bytesPerRow: row stride in bytes.
    ///   - pixelStride: bytes between horizontally adjacent luma samples (1 for planar luma, 2 for packed 4:2:2).
    ///   - lumaOffset: byte offset of the luma sample inside a pixel (1 for '2vuy', 0 otherwise).
    /// - Returns: nil for an empty or inconsistent plane.
    public static func meanLuma(
        base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int,
        pixelStride: Int = 1, lumaOffset: Int = 0, grid: Int = 8
    ) -> Double? {
        guard width > 0, height > 0, grid > 0, pixelStride > 0, lumaOffset >= 0,
              bytesPerRow >= (width - 1) * pixelStride + lumaOffset + 1 else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var sum = 0
        for gy in 0..<grid {
            let y = Swift.min(height - 1, (2 * gy + 1) * height / (2 * grid))
            let row = y * bytesPerRow
            for gx in 0..<grid {
                let x = Swift.min(width - 1, (2 * gx + 1) * width / (2 * grid))
                sum += Int(bytes[row + x * pixelStride + lumaOffset])
            }
        }
        return Double(sum) / Double(grid * grid)
    }

    /// Converts a raw 8-bit luma mean to 0 (black) ... 1 (white). Video-range luma spans 16...235.
    public static func normalized(_ rawMean: Double, videoRange: Bool) -> Double {
        let value = videoRange ? (rawMean - 16) / 219 : rawMean / 255
        return Swift.min(Swift.max(value, 0), 1)
    }
}

/// Detects a black image: every frame darker than `threshold` for at least `holdTime` seconds (lens covered,
/// shutter closed, or a camera that turned on its light but sends black). Pure, fed with capture timestamps.
public struct BlackFrameDetector: Sendable, Equatable {
    /// Normalized luma (see `LumaSampler.normalized`) below which a frame counts as dark. 0.02 is about 20 in
    /// video range, where 16 is black.
    public var threshold: Double
    /// How long frames must stay dark before the image counts as black.
    public var holdTime: Double

    private var darkSince: Timestamp?
    /// The image has been black for at least `holdTime`.
    public private(set) var isBlack = false

    /// A detector with the given dark threshold (normalized luma) and hold time (seconds).
    public init(threshold: Double = 0.02, holdTime: Double = 2) {
        self.threshold = threshold
        self.holdTime = holdTime
    }

    /// Whether one frame with this normalized luma is dark.
    public func isDark(_ luma: Double) -> Bool { luma < threshold }

    /// Feeds one frame; returns whether the image is black now.
    @discardableResult
    public mutating func update(luma: Double, at t: Timestamp) -> Bool {
        if isDark(luma) {
            let since = darkSince ?? t
            darkSince = since
            isBlack = t - since >= holdTime
        } else {
            darkSince = nil
            isBlack = false
        }
        return isBlack
    }

    /// Forgets the current dark run (after a camera restart).
    public mutating func reset() {
        darkSince = nil
        isBlack = false
    }
}

/// Chooses which detected face gets the expensive landmark pass, so a second person in view cannot take over
/// from the user: the face continuing the previous (or runtime-hinted) face wins; otherwise the largest.
public enum FaceTargetSelector {
    /// Minimum overlap with the previous face box to count as the same face.
    public static let minimumIoU = 0.3

    /// Index into `boxes` (normalized, any consistent origin), or nil when there are none.
    ///
    /// Continuity: the highest IoU >= 0.3 with `previous`; failing that, a face whose centre is within 0.6
    /// previous-widths of the previous centre and whose width is 0.7-1.4 times the previous width (fast head
    /// turns at 15 fps). Without continuity, the largest box.
    public static func select(_ boxes: [CGRect], previous: CGRect?) -> Int? {
        guard !boxes.isEmpty else { return nil }
        if let previous, previous.width > 0, previous.height > 0 {
            let overlaps = boxes.indices.map { (index: $0, iou: iou(boxes[$0], previous)) }
            if let best = overlaps.max(by: { $0.iou < $1.iou }), best.iou >= minimumIoU { return best.index }
            let near = boxes.indices.filter { i in
                let b = boxes[i]
                let ratio = b.width / previous.width
                return b.center.distance(to: previous.center) <= 0.6 * previous.width && ratio >= 0.7 && ratio <= 1.4
            }
            if let closest = near.min(by: { boxes[$0].center.distance(to: previous.center) < boxes[$1].center.distance(to: previous.center) }) {
                return closest
            }
        }
        return boxes.indices.max { boxes[$0].width * boxes[$0].height < boxes[$1].width * boxes[$1].height }
    }

    /// Intersection over union of two rects (0 when disjoint or empty).
    public static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.overlapArea(with: b)
        let union = Double(a.width * a.height + b.width * b.height) - inter
        return union > 0 ? inter / union : 0
    }
}

/// Conversions from Vision's normalized coordinates (origin bottom-left, y up) to Sightline's normalized image
/// coordinates (origin top-left, y down), as used by `FrameObservation`.
public enum VisionCoordinates {
    /// A Vision bounding box in top-left coordinates.
    public static func topLeftRect(fromVision r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    /// A landmark point, given relative to its face's Vision bounding box (VNFaceLandmarkRegion2D
    /// `normalizedPoints`), as a top-left normalized image point.
    public static func imagePoint(_ p: CGPoint, inFace visionFaceBox: CGRect) -> CGPoint {
        let x = visionFaceBox.minX + p.x * visionFaceBox.width
        let yUp = visionFaceBox.minY + p.y * visionFaceBox.height
        return CGPoint(x: x, y: 1 - yUp)
    }
}
