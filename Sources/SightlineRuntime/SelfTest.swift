import AppKit
import CoreGraphics
import Foundation
import IOKit
import IOKit.hidsystem
import notify
import SightlineCore
import SightlinePlatform

/// Command-line self-tests for verifying the installed app on real hardware without the UI. They run under
/// Sightline's own identity (so its Camera/Accessibility permissions apply) and write numbers-only JSON to
/// the data folder's `selftest/` directory:
///
///   open -n -W /Applications/Sightline.app --args --selftest <name> [value]
///
/// Names: topology, uc, idle, ax, camera <seconds>, focus <rounds>.
@MainActor
public enum SelfTest {
    public static func requested(_ arguments: [String]) -> (name: String, value: String?)? {
        guard let i = arguments.firstIndex(of: "--selftest"), i + 1 < arguments.count else { return nil }
        return (arguments[i + 1], i + 2 < arguments.count ? arguments[i + 2] : nil)
    }

    /// Runs the self-test and terminates the app.
    public static func run(name: String, value: String?) {
        let data = (try? DataDirectory.applicationSupport(bundleID: AppAssembly.bundleID))
            ?? DataDirectory(url: FileManager.default.temporaryDirectory)
        let folder = data.url.appendingPathComponent("selftest", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func finish(_ result: [String: Any]) {
            var r = result
            r["test"] = name
            r["finishedUptime"] = ProcessInfo.processInfo.systemUptime
            if let json = try? JSONSerialization.data(withJSONObject: r, options: [.prettyPrinted, .sortedKeys]) {
                try? json.write(to: folder.appendingPathComponent("\(name).json"), options: .atomic)
            }
            NSApp.terminate(nil)
        }
        switch name {
        case "topology":
            let topology = DisplayTopology()
            topology.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let layout = topology.layout
                finish([
                    "separateSpaces": topology.separateSpaces,
                    "displays": layout.displays.map { d in
                        ["name": d.name, "uuid": d.key.uuid, "frame": [d.frame.minX, d.frame.minY, d.frame.width, d.frame.height],
                         "visible": [d.visibleFrame.minX, d.visibleFrame.minY, d.visibleFrame.width, d.visibleFrame.height],
                         "builtin": d.isBuiltin, "main": d.isMain, "scale": d.scale] as [String: Any]
                    },
                    "sharedEdges": layout.displays.flatMap { d in layout.sharedEdges(of: d.key).map { "\(d.name) \($0.side.rawValue) → \(layout.display($0.neighbor)?.name ?? "?")" } },
                    "stageManager": StageManagerMonitor.isEnabled(),
                    "lidClosed": ClamshellMonitor.isLidClosed() as Any,
                ])
            }
        case "uc":
            let signals = SystemSignals(remoteSignalPreviouslyValidated: RemoteInputMemory.currentBuildVerified)
            signals.remoteInput.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let status = signals.remoteInput.status
                finish([
                    "rawBits": status.rawBits, "keyboardRemote": status.state.keyboardRemote, "pointerRemote": status.state.pointerRemote,
                    "signal": status.signal.rawValue, "assertionPresent": status.activityAssertionPresent as Any,
                    "osBuild": RemoteInputMemory.currentBuild, "buildVerified": RemoteInputMemory.currentBuildVerified,
                ])
            }
        case "idle":
            let now = ProcessInfo.processInfo.systemUptime
            finish([
                "secondsSinceKeyDown": CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown),
                "secondsSinceMouseMoved": CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved),
                "inputMonitoringGranted": Permissions.inputMonitoringGranted(),
                "accessibilityTrusted": Permissions.accessibilityTrusted(),
                "cameraAuthorization": Permissions.cameraAuthorization().rawValue,
                "uptime": now,
            ])
        case "ax":
            Task {
                let report = AXDump.environmentReport()
                let executor = AXExecutor()
                let dump = await AXDump.run(AXDumpOptions(), on: executor)
                finish(["trusted": Permissions.accessibilityTrusted(), "environment": report, "frontmostTree": dump])
            }
        case "camera":
            runCamera(seconds: Double(value ?? "") ?? 10, finish: finish)
        case "focus":
            runFocus(rounds: Int(value ?? "") ?? 2, finish: finish)
        case "ucpush":
            runUniversalControlPush(finish: finish)
        case "ucreturn":
            runUniversalControlReturn(finish: finish)
        default:
            finish(["error": "unknown self-test \(name)"])
        }
    }

    /// Runs the camera and Vision for a while and reports rate, detection, head-pose noise, eye readings and CPU.
    private static func runCamera(seconds: Double, finish: @escaping @MainActor ([String: Any]) -> Void) {
        let controller = CameraController()
        let collected = Collected()
        let cpuStart = CPUMeter.processCPUSeconds()
        let wallStart = ProcessInfo.processInfo.systemUptime
        controller.onObservation = { observation in collected.add(observation) }
        controller.start(preferredUniqueID: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            let status = controller.status
            let stats = controller.stats
            controller.stop()
            let cpu = (CPUMeter.processCPUSeconds() - cpuStart) / max(ProcessInfo.processInfo.systemUptime - wallStart, 1e-3) * 100
            var result = collected.summary()
            result["cameraState"] = status.state.description
            result["authorization"] = status.authorization.rawValue
            result["device"] = status.device?.name ?? "none"
            result["format"] = stats.format.map { "\($0.width)x\($0.height) \($0.devicePixelFormat) captureFPS \($0.captureFPS) (\($0.selection))" } ?? "none"
            result["processedFPS"] = stats.processedFPS
            result["deliveredFPS"] = stats.deliveredFPS
            result["droppedFrames"] = stats.droppedFrames
            result["averageProcessingMs"] = stats.averageProcessingMs
            result["averageLatencyMs"] = stats.averageLatencyMs
            result["meanLuma"] = stats.meanLuma as Any
            result["processCPUPercentIncludingStartup"] = cpu
            result["seconds"] = seconds
            finish(result)
        }
    }

    /// Experiment: can Sightline hand the pointer to the other Mac by pushing against Universal Control's
    /// linked edge (top of the built-in display)? Tries posted CGEvents, then the legacy IOHIDPostEvent path.
    /// Moves the pointer.
    private static func runUniversalControlPush(finish: @escaping @MainActor ([String: Any]) -> Void) {
        func state() -> UInt64 {
            var token: Int32 = 0
            guard notify_register_check("user.uid.\(getuid()).com.apple.universalcontrol.inputstate", &token) == NOTIFY_STATUS_OK else { return 999 }
            defer { notify_cancel(token) }
            var value: UInt64 = 0
            notify_get_state(token, &value)
            return value
        }
        func pointer() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }
        var log: [String] = []
        let start = pointer()
        log.append("start uc=\(state()) pointer=\(start)")
        Task { @MainActor in
            // A: CGEvents posted at the HID tap, moving up against the top edge.
            CGWarpMouseCursorPosition(CGPoint(x: 900, y: 4))
            CGAssociateMouseAndMouseCursorPosition(1)
            try? await Task.sleep(nanoseconds: 150_000_000)
            for source in [CGEventSource(stateID: .hidSystemState), CGEventSource(stateID: .combinedSessionState)] {
                for _ in 0..<8 {
                    if let e = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 900, y: 0), mouseButton: .left) {
                        e.setIntegerValueField(.mouseEventDeltaY, value: -12)
                        e.post(tap: .cghidEventTap)
                    }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
                log.append("A(cgevent \(source == nil ? "nil" : "src")) uc=\(state()) pointer=\(pointer())")
                if state() & 2 != 0 { break }
            }
            // B: legacy IOHIDPostEvent relative moves.
            if state() & 2 == 0 {
                CGWarpMouseCursorPosition(CGPoint(x: 900, y: 4))
                try? await Task.sleep(nanoseconds: 150_000_000)
                let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
                var connect: io_connect_t = 0
                let open = IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect)
                log.append("B open=\(open)")
                if open == KERN_SUCCESS {
                    for _ in 0..<8 {
                        var data = NXEventData()
                        data.mouseMove.dx = 0
                        data.mouseMove.dy = -12
                        let r = IOHIDPostEvent(connect, UInt32(NX_MOUSEMOVED), IOGPoint(x: 900, y: 0), &data, UInt32(kNXEventDataVersion), 0,
                                               IOOptionBits(kIOHIDSetRelativeCursorPosition))
                        if r != KERN_SUCCESS { log.append("B post=\(r)"); break }
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    IOServiceClose(connect)
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
                log.append("B(IOHIDPostEvent) uc=\(state()) pointer=\(pointer())")
            }
            let crossed = state() & 2 != 0
            if !crossed { CGWarpMouseCursorPosition(start) }
            finish(["crossedToOtherMac": crossed, "log": log])
        }
    }

    /// Experiment: after handing the pointer to the other Mac, can Sightline bring it back? Tries a local warp,
    /// then posted downward motion, then IOHIDPostEvent. Moves the pointer.
    private static func runUniversalControlReturn(finish: @escaping @MainActor ([String: Any]) -> Void) {
        func state() -> UInt64 {
            var token: Int32 = 0
            guard notify_register_check("user.uid.\(getuid()).com.apple.universalcontrol.inputstate", &token) == NOTIFY_STATUS_OK else { return 999 }
            defer { notify_cancel(token) }
            var value: UInt64 = 0
            notify_get_state(token, &value)
            return value
        }
        func pointer() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }
        func push(dy: Int64, at point: CGPoint) async {
            let source = CGEventSource(stateID: .hidSystemState)
            for _ in 0..<8 {
                if let e = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
                    e.setIntegerValueField(.mouseEventDeltaY, value: dy)
                    e.post(tap: .cghidEventTap)
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        var log: [String] = []
        let start = pointer()
        Task { @MainActor in
            CGWarpMouseCursorPosition(CGPoint(x: 900, y: 4))
            CGAssociateMouseAndMouseCursorPosition(1)
            try? await Task.sleep(nanoseconds: 150_000_000)
            let t0 = ProcessInfo.processInfo.systemUptime
            await push(dy: -12, at: CGPoint(x: 900, y: 0))
            try? await Task.sleep(nanoseconds: 250_000_000)
            log.append("push up: uc=\(state()) pointer=\(pointer()) after \(Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)) ms")
            guard state() & 2 != 0 else {
                finish(["pushWorked": false, "log": log])
                return
            }
            // R1: plain local warp.
            CGWarpMouseCursorPosition(CGPoint(x: 900, y: 600))
            try? await Task.sleep(nanoseconds: 400_000_000)
            log.append("R1 warp: uc=\(state()) pointer=\(pointer())")
            // R2: posted downward motion (the remote pointer would move down toward the shared edge).
            if state() & 2 != 0 {
                for _ in 0..<4 {
                    await push(dy: 40, at: pointer())
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if state() & 2 == 0 { break }
                }
                log.append("R2 posted down: uc=\(state()) pointer=\(pointer())")
            }
            let back = state() & 2 == 0
            if back { CGWarpMouseCursorPosition(start) }
            finish(["pushWorked": true, "returned": back, "log": log])
        }
    }

    /// Focuses each display in turn and reports what happened. Moves your windows and pointer.
    private static func runFocus(rounds: Int, finish: @escaping @MainActor ([String: Any]) -> Void) {
        let topology = DisplayTopology()
        topology.start()
        let signals = SystemSignals(remoteSignalPreviouslyValidated: RemoteInputMemory.currentBuildVerified)
        signals.remoteInput.start()
        let platform = FocusPlatform(isInputRemote: { signals.checkRemoteInputNow().isRemote }, layout: topology.layoutProvider)
        platform.start()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            var results: [[String: Any]] = []
            let layout = topology.layout
            for round in 0..<rounds {
                for display in layout.displays {
                    let before = platform.focusSnapshot()
                    let r = await platform.execute(.focusDisplay(display.key, preferredWindow: nil), layout: layout)
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    let after = platform.focusSnapshot()
                    results.append([
                        "round": round, "target": display.name, "succeeded": r.succeeded, "backend": r.backend.rawValue,
                        "attempts": r.attempts, "latencyMs": Int(r.latency * 1000), "failure": r.failureReason ?? "",
                        "focusedBefore": before.focusedDisplay.flatMap { layout.display($0)?.name } ?? "none",
                        "focusedAfter": after.focusedDisplay.flatMap { layout.display($0)?.name } ?? "none",
                        "focusedAppAfter": after.focusedWindow?.bundleID ?? "none",
                    ])
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            finish(["trusted": Permissions.accessibilityTrusted(), "results": results,
                    "privateSymbols": platform.privateSymbolAvailability.mapValues { $0 }])
        }
    }
}

/// Thread-safe accumulator for the camera self-test (called on the video queue).
private final class Collected: @unchecked Sendable {
    // Confinement: every access takes `lock`.
    private let lock = NSLock()
    private var frames = 0
    private var withFace = 0
    private var multiFace = 0
    private var yaw: [Double] = []
    private var pitch: [Double] = []
    private var eyeH: [Double] = []
    private var eyeV: [Double] = []
    private var eyeQuality: [Double] = []
    private var faceWidth: [Double] = []
    private var blinks = 0
    private var blink = BlinkDetector()

    func add(_ observation: FrameObservation) {
        lock.lock()
        defer { lock.unlock() }
        frames += 1
        guard let face = observation.faces.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return }
        withFace += 1
        if observation.faces.count > 1 { multiFace += 1 }
        guard let f = FeatureExtractor.features(for: face, t: observation.t, imageWidth: observation.imageWidth, imageHeight: observation.imageHeight) else { return }
        if blink.update(openness: f.eyeOpenness, eyesMeasured: f.eyeQuality > 0) { blinks += 1; return }
        yaw.append(f.yaw)
        pitch.append(f.pitch)
        eyeH.append(f.eyeH)
        eyeV.append(f.eyeV)
        eyeQuality.append(f.eyeQuality)
        faceWidth.append(f.faceWidth)
    }

    func summary() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        func deg(_ x: Double) -> Double { x * 180 / .pi }
        // Frame-to-frame jitter (std of first differences / √2) estimates measurement noise even if the head moves slowly.
        func jitter(_ xs: [Double]) -> Double {
            guard xs.count > 2 else { return .nan }
            let d = zip(xs.dropFirst(), xs).map { $0 - $1 }
            return Stats.standardDeviation(d) / 2.0.squareRoot()
        }
        return [
            "frames": frames, "framesWithFace": withFace, "framesWithSeveralFaces": multiFace, "blinkFrames": blinks,
            "yawMeanDeg": deg(Stats.mean(yaw)), "pitchMeanDeg": deg(Stats.mean(pitch)),
            "yawStdDeg": deg(Stats.standardDeviation(yaw)), "pitchStdDeg": deg(Stats.standardDeviation(pitch)),
            "yawJitterDeg": deg(jitter(yaw)), "pitchJitterDeg": deg(jitter(pitch)),
            "eyeHMean": Stats.mean(eyeH), "eyeVMean": Stats.mean(eyeV),
            "eyeHJitter": jitter(eyeH), "eyeVJitter": jitter(eyeV),
            "eyeQualityMean": Stats.mean(eyeQuality), "faceWidthMean": Stats.mean(faceWidth),
        ]
    }
}
