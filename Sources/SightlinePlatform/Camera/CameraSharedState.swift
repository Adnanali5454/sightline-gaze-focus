import CoreGraphics
import CoreMedia
import Foundation
import SightlineCore
import os

/// State shared by the facade (any thread), the session actor (session queue) and the frame processor (video
/// queue). Everything is guarded by two unfair locks that are only ever held for a few field copies (never
/// across a callback, AVFoundation call or Vision request), so no thread can block another for long.
final class CameraSharedState: Sendable {
    /// What the frame processor needs on every frame.
    struct FrameControl: Sendable {
        var targetFPS: Double
        /// Increments at every session start; the processor resets its warm-up, gate and detectors on change.
        var generation = 0
        /// AVCaptureSession.synchronizationClock of the running session (nil until started).
        var syncClock: CMClock?
        var reactionEffectInProgress = false
        var centerStageActive = false
        /// Top-left normalized box of the face the runtime is tracking; gets the landmark pass.
        var faceHint: CGRect?
        /// Run the landmark pass (eyes, pupils); off = boxes and head pose only.
        var landmarksEnabled = true
        /// Run the landmark pass on every Nth analysed frame (1 = every frame). Head pose comes every frame.
        var landmarkInterval = 1
        var onObservation: (@Sendable (FrameObservation) -> Void)?
        /// Called once per run, from the video queue, when its first frame arrives.
        var onFirstFrame: (@Sendable () -> Void)?
    }

    /// What happened to one frame after the gate accepted it.
    struct FrameOutcome: Sendable {
        enum Kind: Sendable { case analyzed, effect, dark }
        var kind: Kind
        var t: Timestamp
        var latencySeconds: Double
        var processingMs: Double
        var callbackMs: Double
        var luma: Double?
        var isBlack: Bool
        var visionFailed: Bool
    }

    private struct FrameBook: Sendable {
        var control: FrameControl
        var framesThisRun = 0
        var lastFrameAt: Timestamp?
        var isBlack = false
        var stats = CaptureStats()
        var deliveredMeter = RateMeter()
        var processedMeter = RateMeter()
    }

    private struct Published: Sendable {
        var status = CameraStatus()
        var devices: [CameraDeviceInfo] = []
        var format: CaptureFormatInfo?
        var onStatusChange: (@Sendable (CameraStatus) -> Void)?
        var onDevicesChange: (@Sendable ([CameraDeviceInfo]) -> Void)?
    }

    private let frame: OSAllocatedUnfairLock<FrameBook>
    private let published = OSAllocatedUnfairLock(initialState: Published())

    init(targetFPS: Double) {
        frame = OSAllocatedUnfairLock(initialState: FrameBook(control: FrameControl(targetFPS: targetFPS)))
    }

    // MARK: - Frame path (video queue)

    /// Records a delivered frame; returns the controls for it and whether it is the first of its run.
    func frameDelivered(at arrival: Timestamp) -> (control: FrameControl, firstOfRun: Bool) {
        frame.withLock { book in
            book.framesThisRun += 1
            book.lastFrameAt = arrival
            book.stats.deliveredFrames += 1
            book.deliveredMeter.record(arrival)
            return (book.control, book.framesThisRun == 1)
        }
    }

    func warmupFrameDiscarded() {
        frame.withLock { $0.stats.warmupFrames += 1 }
    }

    func frameDropped() {
        frame.withLock { $0.stats.droppedFrames += 1 }
    }

    /// Records the outcome of an accepted frame.
    func frameFinished(_ outcome: FrameOutcome) {
        frame.withLock { book in
            book.isBlack = outcome.isBlack
            book.processedMeter.record(outcome.t)
            var s = book.stats
            s.processedFrames += 1
            switch outcome.kind {
            case .analyzed:
                // The first analysed frame of the process also loads Vision's models; it is left out.
                let analyzed = s.processedFrames - s.effectFrames - s.darkFrames
                if analyzed >= 2 {
                    s.averageProcessingMs = Self.average(s.averageProcessingMs, outcome.processingMs, first: analyzed == 2)
                }
            case .effect:
                s.effectFrames += 1
            case .dark:
                s.darkFrames += 1
            }
            if outcome.visionFailed { s.visionErrors += 1 }
            s.averageCallbackMs = Self.average(s.averageCallbackMs, outcome.callbackMs, first: s.processedFrames == 1)
            s.averageLatencyMs = Self.average(s.averageLatencyMs, outcome.latencySeconds * 1000, first: s.processedFrames == 1)
            if let luma = outcome.luma { s.meanLuma = luma }
            book.stats = s
        }
    }

    // MARK: - Session side

    /// Starts a new run: bumps the generation and clears frame health. Returns the new generation.
    @discardableResult
    func beginRun() -> Int {
        frame.withLock { book in
            book.control.generation += 1
            book.framesThisRun = 0
            book.lastFrameAt = nil
            book.isBlack = false
            return book.control.generation
        }
    }

    func health() -> CameraFrameHealth {
        frame.withLock { CameraFrameHealth(framesThisRun: $0.framesThisRun, lastFrameAt: $0.lastFrameAt, isBlack: $0.isBlack) }
    }

    func setSyncClock(_ clock: CMClock?) {
        frame.withLock { $0.control.syncClock = clock }
    }

    func setReactionEffectInProgress(_ value: Bool) {
        frame.withLock { $0.control.reactionEffectInProgress = value }
    }

    func setCenterStageActive(_ value: Bool) {
        frame.withLock { $0.control.centerStageActive = value }
    }

    var effects: (reaction: Bool, centerStage: Bool) {
        frame.withLock { ($0.control.reactionEffectInProgress, $0.control.centerStageActive) }
    }

    func setFirstFrameHandler(_ handler: (@Sendable () -> Void)?) {
        frame.withLock { $0.control.onFirstFrame = handler }
    }

    // MARK: - Facade

    var targetFPS: Double {
        get { frame.withLock { $0.control.targetFPS } }
        set { frame.withLock { $0.control.targetFPS = newValue } }
    }

    var faceHint: CGRect? {
        get { frame.withLock { $0.control.faceHint } }
        set { frame.withLock { $0.control.faceHint = newValue } }
    }

    var landmarksEnabled: Bool {
        get { frame.withLock { $0.control.landmarksEnabled } }
        set { frame.withLock { $0.control.landmarksEnabled = newValue } }
    }

    var landmarkInterval: Int {
        get { frame.withLock { $0.control.landmarkInterval } }
        set { frame.withLock { $0.control.landmarkInterval = max(1, newValue) } }
    }

    var onObservation: (@Sendable (FrameObservation) -> Void)? {
        get { frame.withLock { $0.control.onObservation } }
        set { frame.withLock { $0.control.onObservation = newValue } }
    }

    var onStatusChange: (@Sendable (CameraStatus) -> Void)? {
        get { published.withLock { $0.onStatusChange } }
        set { published.withLock { $0.onStatusChange = newValue } }
    }

    var onDevicesChange: (@Sendable ([CameraDeviceInfo]) -> Void)? {
        get { published.withLock { $0.onDevicesChange } }
        set { published.withLock { $0.onDevicesChange = newValue } }
    }

    var status: CameraStatus { published.withLock { $0.status } }

    var devices: [CameraDeviceInfo] { published.withLock { $0.devices } }

    /// Stores the status; calls `onStatusChange` (on the caller's queue) when it changed. Returns the previous one.
    @discardableResult
    func publish(status: CameraStatus) -> CameraStatus {
        let (previous, callback) = published.withLock { state -> (CameraStatus, (@Sendable (CameraStatus) -> Void)?) in
            let previous = state.status
            state.status = status
            return (previous, previous == status ? nil : state.onStatusChange)
        }
        callback?(status)
        return previous
    }

    /// Stores the device list; calls `onDevicesChange` when it changed.
    func publish(devices: [CameraDeviceInfo]) {
        let callback = published.withLock { state -> (@Sendable ([CameraDeviceInfo]) -> Void)? in
            guard state.devices != devices else { return nil }
            state.devices = devices
            return state.onDevicesChange
        }
        callback?(devices)
    }

    func setFormat(_ format: CaptureFormatInfo?) {
        published.withLock { $0.format = format }
    }

    /// Current statistics, with rates evaluated at `now`.
    func stats(now: Timestamp) -> CaptureStats {
        let format = published.withLock { $0.format }
        return frame.withLock { book in
            var s = book.stats
            s.deliveredFPS = book.deliveredMeter.rate(at: now)
            s.processedFPS = book.processedMeter.rate(at: now)
            s.targetFPS = book.control.targetFPS
            s.format = format
            return s
        }
    }

    /// Exponential moving average (alpha 0.1), seeded by the first sample.
    private static func average(_ current: Double, _ sample: Double, first: Bool) -> Double {
        guard sample.isFinite else { return current }
        return first ? sample : current + 0.1 * (sample - current)
    }
}
