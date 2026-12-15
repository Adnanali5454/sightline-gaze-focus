import CoreGraphics
import Foundation

/// Timing of the calibration protocol (research methods-14), tunable.
public struct CalibrationTiming: Sendable, Equatable, Codable {
    /// Dot glide between two points on the same display.
    public var glide: Double = 0.25
    /// Wait after the dot arrives before sampling.
    public var settle: Double = 0.45
    /// Longer settle after jumping to another display or far across one.
    public var settleAfterJump: Double = 0.8
    /// Sampling window per target.
    public var sample: Double = 0.7
    /// Extra sampling allowed when too few good frames arrived.
    public var maxExtension: Double = 0.6
    /// Good frames needed per target.
    public var minimumGoodFrames = 7
    /// Instruction/countdown before a blind (other computer) or desk target.
    public var blindLead: Double = 2.2
    public var blindSample: Double = 1.0
    /// Frames with head speed above this (radians/s) are rejected (head still moving).
    public var maxHeadSpeed: Double = 20 * .pi / 180

    public init() {}
}

/// What the calibration overlay should show right now.
public struct CalibrationFrame: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case notStarted
        /// Dot moving toward the target (progress 0…1).
        case gliding(progress: Double)
        case settling
        case sampling(progress: Double)
        /// Instruction for a blind or desk target, with seconds left before sampling.
        case instruction(secondsLeft: Double)
        case finished
    }

    public var phase: Phase
    public var target: CalibrationTarget?
    /// Where to draw the dot (desktop space), when the target is on a display.
    public var dotPoint: CGPoint?
    /// 0…1 over the whole session.
    public var overallProgress: Double
}

/// Pure calibration state machine. Feed it the clock and raw (unsmoothed) features for every camera frame;
/// it decides when to move the dot, which frames to keep, and re-queues targets that got too few good frames.
public struct CalibrationSession: Sendable {
    public let timing: CalibrationTiming
    public private(set) var queue: [CalibrationTarget]
    public private(set) var accepted: [Int: [FaceFeatures]] = [:]
    public private(set) var skipped: [Int] = []
    private let totalTargets: Int
    private var index = 0
    private var stageStart: Timestamp = 0
    private var stage: Stage = .notStarted
    private var collected: [FaceFeatures] = []
    /// Recent frames (about 0.3 s) for the head-speed check.
    private var recentFrames: [FaceFeatures] = []
    private var previousDot: CGPoint?
    private var previousDisplay: ZoneID?
    private var requeued = Set<Int>()

    private enum Stage: Equatable {
        case notStarted, gliding, settling(Double), sampling(extended: Bool), instruction, finished
    }

    public init(targets: [CalibrationTarget], timing: CalibrationTiming = CalibrationTiming()) {
        self.timing = timing
        self.queue = targets
        self.totalTargets = targets.count
    }

    public var isFinished: Bool { stage == .finished }

    public var currentTarget: CalibrationTarget? { index < queue.count ? queue[index] : nil }

    public mutating func start(at t: Timestamp) {
        index = 0
        beginTarget(at: t)
    }

    /// Advances to time `t`, consuming `frame` if one arrived. Returns what to draw.
    public mutating func advance(to t: Timestamp, frame: FaceFeatures?) -> CalibrationFrame {
        guard stage != .notStarted, stage != .finished, let target = currentTarget else {
            return CalibrationFrame(phase: stage == .finished ? .finished : .notStarted, target: nil, dotPoint: nil, overallProgress: progress)
        }
        let elapsed = t - stageStart
        switch stage {
        case .gliding:
            if elapsed >= timing.glide {
                enter(.settling(settleDuration(for: target)), at: t)
            }
        case .settling(let duration):
            if elapsed >= duration { enter(.sampling(extended: false), at: t) }
        case .instruction:
            if elapsed >= timing.blindLead { enter(.sampling(extended: false), at: t) }
        case .sampling(let extended):
            if let frame { consider(frame) }
            let window = target.desktopPoint == nil ? timing.blindSample : timing.sample
            let limit = extended ? window + timing.maxExtension : window
            let enough = collected.count >= timing.minimumGoodFrames
            if elapsed >= limit || (extended && enough) {
                if enough {
                    finishTarget(target)
                    advanceTarget(at: t)
                } else if !extended {
                    stage = .sampling(extended: true)  // Keep the same start: the limit grows.
                } else {
                    if !requeued.contains(target.id) {
                        requeued.insert(target.id)
                        queue.append(target)
                    } else {
                        skipped.append(target.id)
                    }
                    advanceTarget(at: t)
                }
            }
        case .notStarted, .finished:
            break
        }
        if let frame {
            recentFrames.append(frame)
            recentFrames.removeAll { frame.t - $0.t > 0.35 }
        }
        return render(at: t)
    }

    /// Fraction of targets done.
    public var progress: Double {
        guard totalTargets > 0 else { return 1 }
        let done = accepted.count + skipped.count
        return min(1, Double(done) / Double(totalTargets))
    }

    /// Every accepted frame, labelled for the classifier.
    public func labeledPoses() -> [LabeledPose] {
        var byID: [Int: CalibrationTarget] = [:]
        for t in queue { byID[t.id] = t }
        return accepted.keys.sorted().flatMap { id -> [LabeledPose] in
            guard let target = byID[id] else { return [] }
            return accepted[id]!.map {
                LabeledPose(zone: target.zone, kind: target.zoneKind, targetID: id, edgePartner: target.edgePartner, features: $0)
            }
        }
    }

    // MARK: - Internals

    private mutating func beginTarget(at t: Timestamp) {
        collected = []
        guard let target = currentTarget else {
            stage = .finished
            return
        }
        if target.desktopPoint == nil {
            enter(.instruction, at: t)
        } else if previousDot == nil || previousDisplay != target.zone {
            enter(.settling(timing.settleAfterJump), at: t)  // Dot appears on a new display.
        } else {
            enter(.gliding, at: t)
        }
    }

    private mutating func advanceTarget(at t: Timestamp) {
        if let target = currentTarget, let p = target.desktopPoint {
            previousDot = p
            previousDisplay = target.zone
        } else {
            previousDot = nil
            previousDisplay = nil
        }
        index += 1
        beginTarget(at: t)
    }

    private mutating func enter(_ s: Stage, at t: Timestamp) {
        stage = s
        stageStart = t
    }

    private func settleDuration(for target: CalibrationTarget) -> Double {
        guard let from = previousDot, let to = target.desktopPoint else { return timing.settleAfterJump }
        // A long jump across a display needs the longer settle too.
        return from.distance(to: to) > 900 ? timing.settleAfterJump : timing.settle
    }

    private mutating func consider(_ f: FaceFeatures) {
        guard !f.isBlink, f.faceConfidence >= 0.5 else { return }
        // Head speed over a ~0.2 s baseline, so frame-to-frame jitter does not read as movement.
        if let base = recentFrames.first(where: { f.t - $0.t >= 0.18 }) {
            let dt = f.t - base.t
            let speed = ((f.yaw - base.yaw) * (f.yaw - base.yaw) + (f.pitch - base.pitch) * (f.pitch - base.pitch)).squareRoot() / dt
            if speed > timing.maxHeadSpeed { return }
        }
        collected.append(f)
    }

    private mutating func finishTarget(_ target: CalibrationTarget) {
        // Drop outliers per channel with the modified z-score (> 3.5 robust sigmas).
        var keep = Array(collected.indices)
        for channel in [\FaceFeatures.yaw, \FaceFeatures.pitch, \FaceFeatures.eyeH, \FaceFeatures.eyeV] {
            let values = keep.map { collected[$0][keyPath: channel] }
            let inliers = Set(Stats.inlierIndices(values, k: 3.5).map { keep[$0] })
            keep = keep.filter { inliers.contains($0) }
        }
        let frames = keep.map { collected[$0] }
        if frames.count >= max(3, timing.minimumGoodFrames / 2) {
            accepted[target.id] = frames
        } else {
            skipped.append(target.id)
        }
    }

    private func render(at t: Timestamp) -> CalibrationFrame {
        guard let target = currentTarget else {
            return CalibrationFrame(phase: .finished, target: nil, dotPoint: nil, overallProgress: progress)
        }
        let elapsed = t - stageStart
        switch stage {
        case .gliding:
            let p = min(1, elapsed / timing.glide)
            let eased = p * p * (3 - 2 * p)
            var dot = target.desktopPoint
            if let from = previousDot, let to = target.desktopPoint {
                dot = CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased)
            }
            return CalibrationFrame(phase: .gliding(progress: p), target: target, dotPoint: dot, overallProgress: progress)
        case .settling:
            return CalibrationFrame(phase: .settling, target: target, dotPoint: target.desktopPoint, overallProgress: progress)
        case .instruction:
            return CalibrationFrame(phase: .instruction(secondsLeft: max(0, timing.blindLead - elapsed)), target: target, dotPoint: nil, overallProgress: progress)
        case .sampling(let extended):
            let window = (target.desktopPoint == nil ? timing.blindSample : timing.sample) + (extended ? timing.maxExtension : 0)
            return CalibrationFrame(phase: .sampling(progress: min(1, elapsed / window)), target: target, dotPoint: target.desktopPoint, overallProgress: progress)
        case .notStarted:
            return CalibrationFrame(phase: .notStarted, target: target, dotPoint: nil, overallProgress: progress)
        case .finished:
            return CalibrationFrame(phase: .finished, target: nil, dotPoint: nil, overallProgress: 1)
        }
    }
}
