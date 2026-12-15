import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import SightlineCore

/// Processes camera frames on the video queue (its executor is the queue given to `setSampleBufferDelegate`):
/// warm-up discard, software frame gate, black-frame detection, effect skipping and Vision, all synchronous
/// inside an autorelease pool. Only Sendable numbers (`FrameObservation`) leave; sample and pixel buffers
/// never cross an isolation boundary and are released before the callback returns to AVFoundation.
actor FrameProcessor: QueueBackedActor {
    nonisolated let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let shared: CameraSharedState
    private let analyzer = FaceAnalyzer()
    private let warmupFrames: Int
    private var gate: FrameGate
    private var black: BlackFrameDetector
    private var generation = -1
    private var warmupRemaining = 0
    private var reportedClockFallback = false
    private var landmarkCounter = 0

    init(queue: DispatchSerialQueue, shared: CameraSharedState, configuration: CameraController.Configuration) {
        self.queue = queue
        self.shared = shared
        warmupFrames = max(0, configuration.warmupFrames)
        gate = FrameGate(targetFPS: configuration.initialTargetFPS)
        black = BlackFrameDetector(threshold: configuration.blackLumaThreshold, holdTime: configuration.blackHoldTime)
    }

    /// Handles one delivered sample buffer. Never retains it.
    func process(_ sampleBuffer: CMSampleBuffer) {
        autoreleasepool { processFrame(sampleBuffer) }
    }

    private func processFrame(_ sampleBuffer: CMSampleBuffer) {
        let arrival = ProcessInfo.processInfo.systemUptime
        let (control, firstOfRun) = shared.frameDelivered(at: arrival)
        if firstOfRun { control.onFirstFrame?() }
        if control.generation != generation {
            // A new session run: the first frames are dark or not yet exposed, and old timing no longer applies.
            generation = control.generation
            warmupRemaining = warmupFrames
            gate.reset()
            black.reset()
            analyzer.resetTracking()
        }
        if warmupRemaining > 0 {
            warmupRemaining -= 1
            shared.warmupFrameDiscarded()
            return
        }
        let t = captureTime(of: sampleBuffer, clock: control.syncClock, arrival: arrival)
        gate.setTargetFPS(control.targetFPS)
        guard gate.shouldAccept(t), let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let started = ProcessInfo.processInfo.systemUptime
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let luma = Self.normalizedMeanLuma(pixelBuffer)
        let isBlack = luma.map { black.update(luma: $0, at: t) } ?? false
        let effectActive = control.reactionEffectInProgress || control.centerStageActive

        var faces: [FaceObservationData] = []
        var visionFailed = false
        let kind: CameraSharedState.FrameOutcome.Kind
        if effectActive {
            kind = .effect  // Reactions rendering or Center Stage reframing: features would be wrong.
        } else if let luma, black.isDark(luma) {
            kind = .dark    // Nothing to find; save the Vision work.
        } else {
            // The landmark pass is about half of Vision's cost; while tracking it runs on every other frame
            // (the runtime carries the last eye reading across the gap), during calibration on every frame.
            let wantLandmarks = control.landmarksEnabled && landmarkCounter % max(1, control.landmarkInterval) == 0
            landmarkCounter &+= 1
            let result = analyzer.analyze(pixelBuffer, preferredFace: control.faceHint, landmarks: wantLandmarks)
            faces = result.faces
            visionFailed = result.failed
            kind = .analyzed
        }
        let finished = ProcessInfo.processInfo.systemUptime

        var callbackMs = 0.0
        if let onObservation = control.onObservation {
            onObservation(FrameObservation(t: t, imageWidth: width, imageHeight: height, faces: faces, effectActive: effectActive))
            callbackMs = (ProcessInfo.processInfo.systemUptime - finished) * 1000
        }
        shared.frameFinished(CameraSharedState.FrameOutcome(
            kind: kind, t: t, latencySeconds: arrival - t, processingMs: (finished - started) * 1000,
            callbackMs: callbackMs, luma: luma, isBlack: isBlack, visionFailed: visionFailed))
    }

    /// Capture time in uptime seconds: the PTS converted from the session's synchronization clock to the host
    /// clock (mach_absolute_time, the base of systemUptime and NSEvent timestamps). Falls back to the arrival
    /// time if the PTS is missing or implausible.
    private func captureTime(of sampleBuffer: CMSampleBuffer, clock: CMClock?, arrival: Timestamp) -> Timestamp {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return fallbackTime(arrival, reason: "invalid PTS") }
        let host = clock.map { CMSyncConvertTime(pts, from: $0, to: CMClockGetHostTimeClock()) } ?? pts
        let seconds = host.seconds
        // VERIFY: capture latency (arrival - PTS) stays within 0-150 ms on this Mac (research camera-15).
        guard seconds.isFinite, abs(arrival - seconds) < 2 else { return fallbackTime(arrival, reason: "PTS off the host clock") }
        return seconds
    }

    private func fallbackTime(_ arrival: Timestamp, reason: StaticString) -> Timestamp {
        if !reportedClockFallback {
            reportedClockFallback = true
            Log.camera.error("frame timestamps: \(reason, privacy: .public); using arrival time")
        }
        return arrival
    }

    /// Mean luma (0 black ... 1 white) from 64 samples of the luma plane; nil for pixel formats without an
    /// 8-bit luma channel.
    static func normalizedMeanLuma(_ pixelBuffer: CVPixelBuffer) -> Double? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let videoRange: Bool
        let planar: Bool
        let pixelStride: Int
        let lumaOffset: Int
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: (videoRange, planar, pixelStride, lumaOffset) = (true, true, 1, 0)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: (videoRange, planar, pixelStride, lumaOffset) = (false, true, 1, 0)
        case kCVPixelFormatType_422YpCbCr8: (videoRange, planar, pixelStride, lumaOffset) = (true, false, 2, 1)
        case kCVPixelFormatType_422YpCbCr8_yuvs: (videoRange, planar, pixelStride, lumaOffset) = (true, false, 2, 0)
        default: return nil
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let base: UnsafeMutableRawPointer?
        let width, height, bytesPerRow: Int
        if planar {
            base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
            width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        } else {
            base = CVPixelBufferGetBaseAddress(pixelBuffer)
            width = CVPixelBufferGetWidth(pixelBuffer)
            height = CVPixelBufferGetHeight(pixelBuffer)
            bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        }
        guard let base else { return nil }
        let raw = LumaSampler.meanLuma(
            base: UnsafeRawPointer(base), width: width, height: height, bytesPerRow: bytesPerRow,
            pixelStride: pixelStride, lumaOffset: lumaOffset)
        return raw.map { LumaSampler.normalized($0, videoRange: videoRange) }
    }
}

/// AVCaptureVideoDataOutput delegate. AVFoundation calls it on the video queue, which is the frame processor's
/// executor, so each frame enters the processor synchronously and in order.
final class SampleBufferDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Sendable {
    private let processor: FrameProcessor
    private let shared: CameraSharedState

    init(processor: FrameProcessor, shared: CameraSharedState) {
        self.processor = processor
        self.shared = shared
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // The buffer never changes thread: this callback runs on the video queue, `runOnQueue` checks that the
        // queue is the processor's executor and runs `process` synchronously before returning, and `process`
        // keeps no reference. The compiler cannot see that the closure does not outlive the call.
        nonisolated(unsafe) let buffer = sampleBuffer
        processor.runOnQueue { $0.process(buffer) }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        shared.frameDropped()
    }
}
