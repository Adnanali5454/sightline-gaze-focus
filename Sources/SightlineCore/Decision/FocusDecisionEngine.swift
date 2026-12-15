import Foundation

/// Decides when focus should move. Pure: time and every input are injected, so all behaviour is unit
/// tested over simulated timelines.
///
/// Rules, in priority order (spec §3.5, extended for Universal Control):
/// 1. Paused, locked, asleep, missing permission, not calibrated, Sightline's own window active, or
///    keyboard/pointer currently on another Mac (and for a grace period after it returns): nothing.
///    Secure keyboard entry counts as typing (rule 4/5).
/// 2. Mouse/trackpad used within `mouseQuietPeriod`: nothing.
/// 3. No face, low confidence, off-screen, or facing another computer's screen: nothing. Short gaps (blinks)
///    keep dwell timers running; longer gaps reset them.
/// 4. Facing a different display for the screen dwell (longer while typing): focus that display.
/// 5. Same display, window/pane mode on, not typing: a confident window/pane target held for the pane dwell
///    gets focus.
/// A cooldown follows every command, and failed commands back off until the gaze moves elsewhere.
///
/// Dwell only accumulates while nothing blocks it, so focus never jumps the instant a guard lifts.
public struct FocusDecisionEngine: Sendable {
    public var settings: SightlineSettings

    private var displayCandidate: DisplayKey?
    private var displayCandidateSince: Timestamp = 0
    private var targetCandidateKey: String?
    private var targetCandidateSince: Timestamp = 0
    private var lastGazeAt: Timestamp?
    private var lastFacing: ZoneID?
    private var lastRemoteAt: Timestamp?

    private var cooldownUntil: Timestamp = -.infinity
    private var failures: [String: Failure] = [:]
    /// The last display command, used as the focused display while the focus snapshot catches up.
    private var pendingDisplay: (display: DisplayKey, at: Timestamp)?
    private var lastSucceededDisplay: DisplayKey?
    /// Pane we focused last, for apps that cannot report which pane has focus. Cleared by any click.
    private var paneMemory: (paneKey: String, windowKey: String, at: Timestamp)?

    public private(set) var lastDecision: Decision?

    private struct Failure: Sendable {
        var count: Int
        var until: Timestamp
    }

    /// How long a just-issued display command counts as the focused display if the snapshot lags.
    static let pendingDisplayGrace: Double = 1.0

    public init(settings: SightlineSettings = SightlineSettings()) {
        self.settings = settings
    }

    public mutating func reset() {
        resetDwell()
        lastGazeAt = nil
        lastFacing = nil
        lastRemoteAt = nil
        cooldownUntil = -.infinity
        failures = [:]
        pendingDisplay = nil
        lastSucceededDisplay = nil
        paneMemory = nil
        lastDecision = nil
    }

    public mutating func step(_ input: EngineInput) -> Decision {
        let decision = decide(input)
        lastDecision = decision
        return decision
    }

    // MARK: - Rules

    private mutating func decide(_ input: EngineInput) -> Decision {
        let now = input.now
        let s = settings
        if let feedback = input.feedback { absorb(feedback) }
        if let click = input.activity.lastUserClick, let memory = paneMemory, click > memory.at {
            paneMemory = nil
        }

        // 1. Hard guards.
        let sys = input.system
        if sys.paused { resetDwell(); return Decision(.paused) }
        if sys.screenLocked || sys.screensaverActive || sys.displaysAsleep || sys.systemSleeping || !sys.sessionActive {
            resetDwell(); return Decision(.systemInactive)
        }
        if !sys.accessibilityTrusted { resetDwell(); return Decision(.permissionsMissing) }
        if !sys.calibrationUsable { resetDwell(); return Decision(.notCalibrated) }
        if sys.sightlineWindowActive { resetDwell(); return Decision(.sightlineWindowActive) }
        let remote = input.activity.remoteInput
        if remote.isRemote { lastRemoteAt = now }
        let lastRemoteTransition = max(lastRemoteAt ?? -.infinity, remote.changedAt ?? -.infinity)
        if remote.isRemote || now - lastRemoteTransition < s.remoteInputReturnGrace {
            resetDwell()
            return Decision(.inputOnOtherComputer)
        }

        // 2. Mouse priority.
        if let mouse = input.activity.lastUserMouseActivity, now - mouse < s.mouseQuietPeriod {
            resetDwell()
            return Decision(.mouseActive(until: mouse + s.mouseQuietPeriod))
        }

        // 3. Gaze availability.
        guard let gaze = input.gaze, gaze.faceFound else {
            expireDwellAfterGap(now)
            return Decision(.noFace)
        }
        if gaze.offScreen {
            resetDwell()
            lastGazeAt = now
            return Decision(.offScreen)
        }
        guard let facing = gaze.facing, gaze.zoneConfidence >= s.minZoneConfidence else {
            expireDwellAfterGap(now)
            return Decision(.lowConfidence)
        }
        lastGazeAt = now
        if facing != lastFacing {
            failures.removeAll()  // Looking somewhere new earns a fresh attempt.
            lastFacing = facing
        }
        guard case .display(let display) = facing else {
            resetDwell()
            if case .foreign(let id) = facing { return Decision(.facingOtherComputer(id)) }
            return Decision(.lowConfidence)
        }

        // Secure keyboard entry (password fields, or a terminal's "Secure Keyboard Entry", which stays on while
        // that terminal is frontmost) is treated like typing: panes never move and a screen switch needs the
        // longer dwell. Blocking outright would freeze Sightline whenever such a terminal is in front.
        let typing = sys.secureInputActive
            || (s.typingHoldEnabled && (input.activity.lastKeyActivity.map { now - $0 < s.typingPause } ?? false))
        let focused = effectiveFocusedDisplay(input.focus, now: now)

        // 4. Screen switch.
        if focused != display {
            resetTargetDwell()
            if displayCandidate != display {
                displayCandidate = display
                displayCandidateSince = now
            }
            let needed = typing ? s.typingScreenDwell : s.screenDwell
            let elapsed = now - displayCandidateSince
            guard elapsed >= needed else { return Decision(.dwellingOnDisplay(display, elapsed: elapsed, needed: needed)) }
            if now < cooldownUntil { return Decision(.cooldown(until: cooldownUntil)) }
            let command = FocusCommand.focusDisplay(display, preferredWindow: preferredWindow(on: display, gaze: gaze, target: input.target))
            if let until = backoffUntil(command.targetKey, now: now) { return Decision(.backoff(until: until)) }
            issue(now: now)
            pendingDisplay = (display, now)
            displayCandidate = nil
            return Decision(.switchDisplay(display), command: command)
        }
        resetDisplayDwell()

        // 5. Window or pane within the display.
        guard s.windowPaneFocusEnabled else { resetTargetDwell(); return Decision(.windowPaneFocusOff) }
        if typing { resetTargetDwell(); return Decision(.typingHold) }
        guard gaze.landmarksReliable, let target = input.target, target.probability >= threshold(for: target) else {
            resetTargetDwell()
            return Decision(.noConfidentTarget)
        }
        if isFocused(target, focus: input.focus) {
            resetTargetDwell()
            return Decision(.alreadyFocused)
        }
        if targetCandidateKey != target.key {
            targetCandidateKey = target.key
            targetCandidateSince = now
        }
        let elapsed = now - targetCandidateSince
        guard elapsed >= s.paneDwell else {
            return Decision(.dwellingOnTarget(target.key, elapsed: elapsed, needed: s.paneDwell))
        }
        if now < cooldownUntil { return Decision(.cooldown(until: cooldownUntil)) }
        let command: FocusCommand
        let reason: DecisionReason
        switch target.kind {
        case .window(let window):
            command = .focusWindow(window)
            reason = .switchWindow(window.key)
        case .pane(let pane):
            command = .focusPane(pane)
            reason = .switchPane(pane.key)
        }
        if let until = backoffUntil(command.targetKey, now: now) { return Decision(.backoff(until: until)) }
        issue(now: now)
        targetCandidateKey = nil
        return Decision(reason, command: command)
    }

    // MARK: - Helpers

    private func threshold(for target: TargetCandidate) -> Double {
        switch target.kind {
        case .window: return settings.windowProbabilityThreshold
        case .pane: return settings.paneProbabilityThreshold
        }
    }

    private func effectiveFocusedDisplay(_ focus: FocusSnapshot, now: Timestamp) -> DisplayKey? {
        if let pending = pendingDisplay, now - pending.at < Self.pendingDisplayGrace {
            return pending.display
        }
        return focus.focusedDisplay ?? lastSucceededDisplay
    }

    private func preferredWindow(on display: DisplayKey, gaze: GazeSample, target: TargetCandidate?) -> WindowRef? {
        guard gaze.landmarksReliable, let target, target.probability >= settings.windowProbabilityThreshold,
              target.window.display == display else { return nil }
        return target.window
    }

    private func isFocused(_ target: TargetCandidate, focus: FocusSnapshot) -> Bool {
        guard let focusedWindow = focus.focusedWindow else { return false }
        switch target.kind {
        case .window(let window):
            return focusedWindow.isSameWindow(as: window)
        case .pane(let pane):
            guard focusedWindow.isSameWindow(as: pane.window) else { return false }
            if let focusedPane = focus.focusedPaneID { return focusedPane == pane.paneID }
            if let memory = paneMemory { return memory.paneKey == pane.key && memory.windowKey == pane.window.key }
            return false
        }
    }

    private mutating func issue(now: Timestamp) {
        cooldownUntil = now + settings.cooldown
    }

    private mutating func absorb(_ feedback: ExecutionFeedback) {
        let key = feedback.command.targetKey
        if feedback.succeeded {
            failures[key] = nil
            switch feedback.command {
            case .focusDisplay(let display, _):
                lastSucceededDisplay = display
            case .focusPane(let pane):
                paneMemory = (pane.key, pane.window.key, feedback.finishedAt)
            case .focusWindow:
                break
            }
        } else {
            var failure = failures[key] ?? Failure(count: 0, until: 0)
            failure.count += 1
            failure.until = feedback.finishedAt + min(2 * pow(2, Double(failure.count - 1)), 10)
            failures[key] = failure
            if case .focusDisplay(let display, _) = feedback.command, pendingDisplay?.display == display {
                pendingDisplay = nil
            }
        }
    }

    private func backoffUntil(_ key: String, now: Timestamp) -> Timestamp? {
        guard let failure = failures[key], now < failure.until else { return nil }
        return failure.until
    }

    private mutating func expireDwellAfterGap(_ now: Timestamp) {
        guard let last = lastGazeAt, now - last <= settings.gapTolerance else {
            resetDwell()
            return
        }
    }

    private mutating func resetDwell() {
        resetDisplayDwell()
        resetTargetDwell()
    }

    private mutating func resetDisplayDwell() { displayCandidate = nil }

    private mutating func resetTargetDwell() { targetCandidateKey = nil }
}
