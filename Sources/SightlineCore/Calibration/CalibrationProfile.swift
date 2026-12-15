import CoreGraphics
import Foundation

/// Calibration quality in the user's terms (research methods-14). Scores are 0–100:
/// ≥ 90 excellent, 75–90 good, 60–75 fair, < 60 recalibrate.
public struct CalibrationQuality: Codable, Sendable, Equatable {
    /// How reliably each zone is recognized: 100 × (0.7·interior + 0.3·edge leave-one-target-out accuracy)
    /// × (1 − false off-screen rate).
    public var zoneScores: [ZoneID: Double]
    /// How precisely the gaze point is known on each display: 100 × (1 − 0.399·σ / 0.5), averaged over axes.
    public var gazeScores: [DisplayKey: Double]
    /// Narrowest pane (points) that can be focused reliably on each display: 3.44 σ.
    public var reliablePaneWidth: [DisplayKey: Double]

    public init(zoneScores: [ZoneID: Double] = [:], gazeScores: [DisplayKey: Double] = [:], reliablePaneWidth: [DisplayKey: Double] = [:]) {
        self.zoneScores = zoneScores
        self.gazeScores = gazeScores
        self.reliablePaneWidth = reliablePaneWidth
    }

    public static func label(for score: Double) -> String {
        switch score {
        case 90...: return "Excellent"
        case 75..<90: return "Good"
        case 60..<75: return "Fair"
        default: return "Recalibrate"
        }
    }

    /// Lowest display/other-computer zone score (the weakest link decides whether switching feels right).
    public var overall: Double {
        let values = zoneScores.filter { !$0.key.isForeign || $0.key != CalibrationPlan.deskZone }.map(\.value)
        return values.min() ?? 0
    }
}

/// Camera identity stored with a calibration (a different camera means a different calibration).
public struct CameraIdentity: Codable, Sendable, Equatable {
    public var uniqueID: String
    public var modelID: String
    public var name: String
    public var captureWidth: Int
    public var captureHeight: Int

    public init(uniqueID: String, modelID: String, name: String, captureWidth: Int, captureHeight: Int) {
        self.uniqueID = uniqueID
        self.modelID = modelID
        self.name = name
        self.captureWidth = captureWidth
        self.captureHeight = captureHeight
    }
}

/// A calibrated display, with enough hardware identity to recognize it if its UUID changes (e.g. a different
/// port; research displays-5/-7).
public struct CalibratedDisplay: Codable, Sendable, Equatable {
    public var key: DisplayKey
    public var name: String
    public var isBuiltin: Bool
    public var vendorID: UInt32
    public var modelID: UInt32
    /// Size in points at calibration time (the gaze model works in unit coordinates, so modes may change).
    public var size: CGSize

    public init(_ d: DisplayDescriptor) {
        key = d.key
        name = d.name
        isBuiltin = d.isBuiltin
        vendorID = d.vendorID
        modelID = d.modelID
        size = d.frame.size
    }
}

/// Everything learned in one calibration. Numbers only; never images.
public struct CalibrationProfile: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var version = CalibrationProfile.currentVersion
    public var createdAt: Date
    public var camera: CameraIdentity
    public var displays: [CalibratedDisplay]
    public var foreignZones: [ForeignZoneSpec]
    public var targets: [CalibrationTarget]
    /// Accepted raw frames, kept so models can be refit (numbers only).
    public var poses: [LabeledPose]
    public var classifier: ScreenClassifierModel
    public var gazeModels: [GazeModelParams]
    public var quality: CalibrationQuality

    public init(createdAt: Date, camera: CameraIdentity, displays: [CalibratedDisplay], foreignZones: [ForeignZoneSpec],
                targets: [CalibrationTarget], poses: [LabeledPose], classifier: ScreenClassifierModel,
                gazeModels: [GazeModelParams], quality: CalibrationQuality) {
        self.createdAt = createdAt
        self.camera = camera
        self.displays = displays
        self.foreignZones = foreignZones
        self.targets = targets
        self.poses = poses
        self.classifier = classifier
        self.gazeModels = gazeModels
        self.quality = quality
    }

    public func gazeModel(for key: DisplayKey) -> GazeModelParams? { gazeModels.first { $0.display == key } }

    /// Whether every display attached now is covered by this calibration.
    public func covers(_ layout: DisplayLayout) -> Bool {
        let calibrated = Set(displays.map(\.key))
        return !layout.displays.isEmpty && layout.keys.allSatisfy { calibrated.contains($0) }
    }

    /// Re-keys calibrated displays whose UUID changed but whose hardware identity matches exactly one attached,
    /// uncalibrated display (for example after moving a cable to another port).
    public func remapped(to layout: DisplayLayout) -> CalibrationProfile {
        var mapping: [DisplayKey: DisplayKey] = [:]
        let attached = Set(layout.keys)
        let calibratedKeys = Set(displays.map(\.key))
        for d in displays where !attached.contains(d.key) {
            let candidates = layout.displays.filter {
                !calibratedKeys.contains($0.key) && $0.isBuiltin == d.isBuiltin && $0.vendorID == d.vendorID && $0.modelID == d.modelID
            }
            if candidates.count == 1, !mapping.values.contains(candidates[0].key) { mapping[d.key] = candidates[0].key }
        }
        guard !mapping.isEmpty else { return self }
        func map(_ z: ZoneID) -> ZoneID {
            if case .display(let k) = z, let n = mapping[k] { return .display(n) }
            return z
        }
        var p = self
        p.displays = displays.map { d in var d = d; if let n = mapping[d.key] { d.key = n }; return d }
        p.targets = targets.map { t in var t = t; t.zone = map(t.zone); t.edgePartner = t.edgePartner.map(map); return t }
        p.poses = poses.map { s in var s = s; s.zone = map(s.zone); s.edgePartner = s.edgePartner.map(map); return s }
        p.foreignZones = foreignZones.map { f in var f = f; if let k = f.neighbor, let n = mapping[k] { f.neighbor = n }; return f }
        p.classifier.zones = classifier.zones.map { z in var z = z; z.zone = map(z.zone); return z }
        p.classifier.boundaries = classifier.boundaries.map { b in
            var b = b
            b.a = map(b.a)
            b.b = map(b.b)
            if b.b < b.a {  // Keep canonical order; the axis flips, so mirror the stored bezels.
                swap(&b.a, &b.b)
                b.edgeFull = b.edgeFull.map { -$0 }
                b.edgeHead = b.edgeHead.map { -$0 }
            }
            return b
        }
        p.gazeModels = gazeModels.map { g in var g = g; if let n = mapping[g.display] { g.display = n }; return g }
        p.quality.zoneScores = Dictionary(uniqueKeysWithValues: quality.zoneScores.map { (map($0.key), $0.value) })
        p.quality.gazeScores = Dictionary(uniqueKeysWithValues: quality.gazeScores.map { (mapping[$0.key] ?? $0.key, $0.value) })
        p.quality.reliablePaneWidth = Dictionary(uniqueKeysWithValues: quality.reliablePaneWidth.map { (mapping[$0.key] ?? $0.key, $0.value) })
        return p
    }
}

/// Fits the classifier and gaze models from calibration frames and scores the result.
public enum ModelTrainer {
    public struct Output: Sendable {
        public var classifier: ScreenClassifierModel
        public var gazeModels: [GazeModelParams]
        public var quality: CalibrationQuality
    }

    /// Trains everything. `extraRows` adds learned samples (e.g. from clicks) to the gaze models.
    public static func train(poses: [LabeledPose], targets: [CalibrationTarget], layout: DisplayLayout,
                             extraRows: [DisplayKey: [GazeRow]] = [:]) -> Output? {
        guard let classifier = ScreenClassifierTrainer.fit(poses) else { return nil }
        let faceWidth = classifier.calibratedFaceWidth
        var byTarget: [Int: CalibrationTarget] = [:]
        for t in targets { byTarget[t.id] = t }

        // Gaze models: one row per display target (median of its good frames).
        var gazeModels: [GazeModelParams] = []
        var quality = CalibrationQuality()
        for display in layout.displays {
            let rows = gazeRows(for: display.key, poses: poses, targets: byTarget) + (extraRows[display.key] ?? [])
            guard let model = GazeModelParams.fit(display: display.key, rows: rows, calibratedFaceWidth: faceWidth) else { continue }
            gazeModels.append(model)
            let su = model.u.residualSigma, sv = model.v.residualSigma
            let score = 100 * (1 - 0.399 * ((su + sv) / 2) / 0.5)
            quality.gazeScores[display.key] = min(100, max(0, score))
            quality.reliablePaneWidth[display.key] = 3.44 * su * Double(display.frame.width)
        }
        quality.zoneScores = zoneScores(poses: poses, targets: byTarget)
        return Output(classifier: classifier, gazeModels: gazeModels, quality: quality)
    }

    /// Median features per target on a display.
    public static func gazeRows(for key: DisplayKey, poses: [LabeledPose], targets: [Int: CalibrationTarget]) -> [GazeRow] {
        var grouped: [Int: [FaceFeatures]] = [:]
        for p in poses where p.zone == .display(key) { grouped[p.targetID, default: []].append(p.features) }
        return grouped.keys.sorted().compactMap { id in
            guard let target = targets[id], let frames = grouped[id], frames.count >= 3 else { return nil }
            return GazeRow(features: medianFeatures(frames), target: target.unit)
        }
    }

    public static func medianFeatures(_ frames: [FaceFeatures]) -> FaceFeatures {
        var m = frames[frames.count / 2]
        m.yaw = Stats.median(frames.map(\.yaw))
        m.pitch = Stats.median(frames.map(\.pitch))
        m.roll = Stats.median(frames.map(\.roll))
        m.faceX = Stats.median(frames.map(\.faceX))
        m.faceY = Stats.median(frames.map(\.faceY))
        m.faceWidth = Stats.median(frames.map(\.faceWidth))
        m.ipd = Stats.median(frames.map(\.ipd))
        m.eyeH = Stats.median(frames.map(\.eyeH))
        m.eyeV = Stats.median(frames.map(\.eyeV))
        m.eyeOpenness = Stats.median(frames.map(\.eyeOpenness))
        m.eyeQuality = Stats.median(frames.map(\.eyeQuality))
        m.isBlink = false
        return m
    }

    /// Leave-one-target-out recognition scores per zone.
    static func zoneScores(poses: [LabeledPose], targets: [Int: CalibrationTarget]) -> [ZoneID: Double] {
        let targetIDs = Array(Set(poses.map(\.targetID))).sorted()
        var correct: [ZoneID: (interior: Int, interiorN: Int, edge: Int, edgeN: Int, offscreen: Int, total: Int)] = [:]
        for id in targetIDs {
            let heldOut = poses.filter { $0.targetID == id }
            guard let first = heldOut.first else { continue }
            let rest = poses.filter { $0.targetID != id }
            guard let model = ScreenClassifierTrainer.fit(rest) else { continue }
            let classifier = PreparedClassifier(model)
            var c = correct[first.zone] ?? (0, 0, 0, 0, 0, 0)
            let isEdge = targets[id]?.kind == .edge
            for pose in heldOut {
                let e = classifier.evaluate(pose.features, useEyes: ClassifierFeatures.usesEyes(pose.features))
                let right: Bool
                switch first.kind {
                case .reject: right = e.offScreen
                case .display, .otherComputer: right = !e.offScreen && e.best == first.zone
                }
                if isEdge { c.edgeN += 1; if right { c.edge += 1 } } else { c.interiorN += 1; if right { c.interior += 1 } }
                if first.kind != .reject && e.offScreen { c.offscreen += 1 }
                c.total += 1
            }
            correct[first.zone] = c
        }
        var scores: [ZoneID: Double] = [:]
        for (zone, c) in correct {
            let interior = c.interiorN > 0 ? Double(c.interior) / Double(c.interiorN) : 1
            let edge = c.edgeN > 0 ? Double(c.edge) / Double(c.edgeN) : interior
            let falseOff = c.total > 0 ? Double(c.offscreen) / Double(c.total) : 0
            scores[zone] = 100 * (0.7 * interior + 0.3 * edge) * (1 - falseOff)
        }
        return scores
    }
}
