import ApplicationServices
import Darwin
import Foundation
import os
import SightlineCore

/// A dedicated thread running its own CFRunLoop that owns every AXUIElement and AXObserver Sightline creates
/// (research focus-11, -12). AX types are not Sendable in Swift 6, so they are created, used and released only inside
/// work submitted here; only Sendable values (pids, window ids, frames, results) leave the thread.
///
/// Work runs serially in submission order. An Accessibility call to a busy app blocks for up to its messaging
/// timeout, so callers never wait on this thread synchronously: they `await run { ... }` or `post` work. AXObserver
/// run-loop sources are added to this thread's run loop, so observer callbacks arrive here too.
public final class AXExecutor: Sendable {
    /// Process-wide Accessibility messaging timeout, set on the system-wide element at startup (research focus-12:
    /// 1 s instead of the default of about 6 s). Elements on the focus path get shorter per-element timeouts.
    public static let globalMessagingTimeout: Float = 1.0

    /// Name of the executor thread (visible in debuggers and samples).
    public let name: String
    // The executor thread's run loop. Written once before `init` returns and never changed; other threads only pass
    // it to the thread-safe CFRunLoopPerformBlock / CFRunLoopWakeUp / CFRunLoopStop.
    nonisolated(unsafe) private let runLoop: CFRunLoop
    /// pthread_self() of the executor thread, for `isCurrent`.
    private let threadID: UInt
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    private struct Handoff {
        var runLoop: CFRunLoop
        var threadID: UInt
    }

    /// Starts the executor thread and sets the process-wide messaging timeout. Blocks the caller only until the thread's
    /// run loop exists (microseconds).
    public init(name: String = "dev.sightline.app.ax") {
        self.name = name
        let handoff = OSAllocatedUnfairLock<Handoff?>(uncheckedState: nil)
        let ready = DispatchSemaphore(value: 0)
        let stopped = self.stopped
        let thread = Thread {
            let current: CFRunLoop = CFRunLoopGetCurrent()
            // A source that never fires keeps CFRunLoopRun from returning while no observer is registered yet.
            var context = CFRunLoopSourceContext()
            if let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) {
                CFRunLoopAddSource(current, keepAlive, .commonModes)
            }
            handoff.withLockUnchecked { $0 = Handoff(runLoop: current, threadID: UInt(bitPattern: pthread_self())) }
            ready.signal()
            while !stopped.withLock({ $0 }) {
                CFRunLoopRun()
            }
        }
        thread.name = name
        thread.qualityOfService = .userInitiated
        thread.start()
        ready.wait()
        let started = handoff.withLockUnchecked { $0! }
        runLoop = started.runLoop
        threadID = started.threadID
        post {
            _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), AXExecutor.globalMessagingTimeout)
        }
    }

    /// Whether the caller is running on the executor thread.
    public var isCurrent: Bool { UInt(bitPattern: pthread_self()) == threadID }

    /// Runs `work` on the executor thread and returns its result. Never blocks the calling thread.
    public func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            post { continuation.resume(returning: work()) }
        }
    }

    /// Submits `work` to run on the executor thread without waiting for it.
    public func post(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(runLoop)
    }

    /// Submits `work` after `delay` seconds (uptime-based, unaffected by wall-clock changes).
    public func post(after delay: Double, _ work: @escaping @Sendable () -> Void) {
        let seconds = delay.isFinite ? min(max(0, delay), 3600) : 0
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { [self] in
            post(work)
        }
    }

    /// Stops the executor thread after the work already submitted. Only for teardown; the app keeps one executor for
    /// its whole life.
    public func shutdown() {
        stopped.withLock { $0 = true }
        post { CFRunLoopStop(CFRunLoopGetCurrent()) }
    }
}

/// Time for the focus module, on Sightline's timebase (uptime seconds; never Date or ContinuousClock).
enum FocusClock {
    /// Current uptime in seconds.
    @inline(__always) static func now() -> Timestamp { ProcessInfo.processInfo.systemUptime }

    /// Suspends the calling task for `seconds` (never blocks a thread). Cancellation ends the wait early.
    static func sleep(_ seconds: Double) async {
        guard seconds.isFinite, seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(min(seconds, 60) * 1_000_000_000))
    }
}
