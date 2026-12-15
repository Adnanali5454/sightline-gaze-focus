import CoreGraphics
import Foundation
import os
import SightlineCore

/// Everything the per-frame loop mutates. A value type guarded by one lock in `FrameProcessor`.
struct ProcessorState: Sendable {
    var settings: SightlineSettings
    var layout: DisplayLayout
    var pipeline: GazePipeline
    var engine: FocusDecisionEngine
    var history = FeatureHistory()
    var learner: ClickLearner
    var drift: DriftDetector
    var calibration: CalibrationSession?
    var paused = false
    var sightlineWindowActive = false
    var accessibilityTrusted = false
    var calibrationUsable = false
    var tracking = false
    var pendingFeedback: ExecutionFeedback?
    var lastFaceAt: Timestamp = 0
    var requestedFPS: Double = 15
    var lastCommand = "—"
    var lastResult = "—"
    var lastDiagnosticsAt: Timestamp = 0
    var lastGazeDotAt: Timestamp = 0
    var lastDecisionLabel = ""
    var lastFacingLogged: ZoneID?
    var lastOffScreenLogged = false
    var usedClicksSinceRefit = 0
    var clicksSinceSave = 0
    /// Recorded events not yet handed to the coordinator (nil when not recording).
    var recording: [RecordingEvent]?
    var recordingUntil: Timestamp = 0
    var recordingFlushedAt: Timestamp = 0
    var lastRecordedRemote: [Bool]?
    var lastRecordedFocus: DisplayKey??
    var lastRecordedKey: Timestamp?
    var lastRecordedMouse: Timestamp?
    var cpu = CPUSampler()
}

/// Tiny process CPU sampler (kept here so the core stays free of Darwin calls).
struct CPUSampler: Sendable {
    private var lastCPU: Double = CPUSampler.processCPUSeconds()
    private var lastWall: Double = ProcessInfo.processInfo.systemUptime
    private(set) var percent: Double = 0

    mutating func sampleIfDue() {
        let wall = ProcessInfo.processInfo.systemUptime
        guard wall - lastWall >= 1 else { return }
        let cpu = Self.processCPUSeconds()
        percent = max(0, (cpu - lastCPU) / (wall - lastWall) * 100)
        lastCPU = cpu
        lastWall = wall
    }

    static func processCPUSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    }
}

/// Messages from the frame loop to the main actor.
enum Publication: Sendable {
    case diagnostics(DiagnosticsSnapshot, facing: ZoneID?, faceRecentlySeen: Bool)
    case gazeDot(point: CGPoint?, sigma: Double?, facing: ZoneID?)
    case calibration(CalibrationFrame, faceVisible: Bool)
    case calibrationFinished([LabeledPose], [CalibrationTarget], skipped: Int)
    case decision(String)
    case facing(String)
    case command(FocusCommand)
    case commandResult(ExecutionResult)
    case driftAlert(DisplayKey)
    case learningChanged(ClickLearningState, DriftDetector)
    case refitRequested([LabeledPose])
    /// Recorded events since the last chunk; `final` ends the recording.
    case recordingChunk([RecordingEvent], final: Bool)
    case frameRate(Double)
}

/// Runs the per-frame loop on the camera's video queue: gaze pipeline, target resolution, decision engine,
/// calibration, click learning. All mutable state sits behind one lock; platform reads happen through
/// thread-safe ports; side effects are handed to `publish` (main actor) or to async focus execution.
final class FrameProcessor: Sendable {
    let state: OSAllocatedUnfairLock<ProcessorState>
    let focus: any FocusPort
    let activity: any ActivityPort
    let system: any SystemStatePort
    let remote: any RemoteInputPort
    let camera: any CameraPort
    let publish: @Sendable (Publication) -> Void

    init(initial: ProcessorState, focus: any FocusPort, activity: any ActivityPort, system: any SystemStatePort,
         remote: any RemoteInputPort, camera: any CameraPort, publish: @escaping @Sendable (Publication) -> Void) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
        self.focus = focus
        self.activity = activity
        self.system = system
        self.remote = remote
        self.camera = camera
        self.publish = publish
    }

    // MARK: - Frames

    func handle(_ observation: FrameObservation) {
        let now = observation.t
        let remoteState = remote.current()
        let activitySnapshot = activity.snapshot(now: now, remote: remoteState)
        let systemState = system.state()
        let secure = system.secureInputActive()
        let focusSnapshot = focus.focusSnapshot()
        var outbox: [Publication] = []
        var commandToRun: (FocusCommand, DisplayLayout)?
        var desiredFPS: Double?
        var faceHint: CGRect?

        // withLockUnchecked: the closure fills local outboxes synchronously while holding the lock.
        state.withLockUnchecked { s in
            // A calibration measures the user wherever they sit now: the old profile's face-size gate is off meanwhile.
            s.pipeline.setFaceSizeGate(s.calibration == nil)
            let output = s.pipeline.process(observation)
            if output.sample.faceFound { s.lastFaceAt = now }
            faceHint = s.pipeline.trackedFaceBox
            if var raw = output.raw {
                s.history.append(output.smoothed ?? raw)
                raw.isBlink = output.raw?.isBlink ?? false
                if s.recording != nil { s.recording?.append(.frame(raw)) }
            } else if s.recording != nil {
                s.recording?.append(.noFace(t: now))
            }
            recordActivity(&s, activitySnapshot, now: now)
            if s.recording != nil {
                let bits = [remoteState.keyboardRemote, remoteState.pointerRemote]
                if bits != s.lastRecordedRemote {
                    s.lastRecordedRemote = bits
                    s.recording?.append(.remote(t: now, keyboard: bits[0], pointer: bits[1]))
                }
                if s.lastRecordedFocus != .some(focusSnapshot.focusedDisplay) {
                    s.lastRecordedFocus = .some(focusSnapshot.focusedDisplay)
                    s.recording?.append(.focus(t: now, display: focusSnapshot.focusedDisplay))
                }
            }

            if var session = s.calibration {
                // The session runs on the wall clock (shared with the 60 Hz ticks); frames keep their capture time.
                let frame = session.advance(to: ProcessInfo.processInfo.systemUptime, frame: output.raw)
                s.calibration = session
                outbox.append(.calibration(frame, faceVisible: output.sample.faceFound))
                if session.isFinished {
                    outbox.append(.calibrationFinished(session.labeledPoses(), session.queue, skipped: session.skipped.count))
                    s.calibration = nil
                }
                s.cpu.sampleIfDue()
                publishDiagnostics(&s, output: output, now: now, remote: remoteState, focusSnapshot: focusSnapshot, into: &outbox, force: false)
                return
            }

            // Target under the gaze point, filtered by the app's focus mode.
            var target: TargetCandidate?
            if s.settings.windowPaneFocusEnabled, let point = output.sample.point, let sigma = output.sample.pointSigma {
                target = resolveTarget(point: point, sigma: sigma, settings: s.settings)
            }

            var system = SystemSnapshot()
            system.paused = s.paused || !s.tracking
            system.screenLocked = systemState.screenLocked
            system.screensaverActive = systemState.screensaverActive
            system.displaysAsleep = systemState.displaysAsleep
            system.systemSleeping = systemState.systemSleeping
            system.sessionActive = systemState.sessionActive
            system.secureInputActive = secure
            system.sightlineWindowActive = s.sightlineWindowActive
            system.accessibilityTrusted = s.accessibilityTrusted
            system.calibrationUsable = s.calibrationUsable

            let feedback = s.pendingFeedback
            s.pendingFeedback = nil
            let decision = s.engine.step(EngineInput(now: now, gaze: output.sample, activity: activitySnapshot, system: system,
                                                     focus: focusSnapshot, target: target, feedback: feedback))
            if decision.reason.label != s.lastDecisionLabel {
                s.lastDecisionLabel = decision.reason.label
                outbox.append(.decision(decision.reason.description))
            }
            // Log every change of the facing zone (numbers only) so misfires can be diagnosed.
            let facingNow = output.sample.facing
            if output.sample.faceFound, facingNow != s.lastFacingLogged || output.sample.offScreen != s.lastOffScreenLogged {
                s.lastFacingLogged = facingNow
                s.lastOffScreenLogged = output.sample.offScreen
                let f = output.smoothed
                let text = "facing \(facingNow.map { name(of: $0, layout: s.layout) } ?? (output.sample.offScreen ? "off-screen" : "none"))"
                    + " conf \(String(format: "%.2f", output.sample.zoneConfidence))"
                    + " best \(output.evidence?.best.map { name(of: $0, layout: s.layout) } ?? "-")"
                    + " yaw \(String(format: "%.1f", (f?.yaw ?? 0) * 180 / .pi)) pitch \(String(format: "%.1f", (f?.pitch ?? 0) * 180 / .pi))"
                    + " eyes \(output.evidence?.featureSet == .full ? "on" : "off")"
                outbox.append(.facing(text))
            }
            if let command = decision.command {
                s.lastCommand = command.description
                commandToRun = (command, s.layout)
                outbox.append(.command(command))
            }

            // Adaptive frame rate: 5 fps when nobody is there or input is on another Mac.
            let idle = now - s.lastFaceAt > 10 || remoteState.isRemote
            let fps: Double = idle ? 5 : 15
            if fps != s.requestedFPS {
                s.requestedFPS = fps
                desiredFPS = fps
            }

            s.cpu.sampleIfDue()
            publishDiagnostics(&s, output: output, now: now, remote: remoteState, focusSnapshot: focusSnapshot, into: &outbox, force: false)
            if s.settings.showGazeDot, now - s.lastGazeDotAt >= 1.0 / 30 {
                s.lastGazeDotAt = now
                outbox.append(.gazeDot(point: output.sample.point, sigma: output.sample.pointSigma, facing: output.sample.facing))
            }
            // Long recordings go to disk in chunks so memory stays small.
            if let events = s.recording, now >= s.recordingUntil || now - s.recordingFlushedAt >= 30 {
                let final = now >= s.recordingUntil
                outbox.append(.recordingChunk(events, final: final))
                s.recording = final ? nil : []
                s.recordingFlushedAt = now
            }
        }

        camera.setFaceHint(faceHint)
        if let fps = desiredFPS { publish(.frameRate(fps)) }
        for item in outbox { publish(item) }
        if let (command, layout) = commandToRun { execute(command, layout: layout) }
    }

    /// Advances calibration between frames so the dot animates smoothly.
    func tickCalibration(now: Timestamp) {
        var outbox: [Publication] = []
        state.withLockUnchecked { s in
            guard var session = s.calibration else { return }
            let frame = session.advance(to: now, frame: nil)
            s.calibration = session
            outbox.append(.calibration(frame, faceVisible: now - s.lastFaceAt < 0.5))
            if session.isFinished {
                outbox.append(.calibrationFinished(session.labeledPoses(), session.queue, skipped: session.skipped.count))
                s.calibration = nil
            }
        }
        for item in outbox { publish(item) }
    }

    // MARK: - Commands

    func execute(_ command: FocusCommand, layout: DisplayLayout) {
        let focus = self.focus
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = await focus.execute(command, layout: layout)
            self?.deliver(result)
        }
    }

    func deliver(_ result: ExecutionResult) {
        state.withLock { s in
            // A superseded command (a newer one started, or displays were reconfiguring) says nothing about the
            // target, so it must not trigger the engine's failure backoff. Nor does one the user's mouse use stopped.
            if result.failureReason != "superseded", result.failureReason != FocusFailureReason.userPointerActive {
                s.pendingFeedback = result.feedback
            }
            s.lastResult = result.succeeded ? "ok via \(result.backend.rawValue) in \(Int(result.latency * 1000)) ms"
                : "failed: \(result.failureReason ?? "unknown")"
        }
        publish(.commandResult(result))
    }

    // MARK: - Clicks

    func handleClick(_ click: ClickEvent) {
        var outbox: [Publication] = []
        state.withLockUnchecked { s in
            if s.recording != nil { s.recording?.append(.click(t: click.t, x: Double(click.location.x), y: Double(click.location.y))) }
            // Clicks in Sightline's own windows (Settings, onboarding) say nothing about the gaze model.
            guard s.tracking, !s.paused, !s.sightlineWindowActive, s.calibration == nil, s.settings.learnFromClicks, click.button == 0 else { return }
            let pipeline = s.pipeline
            guard let result = s.learner.learn(click: click, history: s.history, layout: s.layout, classifier: pipeline.classifier,
                                               gazeModel: { pipeline.gazeModel(for: $0) }, date: Date()) else { return }
            s.pipeline.update(offsets: s.learner.offsets)
            if result.predictionConfidence >= 0.7, let predicted = result.predictedZone {
                let mismatch = predicted != .display(result.display)
                if s.drift.record(display: result.display, mismatch: mismatch, date: Date(), uptime: click.t) != nil {
                    outbox.append(.driftAlert(result.display))
                }
            }
            if result.taughtClassifier { s.usedClicksSinceRefit += 1 }
            s.clicksSinceSave += 1
            if s.clicksSinceSave >= 10 {
                s.clicksSinceSave = 0
                outbox.append(.learningChanged(s.learner.state, s.drift))
            }
            if s.usedClicksSinceRefit >= 25 {
                s.usedClicksSinceRefit = 0
                outbox.append(.refitRequested(s.learner.state.samples))
            }
        }
        for item in outbox { publish(item) }
    }

    // MARK: - Helpers

    private func resolveTarget(point: CGPoint, sigma: Double, settings: SightlineSettings) -> TargetCandidate? {
        let windows = focus.eligibleWindows()
        guard let best = GazeTargetPicker.bestWindow(point: point, sigma: sigma, windows: windows) else { return nil }
        let mode = settings.focusMode(forBundleID: best.window.bundleID)
        switch mode {
        case .ignore:
            return nil
        case .windowOnly:
            return TargetCandidate(kind: .window(best.window), probability: best.mass)
        case .pane:
            if let layout = focus.paneLayout(for: best.window, near: point), layout.panes.count > 1,
               let pane = GazeTargetPicker.paneMasses(point: point, sigma: sigma, panes: layout.panes, windows: windows).first {
                return TargetCandidate(kind: .pane(pane.pane), probability: pane.mass)
            }
            return TargetCandidate(kind: .window(best.window), probability: best.mass)
        }
    }

    private func recordActivity(_ s: inout ProcessorState, _ a: ActivitySnapshot, now: Timestamp) {
        guard s.recording != nil else { return }
        if let k = a.lastKeyActivity, k != s.lastRecordedKey, now - k < 0.2 {
            s.lastRecordedKey = k
            s.recording?.append(.key(t: k))
        }
        if let m = a.lastUserMouseActivity, m != s.lastRecordedMouse, now - m < 0.2 {
            s.lastRecordedMouse = m
            s.recording?.append(.mouse(t: m))
        }
    }

    private func publishDiagnostics(_ s: inout ProcessorState, output: PipelineOutput, now: Timestamp, remote: RemoteInputState,
                                    focusSnapshot: FocusSnapshot, into outbox: inout [Publication], force: Bool) {
        guard force || now - s.lastDiagnosticsAt >= 0.2 else { return }
        s.lastDiagnosticsAt = now
        var d = DiagnosticsSnapshot()
        let stats = camera.stats()
        d.cameraName = stats.name
        d.cameraFormat = stats.formatDescription
        d.fps = stats.deliveredFPS
        d.droppedFrames = stats.droppedFrames
        d.processingMilliseconds = stats.processingMilliseconds
        d.cpuPercent = s.cpu.percent
        d.faceCount = output.faceCount
        d.faceFound = output.sample.faceFound
        if let f = output.smoothed {
            d.yawDegrees = f.yaw * 180 / .pi
            d.pitchDegrees = f.pitch * 180 / .pi
            d.rollDegrees = f.roll * 180 / .pi
            d.eyeH = f.eyeH
            d.eyeV = f.eyeV
            d.eyeQuality = f.eyeQuality
            d.landmarkConfidence = f.landmarkConfidence
            d.faceWidth = f.faceWidth
            d.interPupilDistance = f.ipd
        }
        d.blink = output.raw?.isBlink ?? false
        d.facing = output.sample.facing.map { name(of: $0, layout: s.layout) } ?? (output.sample.offScreen ? "off-screen" : "—")
        d.confidence = output.sample.zoneConfidence
        d.offScreen = output.sample.offScreen
        d.usingEyes = output.evidence?.featureSet == .full
        d.gazePoint = output.sample.point
        d.gazeSigma = output.sample.pointSigma
        d.decision = s.engine.lastDecision?.reason.description ?? "—"
        d.universalControl = remote.isRemote
            ? [remote.keyboardRemote ? "keyboard" : nil, remote.pointerRemote ? "pointer" : nil].compactMap { $0 }.joined(separator: " + ") + " on other Mac"
            : "local"
        d.focusedDisplay = focusSnapshot.focusedDisplay.flatMap { s.layout.display($0)?.name } ?? "—"
        d.lastCommand = s.lastCommand
        d.lastCommandResult = s.lastResult
        outbox.append(.diagnostics(d, facing: output.sample.facing, faceRecentlySeen: now - s.lastFaceAt < 2))
    }
}

/// Display name for a zone.
func name(of zone: ZoneID, layout: DisplayLayout) -> String {
    switch zone {
    case .display(let key): return layout.display(key)?.name ?? "Display"
    case .foreign(let id): return id == "other-mac" ? "other Mac's screen" : (id == "desk" ? "Keyboard" : id)
    }
}
