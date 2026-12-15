import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import SightlineCore

/// Diagnostics for one executed command (no titles, only keys, pids and window ids).
public struct FocusExecutionRecord: Sendable, Equatable {
    /// What `execute` returned.
    public var result: ExecutionResult
    /// For display commands: "preferred", "recent", "topmost" or "pointerOnly".
    public var source: String?
    /// Key of the window acted on (`WindowRef.key`).
    public var targetKey: String?
    /// Whether the target's app was already frontmost.
    public var wasFrontmost: Bool?
    /// Return value of `NSRunningApplication.activate(options:)` (the request was sent, not that it succeeded).
    public var activationRequested: Bool?
    /// Seconds from the activation request until the app was frontmost; nil if it never was within the timeout.
    public var activationWait: Double?
    /// Verdict of every verification check in order ("verified", "wrongWindow", ...), private-backend checks
    /// prefixed "private:".
    public var checks: [String] = []
    /// Outcome of the private backend call, when it ran.
    public var privateBackend: String?
    /// What the pointer did.
    public var warp: PointerWarpOutcome?

    /// A record with only the result filled in.
    public init(result: ExecutionResult) {
        self.result = result
    }
}

/// Executes focus commands (spec §3.6, research focus-3 … -6, -16): brings the target window forward and makes it key,
/// moves the pointer for display commands, and focuses panes through `PaneResolver`.
///
/// `execute` is async and callable from any task; it never blocks a thread. Accessibility work runs on the AX executor
/// and waits are task sleeps. A newer command supersedes an in-flight one at its next checkpoint
/// (failureReason "superseded"). The injected `isInputRemote` gate is re-checked immediately before every activation,
/// raise, warp and click; when it is true the command aborts with failureReason "gatedRemoteInput". Likewise, user
/// mouse or trackpad use since the command started (`lastUserPointerActivity`) aborts it with "userPointerActive".
public final class FocusController: Sendable {
    /// Sightline's own process, never a focus target.
    public let ownPID: pid_t
    private let executor: AXExecutor
    private let registry: AXWindowRegistry
    private let windowList: WindowListProvider
    private let tracker: WindowTracker
    private let pointer: PointerController
    private let panes: PaneResolver
    private let isInputRemote: @Sendable () -> Bool
    private let lastUserPointerActivity: @Sendable () -> Timestamp?
    private let state = OSAllocatedUnfairLock(initialState: State())
    static let recordCapacity = 32

    private struct State: Sendable {
        var generation: UInt64 = 0
        var allowPrivateFallback = true
        var allowClickFallback = true
        var ignoredBundleIDs: Set<String> = []
        var tuning = FocusTuning()
        var records: [FocusExecutionRecord] = []
    }

    init(executor: AXExecutor, registry: AXWindowRegistry, windowList: WindowListProvider, tracker: WindowTracker,
         pointer: PointerController, panes: PaneResolver, isInputRemote: @escaping @Sendable () -> Bool,
         lastUserPointerActivity: @escaping @Sendable () -> Timestamp?, ownPID: pid_t) {
        self.executor = executor
        self.registry = registry
        self.windowList = windowList
        self.tracker = tracker
        self.pointer = pointer
        self.panes = panes
        self.isInputRemote = isInputRemote
        self.lastUserPointerActivity = lastUserPointerActivity
        self.ownPID = ownPID
    }

    // MARK: - Configuration (thread-safe)

    /// Use the private SkyLight backend when public activation cannot be verified (default true). The crash guard
    /// (`PrivateFocusGuard`) can still disable it.
    public var allowPrivateFallback: Bool {
        get { state.withLock { $0.allowPrivateFallback } }
        set { state.withLock { $0.allowPrivateFallback = newValue } }
    }

    /// Allow the pane click fallback in allowlisted apps (mirror `SightlineSettings.allowClickFallback`; default true).
    public var allowClickFallback: Bool {
        get { state.withLock { $0.allowClickFallback } }
        set { state.withLock { $0.allowClickFallback = newValue } }
    }

    /// Apps set to "Ignore" (mirror `SightlineSettings.ignoredBundleIDs`): never focused, screen switches included.
    public var ignoredBundleIDs: Set<String> {
        get { state.withLock { $0.ignoredBundleIDs } }
        set { state.withLock { $0.ignoredBundleIDs = newValue } }
    }

    /// Timing parameters of the focus state machine.
    public var tuning: FocusTuning {
        get { state.withLock { $0.tuning } }
        set { state.withLock { $0.tuning = newValue } }
    }

    /// The last executions, oldest first, for diagnostics.
    public var recentExecutions: [FocusExecutionRecord] { state.withLock { $0.records } }

    /// Makes any in-flight command stop at its next checkpoint (failureReason "superseded").
    public func cancelInFlight() {
        state.withLock { $0.generation &+= 1 }
    }

    // MARK: - Execution

    /// Executes `command` against the current desktop and returns what happened: success, backend, attempts, latency
    /// and a failure class (`FocusFailureReason`). `layout` is the current display arrangement.
    public func execute(_ command: FocusCommand, layout: DisplayLayout) async -> ExecutionResult {
        let generation = state.withLock { s -> UInt64 in
            s.generation &+= 1
            return s.generation
        }
        let gate = isInputRemote
        let pointerActivity = lastUserPointerActivity
        let started = FocusClock.now()
        let checkpoint: @Sendable () -> String? = { [state] in
            if gate() { return FocusFailureReason.gatedRemoteInput }
            if state.withLock({ $0.generation }) != generation { return FocusFailureReason.superseded }
            // The user took the mouse or trackpad after the decision: mouse priority wins over the rest of the command.
            if let t = pointerActivity(), t >= started { return FocusFailureReason.userPointerActive }
            return nil
        }
        let run = Execution(command: command, checkpoint: checkpoint, tuning: tuning)

        let result: ExecutionResult
        if let reason = checkpoint() {
            result = run.finish(false, .none, reason)
        } else if !AXTrust.isTrusted {
            result = run.finish(false, .none, FocusFailureReason.accessibilityDenied)
        } else {
            switch command {
            case .focusDisplay(let display, let preferred):
                result = await focusDisplay(display, preferred: preferred, layout: layout, run)
            case .focusWindow(let window):
                result = await focusWindow(window, layout: layout, run)
            case .focusPane(let pane):
                result = await focusPane(pane, layout: layout, run)
            }
        }

        windowList.invalidate()
        tracker.refresh()
        run.record.result = result
        let record = run.record
        state.withLock { s in
            s.records.append(record)
            if s.records.count > Self.recordCapacity { s.records.removeFirst(s.records.count - Self.recordCapacity) }
        }
        let checks = record.checks.joined(separator: ",")
        Log.focus.info("""
            \(command.description, privacy: .public) → \(result.succeeded ? "ok" : (result.failureReason ?? "failed"), privacy: .public) \
            backend=\(result.backend.rawValue, privacy: .public) attempts=\(result.attempts) \
            \(Int(result.latency * 1000)) ms source=\(record.source ?? "-", privacy: .public) checks=[\(checks, privacy: .public)]
            """)
        return result
    }

    // MARK: - Commands

    private func focusDisplay(_ display: DisplayKey, preferred: SightlineCore.WindowRef?, layout: DisplayLayout,
                              _ run: Execution) async -> ExecutionResult {
        guard layout.display(display) != nil else { return run.finish(false, .none, FocusFailureReason.displayNotFound) }
        let env = environment(layout: layout)
        let plan = FocusPlanner.target(forDisplay: display, preferred: preferred,
                                       recentWindowIDs: tracker.recentWindowIDs(on: display), in: env)
        switch plan {
        case .pointerOnly:
            run.record.source = "pointerOnly"
            if let reason = warp(onto: display, window: nil, layout: layout, run) { return run.finish(false, .none, reason) }
            return run.finish(false, .pointerOnly, FocusFailureReason.noEligibleWindow)
        case .window(let window, let source):
            run.record.source = source.rawValue
            run.record.targetKey = window.key
            let outcome = await focus(window: window, run)
            if case .failure(let reason) = outcome, Self.isAbort(reason) { return run.finish(false, .none, reason) }
            // The pointer follows the user's gaze even when keyboard focus could not be verified.
            if let reason = warp(onto: display, window: window, layout: layout, run) { return run.finish(false, .none, reason) }
            switch outcome {
            case .success(let backend): return run.finish(true, backend, nil)
            case .failure(let reason): return run.finish(false, run.lastBackend, reason)
            }
        }
    }

    private func focusWindow(_ window: SightlineCore.WindowRef, layout: DisplayLayout, _ run: Execution) async -> ExecutionResult {
        let (eligibility, live) = FocusPlanner.eligibility(of: window, in: environment(layout: layout))
        guard eligibility == .eligible, let live else {
            return run.finish(false, .none, FocusFailureReason.ineligible(eligibility))
        }
        run.record.targetKey = live.key
        switch await focus(window: live, run) {
        case .success(let backend): return run.finish(true, backend, nil)
        case .failure(let reason): return run.finish(false, Self.isAbort(reason) ? .none : run.lastBackend, reason)
        }
    }

    private func focusPane(_ pane: PaneRef, layout: DisplayLayout, _ run: Execution) async -> ExecutionResult {
        let (eligibility, live) = FocusPlanner.eligibility(of: pane.window, in: environment(layout: layout))
        guard eligibility == .eligible, let live else {
            return run.finish(false, .none, FocusFailureReason.ineligible(eligibility))
        }
        run.record.targetKey = "\(live.key)/\(pane.paneID)"
        // The pane's window gets focus first (a no-op when it already has it).
        if case .failure(let reason) = await focus(window: live, run) {
            return run.finish(false, Self.isAbort(reason) ? .none : run.lastBackend, reason)
        }
        // Pane frames were resolved against the window's frame at that time: follow a move, distrust a resize.
        var target = pane
        target.window = live
        var allowClick = allowClickFallback
        let old = pane.window.frame, new = live.frame
        if WindowMatching.framesMatch(CGRect(origin: .zero, size: old.size), CGRect(origin: .zero, size: new.size)) {
            target.frame = pane.frame.offsetBy(dx: new.minX - old.minX, dy: new.minY - old.minY)
        } else {
            allowClick = false
        }
        let outcome = await panes.focus(target, allowClickFallback: allowClick, verifyDelay: run.tuning.paneVerifyDelay,
                                        checkpoint: run.checkpoint)
        run.attempts += 1
        return run.finish(outcome.succeeded, outcome.backend, outcome.failureReason)
    }

    // MARK: - Window focusing state machine

    private enum Outcome {
        case success(ExecutionResult.Backend)
        case failure(String)
    }

    private static func isAbort(_ reason: String) -> Bool {
        reason == FocusFailureReason.gatedRemoteInput || reason == FocusFailureReason.superseded
            || reason == FocusFailureReason.userPointerActive
    }

    /// Focuses `target` (a live, eligible window):
    /// 1. already focused → done;
    /// 2. app frontmost → AXMain + AXRaise only (same-app switch, research focus-5);
    /// 3. otherwise (AXMain alone first when `setMainBeforeActivating`), activate(options: []), wait up to 300 ms for
    ///    the app to become frontmost, then AXMain, plus AXRaise only once the app was seen frontmost (raising a window
    ///    whose app refused activation would make it look focused while keys still go elsewhere);
    /// 4. verify at about +50 and +150 ms (frontmost pid AND the app's focused window is the target); re-assert up to
    ///    `maxReasserts` times (raising again only while the app is frontmost);
    /// 5. still unverified and allowed: the private SkyLight backend, then verify again.
    private func focus(window target: SightlineCore.WindowRef, _ run: Execution) async -> Outcome {
        let tuning = run.tuning
        let pid = target.pid
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            return .failure(FocusFailureReason.appNotRunning)
        }
        let registry = self.registry
        let initial = await executor.run { registry.observe(pid: pid) }
        if FocusVerifier.verdict(initial, target: target) == .verified {
            run.record.checks.append("alreadyFocused")
            return .success(.publicAX)
        }
        let wasFrontmost = initial.frontmostPID == pid
        run.record.wasFrontmost = run.record.wasFrontmost ?? wasFrontmost
        run.lastBackend = .publicAX

        var frontmost = wasFrontmost
        if !wasFrontmost {
            if tuning.setMainBeforeActivating, let failure = await assertMain(target, raise: false, run) { return .failure(failure) }
            let activation = await activate(app, run)
            if let reason = activation.abort { return .failure(reason) }
            frontmost = activation.frontmost
        }
        if let failure = await assertMain(target, raise: frontmost, run) { return .failure(failure) }
        run.attempts += 1
        var lastAssert = FocusClock.now()
        var reasserts = 0
        var lastVerdict = FocusVerdict.notFrontmost

        verification: while true {
            for (index, delay) in [tuning.firstVerifyDelay, tuning.settleVerifyDelay].enumerated() {
                await FocusClock.sleep(lastAssert + delay - FocusClock.now())
                if let reason = run.interrupted() { return .failure(reason) }
                let observation = await executor.run { registry.observe(pid: pid) }
                let verdict = FocusVerifier.verdict(observation, target: target)
                run.record.checks.append(verdict.rawValue)
                lastVerdict = verdict
                let settled = index == 1
                if verdict == .verified {
                    if settled { return .success(.publicAX) }
                    continue
                }
                // Not verified: re-assert at the settle check, or right away when the wrong window of the app took
                // focus (the app restoring its own key window as activation completes).
                guard settled || verdict == .wrongWindow else { continue }
                guard reasserts < tuning.maxReasserts else { break verification }
                reasserts += 1
                run.attempts += 1
                var frontmostNow = observation.frontmostPID == pid
                if !frontmostNow {
                    let activation = await activate(app, run)
                    if let reason = activation.abort { return .failure(reason) }
                    frontmostNow = activation.frontmost
                }
                if let failure = await assertMain(target, raise: frontmostNow, run) { return .failure(failure) }
                lastAssert = FocusClock.now()
                continue verification
            }
            break
        }

        guard allowPrivateFallback, target.windowID != 0, FocusPrivateSymbols.skyLightFocusAvailable, !PrivateFocusGuard.isDisabled else {
            return .failure(lastVerdict.rawValue)
        }
        if let reason = run.checkpoint() { return .failure(reason) }
        run.attempts += 1
        run.lastBackend = .privateSkyLight
        let checkpoint = run.checkpoint
        let outcome = await executor.run { () -> FocusPrivateSymbols.SkyLightFocusOutcome in
            if let reason = checkpoint() { return .failed(reason) }
            let outcome = FocusPrivateSymbols.skyLightFocus(pid: pid, windowID: target.windowID)
            if outcome == .posted { _ = registry.setMainAndRaise(target, checkpoint: checkpoint) }
            return outcome
        }
        run.record.privateBackend = "\(outcome)"
        if case .failed(let reason) = outcome, Self.isAbort(reason) { return .failure(reason) }
        guard outcome == .posted else { return .failure(lastVerdict.rawValue) }
        lastAssert = FocusClock.now()
        for (index, delay) in [tuning.firstVerifyDelay, tuning.settleVerifyDelay].enumerated() {
            await FocusClock.sleep(lastAssert + delay - FocusClock.now())
            if let reason = run.interrupted() { return .failure(reason) }
            let verdict = FocusVerifier.verdict(await executor.run { registry.observe(pid: pid) }, target: target)
            run.record.checks.append("private:\(verdict.rawValue)")
            lastVerdict = verdict
            if verdict == .verified && index == 1 { return .success(.privateSkyLight) }
        }
        return .failure(lastVerdict.rawValue)
    }

    /// AXMain (+ AXRaise) on the AX executor, gated right before the side effect. Returns a failure reason, or nil.
    private func assertMain(_ target: SightlineCore.WindowRef, raise: Bool = true, _ run: Execution) async -> String? {
        let checkpoint = run.checkpoint
        let registry = self.registry
        switch await executor.run({ registry.setMainAndRaise(target, raise: raise, checkpoint: checkpoint) }) {
        case .asserted: return nil
        case .windowNotFound: return FocusFailureReason.windowNotFound
        case .refused(let reason): return reason
        }
    }

    /// Requests activation, then waits (task sleeps, never blocking) up to `activationTimeout` for the app to become
    /// frontmost. Returns an abort reason (nil to go on, also when the app did not become frontmost in time:
    /// verification decides) and whether the app was seen frontmost.
    private func activate(_ app: NSRunningApplication, _ run: Execution) async -> (abort: String?, frontmost: Bool) {
        if let reason = run.checkpoint() { return (reason, false) }
        let pid = app.processIdentifier
        let start = FocusClock.now()
        // VERIFY: activation requested off the main thread; a request, not a guarantee, since macOS 14 (focus-3).
        run.record.activationRequested = app.activate(options: [])
        while FocusClock.now() - start < run.tuning.activationTimeout {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                run.record.activationWait = FocusClock.now() - start
                return (nil, true)
            }
            await FocusClock.sleep(run.tuning.activationPollInterval)
            if let reason = run.interrupted() { return (reason, false) }
        }
        // NSWorkspace only updates while the main run loop runs: ask Accessibility before giving up on the wait.
        let registry = self.registry
        let frontmost = await executor.run({ registry.frontmostPID() }) == pid
        if frontmost { run.record.activationWait = FocusClock.now() - start }
        return (nil, frontmost)
    }

    /// Moves the pointer onto `display` unless it is already there. Returns an abort reason, or nil.
    private func warp(onto display: DisplayKey, window: SightlineCore.WindowRef?, layout: DisplayLayout, _ run: Execution) -> String? {
        if let reason = run.checkpoint() { return reason }
        let outcome = pointer.warp(onto: display, window: window, layout: layout)
        run.record.warp = outcome
        return outcome == .gated ? FocusFailureReason.gatedRemoteInput : nil
    }

    /// What eligibility rules need, read fresh at execution time.
    private func environment(layout: DisplayLayout) -> FocusEnvironment {
        let onScreen = windowList.windows(layout: layout, maxAge: 0.05)
        let pids = Set(onScreen.map(\.pid))
        let hidden = NSWorkspace.shared.runningApplications.filter { pids.contains($0.processIdentifier) && $0.isHidden }
        return FocusEnvironment(onScreen: onScreen, hiddenPIDs: Set(hidden.map(\.processIdentifier)), ownPID: ownPID,
                                stripWindowIDs: tracker.stageManagerStripWindowIDs, ignoredBundleIDs: ignoredBundleIDs)
    }
}

/// Per-command bookkeeping. Used only by the task executing the command (never shared across tasks); it is a class so
/// the helpers can update counters and the diagnostics record in place.
private final class Execution {
    let command: FocusCommand
    let checkpoint: @Sendable () -> String?
    let tuning: FocusTuning
    let start = FocusClock.now()
    var attempts = 0
    var lastBackend: ExecutionResult.Backend = .none
    var record: FocusExecutionRecord

    init(command: FocusCommand, checkpoint: @escaping @Sendable () -> String?, tuning: FocusTuning) {
        self.command = command
        self.checkpoint = checkpoint
        self.tuning = tuning
        record = FocusExecutionRecord(result: ExecutionResult(command: command, succeeded: false, backend: .none, attempts: 0,
                                                              latency: 0, finishedAt: start))
    }

    /// Superseded, cancelled or stopped by the user's mouse (checked between waits; the remote-input gate is checked
    /// before side effects).
    func interrupted() -> String? {
        if Task.isCancelled { return FocusFailureReason.superseded }
        let reason = checkpoint()
        return reason == FocusFailureReason.superseded || reason == FocusFailureReason.userPointerActive ? reason : nil
    }

    func finish(_ succeeded: Bool, _ backend: ExecutionResult.Backend, _ failureReason: String?) -> ExecutionResult {
        let end = FocusClock.now()
        return ExecutionResult(command: command, succeeded: succeeded, backend: backend, attempts: attempts,
                               latency: end - start, failureReason: succeeded ? nil : failureReason, finishedAt: end)
    }
}
