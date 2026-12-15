import Foundation

/// Four-character pixel-format and codec codes as used by CoreVideo/CoreMedia (media subtypes).
public enum FourCC {
    /// '420v': 4:2:0 bi-planar, video range (the native format of the FaceTime cameras).
    public static let yuv420VideoRange: UInt32 = 0x3432_3076
    /// '420f': 4:2:0 bi-planar, full range.
    public static let yuv420FullRange: UInt32 = 0x3432_3066
    /// '2vuy': 4:2:2 packed (Cb Y0 Cr Y1), common on UVC webcams.
    public static let yuv422: UInt32 = 0x3276_7579
    /// 'yuvs': 4:2:2 packed (Y0 Cb Y1 Cr).
    public static let yuv422YUVS: UInt32 = 0x7975_7673
    /// 'dmb1': Motion-JPEG (OpenDML), what UVC webcams use for high resolutions.
    public static let mjpegOpenDML: UInt32 = 0x646D_6231
    /// 'jpeg': Motion-JPEG.
    public static let jpeg: UInt32 = 0x6A70_6567

    /// The code as four ASCII characters (e.g. "420v"), or its hex value when not printable.
    public static func string(_ code: UInt32) -> String {
        let bytes = [UInt8(code >> 24 & 0xFF), UInt8(code >> 16 & 0xFF), UInt8(code >> 8 & 0xFF), UInt8(code & 0xFF)]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }), let s = String(bytes: bytes, encoding: .ascii) { return s }
        return String(format: "0x%08X", code)
    }

    /// The code for a four-character string (nil unless exactly four ASCII characters).
    public static func code(_ s: String) -> UInt32? {
        let bytes = Array(s.utf8)
        guard bytes.count == 4 else { return nil }
        return bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// One supported frame-rate range of a capture format, in frames per second. Discrete rates have min == max.
public struct CameraFrameRateRange: Codable, Sendable, Equatable {
    /// Lowest supported rate.
    public var minFPS: Double
    /// Highest supported rate.
    public var maxFPS: Double

    public init(minFPS: Double, maxFPS: Double) {
        self.minFPS = minFPS
        self.maxFPS = maxFPS
    }

    /// Whether `fps` lies in the range, allowing for rates reported as, say, 14.99985.
    public func contains(_ fps: Double, epsilon: Double = FormatSelector.fpsEpsilon) -> Bool {
        fps >= minFPS - epsilon && fps <= maxFPS + epsilon
    }
}

/// A value snapshot of one AVCaptureDevice.Format, so format choice is pure and testable.
public struct CameraFormatSnapshot: Codable, Sendable, Equatable {
    /// Position in `AVCaptureDevice.formats` (the platform maps the choice back through it).
    public var index: Int
    /// Pixel size of the format.
    public var width: Int
    /// See `width`.
    public var height: Int
    /// Media subtype FourCC (see `FourCC`).
    public var pixelFormat: UInt32
    /// Supported frame-rate ranges, in the device's order.
    public var frameRateRanges: [CameraFrameRateRange]

    public init(index: Int, width: Int, height: Int, pixelFormat: UInt32, frameRateRanges: [CameraFrameRateRange]) {
        self.index = index
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        self.frameRateRanges = frameRateRanges
    }

    /// Width x height.
    public var pixelCount: Int { width * height }
    /// Wider than tall (square and portrait formats do not qualify).
    public var isLandscape: Bool { width > height }
}

/// How the chosen frame rate maps to a frame duration. Using a range's own CMTime bound avoids equality
/// failures for rates reported as, say, 14.99985 fps.
public enum FrameDurationChoice: Sendable, Equatable {
    /// Use the range's own `maxFrameDuration` (its minimum rate).
    case rangeMinimumRate
    /// Use the range's own `minFrameDuration` (its maximum rate).
    case rangeMaximumRate
    /// Use exactly 1/fps.
    case exact(Double)
}

/// The format FormatSelector picked.
public struct FormatChoice: Sendable, Equatable {
    /// Which rule produced the choice, most preferred first.
    public enum Tier: String, Sendable, Equatable, CaseIterable {
        /// Uncompressed YUV, landscape, at least the minimum size, with a range containing the target rate.
        case preferred
        /// As `preferred`, but no range contains the target: the lowest supported rate above it (the frame
        /// gate decimates).
        case lowestRateAboveTarget
        /// Uncompressed YUV below the minimum size (for example 640x480).
        case smallResolution
        /// Motion-JPEG, decoded to 420v by the video data output.
        case compressed
        /// Nothing reaches the target rate: the fastest landscape format.
        case bestEffort
    }

    /// Index into `AVCaptureDevice.formats` (`CameraFormatSnapshot.index`).
    public var formatIndex: Int
    /// Index into that format's `videoSupportedFrameRateRanges`.
    public var rangeIndex: Int
    /// Rate to request from the hardware (the connection's minimum frame duration).
    public var captureFPS: Double
    /// How to express `captureFPS` as a frame duration.
    public var duration: FrameDurationChoice
    /// The rule that produced the choice.
    public var tier: Tier

    public init(formatIndex: Int, rangeIndex: Int, captureFPS: Double, duration: FrameDurationChoice, tier: Tier) {
        self.formatIndex = formatIndex
        self.rangeIndex = rangeIndex
        self.captureFPS = captureFPS
        self.duration = duration
        self.tier = tier
    }
}

/// Chooses the capture format explicitly instead of relying on session presets.
///
/// Rules, in order (research camera-22):
/// 1. `preferred`: uncompressed YUV (420v, 420f, 2vuy, yuvs), landscape, at least `minimumWidth` x
///    `minimumHeight`, with a range containing the target rate. Smallest pixel count wins, then the subtype
///    (420v, 420f, 2vuy, yuvs), then the narrowest range around the target.
/// 2. `lowestRateAboveTarget`: the same formats when no range contains the target; the smallest one, at the
///    lowest rate above the target.
/// 3. `smallResolution`: uncompressed YUV below the minimum size reaching the target rate; the largest wins.
/// 4. `compressed`: Motion-JPEG, landscape, reaching the target; smallest at or above the minimum size, else
///    the largest.
/// 5. `bestEffort`: any landscape format; the highest rate wins.
/// Nil when there is no landscape format; the caller then keeps the device's own format.
///
/// On this Mac's FaceTime HD camera (7 formats, all 420v, 15-30 fps) the choice is 1280x720 at 15 fps.
public enum FormatSelector {
    /// Tolerance when comparing frame rates.
    public static let fpsEpsilon = 0.01

    /// The format to capture with for `targetFPS`, or nil to keep the device's own. See the rules above.
    public static func choose(
        from formats: [CameraFormatSnapshot], targetFPS: Double = 15, minimumWidth: Int = 1280, minimumHeight: Int = 720
    ) -> FormatChoice? {
        let landscape = formats.filter(\.isLandscape)
        let yuv = landscape.filter { yuvRank($0.pixelFormat) != nil }
        let bigYUV = yuv.filter { $0.width >= minimumWidth && $0.height >= minimumHeight }

        // 1. Preferred.
        let preferred = bigYUV.compactMap { f -> (CameraFormatSnapshot, Int)? in
            containingRange(f, targetFPS).map { (f, $0) }
        }
        if let best = preferred.min(by: { a, b in
            (a.0.pixelCount, yuvRank(a.0.pixelFormat) ?? 9, width(of: a.0.frameRateRanges[a.1]))
                < (b.0.pixelCount, yuvRank(b.0.pixelFormat) ?? 9, width(of: b.0.frameRateRanges[b.1]))
        }) {
            return choice(best.0, best.1, rate: targetFPS, tier: .preferred)
        }

        // 2. Lowest rate above the target.
        let above = bigYUV.compactMap { f -> (CameraFormatSnapshot, Int, Double)? in
            lowestRateAbove(f, targetFPS).map { (f, $0.0, $0.1) }
        }
        if let best = above.min(by: { a, b in
            (a.0.pixelCount, a.2, yuvRank(a.0.pixelFormat) ?? 9) < (b.0.pixelCount, b.2, yuvRank(b.0.pixelFormat) ?? 9)
        }) {
            return choice(best.0, best.1, rate: best.2, tier: .lowestRateAboveTarget)
        }

        // 3. Smaller uncompressed YUV (for example 640x480): the largest that reaches the target.
        let small = yuv.filter { !($0.width >= minimumWidth && $0.height >= minimumHeight) }
        if let pick = bestReaching(small, targetFPS, preferLarger: true) {
            return choice(pick.format, pick.range, rate: pick.rate, tier: .smallResolution)
        }

        // 4. Motion-JPEG.
        let mjpeg = landscape.filter { isMJPEG($0.pixelFormat) }
        let bigMJPEG = mjpeg.filter { $0.width >= minimumWidth && $0.height >= minimumHeight }
        if let pick = bestReaching(bigMJPEG, targetFPS, preferLarger: false)
            ?? bestReaching(mjpeg.filter { !bigMJPEG.contains($0) }, targetFPS, preferLarger: true) {
            return choice(pick.format, pick.range, rate: pick.rate, tier: .compressed)
        }

        // 5. Anything landscape: a rate reaching the target (the lowest such), else the highest rate; then
        //    uncompressed YUV; then the size closest to the minimum.
        var best: (format: CameraFormatSnapshot, range: Int, rate: Double, key: BestEffortKey)?
        for f in landscape {
            for (i, r) in f.frameRateRanges.enumerated() where r.maxFPS > 0 {
                let rate = r.contains(targetFPS) ? targetFPS : (r.minFPS > targetFPS ? r.minFPS : r.maxFPS)
                let reaches = rate >= targetFPS - fpsEpsilon
                let key = BestEffortKey(
                    reach: reaches ? 0 : 1, rate: reaches ? rate : -rate, subtype: yuvRank(f.pixelFormat) ?? 9,
                    size: sizeDistance(f, minimumWidth, minimumHeight))
                if best == nil || key < best!.key { best = (f, i, rate, key) }
            }
        }
        if let best { return choice(best.format, best.range, rate: best.rate, tier: .bestEffort) }
        return nil
    }

    private struct BestEffortKey: Comparable {
        var reach: Int
        var rate: Double
        var subtype: Int
        var size: Int

        static func < (a: BestEffortKey, b: BestEffortKey) -> Bool {
            (a.reach, a.rate, a.subtype, a.size) < (b.reach, b.rate, b.subtype, b.size)
        }
    }

    /// Pixel format to request from the video data output: 420v, else 420f; nil keeps the output's default.
    public static func outputPixelFormat(available: [UInt32]) -> UInt32? {
        if available.contains(FourCC.yuv420VideoRange) { return FourCC.yuv420VideoRange }
        if available.contains(FourCC.yuv420FullRange) { return FourCC.yuv420FullRange }
        return nil
    }

    // MARK: - Helpers

    /// Preference among uncompressed YUV subtypes (lower is better); nil for anything else.
    static func yuvRank(_ code: UInt32) -> Int? {
        switch code {
        case FourCC.yuv420VideoRange: return 0
        case FourCC.yuv420FullRange: return 1
        case FourCC.yuv422: return 2
        case FourCC.yuv422YUVS: return 3
        default: return nil
        }
    }

    static func isMJPEG(_ code: UInt32) -> Bool {
        code == FourCC.mjpegOpenDML || code == FourCC.jpeg
    }

    private static func width(of r: CameraFrameRateRange) -> Double { r.maxFPS - r.minFPS }

    /// Index of the narrowest range containing `fps`.
    private static func containingRange(_ f: CameraFormatSnapshot, _ fps: Double) -> Int? {
        f.frameRateRanges.indices
            .filter { f.frameRateRanges[$0].contains(fps) }
            .min { width(of: f.frameRateRanges[$0]) < width(of: f.frameRateRanges[$1]) }
    }

    /// The range offering the lowest rate strictly above `fps` (all its rates are above `fps`), and that rate.
    private static func lowestRateAbove(_ f: CameraFormatSnapshot, _ fps: Double) -> (Int, Double)? {
        f.frameRateRanges.indices
            .filter { f.frameRateRanges[$0].minFPS > fps + fpsEpsilon }
            .map { ($0, f.frameRateRanges[$0].minFPS) }
            .min { $0.1 < $1.1 }
    }

    /// The format and rate reaching `fps` (a containing range, else the lowest rate above it), preferring the
    /// larger or the smaller pixel count.
    private static func bestReaching(
        _ formats: [CameraFormatSnapshot], _ fps: Double, preferLarger: Bool
    ) -> (format: CameraFormatSnapshot, range: Int, rate: Double)? {
        let candidates = formats.compactMap { f -> (format: CameraFormatSnapshot, range: Int, rate: Double)? in
            if let i = containingRange(f, fps) { return (f, i, fps) }
            if let (i, rate) = lowestRateAbove(f, fps) { return (f, i, rate) }
            return nil
        }
        return candidates.min { a, b in
            let sizeA = preferLarger ? -a.format.pixelCount : a.format.pixelCount
            let sizeB = preferLarger ? -b.format.pixelCount : b.format.pixelCount
            return (sizeA, a.rate, yuvRank(a.format.pixelFormat) ?? 9) < (sizeB, b.rate, yuvRank(b.format.pixelFormat) ?? 9)
        }
    }

    /// Distance of the pixel count from the minimum size (formats at or above it first, then larger ones).
    private static func sizeDistance(_ f: CameraFormatSnapshot, _ w: Int, _ h: Int) -> Int {
        let minimum = w * h
        return f.pixelCount >= minimum ? f.pixelCount - minimum : (minimum - f.pixelCount) + Int(Int32.max)
    }

    private static func choice(_ f: CameraFormatSnapshot, _ rangeIndex: Int, rate: Double, tier: FormatChoice.Tier) -> FormatChoice {
        let r = f.frameRateRanges[rangeIndex]
        let clamped = Swift.min(Swift.max(rate, r.minFPS), r.maxFPS)
        let duration: FrameDurationChoice
        if abs(clamped - r.minFPS) <= fpsEpsilon {
            duration = .rangeMinimumRate
        } else if abs(clamped - r.maxFPS) <= fpsEpsilon {
            duration = .rangeMaximumRate
        } else {
            duration = .exact(clamped)
        }
        let captureFPS: Double
        switch duration {
        case .rangeMinimumRate: captureFPS = r.minFPS
        case .rangeMaximumRate: captureFPS = r.maxFPS
        case .exact(let fps): captureFPS = fps
        }
        return FormatChoice(formatIndex: f.index, rangeIndex: rangeIndex, captureFPS: captureFPS, duration: duration, tier: tier)
    }
}
