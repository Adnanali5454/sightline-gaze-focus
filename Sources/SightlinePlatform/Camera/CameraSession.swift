import AVFoundation
import CoreMedia
import Foundation
import SightlineCore

/// Owns the AVCaptureSession and everything attached to it: discovery, device KVO, session notifications,
/// configuration, start/stop and the watchdog timer. Its executor is the serial session queue, so all of this
/// is serialized there, and the blocking `startRunning`/`stopRunning` never run on the main thread or the
/// video queue. Decisions (when to run, retry, back off) come from the pure `CameraAvailability`; this actor
/// executes its actions and feeds it events.
actor CameraSession: QueueBackedActor {
    nonisolated let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// The capture session. Configured, started and stopped only on `queue`. `nonisolated(unsafe)` solely so
    /// the Settings preview layer can be attached to it from the main thread, as Apple's AVCam sample does;
    /// nothing else touches it off `queue`.
    nonisolated(unsafe) let session = AVCaptureSession()

    private let output = AVCaptureVideoDataOutput()
    private let delegate: SampleBufferDelegate
    private let videoQueue: DispatchSerialQueue
    private let shared: CameraSharedState
    private let configuration: CameraController.Configuration

    private var machine: CameraAvailability
    private var prepared = false
    private var discovery: AVCaptureDevice.DiscoverySession?
    private var discoveryObservation: NSKeyValueObservation?
    private var deviceObservations: [NSKeyValueObservation] = []
    private let notificationObservers = NotificationObservers()
    private var timer: (any DispatchSourceTimer)?

    private var preferredUniqueID: String?
    private var fallbackToBuiltIn = true
    private var knownBuiltInIDs: Set<String> = []
    /// The camera to use (current instance) and its info.
    private var resolvedDevice: AVCaptureDevice?
    private var resolvedInfo: CameraDeviceInfo?
    private var usingFallback = false
    /// The device the session's input was built from.
    private var configuredDevice: AVCaptureDevice?
    private var input: AVCaptureDeviceInput?
    private var outputAdded = false
    private var outputPixelFormat: UInt32?
    private var formatSelection = "kept"
    private var captureFPS: Double?
    private var appliedFormat: AppliedFormat?
    /// The active format as of the last read-back, to tell other apps' format changes from Sightline's own.
    private var lastReadBackFormat: AVCaptureDevice.Format?
    /// didStopRunning notifications still expected for stops Sightline made itself.
    private var ownStopsPending = 0
    private var lastLoggedState: CameraState?

    init(queue: DispatchSerialQueue, videoQueue: DispatchSerialQueue, shared: CameraSharedState, processor: FrameProcessor,
         configuration: CameraController.Configuration) {
        self.queue = queue
        self.videoQueue = videoQueue
        self.shared = shared
        self.configuration = configuration
        delegate = SampleBufferDelegate(processor: processor, shared: shared)
        var machine = CameraAvailability(configuration: configuration.availability)
        machine.setTargetFPS(configuration.initialTargetFPS)
        self.machine = machine
    }

    deinit {
        // KVO tokens invalidate themselves and `notificationObservers` removes its observers when released;
        // the timer must be cancelled explicitly.
        timer?.cancel()
    }

    private var now: Timestamp { ProcessInfo.processInfo.systemUptime }

    // MARK: - Commands (from CameraController)

    func start(preferredUniqueID: String?, fallbackToBuiltIn: Bool) {
        prepareIfNeeded()
        self.preferredUniqueID = preferredUniqueID
        self.fallbackToBuiltIn = fallbackToBuiltIn
        Log.camera.info("camera start requested (preferred \(preferredUniqueID ?? "built-in", privacy: .public), fallback \(fallbackToBuiltIn))")
        run(machine.setAuthorization(currentAuthorization(), at: now))
        refreshDevices()
        run(machine.setWanted(true, at: now))
    }

    func stop() {
        Log.camera.info("camera stop requested")
        run(machine.setWanted(false, at: now))
    }

    func setStopReason(_ reason: CameraStopReason, active: Bool) {
        prepareIfNeeded()
        if !active {
            // Coming back from lock/sleep/pause: devices and permission may have changed meanwhile.
            run(machine.setAuthorization(currentAuthorization(), at: now))
            refreshDevices()
        }
        run(machine.setStopReason(reason, active: active, at: now))
    }

    func setTargetFPS(_ fps: Double) {
        machine.setTargetFPS(fps)
        publishStatus()
    }

    func refreshAuthorization() {
        run(machine.setAuthorization(currentAuthorization(), at: now))
    }

    /// Lists cameras without starting capture (for the Settings picker). Enumeration needs no permission.
    func loadDevices() {
        prepareIfNeeded()
        refreshDevices()
    }

    // MARK: - Preparation

    private func prepareIfNeeded() {
        guard !prepared else { return }
        prepared = true
        forceCenterStageOff()
        createDiscoveryIfNeeded()
        installNotifications()
        shared.setFirstFrameHandler { [weak self] in
            self?.enqueue { $0.tick() }
        }
    }

    /// One retained discovery session for every camera kind Sightline supports (never .deskViewCamera or the
    /// deprecated .externalUnknown), with KVO on its device list. Retried on the next refresh if AVFoundation
    /// raised while creating it.
    private func createDiscoveryIfNeeded() {
        guard discovery == nil else { return }
        var created: AVCaptureDevice.DiscoverySession?
        AVGuard.perform("DiscoverySession") {
            created = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified)
        }
        discovery = created
        discoveryObservation = created?.observe(\.devices, options: [.new]) { @Sendable [weak self] _, _ in
            self?.enqueue { $0.refreshDevices() }
        }
    }

    /// Center Stage pans and zooms, which would corrupt face position and size features. The class properties
    /// are process-wide; the mode must be .app before `isCenterStageEnabled` may be set (in .user mode setting it
    /// throws). The FaceTime HD camera of this Mac does not support Center Stage at all.
    private func forceCenterStageOff() {
        AVGuard.perform("centerStageControlMode") { AVCaptureDevice.centerStageControlMode = .app }
        AVGuard.perform("isCenterStageEnabled") { AVCaptureDevice.isCenterStageEnabled = false }
        Log.camera.info("""
            center stage mode \(AVCaptureDevice.centerStageControlMode.rawValue) enabled \(AVCaptureDevice.isCenterStageEnabled); \
            reactions \(AVCaptureDevice.reactionEffectsEnabled) gestures \(AVCaptureDevice.reactionEffectGesturesEnabled); \
            portrait \(AVCaptureDevice.isPortraitEffectEnabled) studio light \(AVCaptureDevice.isStudioLightEnabled)
            """)
    }

    private func installNotifications() {
        let center = NotificationCenter.default
        func add(_ name: Notification.Name, object: Any?, _ handler: @escaping @Sendable (Notification) -> Void) {
            notificationObservers.add(center.addObserver(forName: name, object: object, queue: nil, using: handler))
        }
        add(AVCaptureSession.runtimeErrorNotification, object: session) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Log.camera.error("capture runtime error \(error?.code ?? 0): \(error?.localizedDescription ?? "unknown", privacy: .public)")
            let code = error?.code
            self?.enqueue { $0.sessionEvent(.runtimeError(code: code)) }
        }
        add(AVCaptureSession.didStopRunningNotification, object: session) { [weak self] _ in
            self?.enqueue { $0.sessionDidStop() }
        }
        add(AVCaptureSession.wasInterruptedNotification, object: session) { [weak self] _ in
            Log.camera.info("capture session interrupted")
            self?.enqueue { $0.sessionEvent(.interrupted) }
        }
        add(AVCaptureSession.interruptionEndedNotification, object: session) { [weak self] _ in
            Log.camera.info("capture session interruption ended")
            self?.enqueue { $0.sessionEvent(.interruptionEnded) }
        }
        add(AVCaptureDevice.wasConnectedNotification, object: nil) { [weak self] _ in
            self?.enqueue { $0.refreshDevices() }
        }
        add(AVCaptureDevice.wasDisconnectedNotification, object: nil) { [weak self] _ in
            self?.enqueue { $0.refreshDevices() }
        }
    }

    // MARK: - Devices

    /// Re-reads the connected cameras, publishes them, resolves which one to use and tells the machine.
    /// Idempotent: every device-related KVO change and notification lands here.
    func refreshDevices() {
        if prepared { createDiscoveryIfNeeded() }
        var infos: [CameraDeviceInfo] = []
        var byID: [String: AVCaptureDevice] = [:]
        for device in discovery?.devices ?? [] where device.isConnected && byID[device.uniqueID] == nil {
            byID[device.uniqueID] = device
            let info = CameraDeviceMapping.info(for: device)
            infos.append(info)
            if info.kind == .builtIn { knownBuiltInIDs.insert(info.uniqueID) }
        }
        shared.publish(devices: infos)

        let lidClosed = ClamshellProbe.isLidClosed() ?? false
        let resolution = CameraDeviceResolver.resolve(
            preferredUniqueID: preferredUniqueID, devices: infos, fallbackToBuiltIn: fallbackToBuiltIn,
            lidClosed: lidClosed, knownBuiltInIDs: knownBuiltInIDs)
        let device = resolution.device.flatMap { byID[$0.uniqueID] }
        let condition: CameraDeviceCondition
        switch resolution {
        case .use(let info, let isFallback):
            let suspended = device?.isSuspended ?? false
            condition = CameraDeviceCondition(
                presence: device == nil ? .missing : .present, suspended: suspended,
                inUseByAnotherApplication: device?.isInUseByAnotherApplication ?? false,
                lidClosed: lidClosed && info.kind == .builtIn && suspended)
            usingFallback = isFallback
        case .unavailable(.lidClosed):
            condition = CameraDeviceCondition(presence: .missing, lidClosed: true)
            usingFallback = false
        case .unavailable(.missing):
            condition = CameraDeviceCondition(presence: .missing)
            usingFallback = false
        case .unavailable(.noCameras):
            condition = .noCameras
            usingFallback = false
        }
        resolvedInfo = resolution.device
        if device !== resolvedDevice {
            if let info = resolution.device {
                Log.camera.info("camera resolved: \(info.name, privacy: .private) [\(info.kind.rawValue, privacy: .public)]\(self.usingFallback ? " (fallback)" : "", privacy: .public)")
            } else {
                Log.camera.info("no camera to use: \(String(describing: resolution), privacy: .public)")
            }
            resolvedDevice = device
            observe(device)
            run(machine.deviceChanged(to: condition, at: now))
        } else {
            run(machine.setDevice(condition, at: now))
        }
    }

    /// KVO on the camera in use. Handlers run on arbitrary threads, so they only touch the lock-protected
    /// shared state or hop back to this actor's queue.
    private func observe(_ device: AVCaptureDevice?) {
        deviceObservations.forEach { $0.invalidate() }
        deviceObservations = []
        guard let device else {
            shared.setReactionEffectInProgress(false)
            shared.setCenterStageActive(false)
            return
        }
        let shared = shared
        let refresh: @Sendable () -> Void = { [weak self] in self?.enqueue { $0.refreshDevices() } }
        let republish: @Sendable () -> Void = { [weak self] in self?.enqueue { $0.publishStatus() } }
        deviceObservations = [
            device.observe(\.isSuspended, options: [.new]) { @Sendable _, _ in refresh() },
            device.observe(\.isConnected, options: [.new]) { @Sendable _, _ in refresh() },
            device.observe(\.isInUseByAnotherApplication, options: [.new]) { @Sendable _, _ in refresh() },
            device.observe(\.isCenterStageActive, options: [.initial, .new]) { @Sendable device, _ in
                let active = device.isCenterStageActive
                shared.setCenterStageActive(active)
                if active { Log.camera.error("Center Stage is active: frames are skipped until it turns off") }
                republish()
            },
            device.observe(\.reactionEffectsInProgress, options: [.initial, .new]) { @Sendable device, _ in
                shared.setReactionEffectInProgress(!device.reactionEffectsInProgress.isEmpty)
                republish()
            },
            device.observe(\.activeFormat, options: [.new]) { @Sendable [weak self] _, _ in
                self?.enqueue { $0.activeFormatChanged() }
            },
        ]
    }

    // MARK: - Session events

    func sessionEvent(_ event: CameraSessionEvent) {
        run(machine.handle(event, at: now))
    }

    /// didStopRunning: ignore the ones Sightline caused and stale ones; anything else is unexpected.
    func sessionDidStop() {
        if ownStopsPending > 0 {
            ownStopsPending -= 1
            return
        }
        guard !session.isRunning else { return }
        Log.camera.info("capture session stopped by the system")
        sessionEvent(.stoppedUnexpectedly)
    }

    func tick() {
        run(machine.tick(shared.health(), at: now))
    }

    /// KVO on activeFormat also fires for Sightline's own configuration; only a change from what was last read
    /// back (another app switching the shared camera's format) is reported.
    private func activeFormatChanged() {
        guard let device = configuredDevice, session.isRunning, device.activeFormat != lastReadBackFormat else { return }
        Log.camera.info("the camera's active format changed while running (another app?)")
        readBack(device)
    }

    // MARK: - Actions

    /// Executes the machine's actions (and the actions their outcomes produce), then publishes the status and
    /// arms or cancels the watchdog timer.
    private func run(_ actions: [CameraAction]) {
        var pending = actions
        var steps = 0
        while !pending.isEmpty && steps < 16 {
            steps += 1
            switch pending.removeFirst() {
            case .stopSession: stopSession()
            case .startSession(let attempt): pending += startSession(attempt: attempt)
            }
        }
        if !pending.isEmpty { Log.camera.error("camera actions left undone after \(steps) steps: \(pending.count)") }
        publishStatus()
        updateTimer()
    }

    private func startSession(attempt: Int) -> [CameraAction] {
        guard let device = resolvedDevice, let info = resolvedInfo else {
            return machine.handle(.startFailed(code: nil), at: now)
        }
        // A new camera, or a new instance of it after a reconnect, needs a new input. (No `||` here: its
        // autoclosure would capture `device`, which region checking treats as sending it.)
        var needsConfiguration = input == nil
        if !needsConfiguration { needsConfiguration = configuredDevice !== device }
        if needsConfiguration, let code = configure(device) {
            return machine.handle(.startFailed(code: code), at: now)
        }
        shared.beginRun()
        ownStopsPending = 0
        Log.camera.info("starting capture on \(info.name, privacy: .private) [\(info.kind.rawValue, privacy: .public)] (attempt \(attempt))")
        let started = AVGuard.perform("startRunning") { session.startRunning() }
        let running = started && session.isRunning
        if running {
            shared.setSyncClock(session.synchronizationClock)
            reapplyFormatIfReset(device)
            readBack(device)
        } else {
            Log.camera.error("capture did not start")
        }
        return machine.handle(.started(running: running), at: now)
    }

    private func stopSession() {
        // Always call stopRunning: an interrupted session is not running but would restart by itself.
        let wasRunning = session.isRunning
        if wasRunning { ownStopsPending += 1 }
        AVGuard.perform("stopRunning") { session.stopRunning() }
        if wasRunning { Log.camera.info("capture stopped") }
    }

    /// Builds the session for `device` inside one begin/commitConfiguration: a preset matching the chosen
    /// format, the input, the output (once), 420v buffers, the chosen active format, the connection's frame
    /// rate and mirroring. Returns an error code on failure.
    private func configure(_ device: AVCaptureDevice) -> Int? {
        AVGuard.perform("beginConfiguration") { session.beginConfiguration() }
        defer { AVGuard.perform("commitConfiguration") { session.commitConfiguration() } }

        if let old = input {
            AVGuard.perform("removeInput") { session.removeInput(old) }
            input = nil
            configuredDevice = nil
        }
        let plan = planFormat(for: device)
        selectPreset(matching: plan, device: device)

        var created: AVCaptureDeviceInput?
        if let code = AVGuard.performThrowing("AVCaptureDeviceInput", { created = try AVCaptureDeviceInput(device: device) }) {
            return code
        }
        guard let newInput = created, session.canAddInput(newInput) else {
            Log.camera.error("cannot add the camera input")
            return -1
        }
        // Stored first so the guarded closure only touches actor state (a captured local would count as sent).
        input = newInput
        let added = AVGuard.perform("addInput") {
            if let input { session.addInput(input) }
        }
        guard added else {
            input = nil
            return -1
        }
        configuredDevice = device

        if !outputAdded {
            guard session.canAddOutput(output), AVGuard.perform("addOutput", { session.addOutput(output) }) else {
                Log.camera.error("cannot add the video data output")
                return -1
            }
            outputAdded = true
            AVGuard.perform("alwaysDiscardsLateVideoFrames") { output.alwaysDiscardsLateVideoFrames = true }
            output.setSampleBufferDelegate(delegate, queue: videoQueue)
        }
        configureOutputPixelFormat()
        appliedFormat = apply(plan, to: device)
        configureConnection(appliedFormat)
        return nil
    }

    /// 420v (else 420f) buffers: the native format, no conversion, what Vision reads directly. Never BGRA.
    private func configureOutputPixelFormat() {
        let available = output.availableVideoPixelFormatTypes.map { UInt32($0) }
        guard let pixelFormat = FormatSelector.outputPixelFormat(available: available) else {
            Log.camera.error("neither 420v nor 420f offered by the output; keeping its default")
            outputPixelFormat = nil
            return
        }
        guard pixelFormat != outputPixelFormat else { return }
        let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: pixelFormat)]
        if AVGuard.perform("videoSettings", { output.videoSettings = settings }) { outputPixelFormat = pixelFormat }
    }

    /// The FormatSelector's choice for a device, resolved to its AVFoundation objects.
    private struct FormatPlan {
        var choice: FormatChoice
        var format: AVCaptureDevice.Format
        var range: AVFrameRateRange
    }

    /// What the connection was configured with: the chosen (or kept) format and the frame-rate range used.
    private struct AppliedFormat {
        var choice: FormatChoice
        var format: AVCaptureDevice.Format
        var range: AVFrameRateRange
        /// False when the device's own format was kept.
        var isChosen: Bool
    }

    private func planFormat(for device: AVCaptureDevice) -> FormatPlan? {
        let formats = device.formats
        guard let choice = FormatSelector.choose(
            from: CameraDeviceMapping.formatSnapshots(of: device), targetFPS: configuration.captureFPS,
            minimumWidth: configuration.minimumWidth, minimumHeight: configuration.minimumHeight),
            formats.indices.contains(choice.formatIndex) else { return nil }
        let format = formats[choice.formatIndex]
        let ranges = format.videoSupportedFrameRateRanges
        guard ranges.indices.contains(choice.rangeIndex) else { return nil }
        return FormatPlan(choice: choice, format: format, range: ranges[choice.rangeIndex])
    }

    /// Sets, before the input is added, the session preset with the chosen format's dimensions (else .high).
    /// How macOS combines presets with an explicit activeFormat is undocumented; if the session ever
    /// re-applies its preset, the capture geometry then stays the same. The preset is never changed after
    /// the active format is set.
    private func selectPreset(matching plan: FormatPlan?, device: AVCaptureDevice) {
        var preset = AVCaptureSession.Preset.high
        if let plan {
            let size = CMVideoFormatDescriptionGetDimensions(plan.format.formatDescription)
            let presets: [(width: Int32, height: Int32, preset: AVCaptureSession.Preset)] = [
                (1280, 720, .hd1280x720), (640, 480, .vga640x480), (1920, 1080, .hd1920x1080),
                (960, 540, .qHD960x540), (320, 240, .qvga320x240),
            ]
            if let match = presets.first(where: { $0.width == size.width && $0.height == size.height }),
               device.supportsSessionPreset(match.preset) {
                preset = match.preset
            }
        }
        guard session.sessionPreset != preset, session.canSetSessionPreset(preset) else { return }
        AVGuard.perform("sessionPreset") { session.sessionPreset = preset }
    }

    /// Makes the plan's format the device's active format. The device is shared with other apps, so its
    /// format is left alone while another app uses it, and the configuration lock is released at once.
    private func apply(_ plan: FormatPlan?, to device: AVCaptureDevice) -> AppliedFormat? {
        guard let plan else {
            formatSelection = "kept"
            Log.camera.error("no suitable capture format; keeping the device's own")
            return keptFormat(of: device)
        }
        let applied = AppliedFormat(choice: plan.choice, format: plan.format, range: plan.range, isChosen: true)
        formatSelection = plan.choice.tier.rawValue
        if device.activeFormat == plan.format && !configuration.applyDeviceFrameDuration { return applied }
        if device.isInUseByAnotherApplication {
            formatSelection = "kept"
            Log.camera.info("another app is using the camera; keeping its active format")
            return keptFormat(of: device)
        }
        guard setActiveFormat(plan.format, of: device, duration: plan.choice.duration, range: plan.range) else {
            formatSelection = "kept"
            return keptFormat(of: device)
        }
        return applied
    }

    /// Locks, sets the format (and, if configured, the device frame durations) and unlocks at once.
    private func setActiveFormat(_ format: AVCaptureDevice.Format, of device: AVCaptureDevice, duration: FrameDurationChoice,
                                 range: AVFrameRateRange) -> Bool {
        if let code = AVGuard.performThrowing("lockForConfiguration", { try device.lockForConfiguration() }) {
            Log.camera.error("could not lock the camera for configuration (\(code)); keeping its format")
            return false
        }
        defer { AVGuard.perform("unlockForConfiguration") { device.unlockForConfiguration() } }
        guard AVGuard.perform("activeFormat", { device.activeFormat = format }) else { return false }
        if configuration.applyDeviceFrameDuration {
            // Max duration first, so min never exceeds max in between.
            let frameDuration = CameraDeviceMapping.frameDuration(duration, in: range)
            AVGuard.perform("activeVideoMaxFrameDuration") { device.activeVideoMaxFrameDuration = frameDuration }
            AVGuard.perform("activeVideoMinFrameDuration") { device.activeVideoMinFrameDuration = frameDuration }
        }
        return true
    }

    /// The connection rate for the device's current active format, when it is kept.
    private func keptFormat(of device: AVCaptureDevice) -> AppliedFormat? {
        let active = device.activeFormat
        let snapshot = CameraDeviceMapping.snapshot(of: active, index: 0)
        let ranges = active.videoSupportedFrameRateRanges
        guard let choice = FormatSelector.choose(from: [snapshot], targetFPS: configuration.captureFPS, minimumWidth: 0, minimumHeight: 0),
              ranges.indices.contains(choice.rangeIndex) else { return nil }
        return AppliedFormat(choice: choice, format: active, range: ranges[choice.rangeIndex], isChosen: false)
    }

    /// If starting the session replaced the chosen format (undocumented preset interplay on macOS), sets it
    /// once more, unless another app is using the camera (then its format wins). Logged either way.
    private func reapplyFormatIfReset(_ device: AVCaptureDevice) {
        guard let applied = appliedFormat, applied.isChosen, device.activeFormat != applied.format else { return }
        guard !device.isInUseByAnotherApplication else {
            Log.camera.info("active format differs from the chosen one while another app uses the camera; keeping it")
            return
        }
        // VERIFY: whether this ever fires on this Mac (session preset vs activeFormat on macOS).
        Log.camera.info("the session replaced the chosen format at start; setting it again")
        AVGuard.perform("beginConfiguration") { session.beginConfiguration() }
        defer { AVGuard.perform("commitConfiguration") { session.commitConfiguration() } }
        if setActiveFormat(applied.format, of: device, duration: applied.choice.duration, range: applied.range) {
            configureConnection(applied)
        }
    }

    /// Caps the delivered rate at the connection (the macOS mechanism; device-level durations are unreliable
    /// under presets and shared with other apps) and pins the buffers unmirrored.
    private func configureConnection(_ applied: AppliedFormat?) {
        guard let connection = output.connection(with: .video) else {
            Log.camera.error("the video data output has no connection")
            return
        }
        captureFPS = nil
        if let applied, connection.isVideoMinFrameDurationSupported {
            let duration = CameraDeviceMapping.frameDuration(applied.choice.duration, in: applied.range)
            if AVGuard.perform("videoMinFrameDuration", { connection.videoMinFrameDuration = duration }) {
                captureFPS = applied.choice.captureFPS
            }
        }
        if connection.isVideoMirroringSupported {
            // Auto-adjust must be off before isVideoMirrored may be set (otherwise AVFoundation throws).
            AVGuard.perform("mirroring") {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
    }

    /// Reads back what is actually configured, logs it and publishes it as the capture format.
    private func readBack(_ device: AVCaptureDevice) {
        let active = device.activeFormat
        lastReadBackFormat = active
        let snapshot = CameraDeviceMapping.snapshot(of: active, index: 0)
        let connection = output.connection(with: .video)
        let ranges = snapshot.frameRateRanges
        let info = CaptureFormatInfo(
            width: snapshot.width, height: snapshot.height, devicePixelFormat: FourCC.string(snapshot.pixelFormat),
            outputPixelFormat: outputPixelFormat.map(FourCC.string),
            minFPS: ranges.map(\.minFPS).min() ?? 0, maxFPS: ranges.map(\.maxFPS).max() ?? 0,
            captureFPS: captureFPS ?? ranges.map(\.maxFPS).max() ?? 0, selection: formatSelection,
            videoMirrored: connection?.isVideoMirrored ?? false)
        shared.setFormat(info)
        let clockIsHost = session.synchronizationClock.map { CFEqual($0, CMClockGetHostTimeClock()) } ?? false
        Log.camera.info("""
            capture format \(info.width)x\(info.height) \(info.devicePixelFormat, privacy: .public) \
            -> \(info.outputPixelFormat ?? "default", privacy: .public), \(info.captureFPS) fps (\(info.selection, privacy: .public)); \
            device frame duration \(device.activeVideoMinFrameDuration.seconds)-\(device.activeVideoMaxFrameDuration.seconds) s, \
            connection min \(connection?.videoMinFrameDuration.seconds ?? 0) s, mirrored \(info.videoMirrored), \
            sync clock is host clock \(clockIsHost)
            """)
    }

    // MARK: - Status and timer

    private func publishStatus() {
        let effects = shared.effects
        let status = CameraStatus(
            state: machine.state, authorization: machine.authorization, device: resolvedInfo,
            preferredUniqueID: preferredUniqueID, isUsingFallbackDevice: usingFallback, isSessionRunning: session.isRunning,
            retryAt: machine.retryAt, consecutiveFailures: machine.consecutiveFailures, lastFailure: machine.lastFailure,
            centerStageActive: effects.centerStage, reactionEffectInProgress: effects.reaction,
            inUseByAnotherApplication: machine.device.inUseByAnotherApplication, targetFPS: machine.targetFPS)
        shared.publish(status: status)
        if status.state != lastLoggedState {
            lastLoggedState = status.state
            Log.camera.info("camera state: \(status.state.description, privacy: .public)")
        }
    }

    /// A 0.5 s repeating timer on the session queue while the machine has watchdogs or retries pending.
    private func updateTimer() {
        if machine.needsTicks {
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(50))
            source.setEventHandler { [weak self] in
                self?.runOnQueue { $0.tick() }
            }
            source.resume()
            timer = source
        } else if let source = timer {
            source.cancel()
            timer = nil
        }
    }

    private func currentAuthorization() -> CameraAuthorization {
        CameraDeviceMapping.authorization(AVCaptureDevice.authorizationStatus(for: .video))
    }
}

/// Block-based NotificationCenter observers, removed when this object is released (with its CameraSession).
private final class NotificationObservers {
    private var tokens: [any NSObjectProtocol] = []

    func add(_ token: any NSObjectProtocol) { tokens.append(token) }

    deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
}
