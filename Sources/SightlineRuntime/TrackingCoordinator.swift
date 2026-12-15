import AppKit
import CoreGraphics
import Foundation
import Observation
import SightlineCore
import SightlinePlatform

/// Calibrations per camera (a different camera needs its own calibration).
struct CalibrationStore: Codable, Sendable {
    var version = 1
    var profiles: [String: CalibrationProfile] = [:]

    func profile(for camera: CameraStats) -> CalibrationProfile? {
        if let exact = profiles[camera.uniqueID] { return exact }
        let sameModel = profiles.values.filter { !camera.modelID.isEmpty && $0.camera.modelID == camera.modelID }
        return sameModel.count == 1 ? sameModel.first : nil
    }
}

/// Learned data persisted between runs.
struct LearningFile: Codable, Sendable {
    /// Version 1 accepted clicks made while looking elsewhere; its samples are discarded on load.
    static let currentVersion = 2
    var version = LearningFile.currentVersion
    var learner = ClickLearningState()
    var drift = DriftDetector()
}

struct PersistedAppState: Codable, Sendable {
    var version = 1
    var onboardingComplete = false
}

/// Owns Sightline's lifecycle on the main actor: persistence, permissions, camera control, calibration flow,
/// settings, and every UI action. The per-frame work runs in `FrameProcessor` on the camera queue.
@MainActor
public final class TrackingCoordinator {
    public let model: AppModel
    /// Called when the onboarding window should be shown.
    public var onShowOnboarding: (() -> Void)?

    private let data: DataDirectory
    private let camera: any CameraPort
    private let focus: any FocusPort
    private let activity: any ActivityPort
    private let system: any SystemStatePort
    private let remote: any RemoteInputPort
    private let services: any AppServicesPort
    private var processor: FrameProcessor!

    private var store = CalibrationStore()
    private var learning = LearningFile()
    private var appState = PersistedAppState()
    private var appliedSettings = SightlineSettings()
    private var cameraStatus: CameraServiceStatus = .off
    private var cameraShouldRun = false
    private var currentFPS = 15.0
    private var recordingFile: URL?
    private var recordedEvents = 0
    private var faceRecentlySeen = true
    private var remoteState = RemoteInputState.local
    private var permissionTimer: Timer?
    private var calibrationTimer: Timer?
    private var saveSettingsWork: DispatchWorkItem?
    private var includeOtherMacInCalibration = true
    private var activeProfile: CalibrationProfile?
    /// uniqueID of the last camera resolved (empty until one is), so a change of camera re-selects the calibration.
    private var profileCameraID = ""

    public init(model: AppModel, data: DataDirectory, camera: any CameraPort, focus: any FocusPort, activity: any ActivityPort,
                system: any SystemStatePort, remote: any RemoteInputPort, services: any AppServicesPort) {
        self.model = model
        self.data = data
        self.camera = camera
        self.focus = focus
        self.activity = activity
        self.system = system
        self.remote = remote
        self.services = services
    }

    // MARK: - Startup

    public func start() {
        loadFiles()
        let layout = services.currentLayout()
        model.settings = appliedSettings
        model.layout = layout
        model.dataFolderPath = data.url.path
        model.cameraAuthorized = services.cameraAuthorized()
        model.cameraAccessDenied = services.cameraAccessDenied()
        model.accessibilityTrusted = services.accessibilityTrusted()
        model.cameras = camera.availableCameras()
        model.onboardingComplete = appState.onboardingComplete
        let login = services.launchAtLoginState()
        model.launchAtLoginEnabled = login.enabled
        model.launchAtLoginNeedsApproval = login.needsApproval

        let initialProfile = profileForCurrentCamera(layout: layout)
        activeProfile = initialProfile
        var learner = ClickLearner(state: learning.learner)
        learner.maxSamples = 1500
        var pipeline = GazePipeline(settings: appliedSettings, layout: layout, profile: initialProfile)
        pipeline.update(offsets: learner.offsets)
        var initial = ProcessorState(settings: appliedSettings, layout: layout, pipeline: pipeline,
                                     engine: FocusDecisionEngine(settings: appliedSettings), learner: learner, drift: learning.drift)
        initial.accessibilityTrusted = model.accessibilityTrusted
        initial.calibrationUsable = initialProfile?.covers(layout) ?? false
        processor = FrameProcessor(initial: initial, focus: focus, activity: activity, system: system, remote: remote, camera: camera) { [weak self] publication in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(publication) } }
        }
        updateCalibrationSummary()

        let processor = self.processor!
        camera.setObservationHandler { observation in processor.handle(observation) }
        camera.setStatusHandler { [weak self] status in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.cameraStatusChanged(status) } }
        }
        activity.setClickHandler { click in processor.handleClick(click) }
        system.setChangeHandler { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.reevaluate() } }
        }
        remote.setChangeHandler { [weak self] state in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.remoteChanged(state) } }
        }
        services.setLayoutChangeHandler { [weak self] layout in self?.layoutChanged(layout) }

        system.start()
        remote.start()
        activity.start()
        focus.start()
        focus.setAllowClickFallback(appliedSettings.allowClickFallback)
        focus.setIgnoredBundleIDs(appliedSettings.ignoredBundleIDs)
        focus.setLinkedEdges(remote.linkedEdges())
        remoteChanged(remote.current())
        registerHotkey()
        wireActions()
        observeSettings()
        observeAppActivation()
        refitClassifierWithClicks()
        startPermissionPolling()
        reevaluate()
        if !appState.onboardingComplete { onShowOnboarding?() }
        Log.app.info("Sightline started: \(layout.displays.count, privacy: .public) displays, calibrated=\(initialProfile != nil, privacy: .public)")
    }

    // MARK: - State evaluation

    /// Decides whether the camera runs and what the menu bar says.
    func reevaluate() {
        let calibrating = model.calibration.stage != .idle
        let systemActive = system.state().isActive
        // Locked, asleep or screensaver: a command still under way must not activate, warp or click any more.
        if !systemActive { focus.cancelInFlight() }
        let usable = processor.state.withLock { $0.calibrationUsable }
        let paused = processor.state.withLock { $0.paused }
        let wantCamera = model.cameraAuthorized && systemActive && (calibrating || (usable && !paused))
        processor.state.withLock { $0.tracking = usable && !calibrating }
        applyLandmarkInterval()
        if wantCamera != cameraShouldRun {
            cameraShouldRun = wantCamera
            if wantCamera {
                camera.start(preferredUniqueID: appliedSettings.cameraUniqueID)
                services.beginTrackingActivity()
            } else {
                camera.stop()
                services.endTrackingActivity()
            }
        }
        model.cameraRunning = cameraShouldRun && cameraStatus == .running
        model.status = computeStatus(calibrating: calibrating, systemActive: systemActive, usable: usable, paused: paused)
    }

    private func computeStatus(calibrating: Bool, systemActive: Bool, usable: Bool, paused: Bool) -> TrackingStatus {
        if !model.cameraAuthorized { return .needsPermission(.camera) }
        if calibrating { return .calibrating }
        if !model.accessibilityTrusted { return .needsPermission(.accessibility) }
        if paused { return .paused }
        if !systemActive { return .systemInactive }
        if !usable { return .needsCalibration }
        switch cameraStatus {
        case .unavailable(let reason): return .cameraUnavailable(reason)
        case .noCamera: return .cameraUnavailable("no camera found")
        case .unauthorized: return .needsPermission(.camera)
        default: break
        }
        if remoteState.isRemote { return .inputOnOtherMac }
        if !faceRecentlySeen && cameraStatus == .running { return .noFace }
        return .tracking
    }

    private func cameraStatusChanged(_ status: CameraServiceStatus) {
        cameraStatus = status
        model.cameras = camera.availableCameras()
        let stats = camera.stats()
        model.selectedCameraName = stats.name
        // The resolved camera decides which calibration applies, running or not.
        if status == .running || (!stats.uniqueID.isEmpty && stats.uniqueID != profileCameraID) { refreshProfileForCamera() }
        if !stats.uniqueID.isEmpty { profileCameraID = stats.uniqueID }
        reevaluate()
    }

    private func remoteChanged(_ state: RemoteInputState) {
        remoteState = state
        let edges = remote.linkedEdges()
        focus.setLinkedEdges(edges)
        model.otherMacLinked = !edges.isEmpty
        model.otherMacZone = otherMacSpec()
        reevaluate()
    }

    private func layoutChanged(_ layout: DisplayLayout) {
        model.layout = layout
        let stats = camera.stats()
        // No camera resolved (lid closed, camera unplugged): its identity is unknown, so keep the calibration in use.
        var found = stats.uniqueID.isEmpty ? (activeProfile ?? profileForCurrentCamera(layout: layout)) : store.profile(for: stats)
        if let p = found, !p.covers(layout) { found = p.remapped(to: layout) }
        let profile = found
        activeProfile = profile
        processor.state.withLock { s in
            s.layout = layout
            s.pipeline.update(layout: layout)
            if let profile { s.pipeline.update(profile: profile) }
            s.calibrationUsable = profile?.covers(layout) ?? false
            s.engine.reset()
        }
        updateCalibrationSummary()
        reevaluate()
    }

    // MARK: - Frame loop publications

    private func receive(_ publication: Publication) {
        switch publication {
        case .diagnostics(let d, let facing, let seen):
            model.diagnostics = d
            model.facingName = facing.map { name(of: $0, layout: model.layout) }
            if seen != faceRecentlySeen { faceRecentlySeen = seen; reevaluate() }
            model.cameraRunning = cameraShouldRun && cameraStatus == .running
        case .gazeDot(let point, let sigma, let facing):
            model.gazeDot.visible = model.settings.showGazeDot && point != nil
            model.gazeDot.point = point
            model.gazeDot.sigma = sigma
            model.gazeDot.facingName = facing.map { name(of: $0, layout: model.layout) }
        case .calibration(let frame, let faceVisible):
            applyCalibrationFrame(frame, faceVisible: faceVisible)
        case .calibrationFinished(let poses, let targets, let skipped):
            finishCalibrationSession(poses: poses, targets: targets, skipped: skipped)
        case .decision(let text):
            Log.decision.info("decision: \(text, privacy: .public)")
        case .facing(let text):
            Log.pipeline.info("\(text, privacy: .public)")
        case .command(let command):
            Log.focus.info("command: \(command.description, privacy: .public)")
        case .commandResult(let result):
            if result.succeeded {
                Log.focus.info("done via \(result.backend.rawValue, privacy: .public) in \(Int(result.latency * 1000), privacy: .public) ms")
            } else {
                Log.focus.error("failed: \(result.failureReason ?? "unknown", privacy: .public)")
            }
        case .driftAlert(let display):
            let displayName = model.layout.display(display)?.name ?? "a display"
            services.postNotification(title: "Sightline accuracy dropped on \(displayName)",
                                      body: "Its guesses there have been off lately (monitor or camera moved?). Recalibrate to fix it.",
                                      identifier: "drift-\(display.uuid)")
            // Also in the menu, in case notifications are turned off for Sightline.
            model.message = "Accuracy dropped on \(displayName) — Recalibrate…"
            Log.learning.info("Drift alert for \(displayName, privacy: .public)")
        case .learningChanged(let learner, let drift):
            learning.learner = learner
            learning.drift = drift
            save(learning, to: DataDirectory.learningFile)
        case .refitRequested(let samples):
            refitClassifier(clickSamples: samples)
        case .recordingChunk(let events, let final):
            appendRecording(events, final: final)
        case .frameRate(let fps):
            if fps != currentFPS {
                currentFPS = fps
                camera.setTargetFrameRate(fps)
                applyLandmarkInterval()
            }
        }
    }

    /// Eye landmarks run on every frame while calibrating and at the idle 5 fps (cheap there, and alternate frames
    /// would leave eye readings 0.4 s apart); on alternate frames at 15 fps.
    private func applyLandmarkInterval() {
        let calibrating = model.calibration.stage != .idle
        camera.setLandmarkInterval(calibrating || currentFPS <= 5 ? 1 : 2)
    }

    // MARK: - Calibration

    private func otherMacSpec() -> ForeignZoneSpec? {
        let layout = model.layout
        let edges = remote.linkedEdges()
        let neighbor = edges.first?.0 ?? layout.displays.first(where: \.isBuiltin)?.key ?? layout.mainDisplay?.key
        let direction: ForeignZoneSpec.Direction
        switch edges.first?.1 {
        case .left: direction = .left
        case .right: direction = .right
        case .bottom: direction = .below
        default: direction = .above  // This user's other Mac sits above the laptop.
        }
        return ForeignZoneSpec(id: "other-mac", name: "other Mac's screen", neighbor: neighbor, direction: direction)
    }

    private func startCalibration(includeOtherMac: Bool) {
        includeOtherMacInCalibration = includeOtherMac
        model.calibration.stage = .intro
        model.calibration.dotPoint = nil
        model.calibration.instruction = nil
        processor.state.withLock { $0.tracking = false }
        reevaluate()
    }

    private func beginCalibrationDots() {
        let foreign = includeOtherMacInCalibration ? [otherMacSpec()].compactMap { $0 } : []
        let targets = CalibrationPlan.targets(layout: model.layout, foreignZones: foreign, includeDesk: true)
        let now = ProcessInfo.processInfo.systemUptime
        processor.state.withLock { s in
            var session = CalibrationSession(targets: targets)
            session.start(at: now)
            s.calibration = session
        }
        model.calibration.stage = .running
        calibrationTimer?.invalidate()
        let processor = self.processor!
        calibrationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
            processor.tickCalibration(now: ProcessInfo.processInfo.systemUptime)
        }
        reevaluate()
    }

    private func cancelCalibration() {
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        processor.state.withLock { $0.calibration = nil }
        model.calibration.stage = .idle
        reevaluate()
    }

    private func applyCalibrationFrame(_ frame: CalibrationFrame, faceVisible: Bool) {
        let c = model.calibration
        c.faceVisible = faceVisible
        c.overallProgress = frame.overallProgress
        // The overlay's DotAnimator animates the move; give it the destination, not the session's interpolated glide point.
        c.dotPoint = frame.target?.desktopPoint ?? frame.dotPoint
        switch frame.phase {
        case .sampling(let p):
            c.dotIsSampling = true
            c.dotProgress = p
        default:
            c.dotIsSampling = false
            c.dotProgress = 0
        }
        if let target = frame.target, target.desktopPoint == nil {
            c.instruction = target.instruction
            if target.zone == CalibrationPlan.deskZone {
                c.instructionDisplay = model.layout.mainDisplay?.key
                c.instructionDirection = .below
            } else {
                let spec = otherMacSpec()
                c.instructionDisplay = spec?.neighbor
                c.instructionDirection = spec?.direction
            }
            if case .instruction(let left) = frame.phase { c.secondsLeft = left } else { c.secondsLeft = nil }
        } else {
            c.instruction = nil
            c.secondsLeft = nil
        }
    }

    private func finishCalibrationSession(poses: [LabeledPose], targets: [CalibrationTarget], skipped: Int) {
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        let layout = model.layout
        let stats = camera.stats()
        let foreign = includeOtherMacInCalibration ? [otherMacSpec()].compactMap { $0 } : []
        Task { @MainActor [weak self] in
            let output = await Task.detached(priority: .userInitiated) {
                ModelTrainer.train(poses: poses, targets: targets, layout: layout)
            }.value
            do {
                guard let self else { return }
                // Screen switching needs the classifier to know every attached display; the per-display gaze
                // model (window/pane focus) is optional and simply disables that level where it is missing.
                let classified = Set(output?.classifier.zoneIDs ?? [])
                guard let output, layout.displays.allSatisfy({ classified.contains(.display($0.key)) }) else {
                    self.model.calibration.stage = .failed("Sightline couldn't see your face well enough on every screen (\(skipped) points skipped). Check the lighting and try again.")
                    self.reevaluate()
                    return
                }
                let profile = CalibrationProfile(
                    createdAt: Date(),
                    camera: CameraIdentity(uniqueID: stats.uniqueID, modelID: stats.modelID, name: stats.name,
                                           captureWidth: stats.width, captureHeight: stats.height),
                    displays: layout.displays.map(CalibratedDisplay.init), foreignZones: foreign, targets: targets,
                    poses: poses, classifier: output.classifier, gazeModels: output.gazeModels, quality: output.quality)
                self.store.profiles[stats.uniqueID.isEmpty ? "default" : stats.uniqueID] = profile
                self.save(self.store, to: DataDirectory.calibrationFile)
                self.activeProfile = profile
                self.learning = LearningFile()
                self.save(self.learning, to: DataDirectory.learningFile)
                self.processor.state.withLock { s in
                    s.pipeline.update(profile: profile)
                    s.pipeline.update(offsets: [:])
                    s.learner.reset()
                    s.drift.reset()
                    s.calibrationUsable = profile.covers(layout)
                    s.engine.reset()
                }
                self.updateCalibrationSummary()
                if let summary = self.model.calibrationSummary {
                    self.model.calibration.stage = .finished(summary)
                }
                Log.calibration.info("Calibration done: overall \(Int(profile.quality.overall), privacy: .public)")
                self.reevaluate()
            }
        }
    }

    private func updateCalibrationSummary() {
        guard let profile = activeProfile else {
            model.calibrationSummary = nil
            model.calibrationCoversDisplays = false
            return
        }
        let layout = model.layout
        let zones = profile.quality.zoneScores.filter { $0.key != CalibrationPlan.deskZone }
            .map { CalibrationSummary.ZoneScore(name: name(of: $0.key, layout: layout), score: $0.value) }
            .sorted { $0.name < $1.name }
        let gaze = profile.quality.gazeScores.map { key, score in
            CalibrationSummary.DisplayGaze(name: layout.display(key)?.name ?? "Display", score: score,
                                           reliablePaneWidth: profile.quality.reliablePaneWidth[key] ?? 0)
        }.sorted { $0.name < $1.name }
        model.calibrationSummary = CalibrationSummary(date: profile.createdAt, cameraName: profile.camera.name, zones: zones, gaze: gaze,
                                                      overall: profile.quality.overall)
        model.calibrationCoversDisplays = profile.covers(layout)
    }

    private func profileForCurrentCamera(layout: DisplayLayout) -> CalibrationProfile? {
        var stats = camera.stats()
        if stats.uniqueID.isEmpty, let preferred = appliedSettings.cameraUniqueID ?? camera.availableCameras().first?.uniqueID {
            stats.uniqueID = preferred
        }
        guard var profile = store.profile(for: stats) ?? (store.profiles.count == 1 ? store.profiles.values.first : nil) else { return nil }
        if !profile.covers(layout) { profile = profile.remapped(to: layout) }
        return profile
    }

    private func refreshProfileForCamera() {
        let profile = profileForCurrentCamera(layout: model.layout)
        guard profile != activeProfile else { return }
        activeProfile = profile
        let layout = model.layout
        processor.state.withLock { s in
            s.pipeline.update(profile: profile)
            s.calibrationUsable = profile?.covers(layout) ?? false
        }
        updateCalibrationSummary()
    }

    // MARK: - Learning

    private func refitClassifierWithClicks() {
        guard !learning.learner.samples.isEmpty else { return }
        refitClassifier(clickSamples: learning.learner.samples)
    }

    private func refitClassifier(clickSamples: [LabeledPose]) {
        guard let profile = activeProfile else { return }
        let poses = profile.poses + clickSamples
        let processor = self.processor!
        Task.detached(priority: .utility) {
            guard let model = ScreenClassifierTrainer.fit(poses) else { return }
            processor.state.withLock { $0.pipeline.update(classifier: model) }
            Log.learning.info("Refit classifier with \(clickSamples.count, privacy: .public) click samples")
        }
    }

    // MARK: - Settings

    private func observeSettings() {
        withObservationTracking {
            _ = model.settings
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.settingsChanged()
                self?.observeSettings()
            } }
        }
    }

    private func settingsChanged() {
        let new = model.settings.clamped()
        let old = appliedSettings
        guard new != old else { return }
        appliedSettings = new
        processor.state.withLock { s in
            s.settings = new
            s.pipeline.update(settings: new)
            s.engine.settings = new
        }
        focus.setAllowClickFallback(new.allowClickFallback)
        focus.setIgnoredBundleIDs(new.ignoredBundleIDs)
        if new.pauseShortcut != old.pauseShortcut { registerHotkey() }
        if new.launchAtLogin != old.launchAtLogin {
            let state = services.setLaunchAtLogin(new.launchAtLogin)
            model.launchAtLoginEnabled = state.enabled
            model.launchAtLoginNeedsApproval = state.needsApproval
        }
        if new.cameraUniqueID != old.cameraUniqueID, cameraShouldRun {
            camera.stop()
            camera.start(preferredUniqueID: new.cameraUniqueID)
        }
        if !new.showGazeDot { model.gazeDot.visible = false }
        saveSettingsWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self.map { $0.save($0.appliedSettings, to: DataDirectory.settingsFile) } }
        }
        saveSettingsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func registerHotkey() {
        let ok = services.registerPauseHotkey(appliedSettings.pauseShortcut) { [weak self] in self?.togglePause() }
        if !ok { Log.app.error("Could not register the pause shortcut \(self.appliedSettings.pauseShortcut.displayString, privacy: .public)") }
    }

    private func togglePause() {
        let paused = processor.state.withLock { s -> Bool in
            s.paused.toggle()
            return s.paused
        }
        // Pausing also stops a command already under way (no activation, warp or click after the user paused).
        if paused { focus.cancelInFlight() }
        Log.app.info("Tracking \(paused ? "paused" : "resumed", privacy: .public)")
        reevaluate()
    }

    // MARK: - Permissions and app activation

    private func startPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollPermissions() }
        }
    }

    private func pollPermissions() {
        let ax = services.accessibilityTrusted()
        let cam = services.cameraAuthorized()
        model.cameraAccessDenied = services.cameraAccessDenied()
        if ax != model.accessibilityTrusted || cam != model.cameraAuthorized {
            model.accessibilityTrusted = ax
            model.cameraAuthorized = cam
            processor.state.withLock { $0.accessibilityTrusted = ax }
            if cam { model.cameras = camera.availableCameras() }
            reevaluate()
        }
    }

    private func observeAppActivation() {
        let center = NotificationCenter.default
        let processor = self.processor!
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            processor.state.withLock { $0.sightlineWindowActive = true }
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            processor.state.withLock { $0.sightlineWindowActive = false }
        }
    }

    // MARK: - Actions

    private func wireActions() {
        var a = AppActions()
        a.togglePause = { [weak self] in self?.togglePause() }
        a.startCalibration = { [weak self] includeOtherMac in self?.startCalibration(includeOtherMac: includeOtherMac) }
        a.beginCalibrationDots = { [weak self] in self?.beginCalibrationDots() }
        a.cancelCalibration = { [weak self] in self?.cancelCalibration() }
        a.finishCalibration = { [weak self] in
            self?.model.calibration.stage = .idle
            self?.reevaluate()
        }
        a.requestCameraAccess = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                let granted = await self.services.requestCameraAccess()
                self.model.cameraAuthorized = granted
                self.model.cameraAccessDenied = self.services.cameraAccessDenied()
                self.model.cameras = self.camera.availableCameras()
                self.reevaluate()
            }
        }
        a.requestAccessibility = { [weak self] in self?.services.promptForAccessibility() }
        a.openAccessibilitySettings = { [weak self] in self?.services.openAccessibilitySettings() }
        a.openCameraSettings = { [weak self] in self?.services.openCameraSettings() }
        a.selectCamera = { [weak self] id in self?.model.settings.cameraUniqueID = id }
        a.resetLearnedData = { [weak self] in self?.resetLearnedData() }
        a.deleteAllData = { [weak self] in self?.deleteAllData() }
        a.exportCalibrationCSV = { [weak self] in self?.exportCSV() }
        a.setLaunchAtLogin = { [weak self] enabled in self?.model.settings.launchAtLogin = enabled }
        a.setPauseShortcut = { [weak self] shortcut in self?.model.settings.pauseShortcut = shortcut }
        a.setShortcutRecording = { [weak self] active in
            guard let self else { return }
            if active { self.services.suspendPauseHotkey() } else { self.registerHotkey() }
        }
        a.focusDisplayForTesting = { [weak self] display, delay in self?.focusDisplayLater(display, delay: delay) }
        a.recordFeatures = { [weak self] seconds in self?.startRecording(seconds: seconds) }
        a.completeOnboarding = { [weak self] in self?.completeOnboarding() }
        a.makePreviewLayer = { [weak self] in self?.camera.makePreviewLayer() }
        a.quit = { [weak self] in
            if let self { self.save(self.learning, to: DataDirectory.learningFile) }
            NSApp.terminate(nil)
        }
        model.actions = a
    }

    private func completeOnboarding() {
        appState.onboardingComplete = true
        model.onboardingComplete = true
        save(appState, to: "app-state.json")
        let state = services.setLaunchAtLogin(appliedSettings.launchAtLogin)
        model.launchAtLoginEnabled = state.enabled
        model.launchAtLoginNeedsApproval = state.needsApproval
        services.requestNotificationPermission()
        reevaluate()
    }

    private func resetLearnedData() {
        learning = LearningFile()
        save(learning, to: DataDirectory.learningFile)
        let profile = activeProfile
        processor.state.withLock { s in
            s.learner.reset()
            s.drift.reset()
            s.pipeline.update(offsets: [:])
            if let profile { s.pipeline.update(classifier: profile.classifier) }
        }
        model.message = "Learned data reset."
    }

    private func deleteAllData() {
        camera.stop()
        cameraShouldRun = false
        try? data.removeAll()
        store = CalibrationStore()
        learning = LearningFile()
        appState = PersistedAppState()
        activeProfile = nil
        processor.state.withLock { s in
            s.pipeline.update(profile: nil)
            s.learner.reset()
            s.drift.reset()
            s.calibrationUsable = false
            s.engine.reset()
        }
        model.onboardingComplete = false
        updateCalibrationSummary()
        model.message = "All Sightline data deleted."
        reevaluate()
        onShowOnboarding?()
    }

    private func focusDisplayLater(_ display: DisplayKey, delay: Double) {
        let focus = self.focus
        let layout = model.layout
        _ = focus
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.runFocusTest(display, layout: layout) }
        }
    }

    private func runFocusTest(_ display: DisplayKey, layout: DisplayLayout) {
        let focus = self.focus
        Task { [weak self] in
            let result = await focus.execute(.focusDisplay(display, preferredWindow: nil), layout: layout)
            self?.model.message = result.succeeded
                ? "Focused \(layout.display(display)?.name ?? "display") via \(result.backend.rawValue) in \(Int(result.latency * 1000)) ms"
                : "Focus failed: \(result.failureReason ?? "unknown")"
        }
    }

    private func startRecording(seconds: Double) {
        let header = RecordingHeader(createdAt: Date(), layout: model.layout, cameraModel: camera.stats().modelID,
                                     frameRate: currentFPS, note: "Recorded from Diagnostics")
        let now = ProcessInfo.processInfo.systemUptime
        let folder = data.url.appendingPathComponent(DataDirectory.recordingsFolder, isDirectory: true)
        recordingFile = folder.appendingPathComponent("recording-\(Self.fileStamp()).jsonl")
        recordedEvents = 0
        processor.state.withLock { s in
            s.recording = [.header(header)]
            s.recordingUntil = now + seconds
            s.recordingFlushedAt = now
            s.lastRecordedRemote = nil
            s.lastRecordedFocus = nil
        }
        model.message = "Recording features for \(Int(seconds)) s…"
        Log.pipeline.info("Recording features for \(Int(seconds)) s to \(self.recordingFile?.lastPathComponent ?? "?", privacy: .public)")
    }

    /// Appends a chunk of recorded events (numbers only) to the current recording file.
    private func appendRecording(_ events: [RecordingEvent], final: Bool) {
        guard let file = recordingFile else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let chunk = try FeatureRecording.encode(events)
            if FileManager.default.fileExists(atPath: file.path) {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: chunk)
            } else {
                try chunk.write(to: file, options: .atomic)
            }
            recordedEvents += events.count
            if final {
                model.message = "Saved \(recordedEvents) events to \(file.lastPathComponent)"
                recordingFile = nil
            }
        } catch {
            model.message = "Could not save the recording: \(error.localizedDescription)"
            recordingFile = nil
        }
    }

    private func exportCSV() {
        guard let profile = activeProfile else {
            model.message = "Nothing to export yet: calibrate first."
            return
        }
        let order = model.layout.displays.map(\.key)
        func label(_ zone: ZoneID) -> String {
            switch zone {
            case .display(let key): return "Display \((order.firstIndex(of: key) ?? order.count) + 1)"
            case .foreign(let id): return id == "desk" ? "Keyboard" : "Other Mac"
            }
        }
        var targets: [Int: CalibrationTarget] = [:]
        for t in profile.targets { targets[t.id] = t }
        var csv = "zone,kind,target,unit_x,unit_y,yaw,pitch,roll,face_x,face_y,face_width,ipd,eye_h,eye_v,eye_openness,eye_quality\n"
        for p in profile.poses {
            let t = targets[p.targetID]
            let f = p.features
            let fields: [String] = [label(p.zone), p.kind.rawValue, String(p.targetID),
                                    String(format: "%.4f", Double(t?.unit.x ?? -1)), String(format: "%.4f", Double(t?.unit.y ?? -1))]
                + [f.yaw, f.pitch, f.roll, f.faceX, f.faceY, f.faceWidth, f.ipd, f.eyeH, f.eyeV, f.eyeOpenness, f.eyeQuality].map { String(format: "%.5f", $0) }
            csv += fields.joined(separator: ",") + "\n"
        }
        let file = data.url.appendingPathComponent("calibration-features-\(Self.fileStamp()).csv")
        do {
            try Data(csv.utf8).write(to: file, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([file])
            model.message = "Exported \(profile.poses.count) rows to \(file.lastPathComponent)"
        } catch {
            model.message = "Export failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Persistence

    private func loadFiles() {
        if let s = data.load(SightlineSettings.self, from: DataDirectory.settingsFile).value { appliedSettings = s.clamped() }
        if let s = data.load(CalibrationStore.self, from: DataDirectory.calibrationFile).value {
            store = s
            migrateCalibrations()
        }
        if let l = data.load(LearningFile.self, from: DataDirectory.learningFile).value, l.version >= LearningFile.currentVersion {
            learning = l
        }
        if let a = data.load(PersistedAppState.self, from: "app-state.json").value { appState = a }
    }

    /// Retrains calibrations made with an older feature set from their stored frames (no recalibration needed).
    private func migrateCalibrations() {
        var changed = false
        for (key, profile) in store.profiles where profile.classifier.featureMean.count != ClassifierFeatures.dimension {
            let layout = DisplayLayout(displays: profile.displays.map {
                DisplayDescriptor(key: $0.key, displayID: 0, name: $0.name, frame: CGRect(origin: .zero, size: $0.size),
                                  isBuiltin: $0.isBuiltin, vendorID: $0.vendorID, modelID: $0.modelID)
            }, separateSpaces: true)
            guard let output = ModelTrainer.train(poses: profile.poses, targets: profile.targets, layout: layout) else { continue }
            var updated = profile
            updated.classifier = output.classifier
            updated.quality.zoneScores = output.quality.zoneScores
            store.profiles[key] = updated
            changed = true
            Log.calibration.info("Retrained calibration for the current feature set: overall \(Int(updated.quality.overall), privacy: .public)")
        }
        if changed { save(store, to: DataDirectory.calibrationFile) }
    }

    private func save<T: Encodable>(_ value: T, to name: String) {
        do {
            try data.save(value, to: name)
        } catch {
            Log.app.error("Could not save \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func fileStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
}
