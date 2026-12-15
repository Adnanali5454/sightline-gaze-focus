import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

private let builtin = DisplayKey("builtin")
private let left = DisplayKey("left-monitor")
private let studio = ZoneID.foreign("other-mac")

/// Drives the engine at a fixed frame rate and plays the platform: successful commands update the focus
/// snapshot after `latency` and deliver feedback once.
private struct Sim {
    var engine: FocusDecisionEngine
    var t: Timestamp = 1000
    var focus: FocusSnapshot
    var activity = ActivitySnapshot()
    var system = SystemSnapshot.ready
    var target: TargetCandidate?
    var latency: Double = 0.1
    var commandsSucceed = true
    var applyCommandsToFocus = true
    private(set) var commands: [(t: Timestamp, command: FocusCommand)] = []
    private(set) var decisions: [(t: Timestamp, decision: Decision)] = []
    private var pending: [(due: Timestamp, command: FocusCommand)] = []

    init(settings: SightlineSettings = SightlineSettings(), focused: DisplayKey = builtin) {
        engine = FocusDecisionEngine(settings: settings)
        focus = FocusSnapshot(focusedDisplay: focused)
    }

    /// Runs for `duration` seconds; `gaze` builds the sample for each frame time.
    mutating func run(_ duration: Double, fps: Double = 15, gaze: (Timestamp) -> GazeSample?) {
        let dt = 1 / fps
        let frames = Int((duration * fps).rounded())
        for _ in 0..<frames {
            t += dt
            var feedback: ExecutionFeedback?
            if let first = pending.first, first.due <= t {
                pending.removeFirst()
                feedback = ExecutionFeedback(command: first.command, succeeded: commandsSucceed, finishedAt: first.due)
                if commandsSucceed && applyCommandsToFocus { apply(first.command) }
            }
            let d = engine.step(EngineInput(now: t, gaze: gaze(t), activity: activity, system: system,
                                            focus: focus, target: target, feedback: feedback))
            decisions.append((t, d))
            if let c = d.command {
                commands.append((t, c))
                pending.append((t + latency, c))
            }
        }
    }

    mutating func run(_ duration: Double, facing zone: ZoneID?, confidence: Double = 0.95, reliable: Bool = true) {
        run(duration) { t in
            guard let zone else { return .noFace(at: t) }
            return GazeSample(t: t, faceFound: true, facing: zone, zoneConfidence: confidence, landmarksReliable: reliable)
        }
    }

    mutating func runOffScreen(_ duration: Double) {
        run(duration) { GazeSample(t: $0, faceFound: true, offScreen: true) }
    }

    private mutating func apply(_ command: FocusCommand) {
        switch command {
        case .focusDisplay(let d, let preferred):
            focus.focusedDisplay = d
            focus.focusedWindow = preferred
        case .focusWindow(let w):
            focus.focusedWindow = w
            focus.focusedDisplay = w.display ?? focus.focusedDisplay
        case .focusPane(let p):
            focus.focusedWindow = p.window
        }
    }

    var lastReason: DecisionReason? { decisions.last?.decision.reason }
}

private func window(_ id: UInt32, on display: DisplayKey = builtin, x: Double = 0) -> WindowRef {
    WindowRef(pid: 100 + Int32(id), windowID: id, bundleID: "com.example.app", frame: CGRect(x: x, y: 0, width: 800, height: 600), display: display)
}

@Suite("Decision engine: screen switching")
struct ScreenSwitchingTests {
    @Test func switchesAfterDwellAndNotBefore() {
        var sim = Sim()
        sim.run(0.25, facing: .display(left))
        #expect(sim.commands.isEmpty)
        sim.run(0.10, facing: .display(left))
        #expect(sim.commands.count == 1)
        #expect(sim.commands.first?.command == .focusDisplay(left, preferredWindow: nil))
        // Dwell of 300 ms from the first frame facing the display (t0 + 1/15), within one frame.
        let firstFrame = 1000 + 1.0 / 15
        #expect(abs(sim.commands[0].t - firstFrame - 0.3) <= 1.0 / 15 + 1e-9)
    }

    @Test func quickGlanceDoesNotSwitch() {
        var sim = Sim()
        sim.run(0.2, facing: .display(left))
        sim.run(1.0, facing: .display(builtin))
        #expect(sim.commands.isEmpty)
    }

    @Test func noRepeatWhileFocusSnapshotLags() {
        var sim = Sim()
        sim.latency = 0.9  // platform takes 0.9 s to report the new focus
        sim.run(2.0, facing: .display(left))
        #expect(sim.commands.count == 1)
    }

    @Test func switchesBackAfterAnotherDwell() {
        var sim = Sim()
        sim.run(0.6, facing: .display(left))
        sim.run(0.6, facing: .display(builtin))
        #expect(sim.commands.map(\.command) == [.focusDisplay(left, preferredWindow: nil), .focusDisplay(builtin, preferredWindow: nil)])
    }

    @Test func customDwellIsRespected() {
        var settings = SightlineSettings()
        settings.screenDwell = 1.2
        var sim = Sim(settings: settings)
        sim.run(1.1, facing: .display(left))
        #expect(sim.commands.isEmpty)
        sim.run(0.2, facing: .display(left))
        #expect(sim.commands.count == 1)
    }

    @Test func preferredWindowComesFromConfidentGazeTargetOnThatDisplay() {
        var sim = Sim()
        let w = window(7, on: left, x: -1500)
        sim.target = TargetCandidate(kind: .window(w), probability: 0.9)
        sim.run(0.5, facing: .display(left))
        #expect(sim.commands.first?.command == .focusDisplay(left, preferredWindow: w))
    }

    @Test func unreliableEyesStillSwitchScreensButWithoutPreferredWindow() {
        var sim = Sim()
        sim.target = TargetCandidate(kind: .window(window(7, on: left)), probability: 0.95)
        sim.run(0.5, facing: .display(left), reliable: false)
        #expect(sim.commands.first?.command == .focusDisplay(left, preferredWindow: nil))
    }

    @Test func lowConfidenceBlocksSwitching() {
        var sim = Sim()
        sim.run(1.0, facing: .display(left), confidence: 0.3)
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .lowConfidence)
    }
}

@Suite("Decision engine: guards")
struct GuardTests {
    @Test(arguments: ["paused", "locked", "screensaver", "asleep", "sleeping", "session", "ax", "calibration", "own"])
    func guardBlocksAndResetsDwell(_ which: String) {
        var sim = Sim()
        sim.run(0.25, facing: .display(left))
        switch which {
        case "paused": sim.system.paused = true
        case "locked": sim.system.screenLocked = true
        case "screensaver": sim.system.screensaverActive = true
        case "asleep": sim.system.displaysAsleep = true
        case "sleeping": sim.system.systemSleeping = true
        case "session": sim.system.sessionActive = false
        case "ax": sim.system.accessibilityTrusted = false
        case "calibration": sim.system.calibrationUsable = false
        default: sim.system.sightlineWindowActive = true
        }
        sim.run(2.0, facing: .display(left))
        #expect(sim.commands.isEmpty)
        // Dwell restarts from zero once the guard lifts: nothing for the first 0.25 s.
        sim.system = .ready
        sim.run(0.25, facing: .display(left))
        #expect(sim.commands.isEmpty)
        sim.run(0.1, facing: .display(left))
        #expect(sim.commands.count == 1)
    }

    @Test func offScreenResetsDwell() {
        var sim = Sim()
        sim.run(0.2, facing: .display(left))
        sim.runOffScreen(0.1)
        sim.run(0.2, facing: .display(left))
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason?.label == "dwellingOnDisplay")
    }

    @Test func shortGapLikeABlinkKeepsDwell() {
        var sim = Sim()
        sim.run(0.2, facing: .display(left))
        sim.run(0.2, facing: nil)  // blink/detection miss within the 0.35 s gap tolerance
        sim.run(0.07, facing: .display(left))
        #expect(sim.commands.count == 1)
    }

    @Test func longGapResetsDwell() {
        var sim = Sim()
        sim.run(0.2, facing: .display(left))
        sim.run(0.6, facing: nil)
        sim.run(0.2, facing: .display(left))
        #expect(sim.commands.isEmpty)
    }

    @Test func facingAnotherComputerNeverActs() {
        var sim = Sim()
        sim.run(3.0, facing: studio)
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .facingOtherComputer("other-mac"))
    }
}

@Suite("Decision engine: typing and mouse")
struct TypingAndMouseTests {
    @Test func typingHoldNeedsTheLongerScreenDwell() {
        var sim = Sim()
        sim.activity.lastKeyActivity = sim.t
        sim.run(0.9, facing: .display(left))
        #expect(sim.commands.isEmpty)
        sim.run(0.2, facing: .display(left))
        #expect(sim.commands.count == 1)
    }

    @Test func typingHoldFreezesWindowsAndPanesUntilThePauseEnds() {
        var sim = Sim()
        sim.focus.focusedWindow = window(1)
        sim.target = TargetCandidate(kind: .window(window(2, x: 900)), probability: 0.95)
        sim.activity.lastKeyActivity = sim.t
        sim.run(2.9, facing: .display(builtin))
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .typingHold)
        sim.run(0.5, facing: .display(builtin))  // hold ends at 3.0 s, then 0.3 s dwell
        #expect(sim.commands.map(\.command) == [.focusWindow(window(2, x: 900))])
    }

    @Test func secureInputActsLikeTypingNotLikeAFreeze() {
        var sim = Sim()
        sim.system.secureInputActive = true
        sim.run(0.9, facing: .display(left))
        #expect(sim.commands.isEmpty)
        sim.run(0.2, facing: .display(left))
        #expect(sim.commands.count == 1)  // screen switch after the long dwell
        sim.focus.focusedWindow = window(1, on: left)
        sim.target = TargetCandidate(kind: .window(window(2, on: left, x: -900)), probability: 0.95)
        sim.run(2.0, facing: .display(left))
        #expect(sim.commands.count == 1)  // but never a window or pane move
        #expect(sim.lastReason == .typingHold)
    }

    @Test func typingHoldCanBeDisabled() {
        var settings = SightlineSettings()
        settings.typingHoldEnabled = false
        var sim = Sim(settings: settings)
        sim.activity.lastKeyActivity = sim.t
        sim.run(0.4, facing: .display(left))
        #expect(sim.commands.count == 1)
    }

    @Test func mouseUseBlocksForQuietPeriodThenDwellStartsFresh() {
        var sim = Sim()
        sim.activity.lastUserMouseActivity = sim.t + 0.5
        sim.run(1.9, facing: .display(left))  // mouse at +0.5 s → blocked until +2.0 s
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason?.label == "mouseActive")
        sim.run(0.3, facing: .display(left))
        #expect(sim.commands.isEmpty)
        sim.run(0.15, facing: .display(left))
        #expect(sim.commands.count == 1)
    }
}

@Suite("Decision engine: windows and panes")
struct WindowAndPaneTests {
    @Test func confidentWindowTargetGetsFocusAfterPaneDwell() {
        var sim = Sim()
        sim.focus.focusedWindow = window(1)
        let other = window(2, x: 900)
        sim.target = TargetCandidate(kind: .window(other), probability: 0.9)
        sim.run(0.25, facing: .display(builtin))
        #expect(sim.commands.isEmpty)
        sim.run(0.15, facing: .display(builtin))
        #expect(sim.commands.map(\.command) == [.focusWindow(other)])
        sim.run(1.0, facing: .display(builtin))
        #expect(sim.commands.count == 1)
        #expect(sim.lastReason == .alreadyFocused)
    }

    @Test func uncertainTargetIsIgnored() {
        var sim = Sim()
        sim.focus.focusedWindow = window(1)
        sim.target = TargetCandidate(kind: .window(window(2, x: 900)), probability: 0.6)
        sim.run(1.0, facing: .display(builtin))
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .noConfidentTarget)
    }

    @Test func windowPaneModeOffDisablesWithinDisplayFocus() {
        var settings = SightlineSettings()
        settings.windowPaneFocusEnabled = false
        var sim = Sim(settings: settings)
        sim.focus.focusedWindow = window(1)
        sim.target = TargetCandidate(kind: .window(window(2, x: 900)), probability: 0.95)
        sim.run(1.0, facing: .display(builtin))
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .windowPaneFocusOff)
    }

    @Test func paneFocusIsRememberedWhenTheAppCannotReportIt() {
        var sim = Sim()
        let w = window(1)
        sim.focus.focusedWindow = w
        let pane = PaneRef(window: w, paneID: "right", frame: CGRect(x: 400, y: 0, width: 400, height: 600))
        sim.target = TargetCandidate(kind: .pane(pane), probability: 0.9)
        sim.run(2.0, facing: .display(builtin))
        #expect(sim.commands.map(\.command) == [.focusPane(pane)])
        #expect(sim.lastReason == .alreadyFocused)
        // A click may have moved focus to another pane, so the memory is dropped and gaze wins again
        // (after the mouse quiet period).
        sim.activity.lastUserClick = sim.t
        sim.activity.lastUserMouseActivity = sim.t
        sim.run(2.0, facing: .display(builtin))
        #expect(sim.commands.count == 2)
    }

    @Test func reportedPaneFocusWinsOverMemory() {
        var sim = Sim()
        let w = window(1)
        sim.focus.focusedWindow = w
        sim.focus.focusedPaneID = "right"
        let pane = PaneRef(window: w, paneID: "right", frame: CGRect(x: 400, y: 0, width: 400, height: 600))
        sim.target = TargetCandidate(kind: .pane(pane), probability: 0.9)
        sim.run(1.0, facing: .display(builtin))
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .alreadyFocused)
    }

    @Test func cooldownSpacesConsecutiveCommands() throws {
        var settings = SightlineSettings()
        settings.paneDwell = 0.1
        settings.cooldown = 0.4
        var sim = Sim(settings: settings)
        sim.latency = 0.01
        sim.focus.focusedWindow = window(1)
        sim.target = TargetCandidate(kind: .window(window(2, x: 900)), probability: 0.95)
        sim.run(0.2, facing: .display(builtin))
        #expect(sim.commands.count == 1)
        sim.target = TargetCandidate(kind: .window(window(3, x: 1300)), probability: 0.95)
        sim.run(0.3, facing: .display(builtin))
        #expect(sim.commands.count == 1)
        #expect(sim.lastReason?.label == "cooldown")
        sim.run(0.2, facing: .display(builtin))
        try #require(sim.commands.count == 2)
        let gap = sim.commands[1].t - sim.commands[0].t
        #expect(gap >= 0.4 - 1e-9)
    }
}

@Suite("Decision engine: failures and other computers")
struct FailureAndRemoteTests {
    @Test func failedCommandsBackOffUntilGazeMovesElsewhere() {
        var sim = Sim()
        sim.commandsSucceed = false
        sim.run(1.5, facing: .display(left))
        #expect(sim.commands.count == 1)
        #expect(sim.lastReason?.label == "backoff")
        sim.run(1.5, facing: .display(left))  // backoff 2 s after the failure, then a retry
        #expect(sim.commands.count == 2)
        sim.run(0.2, facing: .display(builtin))  // looking away clears the backoff
        sim.run(0.5, facing: .display(left))
        #expect(sim.commands.count == 3)
    }

    @Test func inputOnAnotherMacBlocksEverything() {
        var sim = Sim()
        sim.activity.remoteInput = RemoteInputState(keyboardRemote: true, pointerRemote: false, changedAt: sim.t)
        sim.run(3.0, facing: .display(left))
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .inputOnOtherComputer)
        sim.activity.remoteInput = RemoteInputState(keyboardRemote: false, pointerRemote: true, changedAt: sim.t)
        sim.run(1.0, facing: .display(left))
        #expect(sim.commands.isEmpty)
    }

    @Test func afterInputReturnsWaitForGraceThenAFreshDwell() {
        var sim = Sim()
        sim.activity.remoteInput = RemoteInputState(keyboardRemote: true, pointerRemote: true, changedAt: sim.t)
        sim.run(1.0, facing: .display(left))
        sim.activity.remoteInput = RemoteInputState(changedAt: sim.t)  // back to local now
        sim.run(0.95, facing: .display(left))  // within the 1 s grace
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .inputOnOtherComputer)
        sim.run(0.3, facing: .display(left))  // grace over; dwell has only just started
        #expect(sim.commands.isEmpty)
        sim.run(0.2, facing: .display(left))
        #expect(sim.commands.count == 1)
    }

    @Test func briefEdgeGrazeTheEngineNeverSawStillCountsViaTransitionTime() {
        var sim = Sim()
        sim.run(0.2, facing: .display(left))
        // The pointer crossed to the other Mac and back between two frames; only changedAt tells.
        sim.activity.remoteInput = RemoteInputState(changedAt: sim.t)
        sim.run(0.9, facing: .display(left))
        #expect(sim.commands.isEmpty)
        #expect(sim.lastReason == .inputOnOtherComputer)
    }

    @Test func localStateWithOldTransitionBehavesNormally() {
        var sim = Sim()
        sim.activity.remoteInput = RemoteInputState(changedAt: sim.t - 60)
        sim.run(0.4, facing: .display(left))
        #expect(sim.commands.count == 1)
    }
}
