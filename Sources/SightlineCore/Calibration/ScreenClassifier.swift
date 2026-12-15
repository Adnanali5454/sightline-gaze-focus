import Foundation

/// What kind of thing a calibrated zone is.
public enum ZoneKind: String, Codable, Sendable {
    /// One of this Mac's displays: looking at it can move focus there.
    case display
    /// Another computer's screen (e.g. the other Mac via Universal Control): recognized, never acted on.
    case otherComputer
    /// Somewhere that means "not a screen" (keyboard, desk): classified as off-screen.
    case reject
}

/// Which features the classifier uses for a frame.
public enum ClassifierFeatureSet: String, Codable, Sendable {
    /// Head angles, head position and eye-in-head pupil offsets.
    case full
    /// Head angles and head position only (eyes unreadable: glasses glare, low light, blink).
    case headOnly
}

/// Feature vector used by the screen classifier.
public enum ClassifierFeatures {
    /// [yaw, pitch, eye h, eye v]: where the head points and where the eyes point within it.
    ///
    /// Head position in the image and eye openness are deliberately left out. Real recordings showed both track
    /// posture rather than the screen being looked at: this user's face width ranged 0.12–0.40 of the image
    /// (leaning in to lying back) within minutes, and calibration itself was done at two postures (laptop grid
    /// leaning in, the other screens leaning back). With position in the vector the classifier learned "leaning
    /// back = the external display or the other Mac" and called 77% of real click moments off-screen; without it 93–95% of
    /// clicks matched the facing screen and none were wrong.
    public static let dimension = 4
    public static let headIndices = [0, 1]
    public static let allIndices = Array(0..<dimension)

    public static func vector(_ f: FaceFeatures) -> [Double] {
        [f.yaw, f.pitch, f.eyeH, f.eyeV]
    }

    public static func indices(_ set: ClassifierFeatureSet) -> [Int] { set == .full ? allIndices : headIndices }

    /// Eye features are used from this eye quality up, and dropped again below `eyeQualityOff` (hysteresis, so
    /// the feature set does not flicker on frames near the threshold).
    public static let eyeQualityOn = 0.5
    public static let eyeQualityOff = 0.45

    /// Whether a single frame (no history) should use eye features.
    public static func usesEyes(_ f: FaceFeatures) -> Bool { f.eyeQuality >= eyeQualityOn && f.landmarkConfidence >= 0.3 }

    /// Features used for boundaries between two zones (turn fractions): all of the set's features.
    public static func axisIndices(_ set: ClassifierFeatureSet) -> [Int] { indices(set) }

    /// Variance floors in raw units: head angles (1.5°)², eyes (0.02)².
    static let rawVarianceFloor: [Double] = [
        pow(1.5 * .pi / 180, 2), pow(1.5 * .pi / 180, 2), pow(0.02, 2), pow(0.02, 2),
    ]
}

/// One calibration (or learned) frame with its label.
public struct LabeledPose: Codable, Sendable, Equatable {
    public var zone: ZoneID
    public var kind: ZoneKind
    /// Calibration target the frame belongs to (frames of one target share a gaze location).
    public var targetID: Int
    /// For frames taken right next to a boundary: the zone on the other side of it.
    public var edgePartner: ZoneID?
    public var features: FaceFeatures
    public var weight: Double

    public init(zone: ZoneID, kind: ZoneKind, targetID: Int, edgePartner: ZoneID? = nil, features: FaceFeatures, weight: Double = 1) {
        self.zone = zone
        self.kind = kind
        self.targetID = targetID
        self.edgePartner = edgePartner
        self.features = features
        self.weight = weight
    }
}

/// Classifier output for one frame.
public struct ZoneEvidence: Sendable, Equatable {
    public var featureSet: ClassifierFeatureSet
    /// Standardized feature vector (subset for `featureSet`).
    public var z: [Double]
    /// Standardized full feature vector (all dimensions), for boundary projections.
    public var zAll: [Double]
    public var logLikelihoods: [ZoneID: Double]
    public var posteriors: [ZoneID: Double]
    /// Mahalanobis distance (not squared) to each zone.
    public var distances: [ZoneID: Double]
    public var best: ZoneID?
    public var runnerUp: ZoneID?
    public var bestKind: ZoneKind?
    /// Far from every zone, or closest to a reject zone (desk/keyboard).
    public var offScreen: Bool
    /// Far from every zone (the closest zone's distance is beyond its threshold): looking away from everything.
    public var far: Bool
}

/// Parameters of the classifier (research methods-2/-3/-4/-5): a Gaussian per zone on standardized features
/// with regularized-discriminant-analysis shrinkage (α toward the pooled covariance, γ toward the diagonal)
/// plus a variance floor; off-screen when the closest zone is a reject zone or the Mahalanobis distance exceeds
/// max(1.5 × the zone's own 99th percentile, √χ²₀.₉₉₅); boundaries between zones as Fisher-axis turn fractions
/// anchored at the calibrated bezel.
public struct ScreenClassifierModel: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public struct Zone: Codable, Sendable, Equatable {
        public var zone: ZoneID
        public var kind: ZoneKind
        /// Standardized mean, full dimension.
        public var mean: [Double]
        /// Regularized covariance in standardized units, row-major, full dimension.
        public var covariance: [Double]
        public var sampleCount: Int
        public var thresholdFull: Double
        public var thresholdHead: Double
    }

    public struct Boundary: Codable, Sendable, Equatable {
        /// Canonical order: a < b.
        public var a: ZoneID
        public var b: ZoneID
        /// Projection of the calibrated bezel on the a→b Fisher axis, per feature set, when edge samples exist.
        public var edgeFull: Double?
        public var edgeHead: Double?
    }

    public var version = ScreenClassifierModel.currentVersion
    public var featureMean: [Double]
    public var featureScale: [Double]
    public var zones: [Zone]
    /// Pooled within-zone covariance (standardized, row-major) used for the Fisher axes.
    public var pooledCovariance: [Double]
    /// Within-target frame noise covariance (standardized, row-major) used for confidence.
    public var noiseCovariance: [Double]
    public var boundaries: [Boundary]
    /// Median face width during calibration (for track gating and distance scaling).
    public var calibratedFaceWidth: Double

    public var zoneIDs: [ZoneID] { zones.map(\.zone) }

    public func zone(_ id: ZoneID) -> Zone? { zones.first { $0.zone == id } }

    public func standardize(_ raw: [Double]) -> [Double] {
        (0..<raw.count).map { (raw[$0] - featureMean[$0]) / featureScale[$0] }
    }
}

public struct ClassifierOptions: Sendable, Equatable {
    /// Shrinkage toward the pooled covariance.
    public var alpha = 0.5
    /// Shrinkage toward the diagonal.
    public var gamma = 0.1
    /// Minimum frames for a zone to be modelled.
    public var minimumSamples = 8
    /// Off-screen beyond max(scale × the zone's own 99th-percentile distance, √χ²(level)).
    public var offScreenQuantileScale = 1.5
    public var offScreenLevel = 0.995
    /// Another computer's zone: covariance multiplier and minimum head-angle standard deviation (radians).
    public var otherComputerSpread = 2.0
    public var otherComputerMinimumHeadSD = 6 * Double.pi / 180
    /// Reject-zone (keyboard) targets straying further than this from the others are dropped (radians).
    public var rejectTargetTolerance = 15 * Double.pi / 180
    public init() {}
}

public enum ScreenClassifierTrainer {
    /// Fits the classifier; nil when fewer than two zones have enough samples.
    public static func fit(_ samples: [LabeledPose], options: ClassifierOptions = ClassifierOptions()) -> ScreenClassifierModel? {
        let samples = droppingStrayRejectTargets(samples, tolerance: options.rejectTargetTolerance)
        let d = ClassifierFeatures.dimension
        let raw = samples.map { ClassifierFeatures.vector($0.features) }
        guard !raw.isEmpty else { return nil }
        let weights = samples.map { max($0.weight, 0) }
        // Standardize with pooled statistics so all dimensions are comparable.
        var mean = [Double](repeating: 0, count: d), scale = [Double](repeating: 1, count: d)
        for j in 0..<d {
            let col = raw.map { $0[j] }
            mean[j] = Stats.weightedMean(col, weights: weights)
            let sd = Stats.standardDeviation(col)
            scale[j] = sd > 1e-9 ? sd : 1
        }
        let z = raw.map { r in (0..<d).map { (r[$0] - mean[$0]) / scale[$0] } }

        // Group by zone.
        var order: [ZoneID] = []
        var groups: [ZoneID: [Int]] = [:]
        for (i, s) in samples.enumerated() {
            if groups[s.zone] == nil { order.append(s.zone) }
            groups[s.zone, default: []].append(i)
        }
        let kept = order.filter { (groups[$0]?.count ?? 0) >= options.minimumSamples }
        guard kept.count >= 2 else { return nil }

        var means: [ZoneID: [Double]] = [:]
        var covs: [ZoneID: Matrix] = [:]
        var pooled = Matrix(rows: d, cols: d)
        var pooledN = 0.0
        for zid in kept {
            let idx = groups[zid]!
            let xs = idx.map { z[$0] }, ws = idx.map { weights[$0] }
            let mu = Stats.meanVector(xs, weights: ws)
            let c = Stats.covariance(xs, weights: ws, mean: mu)
            means[zid] = mu
            covs[zid] = c
            pooled = pooled + Double(idx.count) * c
            pooledN += Double(idx.count)
        }
        pooled = (1 / max(pooledN, 1)) * pooled

        // Within-target noise: frames minus their target's median, pooled.
        var residuals: [[Double]] = []
        var targetGroups: [String: [Int]] = [:]
        // Learned click samples (targetID < 0) are not grouped by target, so they do not inform frame noise.
        for (i, s) in samples.enumerated() where s.targetID >= 0 { targetGroups["\(s.zone.rawValue)#\(s.targetID)", default: []].append(i) }
        for idx in targetGroups.values where idx.count >= 2 {
            let med = (0..<d).map { j in Stats.median(idx.map { z[$0][j] }) }
            residuals.append(contentsOf: idx.map { Vector.subtract(z[$0], med) })
        }
        let floor = (0..<d).map { ClassifierFeatures.rawVarianceFloor[$0] / (scale[$0] * scale[$0]) }
        var noise = residuals.count >= 3 ? Stats.covariance(residuals, mean: Array(repeating: 0, count: d)) : Matrix.diagonal(floor)
        noise = Stats.regularizedCovariance(noise, shrinkage: 0.1, minVariance: floor)
        let pooledReg = Stats.regularizedCovariance(pooled, shrinkage: options.gamma, minVariance: floor)

        var zones: [ScreenClassifierModel.Zone] = []
        for zid in kept {
            let idx = groups[zid]!
            let blended = (1 - options.alpha) * covs[zid]! + options.alpha * pooled
            var reg = Stats.regularizedCovariance(blended, shrinkage: options.gamma, minVariance: floor)
            if samples[groups[zid]![0]].kind == .otherComputer {
                // Blind calibration catches mostly eye movement; real use there turns the head further. Another
                // computer's zone is never acted on, so a generous region is the safe side: widen its spread and
                // give head angles a minimum standard deviation.
                reg = options.otherComputerSpread * reg
                let sd = options.otherComputerMinimumHeadSD
                for j in 0..<2 { reg[j, j] = max(reg[j, j], sd * sd / (scale[j] * scale[j])) }
            }
            let mu = means[zid]!
            let kind = samples[idx[0]].kind
            let thresholds = [ClassifierFeatureSet.full, .headOnly].map { set -> Double in
                let ind = ClassifierFeatures.indices(set)
                guard let l = LinearAlgebra.cholesky(subMatrix(reg, ind)) else { return .infinity }
                let dists = idx.map { i in LinearAlgebra.mahalanobisSquared(ind.map { k in z[i][k] }, mean: ind.map { k in mu[k] }, cholesky: l).squareRoot() }
                let q99 = Stats.percentile(dists, 99)
                return max(options.offScreenQuantileScale * q99,
                           Stats.chiSquareQuantile(options.offScreenLevel, degreesOfFreedom: ind.count).squareRoot())
            }
            zones.append(.init(zone: zid, kind: kind, mean: mu, covariance: reg.data, sampleCount: idx.count,
                               thresholdFull: thresholds[0], thresholdHead: thresholds[1]))
        }

        var model = ScreenClassifierModel(
            featureMean: mean, featureScale: scale, zones: zones, pooledCovariance: pooledReg.data,
            noiseCovariance: noise.data, boundaries: [],
            calibratedFaceWidth: Stats.median(samples.map(\.features.faceWidth))
        )

        // Calibrated bezels: median projections of the edge samples on each side.
        var pairs = Set<[ZoneID]>()
        for s in samples { if let p = s.edgePartner, kept.contains(p), kept.contains(s.zone) { pairs.insert([s.zone, p].sorted()) } }
        let prepared = PreparedClassifier(model)
        for pair in pairs.sorted(by: { $0[0].rawValue + $0[1].rawValue < $1[0].rawValue + $1[1].rawValue }) {
            let a = pair[0], b = pair[1]
            var boundary = ScreenClassifierModel.Boundary(a: a, b: b, edgeFull: nil, edgeHead: nil)
            for set in [ClassifierFeatureSet.full, .headOnly] {
                guard let axis = prepared.axis(from: a, to: b, set: set) else { continue }
                let ind = ClassifierFeatures.axisIndices(set)
                let side = { (zone: ZoneID, partner: ZoneID) -> [Double] in
                    samples.indices.filter { samples[$0].zone == zone && samples[$0].edgePartner == partner }
                        .map { i in Vector.dot(axis.w, ind.map { z[i][$0] }) }
                }
                let aSide = side(a, b), bSide = side(b, a)
                guard aSide.count >= 3, bSide.count >= 3 else { continue }
                let edge = (Stats.median(aSide) + Stats.median(bSide)) / 2
                // Only trust the bezel if it lies between the two centroids.
                guard edge > min(axis.za, axis.zb), edge < max(axis.za, axis.zb) else { continue }
                if set == .full { boundary.edgeFull = edge } else { boundary.edgeHead = edge }
            }
            model.boundaries.append(boundary)
        }
        return model
    }

    /// A reject zone (the keyboard) is one place, so its calibration targets must agree on where the head points.
    /// A target whose median head yaw or pitch is more than `tolerance` (radians) from the median of the zone's
    /// targets was not looked at: typically the first keyboard target, sampled while the user was still looking at
    /// the previous screen (a real calibration had one at 22° up, among keyboard targets at 12° and 18° down). Its
    /// frames are dropped. Needs at least three targets to tell which one strays.
    static func droppingStrayRejectTargets(_ samples: [LabeledPose], tolerance: Double) -> [LabeledPose] {
        var byZone: [ZoneID: [Int: [FaceFeatures]]] = [:]
        for s in samples where s.kind == .reject && s.targetID >= 0 { byZone[s.zone, default: [:]][s.targetID, default: []].append(s.features) }
        var stray = Set<String>()
        for (zone, targets) in byZone where targets.count >= 3 {
            let medians = targets.mapValues { frames in (Stats.median(frames.map(\.yaw)), Stats.median(frames.map(\.pitch))) }
            let centerYaw = Stats.median(medians.values.map(\.0)), centerPitch = Stats.median(medians.values.map(\.1))
            for (id, m) in medians where abs(m.0 - centerYaw) > tolerance || abs(m.1 - centerPitch) > tolerance {
                stray.insert("\(zone.rawValue)#\(id)")
            }
        }
        guard !stray.isEmpty else { return samples }
        return samples.filter { !($0.kind == .reject && stray.contains("\($0.zone.rawValue)#\($0.targetID)")) }
    }

    static func subMatrix(_ m: Matrix, _ ind: [Int]) -> Matrix {
        var out = Matrix(rows: ind.count, cols: ind.count)
        for (i, a) in ind.enumerated() {
            for (j, b) in ind.enumerated() { out[i, j] = m[a, b] }
        }
        return out
    }
}

/// A classifier ready for per-frame use: Cholesky factors and Fisher axes are precomputed.
public struct PreparedClassifier: Sendable {
    public let model: ScreenClassifierModel

    struct ZoneFactors: Sendable {
        var mean: [Double]
        var cholesky: Matrix
        var logDet: Double
    }

    struct Axis: Sendable {
        /// Fisher direction in the feature subset.
        var w: [Double]
        /// Projections of the two centroids.
        var za: Double
        var zb: Double
        /// Projection of the calibrated bezel (or the midpoint).
        var ze: Double
        /// Noise standard deviation along the axis.
        var sigma: Double
    }

    private var factors: [ClassifierFeatureSet: [ZoneID: ZoneFactors]] = [:]
    private var axes: [String: Axis] = [:]

    public init(_ model: ScreenClassifierModel) {
        self.model = model
        let d = ClassifierFeatures.dimension
        for set in [ClassifierFeatureSet.full, .headOnly] {
            let ind = ClassifierFeatures.indices(set)
            var zoneFactors: [ZoneID: ZoneFactors] = [:]
            for zone in model.zones {
                let cov = ScreenClassifierTrainer.subMatrix(Matrix(rows: d, cols: d, data: zone.covariance), ind)
                guard let l = LinearAlgebra.cholesky(cov) else { continue }
                zoneFactors[zone.zone] = ZoneFactors(mean: ind.map { zone.mean[$0] }, cholesky: l, logDet: LinearAlgebra.logDeterminant(cholesky: l))
            }
            factors[set] = zoneFactors
            // Fisher axes for every pair (both directions share one canonical axis), without eye openness.
            let axisInd = ClassifierFeatures.axisIndices(set)
            let pooled = ScreenClassifierTrainer.subMatrix(Matrix(rows: d, cols: d, data: model.pooledCovariance), axisInd)
            let noise = ScreenClassifierTrainer.subMatrix(Matrix(rows: d, cols: d, data: model.noiseCovariance), axisInd)
            let ids = model.zones.map(\.zone).sorted()
            for (i, a) in ids.enumerated() {
                for b in ids[(i + 1)...] {
                    guard let zoneA = model.zone(a), let zoneB = model.zone(b) else { continue }
                    let ma = axisInd.map { zoneA.mean[$0] }, mb = axisInd.map { zoneB.mean[$0] }
                    guard let w = LinearAlgebra.solveSPD(pooled, Vector.subtract(mb, ma)) else { continue }
                    let za = Vector.dot(w, ma), zb = Vector.dot(w, mb)
                    let boundary = model.boundaries.first { $0.a == a && $0.b == b }
                    let edge = set == .full ? boundary?.edgeFull : boundary?.edgeHead
                    let sigma = max(Vector.dot(w, noise * w).squareRoot(), 1e-9)
                    axes[Self.key(a, b, set)] = Axis(w: w, za: za, zb: zb, ze: edge ?? (za + zb) / 2, sigma: sigma)
                }
            }
        }
    }

    static func key(_ a: ZoneID, _ b: ZoneID, _ set: ClassifierFeatureSet) -> String { "\(a.rawValue)|\(b.rawValue)|\(set.rawValue)" }

    func axis(from a: ZoneID, to b: ZoneID, set: ClassifierFeatureSet) -> Axis? {
        if a < b { return axes[Self.key(a, b, set)] }
        guard let reversed = axes[Self.key(b, a, set)] else { return nil }
        return Axis(w: reversed.w.map { -$0 }, za: -reversed.zb, zb: -reversed.za, ze: -reversed.ze, sigma: reversed.sigma)
    }

    /// Classifies one frame. Uses eye features only when `useEyes` is true.
    public func evaluate(_ f: FaceFeatures, useEyes: Bool) -> ZoneEvidence {
        let set: ClassifierFeatureSet = useEyes ? .full : .headOnly
        let ind = ClassifierFeatures.indices(set)
        let zAll = model.standardize(ClassifierFeatures.vector(f))
        let z = ind.map { zAll[$0] }
        var logL: [ZoneID: Double] = [:], dist: [ZoneID: Double] = [:]
        let table = factors[set] ?? [:]
        for zone in model.zones {
            guard let fz = table[zone.zone] else { continue }
            let d2 = LinearAlgebra.mahalanobisSquared(z, mean: fz.mean, cholesky: fz.cholesky)
            dist[zone.zone] = d2.squareRoot()
            logL[zone.zone] = -0.5 * (d2 + fz.logDet)
        }
        let ranked = logL.sorted { $0.value > $1.value }
        let probs = Stats.softmax(ranked.map(\.value))
        var posteriors: [ZoneID: Double] = [:]
        for (i, entry) in ranked.enumerated() { posteriors[entry.key] = probs[i] }
        let best = ranked.first?.key
        let bestZone = best.flatMap { model.zone($0) }
        var far = best == nil
        if let bestZone, let d = dist[bestZone.zone] {
            far = d > (useEyes ? bestZone.thresholdFull : bestZone.thresholdHead)
        }
        return ZoneEvidence(featureSet: set, z: z, zAll: zAll, logLikelihoods: logL, posteriors: posteriors, distances: dist,
                            best: best, runnerUp: ranked.count > 1 ? ranked[1].key : nil,
                            bestKind: bestZone?.kind, offScreen: far || bestZone?.kind == .reject, far: far)
    }

    /// Turn fraction from zone `a` toward zone `b` (0 at a's centre, 0.5 at the calibrated bezel, 1 at b's centre).
    public func turnFraction(from a: ZoneID, to b: ZoneID, evidence: ZoneEvidence) -> Double? {
        guard let axis = axis(from: a, to: b, set: evidence.featureSet) else { return nil }
        let z = Vector.dot(axis.w, ClassifierFeatures.axisIndices(evidence.featureSet).map { evidence.zAll[$0] })
        let lower = axis.ze - axis.za, upper = axis.zb - axis.ze
        guard abs(lower) > 1e-12, abs(upper) > 1e-12 else { return nil }
        if (z - axis.ze) * (axis.zb - axis.za) <= 0 {
            return 0.5 * (z - axis.za) / lower
        }
        return 0.5 + 0.5 * (z - axis.ze) / upper
    }

    /// Probability that the pose is on `zone`'s side of its boundary with the strongest competitor, given the
    /// measurement noise along that boundary's axis (research methods-5).
    public func sideProbability(of zone: ZoneID, evidence: ZoneEvidence) -> Double {
        let competitor = evidence.best == zone ? evidence.runnerUp : evidence.best
        guard let competitor, let axis = axis(from: zone, to: competitor, set: evidence.featureSet) else { return 1 }
        let z = Vector.dot(axis.w, ClassifierFeatures.axisIndices(evidence.featureSet).map { evidence.zAll[$0] })
        let direction = axis.zb >= axis.za ? 1.0 : -1.0
        // Positive when the pose is on `zone`'s side of the bezel.
        let margin = (axis.ze - z) * direction / axis.sigma
        return Stats.normalCDF(margin)
    }

    public var calibratedFaceWidth: Double { model.calibratedFaceWidth }

    public func kind(of zone: ZoneID) -> ZoneKind? { model.zone(zone)?.kind }
}

/// Keeps the facing zone stable near boundaries with a symmetric Schmitt dead band on the per-pair turn
/// fraction (research methods-4): leave the current zone for the classifier's top candidate only when the
/// turn fraction toward it reaches θ = max(headTurnNeeded + hysteresis/2, 0.525). Switching straight back
/// then needs an extra turn of 2θ − 1, and the zone can never chatter while the pose stays inside the band.
/// Reject zones (the keyboard) take part like any zone, so the boundary between the laptop display and the
/// keyboard does not chatter either; only a pose far from every zone clears the facing zone at once.
public struct ZoneSelector: Sendable {
    public private(set) var facing: ZoneID?

    public init() {}

    public mutating func reset() { facing = nil }

    public static func threshold(headTurnNeeded s: Double, hysteresis h: Double) -> Double {
        max(s + h / 2, 0.525)
    }

    /// Updates and returns the facing zone.
    public mutating func update(evidence: ZoneEvidence, classifier: PreparedClassifier,
                                headTurnNeeded: Double, hysteresis: Double) -> ZoneID? {
        if evidence.far {
            facing = nil
            return nil
        }
        guard let best = evidence.best else { return facing }
        guard let current = facing, classifier.model.zone(current) != nil else {
            facing = best
            return facing
        }
        if best == current { return current }
        let theta = Self.threshold(headTurnNeeded: headTurnNeeded, hysteresis: hysteresis)
        if let f = classifier.turnFraction(from: current, to: best, evidence: evidence), f >= theta {
            facing = best
        } else if classifier.turnFraction(from: current, to: best, evidence: evidence) == nil {
            facing = best  // No axis (degenerate model): follow the classifier.
        }
        return facing
    }
}
