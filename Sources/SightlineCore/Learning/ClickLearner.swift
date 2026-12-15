import CoreGraphics
import Foundation

/// Recent smoothed features, so a click can be matched with where the user was looking just before it.
public struct FeatureHistory: Sendable {
    public var span: Double = 1.5
    private(set) var frames: [FaceFeatures] = []

    public init() {}

    public mutating func append(_ f: FaceFeatures) {
        frames.append(f)
        let cutoff = f.t - span
        if let first = frames.firstIndex(where: { $0.t >= cutoff }), first > 0 { frames.removeFirst(first) }
    }

    public mutating func removeAll() { frames.removeAll() }

    /// Frames with t in [from, to].
    public func frames(from: Timestamp, to: Timestamp) -> [FaceFeatures] { frames.filter { $0.t >= from && $0.t <= to } }
}

/// What the learner keeps between runs (numbers only).
public struct ClickLearningState: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    /// Robust, anchored per-display correction of the gaze model, in unit display coordinates.
    public struct Offset: Codable, Sendable, Equatable {
        public var sumWeight: Double = 0
        public var sumWeightedDU: Double = 0
        public var sumWeightedDV: Double = 0
        /// Uptime of the last update (decay only counts time while Sightline runs).
        public var lastUpdate: Timestamp?

        public init() {}
    }

    public var version = ClickLearningState.currentVersion
    public var offsets: [DisplayKey: Offset] = [:]
    /// Click-labelled frames used (with a low weight) when the classifier is refit.
    public var samples: [LabeledPose] = []
    public var qualifiedClicks = 0

    public init() {}
}

/// Result of one qualified click.
public struct LearnedClick: Sendable, Equatable {
    public var display: DisplayKey
    /// Zone the classifier believed the user was facing just before the click, and how confidently.
    public var predictedZone: ZoneID?
    public var predictionConfidence: Double
    /// Click minus predicted gaze point (unit coordinates), when a gaze model exists.
    public var residual: CGVector?
    /// False when the gaze was too far from the click to count (the user clicked without looking).
    public var usedForLearning: Bool
    /// Whether the click was added to the classifier's samples (see `ClickLearner.classifierGate`).
    public var taughtClassifier = false
}

/// Learns from clicks (spec 1.2 E; research methods-15): the user usually looks where they click, so a mouse-down
/// is a weak label. Features come from 300–50 ms before the click; clicks without a steady gaze or far from the
/// predicted point (> 3σ) are ignored; accepted residuals update a Huber-weighted, anchored offset per display
/// (δ = Σwr / (W0 + Σw), W0 = 20, 8 h half-life of tracking time, capped at 25% of the display).
public struct ClickLearner: Sendable {
    public var state: ClickLearningState
    public var anchorWeight = 20.0
    public var halfLife: Double = 8 * 3600
    public var maxOffset = 0.25
    /// Weight of one click sample relative to a calibration frame when refitting the classifier.
    public var sampleWeight = 0.2
    public var maxSamples = 1500
    public var classifierGate = ClassifierGate.notContradicted

    /// Which clicks may teach the screen classifier.
    public enum ClassifierGate: String, Sendable, Codable {
        /// Only clicks the classifier already attributed, confidently and inside the zone, to the clicked display.
        case agreeing
        /// Clicks unless the pose says the user was facing a different screen (or clearly the keyboard): the
        /// clicked display must be the most likely of the screens. Lets the classifier learn postures it has not
        /// seen (where it says "off-screen"), while clicks made while looking at another screen stay out.
        case notContradicted
        /// Every click with a steady gaze.
        case any
        /// No click teaches the classifier.
        case none
    }

    public init(state: ClickLearningState = ClickLearningState()) {
        self.state = state
    }

    /// Current correction for a display (unit coordinates).
    public func offset(for display: DisplayKey) -> CGVector {
        guard let o = state.offsets[display], o.sumWeight > 0 else { return .zero }
        let du = o.sumWeightedDU / (anchorWeight + o.sumWeight)
        let dv = o.sumWeightedDV / (anchorWeight + o.sumWeight)
        let norm = (du * du + dv * dv).squareRoot()
        let scale = norm > maxOffset ? maxOffset / norm : 1
        return CGVector(dx: du * scale, dy: dv * scale)
    }

    public var offsets: [DisplayKey: CGVector] {
        Dictionary(uniqueKeysWithValues: state.offsets.keys.map { ($0, offset(for: $0)) })
    }

    /// Considers a click. Returns nil when it does not qualify (no display under it, gaze moving, no frames).
    public mutating func learn(
        click: ClickEvent, history: FeatureHistory, layout: DisplayLayout,
        classifier: PreparedClassifier?, gazeModel: (DisplayKey) -> GazeModelParams?, date: Date
    ) -> LearnedClick? {
        guard let display = layout.display(containing: click.location) else { return nil }
        let window = history.frames(from: click.t - 0.30, to: click.t - 0.05).filter { !$0.isBlink }
        guard window.count >= 3 else { return nil }
        // A steady gaze: head angles spread no more than ~1.5° (1.5 × typical noise).
        let spread = max(Stats.standardDeviation(window.map(\.yaw)), Stats.standardDeviation(window.map(\.pitch)))
        guard spread <= 0.03 else { return nil }
        let f = ModelTrainer.medianFeatures(window)
        state.qualifiedClicks += 1

        var predicted: ZoneID?
        var confidence = 0.0
        var teachesClassifier = classifierGate == .any
        if let classifier {
            let clicked = ZoneID.display(display.key)
            let evidence = classifier.evaluate(f, useEyes: ClassifierFeatures.usesEyes(f))
            predicted = evidence.offScreen ? nil : evidence.best  // Keyboard or far: no screen predicted.
            if let best = predicted { confidence = classifier.sideProbability(of: best, evidence: evidence) * f.faceConfidence.clamped(0, 1) }
            switch classifierGate {
            case .agreeing:
                if let zone = classifier.model.zone(clicked), let d = evidence.distances[clicked] {
                    let inside = d <= (evidence.featureSet == .full ? zone.thresholdFull : zone.thresholdHead)
                    teachesClassifier = predicted == clicked && confidence >= 0.6 && inside
                }
            case .notContradicted:
                let screens = evidence.logLikelihoods.filter { classifier.kind(of: $0.key) != .reject }
                let mostLikelyScreen = screens.max { $0.value < $1.value }?.key
                let clearlyKeyboard = evidence.bestKind == .reject && (evidence.best.flatMap { evidence.posteriors[$0] } ?? 0) >= 0.9
                teachesClassifier = mostLikelyScreen == clicked && !clearlyKeyboard
            case .any, .none:
                break
            }
        }

        var residual: CGVector?
        var used = false
        let unit = display.frame.unitPoint(of: click.location)
        if let model = gazeModel(display.key) {
            let prediction = model.predict(f)
            let current = offset(for: display.key)
            let du = Double(unit.x) - (Double(prediction.unit.x) + current.dx)
            let dv = Double(unit.y) - (Double(prediction.unit.y) + current.dy)
            residual = CGVector(dx: du, dy: dv)
            // Effective error: the model's calibrated residual spread (not the leverage-inflated one, which balloons for
            // poses far outside calibration), never below 4% of the display.
            let sigma = max(((model.u.residualSigma * model.u.residualSigma + model.v.residualSigma * model.v.residualSigma) / 2).squareRoot(), 0.04)
            let r = (du * du + dv * dv).squareRoot()
            if r <= 3 * sigma, (0...1).contains(Double(unit.x)), prediction.sigmaU < 3 * max(model.u.residualSigma, 0.02) {
                used = true
                let weight = r > 1.5 * sigma ? 1.5 * sigma / r : 1  // Huber
                var o = state.offsets[display.key] ?? ClickLearningState.Offset()
                if let last = o.lastUpdate {
                    // Decay with tracking time; long gaps (sleep, quit) count as at most one hour.
                    let elapsed = min(max(click.t - last, 0), 3600)
                    let decay = pow(0.5, elapsed / halfLife)
                    o.sumWeight *= decay
                    o.sumWeightedDU *= decay
                    o.sumWeightedDV *= decay
                }
                // Learn the full residual relative to the uncorrected model.
                o.sumWeight += weight
                o.sumWeightedDU += weight * (du + current.dx)
                o.sumWeightedDV += weight * (dv + current.dy)
                o.lastUpdate = click.t
                state.offsets[display.key] = o
            }
        } else {
            used = true
        }
        // Clicks made while looking at another screen (easy with a trackpad) would stretch one display's region
        // over another's, so `classifierGate` decides which clicks teach the classifier.
        let taught = teachesClassifier && classifierGate != .none
        if taught {
            var sample = f
            sample.t = click.t
            state.samples.append(LabeledPose(zone: .display(display.key), kind: .display, targetID: -1, features: sample, weight: sampleWeight))
            if state.samples.count > maxSamples { state.samples.removeFirst(state.samples.count - maxSamples) }
        }
        return LearnedClick(display: display.key, predictedZone: predicted, predictionConfidence: confidence, residual: residual,
                            usedForLearning: used, taughtClassifier: taught)
    }

    /// Forgets everything (after recalibration or "Reset learned data").
    public mutating func reset() { state = ClickLearningState() }
}
