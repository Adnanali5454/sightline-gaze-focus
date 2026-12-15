import Dispatch

/// An actor whose executor is a serial dispatch queue. AVFoundation delivers sample buffers, KVO changes and
/// notifications as plain dispatch work, not Swift tasks; this lets such work enter the actor synchronously
/// once it runs on (or is sent to) that queue, keeping order and never letting non-Sendable capture objects
/// leave the queue.
protocol QueueBackedActor: Actor {
    /// The serial queue the actor runs on (its `unownedExecutor`).
    nonisolated var queue: DispatchSerialQueue { get }
}

extension QueueBackedActor {
    /// Runs `body` with the actor's isolation. The caller must already be executing on `queue`.
    ///
    /// macOS 15+ uses `assumeIsolated`, which asks the queue itself (SE-0424 `checkIsolated`). The macOS 14
    /// concurrency runtime cannot recognise a dispatch-queue executor outside a Swift task and would trap in
    /// `assumeIsolated`, so there `runOnQueueCheckedByDispatch` provides the same guarantee.
    nonisolated func runOnQueue<T: Sendable>(_ body: (isolated Self) throws -> T) rethrows -> T {
        if #available(macOS 15.0, *) {
            return try assumeIsolated(body)
        }
        return try runOnQueueCheckedByDispatch(body)
    }

    /// The macOS 14 path of `runOnQueue`: verifies with `dispatchPrecondition` that the caller runs on the
    /// actor's queue (so no other job of the actor can run meanwhile), then calls `body` the way the standard
    /// library's `assumeIsolated` does after its own check.
    nonisolated func runOnQueueCheckedByDispatch<T>(_ body: (isolated Self) throws -> T) rethrows -> T {
        dispatchPrecondition(condition: .onQueue(queue))
        return try withoutActuallyEscaping(body) { escapable in
            let unisolated = unsafeBitCast(escapable, to: ((Self) throws -> T).self)
            return try unisolated(self)
        }
    }

    /// Schedules `body` on the actor's queue, after everything already queued (FIFO, unlike separate Tasks).
    nonisolated func enqueue(_ body: @escaping @Sendable (isolated Self) -> Void) {
        queue.async { self.runOnQueue(body) }
    }
}
