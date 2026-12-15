import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

// MARK: - Frame gate

/// Frame timestamps from a source at `fps`, starting at `start`, with a deterministic jitter of up to `jitter` s.
private func frameTimes(fps: Double, seconds: Double, start: Timestamp = 1000, jitter: Double = 0) -> [Timestamp] {
    let count = Int((seconds * fps).rounded())
    return (0..<count).map { i in start + Double(i) / fps + jitter * sin(Double(i) * 1.7) }
}

private func accepted(_ times: [Timestamp], gate: inout FrameGate) -> [Timestamp] {
    times.filter { gate.shouldAccept($0) }
}

private func intervals(_ times: [Timestamp]) -> [Double] {
    zip(times.dropFirst(), times).map { $0 - $1 }
}

@Suite("Camera: frame gate")
struct FrameGateTests {
    @Test(arguments: [30.0, 25.0, 24.0])
    func passesFifteenFromFasterSources(sourceFPS: Double) {
        var gate = FrameGate(targetFPS: 15)
        let passed = accepted(frameTimes(fps: sourceFPS, seconds: 10), gate: &gate)
        #expect((149...151).contains(passed.count), "\(passed.count) frames from \(sourceFPS) fps")
        // Never two frames of the same interval: no gap shorter than one source frame.
        #expect(intervals(passed).allSatisfy { $0 >= 1 / sourceFPS - 1e-9 })
        // And never a hole of more than two target intervals.
        #expect(intervals(passed).allSatisfy { $0 <= 2 / 15.0 })
    }

    @Test func thirtyWithJitterStillGivesFifteen() {
        var gate = FrameGate(targetFPS: 15)
        let passed = accepted(frameTimes(fps: 30, seconds: 10, jitter: 0.004), gate: &gate)
        #expect((148...152).contains(passed.count))
    }

    @Test func fifteenSourcePassesEveryFrameDespiteJitter() {
        var gate = FrameGate(targetFPS: 15)
        let times = frameTimes(fps: 15, seconds: 10, jitter: 0.003)
        #expect(accepted(times, gate: &gate).count == times.count)
    }

    @Test(arguments: [15.0, 30.0, 25.0])
    func idleRateIsFive(sourceFPS: Double) {
        var gate = FrameGate(targetFPS: 5)
        let passed = accepted(frameTimes(fps: sourceFPS, seconds: 10), gate: &gate)
        #expect((49...51).contains(passed.count), "\(passed.count) frames from \(sourceFPS) fps")
    }

    @Test func raisingTheTargetTakesEffectWithinTwoFrames() throws {
        var gate = FrameGate(targetFPS: 5)
        let times = frameTimes(fps: 30, seconds: 6)
        let switchAt = 1003.0
        var afterSwitch: [Timestamp] = []
        for t in times {
            if t >= switchAt && gate.targetFPS == 5 { gate.setTargetFPS(15) }
            if gate.shouldAccept(t) && t >= switchAt { afterSwitch.append(t) }
        }
        let first = try #require(afterSwitch.first)
        #expect(first - switchAt <= 2 / 30.0 + 1e-9)
        // Three seconds at 15 fps afterwards.
        #expect((44...46).contains(afterSwitch.count))
    }

    @Test func loweringTheTargetTakesEffectAtOnce() {
        var gate = FrameGate(targetFPS: 15)
        _ = accepted(frameTimes(fps: 30, seconds: 2), gate: &gate)
        gate.setTargetFPS(5)
        let passed = accepted(frameTimes(fps: 30, seconds: 4, start: 1002), gate: &gate)
        #expect((19...21).contains(passed.count))
        #expect(intervals(passed).allSatisfy { $0 >= 0.15 - 1e-9 })
    }

    @Test func noBurstAfterAGap() {
        var gate = FrameGate(targetFPS: 15)
        var times = frameTimes(fps: 30, seconds: 1)
        times += frameTimes(fps: 30, seconds: 1, start: 1002)  // one second without frames
        let passed = accepted(times, gate: &gate)
        #expect(intervals(passed).allSatisfy { $0 >= 1 / 30.0 - 1e-9 })
        let afterGap = passed.filter { $0 >= 1002 }
        #expect(intervals(afterGap).allSatisfy { $0 >= 0.05 - 1e-9 })
        #expect((14...16).contains(afterGap.count))
    }

    @Test func slowerSourcePassesEverything() {
        var gate = FrameGate(targetFPS: 15)
        let times = frameTimes(fps: 10, seconds: 5)
        #expect(accepted(times, gate: &gate).count == times.count)
    }

    @Test func staleBackwardAndInvalidTimestamps() {
        var gate = FrameGate(targetFPS: 15)
        // 999.9: slightly older, a stale frame, dropped. 990: far older, a new timeline starts.
        let decisions = [1000, 999.9, .nan, 990, 990.01, 990 + 1 / 15.0].map { gate.shouldAccept($0) }
        #expect(decisions == [true, false, false, true, false, true])
        #expect(gate.acceptedCount == 3)
        #expect(gate.rejectedCount == 3)
    }

    @Test func targetIsClamped() {
        #expect(FrameGate(targetFPS: 0).targetFPS == 1)
        #expect(FrameGate(targetFPS: 500).targetFPS == 60)
        #expect(FrameGate(targetFPS: .nan).targetFPS == 15)
    }
}

@Suite("Camera: rate meter")
struct RateMeterTests {
    @Test func measuresSteadyRateAndDecaysToZero() {
        var meter = RateMeter(window: 2)
        for t in frameTimes(fps: 15, seconds: 3) { meter.record(t) }
        let last = 1000 + 3 - 1 / 15.0
        #expect(abs(meter.rate(at: last) - 15) < 0.01)
        #expect(meter.rate(at: last + 2.5) == 0)
    }

    @Test func boundedByCapacity() {
        var meter = RateMeter(window: 10, capacity: 16)
        for t in frameTimes(fps: 30, seconds: 5) { meter.record(t) }
        #expect(abs(meter.rate(at: 1005) - 30) < 0.01)
    }
}

// MARK: - Format selection

private let v420 = FourCC.yuv420VideoRange
private let f420 = FourCC.yuv420FullRange

private func format(_ index: Int, _ w: Int, _ h: Int, _ pixelFormat: UInt32 = FourCC.yuv420VideoRange,
                    _ ranges: [(Double, Double)] = [(15, 30)]) -> CameraFormatSnapshot {
    CameraFormatSnapshot(index: index, width: w, height: h, pixelFormat: pixelFormat,
                         frameRateRanges: ranges.map { CameraFrameRateRange(minFPS: $0.0, maxFPS: $0.1) })
}

/// This Mac's built-in "FaceTime HD Camera" as probed (research camera-2): 7 formats, all 420v, 15-30 fps.
private let faceTimeHD: [CameraFormatSnapshot] = [
    format(0, 1920, 1080), format(1, 1280, 720), format(2, 1080, 1920), format(3, 1760, 1328),
    format(4, 640, 480), format(5, 1328, 1760), format(6, 1552, 1552),
]

private func discrete(_ rates: [Double]) -> [(Double, Double)] { rates.map { ($0, $0) } }

@Suite("Camera: format selection")
struct FormatSelectorTests {
    @Test func faceTimeHDGetsNative720pAtFifteen() throws {
        let choice = try #require(FormatSelector.choose(from: faceTimeHD))
        #expect(choice.formatIndex == 1)
        #expect(choice.rangeIndex == 0)
        #expect(choice.tier == .preferred)
        #expect(choice.captureFPS == 15)
        #expect(choice.duration == .rangeMinimumRate)
    }

    @Test func smallestQualifyingFormatThenSubtype() throws {
        let formats = [format(0, 1920, 1080), format(1, 1280, 720, FourCC.yuv422), format(2, 1280, 960, f420)]
        #expect(try #require(FormatSelector.choose(from: formats)).formatIndex == 1)
        let sameSize = [format(0, 1280, 720, f420), format(1, 1280, 720, FourCC.yuv422YUVS), format(2, 1280, 720, v420)]
        #expect(try #require(FormatSelector.choose(from: sameSize)).formatIndex == 2)
    }

    @Test func prefersTheNarrowestRangeAroundTheTarget() throws {
        let formats = [format(0, 1280, 720, v420, [(5, 30), (15, 15), (1, 60)])]
        let choice = try #require(FormatSelector.choose(from: formats))
        #expect(choice.rangeIndex == 1)
        #expect(choice.duration == .rangeMinimumRate)
    }

    @Test func toleratesRateNoiseAndUsesTheRangesOwnBound() throws {
        let formats = [format(0, 1280, 720, v420, [(14.99985, 30.00008)])]
        let choice = try #require(FormatSelector.choose(from: formats))
        #expect(choice.tier == .preferred)
        #expect(choice.duration == .rangeMinimumRate)
        #expect(choice.captureFPS == 14.99985)
    }

    @Test func exactRateInsideARange() throws {
        let choice = try #require(FormatSelector.choose(from: [format(0, 1280, 720, v420, [(5, 30)])], targetFPS: 12))
        #expect(choice.duration == .exact(12))
        #expect(choice.captureFPS == 12)
    }

    @Test func lowestRateAboveTheTargetWhenNoRangeContainsIt() throws {
        let formats = [
            format(0, 1920, 1080, FourCC.yuv422YUVS, discrete([30, 24])),
            format(1, 1280, 720, FourCC.yuv422YUVS, discrete([30, 24, 20])),
        ]
        let choice = try #require(FormatSelector.choose(from: formats))
        #expect(choice.tier == .lowestRateAboveTarget)
        #expect(choice.formatIndex == 1)
        #expect(choice.captureFPS == 20)
    }

    @Test func usbTwoWebcamFallsBackTo640x480BeforeMJPEG() throws {
        // A typical USB 2 webcam: uncompressed HD is bandwidth-limited to 10 fps, HD at 15+ only as MJPEG.
        let formats = [
            format(0, 640, 480, FourCC.yuv422, discrete([30, 24, 20, 15, 10, 7.5, 5])),
            format(1, 1280, 720, FourCC.yuv422, discrete([10, 7.5, 5])),
            format(2, 1920, 1080, FourCC.yuv422, discrete([5])),
            format(3, 1280, 720, FourCC.mjpegOpenDML, discrete([30, 24, 20, 15])),
            format(4, 320, 240, FourCC.yuv422, discrete([30, 15])),
        ]
        let choice = try #require(FormatSelector.choose(from: formats))
        #expect(choice.tier == .smallResolution)
        #expect(choice.formatIndex == 0)
        #expect(choice.rangeIndex == 3)
        #expect(choice.captureFPS == 15)
    }

    @Test func mjpegIsTheLastResortBeforeBestEffort() throws {
        let formats = [
            format(0, 1920, 1080, FourCC.mjpegOpenDML, [(15, 30)]),
            format(1, 1280, 720, FourCC.mjpegOpenDML, [(15, 30)]),
            format(2, 640, 480, FourCC.mjpegOpenDML, [(15, 30)]),
        ]
        let choice = try #require(FormatSelector.choose(from: formats))
        #expect(choice.tier == .compressed)
        #expect(choice.formatIndex == 1)
    }

    @Test func bestEffortTakesTheFastestFormat() throws {
        let formats = [format(0, 1280, 720, v420, [(5, 10)]), format(1, 1920, 1080, v420, [(1, 7)])]
        let choice = try #require(FormatSelector.choose(from: formats))
        #expect(choice.tier == .bestEffort)
        #expect(choice.formatIndex == 0)
        #expect(choice.captureFPS == 10)
        #expect(choice.duration == .rangeMaximumRate)
    }

    @Test func noLandscapeFormatKeepsTheDefault() {
        #expect(FormatSelector.choose(from: [format(0, 1080, 1920), format(1, 1552, 1552)]) == nil)
        #expect(FormatSelector.choose(from: []) == nil)
    }

    @Test func outputPixelFormatPrefers420v() {
        let bgra: UInt32 = 0x4247_5241
        #expect(FormatSelector.outputPixelFormat(available: [bgra, f420, v420]) == v420)
        #expect(FormatSelector.outputPixelFormat(available: [bgra, f420]) == f420)
        #expect(FormatSelector.outputPixelFormat(available: [bgra]) == nil)
    }

    @Test func fourCCRoundTrip() {
        #expect(FourCC.string(FourCC.yuv420VideoRange) == "420v")
        #expect(FourCC.code("2vuy") == FourCC.yuv422)
        #expect(FourCC.code("dmb1") == FourCC.mjpegOpenDML)
        #expect(FourCC.code("toolong") == nil)
        #expect(FourCC.string(0x0102_0304) == "0x01020304")
    }
}

// MARK: - Device resolution

private let builtInCam = CameraDeviceInfo(uniqueID: "BUILTIN-UUID", modelID: "FaceTime HD Camera", name: "FaceTime HD Camera", kind: .builtIn)
private let usbCam = CameraDeviceInfo(uniqueID: "0x1100046d085c", modelID: "UVC Camera VendorID_1133 ProductID_2140", name: "C922 Pro Stream Webcam", kind: .external)
private let phoneCam = CameraDeviceInfo(uniqueID: "PHONE-UUID", modelID: "iPhone15,3", name: "iPhone Camera", kind: .continuity)

@Suite("Camera: device resolution")
struct CameraDeviceResolverTests {
    @Test func preferredCameraWins() {
        let r = CameraDeviceResolver.resolve(preferredUniqueID: usbCam.uniqueID, devices: [builtInCam, usbCam])
        #expect(r == .use(usbCam, isFallback: false))
    }

    @Test func noPreferenceMeansBuiltIn() {
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: nil, devices: [phoneCam, builtInCam]) == .use(builtInCam, isFallback: false))
    }

    @Test func missingPreferredFallsBackToBuiltInOnlyWhenAllowed() {
        let devices = [builtInCam, phoneCam]
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: usbCam.uniqueID, devices: devices) == .use(builtInCam, isFallback: true))
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: usbCam.uniqueID, devices: devices, fallbackToBuiltIn: false)
            == .unavailable(.missing))
        // Never falls back to a camera that is not built-in.
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: usbCam.uniqueID, devices: [phoneCam]) == .unavailable(.missing))
    }

    @Test func closedLidNeverMovesToAnotherCamera() {
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: nil, devices: [usbCam], lidClosed: true) == .unavailable(.lidClosed))
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: builtInCam.uniqueID, devices: [usbCam], lidClosed: true,
                                             knownBuiltInIDs: [builtInCam.uniqueID]) == .unavailable(.lidClosed))
        // Lid open on a Mac without a built-in camera: the first camera.
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: nil, devices: [usbCam, phoneCam]) == .use(usbCam, isFallback: false))
    }

    @Test func noCamerasAtAll() {
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: nil, devices: []) == .unavailable(.noCameras))
        #expect(CameraDeviceResolver.resolve(preferredUniqueID: usbCam.uniqueID, devices: []) == .unavailable(.noCameras))
    }

    @Test func duplicatesAreIgnored() {
        #expect(CameraDeviceResolver.deduplicated([builtInCam, usbCam, builtInCam]) == [builtInCam, usbCam])
    }
}

// MARK: - Availability state machine

/// Plays the platform for the availability machine: executes actions, delivers frames at 15 fps while the
/// session runs, and ticks the machine every frame. Time is an exact frame index, so watchdog deadlines that
/// fall on whole seconds are hit exactly.
private struct CameraSim {
    var machine: CameraAvailability
    private(set) var frameIndex = 0
    var now: Timestamp { 100 + Double(frameIndex) / 15 }
    var sessionRunning = false
    var startsSucceed = true
    var startFailureCode: Int?
    var deliverFrames = true
    var black = false
    private(set) var framesThisRun = 0
    private(set) var lastFrameAt: Timestamp?
    private(set) var starts: [(t: Timestamp, attempt: Int)] = []
    private(set) var stops: [Timestamp] = []

    init(ready: Bool = true) {
        machine = CameraAvailability()
        if ready {
            apply(machine.setAuthorization(.authorized, at: now))
            apply(machine.setDevice(.present, at: now))
            apply(machine.setWanted(true, at: now))
        }
    }

    var state: CameraState { machine.state }

    mutating func apply(_ actions: [CameraAction]) {
        var pending = actions
        while !pending.isEmpty {
            switch pending.removeFirst() {
            case .stopSession:
                sessionRunning = false
                stops.append(now)
            case .startSession(let attempt):
                starts.append((now, attempt))
                framesThisRun = 0
                lastFrameAt = nil
                sessionRunning = startsSucceed
                let event: CameraSessionEvent = startsSucceed ? .started(running: true) : .startFailed(code: startFailureCode)
                pending += machine.handle(event, at: now)
            }
        }
    }

    /// Advances by `seconds`, rounded to whole frames.
    mutating func advance(_ seconds: Double) {
        for _ in 0..<Int((seconds * 15).rounded()) {
            frameIndex += 1
            if sessionRunning && deliverFrames {
                framesThisRun += 1
                lastFrameAt = now
            }
            let health = CameraFrameHealth(framesThisRun: framesThisRun, lastFrameAt: lastFrameAt, isBlack: sessionRunning && black)
            apply(machine.tick(health, at: now))
        }
    }

    mutating func send(_ event: CameraSessionEvent) { apply(machine.handle(event, at: now)) }
    mutating func device(_ condition: CameraDeviceCondition) { apply(machine.setDevice(condition, at: now)) }
    mutating func stopReason(_ reason: CameraStopReason, _ active: Bool) { apply(machine.setStopReason(reason, active: active, at: now)) }
}

private let frame = 1 / 15.0

@Suite("Camera: availability")
struct CameraAvailabilityTests {
    @Test func startsWhenWantedAuthorizedAndPresent() {
        var sim = CameraSim()
        #expect(sim.starts.count == 1)
        #expect(sim.starts.first?.attempt == 1)
        #expect(sim.state == .starting(attempt: 1))
        sim.advance(0.2)
        #expect(sim.state == .running)
        #expect(sim.machine.needsTicks)
    }

    @Test func neverOpensTheCameraWithoutPermission() {
        var sim = CameraSim(ready: false)
        sim.apply(sim.machine.setDevice(.present, at: sim.now))
        sim.apply(sim.machine.setWanted(true, at: sim.now))
        #expect(sim.starts.isEmpty)
        #expect(sim.state == .unauthorized)
        sim.apply(sim.machine.setAuthorization(.denied, at: sim.now))
        #expect(sim.starts.isEmpty)
        sim.apply(sim.machine.setAuthorization(.authorized, at: sim.now))
        #expect(sim.starts.count == 1)
    }

    @Test func noDeviceThenConnectedStartsAtOnce() {
        var sim = CameraSim(ready: false)
        sim.apply(sim.machine.setAuthorization(.authorized, at: sim.now))
        sim.apply(sim.machine.setWanted(true, at: sim.now))
        #expect(sim.state == .noDevice)
        sim.device(CameraDeviceCondition(presence: .missing))
        #expect(sim.state == .unavailable(.disconnected))
        #expect(sim.starts.isEmpty)
        sim.advance(5)
        sim.device(.present)
        #expect(sim.starts.count == 1)
    }

    @Test func firstFrameWatchdogRetriesWithExponentialBackoff() {
        var sim = CameraSim()
        sim.deliverFrames = false
        sim.advance(3 + 1 + 3 + 2 + 3 + 4 + 3 + 8 + 3 + 16 + 3 + 30 + 3 + 60 + 3 + 60 + 1)
        let gaps = intervals(sim.starts.map(\.t))
        let expected: [Double] = [4, 5, 7, 11, 19, 33, 63, 63]
        #expect(gaps.count == expected.count)
        for (gap, want) in zip(gaps, expected) {
            #expect(abs(gap - want) <= frame + 1e-6, "gap \(gap) expected \(want)")
        }
        #expect(sim.starts.map(\.attempt) == Array(1...9))
        #expect(sim.machine.lastFailure == .noFirstFrame)
    }

    @Test func statusWhileWaitingToRetry() throws {
        var sim = CameraSim()
        sim.deliverFrames = false
        sim.advance(3.05)
        #expect(sim.state == .stalled)
        #expect(!sim.sessionRunning)
        let retryAt = try #require(sim.machine.retryAt)
        #expect(abs(retryAt - (100 + 3 + 1)) <= frame + 1e-6)
    }

    @Test func tenHealthySecondsResetTheBackoff() {
        var sim = CameraSim()
        sim.deliverFrames = false
        sim.advance(3 + 1 + 3 + 2 + 3 + 0.5)  // three failures, retry 3 pending in 4 s
        #expect(sim.machine.consecutiveFailures == 3)
        sim.deliverFrames = true
        sim.advance(4 + 11)
        #expect(sim.state == .running)
        #expect(sim.machine.consecutiveFailures == 0)
        let startsBefore = sim.starts.count
        sim.deliverFrames = false
        sim.advance(3 + 1 + frame)
        #expect(sim.starts.count == startsBefore + 1)
        #expect(sim.machine.lastFailure == .stalled)
    }

    @Test func stallTimeoutFollowsTheTargetRate() {
        var sim = CameraSim()
        sim.advance(1)
        sim.deliverFrames = false
        sim.advance(2.9)
        #expect(sim.state == .running)
        sim.advance(0.2)
        #expect(sim.state == .stalled)

        var slow = CameraSim()
        slow.machine.setTargetFPS(5)
        slow.advance(1)
        slow.deliverFrames = false
        slow.advance(4.9)
        #expect(slow.state == .running)
        slow.advance(0.2)
        #expect(slow.state == .stalled)
    }

    @Test func releasedCameraRetriesImmediately() {
        var sim = CameraSim(ready: false)
        sim.startsSucceed = false
        sim.startFailureCode = -11815
        sim.apply(sim.machine.setAuthorization(.authorized, at: sim.now))
        sim.device(CameraDeviceCondition(presence: .present, inUseByAnotherApplication: true))
        sim.apply(sim.machine.setWanted(true, at: sim.now))
        sim.advance(1.5)  // attempt 1 failed at once, attempt 2 at +1 s failed too; next retry in 2 s
        #expect(sim.starts.count == 2)
        #expect(sim.state == .unavailable(.lockedByOther))
        sim.startsSucceed = true
        sim.device(CameraDeviceCondition(presence: .present, inUseByAnotherApplication: false))
        #expect(sim.starts.count == 3)
        sim.advance(0.2)
        #expect(sim.state == .running)
    }

    @Test func blackImageRestartsOncePerHealthyPeriod() {
        var sim = CameraSim()
        sim.advance(1)
        sim.black = true
        sim.advance(frame)
        #expect(sim.starts.count == 2)       // one restart
        #expect(sim.stops.count == 1)
        sim.advance(5)
        #expect(sim.starts.count == 2)       // no loop
        #expect(sim.state == .black)
        sim.black = false
        sim.advance(10.5)
        #expect(sim.state == .running)
        sim.black = true
        sim.advance(frame)
        #expect(sim.starts.count == 3)       // budget restored after 10 s of good frames
    }

    @Test func lockStopsAndUnlockResumesAfterTheDebounce() {
        var sim = CameraSim()
        sim.advance(1)
        sim.stopReason(.lock, true)
        #expect(!sim.sessionRunning)
        #expect(sim.state == .stoppedBySystem(.lock))
        sim.advance(10)
        #expect(sim.starts.count == 1)
        sim.stopReason(.lock, false)
        #expect(sim.starts.count == 1)
        sim.advance(0.4)
        #expect(sim.starts.count == 1)
        sim.advance(0.2)
        #expect(sim.starts.count == 2)
        sim.advance(0.2)
        #expect(sim.state == .running)
    }

    @Test func pauseAndResumeAreImmediate() {
        var sim = CameraSim()
        sim.stopReason(.pause, true)
        #expect(sim.state == .stoppedBySystem(.pause))
        #expect(!sim.machine.needsTicks)
        sim.stopReason(.pause, false)
        #expect(sim.starts.count == 2)
    }

    @Test func stopReasonsCombineByPriority() {
        var sim = CameraSim()
        sim.stopReason(.pause, true)
        sim.stopReason(.remote, true)
        sim.stopReason(.lock, true)
        #expect(sim.state == .stoppedBySystem(.lock))
        sim.stopReason(.lock, false)
        #expect(sim.state == .stoppedBySystem(.pause))
        sim.stopReason(.pause, false)
        #expect(sim.state == .stoppedBySystem(.remote))
        #expect(sim.starts.count == 1)
        sim.stopReason(.remote, false)
        #expect(sim.starts.count == 2)
    }

    @Test func suspendedAndLidClosed() {
        var sim = CameraSim()
        sim.advance(1)
        sim.device(CameraDeviceCondition(presence: .present, suspended: true))
        #expect(!sim.sessionRunning)
        #expect(sim.state == .unavailable(.suspended))
        sim.device(CameraDeviceCondition(presence: .present, suspended: true, lidClosed: true))
        #expect(sim.state == .unavailable(.lidClosed))
        sim.device(CameraDeviceCondition(presence: .missing, lidClosed: true))
        #expect(sim.state == .unavailable(.lidClosed))
        sim.advance(30)
        #expect(sim.starts.count == 1)
        sim.device(.present)
        #expect(sim.starts.count == 2)
    }

    @Test func interruptionWaitsForTheSystemRestart() {
        var sim = CameraSim()
        sim.advance(1)
        sim.send(.interrupted)
        sim.sessionRunning = false
        #expect(sim.state == .unavailable(.lockedByOther))
        sim.advance(20)
        #expect(sim.starts.count == 1)       // no stall restarts while interrupted
        sim.send(.interruptionEnded)
        sim.sessionRunning = true
        sim.advance(0.5)
        #expect(sim.state == .running)
        #expect(sim.starts.count == 1)
    }

    @Test func longInterruptionCountsAsFailure() {
        var sim = CameraSim()
        sim.advance(1)
        sim.send(.interrupted)
        sim.sessionRunning = false
        sim.advance(30 + frame)
        #expect(sim.machine.lastFailure == .interruptedTooLong)
        sim.advance(1)
        #expect(sim.starts.count == 2)
    }

    @Test func runtimeErrorsAndUnexpectedStopsRetry() {
        var sim = CameraSim()
        sim.advance(1)
        sim.send(.runtimeError(code: -11817))
        #expect(sim.machine.lastFailure == .lockedByOther)
        #expect(sim.state == .unavailable(.lockedByOther))
        sim.advance(1 + frame)
        #expect(sim.starts.count == 2)
        sim.advance(1)
        sim.send(.stoppedUnexpectedly)
        #expect(sim.machine.lastFailure == .stoppedUnexpectedly)
        #expect(sim.state == .stalled)
        // An unexpected stop reported while already stopped is ignored.
        sim.send(.stoppedUnexpectedly)
        #expect(sim.machine.consecutiveFailures == 2)
    }

    @Test func failedStartsShowStartingWithTheAttempt() {
        var sim = CameraSim(ready: false)
        sim.startsSucceed = false
        sim.apply(sim.machine.setAuthorization(.authorized, at: sim.now))
        sim.device(.present)
        sim.apply(sim.machine.setWanted(true, at: sim.now))
        #expect(sim.state == .starting(attempt: 2))
        #expect(sim.machine.lastFailure == .startFailed)
    }

    @Test func cameraChangeRestartsWithAFreshCount() {
        var sim = CameraSim()
        sim.deliverFrames = false
        sim.advance(3 + 1 + 3 + 0.5)
        #expect(sim.machine.consecutiveFailures == 2)
        sim.deliverFrames = true
        sim.apply(sim.machine.deviceChanged(to: .present, at: sim.now))
        #expect(sim.starts.last?.attempt == 1)
        #expect(sim.machine.consecutiveFailures == 0)
        sim.advance(0.2)
        #expect(sim.state == .running)
        let stops = sim.stops.count
        sim.apply(sim.machine.deviceChanged(to: .present, at: sim.now))
        #expect(sim.stops.count == stops + 1)
        #expect(sim.sessionRunning)
    }

    @Test func stopTurnsTheCameraOff() {
        var sim = CameraSim()
        sim.advance(1)
        sim.apply(sim.machine.setWanted(false, at: sim.now))
        #expect(!sim.sessionRunning)
        #expect(sim.state == .off)
        #expect(!sim.machine.needsTicks)
        sim.advance(5)
        #expect(sim.starts.count == 1)
    }

    @Test func startingAgainRetriesAtOnce() {
        var sim = CameraSim()
        sim.deliverFrames = false
        sim.advance(3 + 1 + 3 + 0.2)  // waiting 2 s for attempt 3
        sim.deliverFrames = true
        sim.apply(sim.machine.setWanted(true, at: sim.now))
        #expect(sim.starts.count == 3)
    }

    @Test func failuresWhileAnotherAppHoldsTheCameraAreReportedAsLocked() {
        var sim = CameraSim(ready: false)
        sim.deliverFrames = false
        sim.apply(sim.machine.setAuthorization(.authorized, at: sim.now))
        sim.device(CameraDeviceCondition(presence: .present, inUseByAnotherApplication: true))
        sim.apply(sim.machine.setWanted(true, at: sim.now))
        sim.advance(3.1)  // no first frame
        #expect(sim.machine.lastFailure == .lockedByOther)
        #expect(sim.state == .unavailable(.lockedByOther))
    }

    @Test func lateInUseErrorExplainsAFailedStart() {
        var sim = CameraSim(ready: false)
        sim.startsSucceed = false
        sim.apply(sim.machine.setAuthorization(.authorized, at: sim.now))
        sim.device(.present)
        sim.apply(sim.machine.setWanted(true, at: sim.now))
        #expect(sim.machine.lastFailure == .startFailed)
        sim.send(.runtimeError(code: -11815))   // posted after startRunning returned
        #expect(sim.machine.lastFailure == .lockedByOther)
        #expect(sim.machine.consecutiveFailures == 1)
        #expect(sim.state == .unavailable(.lockedByOther))
    }

    @Test func lockedByOtherCodes() {
        #expect(CameraAvailability.isLockedByOther(-11815))
        #expect(CameraAvailability.isLockedByOther(-11817))
        #expect(!CameraAvailability.isLockedByOther(-11800))
        #expect(!CameraAvailability.isLockedByOther(nil))
    }
}

// MARK: - Frame quality

@Suite("Camera: frame quality")
struct FrameQualityTests {
    private func plane(width: Int, height: Int, bytesPerRow: Int, value: (Int, Int) -> UInt8) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xEE, count: bytesPerRow * height)
        for y in 0..<height { for x in 0..<width { bytes[y * bytesPerRow + x] = value(x, y) } }
        return bytes
    }

    @Test func meanLumaOfUniformAndPaddedPlanes() throws {
        let bytes = plane(width: 64, height: 36, bytesPerRow: 80) { _, _ in 100 }
        let mean = bytes.withUnsafeBytes { LumaSampler.meanLuma(base: $0.baseAddress!, width: 64, height: 36, bytesPerRow: 80) }
        #expect(try #require(mean) == 100)
    }

    @Test func meanLumaSamplesCellCentres() throws {
        // Left half 0, right half 200: an 8x8 grid samples 4 columns in each half.
        let bytes = plane(width: 160, height: 90, bytesPerRow: 160) { x, _ in x < 80 ? 0 : 200 }
        let mean = bytes.withUnsafeBytes { LumaSampler.meanLuma(base: $0.baseAddress!, width: 160, height: 90, bytesPerRow: 160) }
        #expect(try #require(mean) == 100)
    }

    @Test func meanLumaOfPacked422() throws {
        // '2vuy': Cb Y0 Cr Y1 ... luma at odd bytes.
        let width = 32, height = 8
        var bytes = [UInt8](repeating: 128, count: width * 2 * height)
        for i in stride(from: 1, to: bytes.count, by: 2) { bytes[i] = 60 }
        let mean = bytes.withUnsafeBytes {
            LumaSampler.meanLuma(base: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 2, pixelStride: 2, lumaOffset: 1)
        }
        #expect(try #require(mean) == 60)
    }

    @Test func meanLumaRejectsInconsistentPlanes() {
        let bytes = [UInt8](repeating: 0, count: 16)
        bytes.withUnsafeBytes { buffer in
            #expect(LumaSampler.meanLuma(base: buffer.baseAddress!, width: 8, height: 2, bytesPerRow: 4) == nil)
            #expect(LumaSampler.meanLuma(base: buffer.baseAddress!, width: 0, height: 2, bytesPerRow: 8) == nil)
        }
    }

    @Test func normalizedLumaRanges() {
        #expect(LumaSampler.normalized(16, videoRange: true) == 0)
        #expect(LumaSampler.normalized(235, videoRange: true) == 1)
        #expect(abs(LumaSampler.normalized(125.5, videoRange: true) - 0.5) < 1e-12)
        #expect(LumaSampler.normalized(5, videoRange: true) == 0)
        #expect(LumaSampler.normalized(255, videoRange: false) == 1)
    }

    @Test func blackNeedsTwoSecondsOfDarkFrames() {
        var detector = BlackFrameDetector()
        #expect(detector.isDark(0.01))
        #expect(!detector.isDark(0.05))
        let early = frameTimes(fps: 15, seconds: 1.9).map { detector.update(luma: 0.005, at: $0) }
        #expect(!early.contains(true))
        let atTwoSeconds = detector.update(luma: 0.005, at: 1002.0)
        #expect(atTwoSeconds && detector.isBlack)
        let afterBrightFrame = detector.update(luma: 0.3, at: 1002.1)
        let darkAgain = detector.update(luma: 0.005, at: 1002.2)
        #expect(!afterBrightFrame && !darkAgain)
        detector.reset()
        #expect(!detector.isBlack)
    }
}

@Suite("Camera: landmark face selection and Vision coordinates")
struct FaceTargetSelectorTests {
    private let user = CGRect(x: 0.35, y: 0.25, width: 0.2, height: 0.3)

    @Test func largestFaceWithoutHistory() {
        let boxes = [CGRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1), user, CGRect(x: 0.7, y: 0.2, width: 0.15, height: 0.2)]
        #expect(FaceTargetSelector.select(boxes, previous: nil) == 1)
        #expect(FaceTargetSelector.select([], previous: user) == nil)
    }

    @Test func aBiggerIntruderDoesNotTakeOver() {
        let intruder = CGRect(x: 0.6, y: 0.1, width: 0.35, height: 0.5)
        let moved = user.offsetBy(dx: 0.02, dy: 0.01)
        #expect(FaceTargetSelector.select([intruder, moved], previous: user) == 1)
    }

    @Test func fastTurnKeepsTheFaceByCentreDistance() {
        let turned = user.offsetBy(dx: 0.11, dy: 0)   // IoU below 0.3, centre within 0.6 widths
        #expect(FaceTargetSelector.iou(turned, user) < FaceTargetSelector.minimumIoU)
        let other = CGRect(x: 0.0, y: 0.5, width: 0.25, height: 0.35)
        #expect(FaceTargetSelector.select([other, turned], previous: user) == 1)
    }

    @Test func lostFaceFallsBackToTheLargest() {
        let far = [CGRect(x: 0.8, y: 0.7, width: 0.1, height: 0.1), CGRect(x: 0.0, y: 0.0, width: 0.15, height: 0.2)]
        #expect(FaceTargetSelector.select(far, previous: user) == 1)
    }

    @Test func iouBasics() {
        #expect(abs(FaceTargetSelector.iou(user, user) - 1) < 1e-9)
        #expect(FaceTargetSelector.iou(user, CGRect(x: 0.9, y: 0.9, width: 0.05, height: 0.05)) == 0)
        let half = CGRect(x: 0, y: 0, width: 2, height: 1)
        #expect(abs(FaceTargetSelector.iou(half, CGRect(x: 1, y: 0, width: 2, height: 1)) - 1.0 / 3) < 1e-12)
    }

    @Test func visionToTopLeftCoordinates() {
        let r = VisionCoordinates.topLeftRect(fromVision: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        #expect(abs(r.minY - 0.4) < 1e-12 && r.minX == 0.1 && r.width == 0.3 && abs(r.height - 0.4) < 1e-12)
        let face = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        let p = VisionCoordinates.imagePoint(CGPoint(x: 0.5, y: 0.5), inFace: face)
        #expect(abs(p.x - 0.4) < 1e-12 && abs(p.y - 0.6) < 1e-12)
        // A point at the top edge of the face box lands at the box's top in top-left coordinates.
        let top = VisionCoordinates.imagePoint(CGPoint(x: 0, y: 1), inFace: face)
        #expect(abs(top.y - VisionCoordinates.topLeftRect(fromVision: face).minY) < 1e-12)
    }
}
