import CoreGraphics
import Foundation

/// Everything the per-frame pipeline produced, for the decision engine and for Diagnostics.
public struct PipelineOutput: Sendable {
    public var sample: GazeSample
    /// Raw features of the tracked face (nil when no face).
    public var raw: FaceFeatures?
    /// Smoothed features used for classification.
    public var smoothed: FaceFeatures?
    public var evidence: ZoneEvidence?
    /// Gaze prediction on the facing display (unit coordinates, before the click offset).
    public var prediction: GazePrediction?
    /// Number of faces Vision reported this frame.
    public var faceCount: Int
}

/// The pure per-frame chain: face tracking → features → blink → smoothing → zone classification → hysteresis →
/// gaze point. Runs on the camera's video queue at up to 15 fps; everything here is allocation-light and never
/// touches the system.
public struct GazePipeline: Sendable {
    public private(set) var settings: SightlineSettings
    public private(set) var layout: DisplayLayout
    public private(set) var classifier: PreparedClassifier?
    private var gazeModels: [DisplayKey: GazeModelParams] = [:]
    private var offsets: [DisplayKey: CGVector] = [:]

    private var tracker = FaceTrackSelector()
    private var blink = BlinkDetector()
    private var smoother = FeatureSmoother()
    private var selector = ZoneSelector()
    private var lastConfidence = 0.0
    private var lastPoint: (CGPoint, Double)?
    /// Last frame whose eyes were measured, and whether it was a blink (for frames analysed without landmarks).
    private var lastEyes: FaceFeatures?
    /// Eye readings older than this are not carried over. At the idle 5 fps with landmarks on alternate frames the
    /// last reading is 0.2 s old, so the limit must be above that or every other frame loses its eyes.
    public static let eyeCarryLimit: Double = 0.45
    /// Whether eye features are in use (with hysteresis on eye quality, so the feature set does not flicker).
    private var eyesInUse = false
    public var eyeQualityOn = ClassifierFeatures.eyeQualityOn
    public var eyeQualityOff = ClassifierFeatures.eyeQualityOff

    public init(settings: SightlineSettings, layout: DisplayLayout, profile: CalibrationProfile?) {
        self.settings = settings
        self.layout = layout
        apply(profile)
    }

    public mutating func update(settings: SightlineSettings) { self.settings = settings }

    public mutating func update(layout: DisplayLayout) {
        self.layout = layout
    }

    public mutating func update(profile: CalibrationProfile?) {
        apply(profile)
        selector.reset()
    }

    /// Replaces the classifier (e.g. after a refit that includes learned click samples).
    public mutating func update(classifier model: ScreenClassifierModel) {
        classifier = PreparedClassifier(model)
        tracker.calibratedFaceWidth = model.calibratedFaceWidth
    }

    public mutating func update(offsets: [DisplayKey: CGVector]) { self.offsets = offsets }

    /// A calibration measures the user wherever they sit now, so the previous profile's face-size gate must not
    /// decide which faces count while one runs.
    public mutating func setFaceSizeGate(_ enabled: Bool) {
        tracker.calibratedFaceWidth = enabled ? classifier?.calibratedFaceWidth : nil
    }

    /// Box of the face being tracked (normalized, top-left origin), nil when none.
    public var trackedFaceBox: CGRect? { tracker.trackedBox }

    /// The gaze model for a display, if calibrated.
    public func gazeModel(for key: DisplayKey) -> GazeModelParams? { gazeModels[key] }

    public mutating func update(gazeModels models: [GazeModelParams]) {
        gazeModels = Dictionary(uniqueKeysWithValues: models.map { ($0.display, $0) })
    }

    private mutating func apply(_ profile: CalibrationProfile?) {
        if let profile {
            classifier = PreparedClassifier(profile.classifier)
            gazeModels = Dictionary(uniqueKeysWithValues: profile.gazeModels.map { ($0.display, $0) })
            tracker.calibratedFaceWidth = profile.classifier.calibratedFaceWidth
        } else {
            classifier = nil
            gazeModels = [:]
            tracker.calibratedFaceWidth = nil
        }
    }

    public mutating func process(_ frame: FrameObservation) -> PipelineOutput {
        let t = frame.t
        guard !frame.effectActive, let face = tracker.select(frame.faces, at: t),
              var raw = FeatureExtractor.features(for: face, t: t, imageWidth: frame.imageWidth, imageHeight: frame.imageHeight)
        else {
            return PipelineOutput(sample: .noFace(at: t), raw: nil, smoothed: nil, evidence: nil, prediction: nil, faceCount: frame.faces.count)
        }
        if face.landmarks == nil, let eyes = lastEyes, t - eyes.t <= Self.eyeCarryLimit {
            // Landmarks run on alternate frames while tracking: reuse the last eye reading for this frame.
            raw.eyeH = eyes.eyeH
            raw.eyeV = eyes.eyeV
            raw.eyeOpenness = eyes.eyeOpenness
            raw.eyeQuality = eyes.eyeQuality
            raw.landmarkConfidence = eyes.landmarkConfidence
            if raw.ipd == 0 { raw.ipd = eyes.ipd }
            raw.isBlink = eyes.isBlink
        } else {
            raw.isBlink = blink.update(openness: raw.eyeOpenness, eyesMeasured: raw.eyeQuality > 0)
            if face.landmarks != nil { lastEyes = raw }
        }
        return classify(raw, faceCount: frame.faces.count)
    }

    /// Replays recorded raw features (after eye carry-over and blink detection, as `RecordingEvent.frame` stores
    /// them) through smoothing, classification and hysteresis. nil means no face at `t`.
    public mutating func process(recorded raw: FaceFeatures?, t: Timestamp) -> PipelineOutput {
        guard let raw else {
            return PipelineOutput(sample: .noFace(at: t), raw: nil, smoothed: nil, evidence: nil, prediction: nil, faceCount: 0)
        }
        return classify(raw, faceCount: 1)
    }

    private mutating func classify(_ raw: FaceFeatures, faceCount: Int) -> PipelineOutput {
        let t = raw.t
        let smoothed = smoother.smooth(raw)

        guard let classifier else {
            // Not calibrated: a face is there, but nothing can be classified yet.
            return PipelineOutput(sample: GazeSample(t: t, faceFound: true, landmarksReliable: false),
                                  raw: raw, smoothed: smoothed, evidence: nil, prediction: nil, faceCount: faceCount)
        }
        if raw.isBlink {
            // Hold the previous estimate through a blink instead of classifying closed-eye frames.
            var held = GazeSample(t: t, faceFound: true, facing: selector.facing, zoneConfidence: lastConfidence,
                                  offScreen: false, landmarksReliable: false)
            if let (p, s) = lastPoint { held.point = p; held.pointSigma = s }
            return PipelineOutput(sample: held, raw: raw, smoothed: smoothed, evidence: nil, prediction: nil, faceCount: faceCount)
        }

        let q = smoothed.eyeQuality
        eyesInUse = smoothed.landmarkConfidence >= 0.3
            && q >= (eyesInUse ? eyeQualityOff : eyeQualityOn)
        let useEyes = eyesInUse
        let evidence = classifier.evaluate(smoothed, useEyes: useEyes)
        var facing = selector.update(evidence: evidence, classifier: classifier,
                                     headTurnNeeded: settings.headTurnNeeded, hysteresis: settings.switchBackMargin)
        let kind = facing.flatMap { classifier.kind(of: $0) }
        var offScreen = evidence.far || kind == .reject
        if offScreen { facing = nil }
        // A calibrated display that is not attached right now cannot be focused.
        if let key = facing?.displayKey, layout.display(key) == nil {
            facing = nil
            offScreen = false
        }
        let quality = smoothed.faceConfidence.clamped(0, 1)
        let confidence = facing.map { classifier.sideProbability(of: $0, evidence: evidence) * quality } ?? 0
        lastConfidence = confidence

        var sample = GazeSample(t: t, faceFound: true, facing: facing, zoneConfidence: confidence,
                                offScreen: offScreen, landmarksReliable: useEyes)
        var prediction: GazePrediction?
        if let key = facing?.displayKey, let display = layout.display(key), let model = gazeModels[key] {
            let p = model.predict(smoothed)
            prediction = p
            let offset = offsets[key] ?? .zero
            let unit = CGPoint(x: Double(p.unit.x) + offset.dx, y: Double(p.unit.y) + offset.dy)
            let point = display.frame.point(atUnit: unit)
            let sx = p.sigmaU * Double(display.frame.width), sy = p.sigmaV * Double(display.frame.height)
            let sigma = ((sx * sx + sy * sy) / 2).squareRoot()
            sample.point = point
            sample.pointSigma = sigma
            lastPoint = (point, sigma)
        } else {
            lastPoint = nil
        }
        return PipelineOutput(sample: sample, raw: raw, smoothed: smoothed, evidence: evidence, prediction: prediction, faceCount: faceCount)
    }
}
