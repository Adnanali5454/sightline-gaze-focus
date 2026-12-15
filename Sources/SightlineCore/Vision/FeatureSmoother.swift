import Foundation

/// Per-channel One Euro smoothing of face features (steady at rest, responsive while turning).
///
/// Starting parameters come from research methods-13 for 15 Hz input; they are tunable and should be
/// refined from measured noise. Calibration always uses raw features; only live classification uses these.
public struct FeatureSmoother: Sendable {
    public struct Parameters: Sendable, Equatable, Codable {
        public var minCutoff: Double
        public var beta: Double
        public var derivativeCutoff: Double

        public init(minCutoff: Double, beta: Double, derivativeCutoff: Double = 1.0) {
            self.minCutoff = minCutoff
            self.beta = beta
            self.derivativeCutoff = derivativeCutoff
        }
    }

    public struct Configuration: Sendable, Equatable, Codable {
        /// Head angles in radians.
        public var headAngles = Parameters(minCutoff: 0.7, beta: 3.0)
        /// Face position in normalized image units.
        public var headPosition = Parameters(minCutoff: 0.5, beta: 2.0)
        /// Face width and inter-pupil distance (distance proxies).
        public var scale = Parameters(minCutoff: 0.3, beta: 1.0)
        /// Pupil offsets in the canthus frame.
        public var pupils = Parameters(minCutoff: 0.4, beta: 2.0)
        /// Reset all filters after a gap longer than this (seconds).
        public var resetGap: Double = 0.5

        public init() {}
    }

    public var configuration: Configuration
    private var filters: [OneEuroFilter]
    private var lastTime: Timestamp?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        let c = configuration
        func make(_ p: Parameters) -> OneEuroFilter { OneEuroFilter(minCutoff: p.minCutoff, beta: p.beta, derivativeCutoff: p.derivativeCutoff) }
        filters = [make(c.headAngles), make(c.headAngles), make(c.headAngles),
                   make(c.headPosition), make(c.headPosition),
                   make(c.scale), make(c.scale),
                   make(c.pupils), make(c.pupils), make(c.pupils)]
    }

    public mutating func reset() {
        for i in filters.indices { filters[i].reset() }
        lastTime = nil
    }

    /// Smoothed copy of `f`. Eye channels are only updated when the eyes were measured (not during blinks),
    /// so a blink never drags the pupil estimate.
    public mutating func smooth(_ f: FaceFeatures) -> FaceFeatures {
        if let last = lastTime, f.t - last > configuration.resetGap { reset() }
        lastTime = f.t
        var out = f
        out.yaw = filters[0].filter(f.yaw, at: f.t)
        out.pitch = filters[1].filter(f.pitch, at: f.t)
        out.roll = filters[2].filter(f.roll, at: f.t)
        out.faceX = filters[3].filter(f.faceX, at: f.t)
        out.faceY = filters[4].filter(f.faceY, at: f.t)
        out.faceWidth = filters[5].filter(f.faceWidth, at: f.t)
        if f.ipd > 0 { out.ipd = filters[6].filter(f.ipd, at: f.t) }
        if !f.isBlink && f.eyeQuality > 0 {
            out.eyeH = filters[7].filter(f.eyeH, at: f.t)
            out.eyeV = filters[8].filter(f.eyeV, at: f.t)
            out.eyeOpenness = filters[9].filter(f.eyeOpenness, at: f.t)
        } else {
            out.eyeH = filters[7].value ?? f.eyeH
            out.eyeV = filters[8].value ?? f.eyeV
            out.eyeOpenness = filters[9].value ?? f.eyeOpenness
        }
        return out
    }
}
