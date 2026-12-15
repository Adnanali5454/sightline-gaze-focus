import AppKit
import Foundation
import os
import SightlineCore

/// The focus module in one object: window tracking, the on-screen window list, focus execution, pointer warps and
/// split panes. The runtime creates one at launch and keeps it for the app's life.
///
/// Its methods match the runtime's `FocusPort` requirements exactly (`start`, `focusSnapshot`, `eligibleWindows`,
/// `paneLayout(for:near:)`, `execute(_:layout:)`, `cancelInFlight`, `setAllowClickFallback`, `setIgnoredBundleIDs`,
/// `setLinkedEdges`), so the runtime can adopt it with `extension FocusPlatform: FocusPort {}`.
///
/// Threading rules:
/// - Synchronous, lock-protected, never waiting on Accessibility or the main thread, safe on any thread including the
///   camera's video queue: `focusSnapshot()`, `snapshot()`, `eligibleWindows()`, `windows(layout:)`,
///   `paneLayout(for:near:)`, `panes.cachedLayout(for:)`, `panes.requestLayout(for:at:)`, `tracker.recentWindowIDs(on:)`,
///   the setters, and everything on `pointer`.
/// - Async (call from a Task; never blocks a thread): `execute(_:layout:)`, `panes.resolveLayout(for:at:)`.
/// - Every AXUIElement and AXObserver lives on `executor`'s thread; nothing Accessibility-typed crosses the API.
/// - Events (`setEventHandler`) arrive on a private serial queue.
/// - All points and rects are desktop space (top-left of the main display, y down); all times are uptime seconds.
public final class FocusPlatform: Sendable {
    /// The thread that owns every Accessibility object.
    public let executor: AXExecutor
    /// Accessibility features apps turned out not to support (diagnostics).
    public let capabilities: AXCapabilities
    /// Eligible on-screen windows, front to back (100 ms cache).
    public let windowList: WindowListProvider
    /// Focused window, per-display recently used windows, focus events.
    public let tracker: WindowTracker
    /// Pointer warps, per-display pointer memory, Universal Control linked edges, the warp log.
    public let pointer: PointerController
    /// Split panes of allowlisted apps.
    public let panes: PaneResolver
    /// Executes `FocusCommand`s.
    public let controller: FocusController
    let registry: AXWindowRegistry
    private let layoutProvider: @Sendable () -> DisplayLayout

    /// - Parameters:
    ///   - isInputRemote: true while Universal Control has the keyboard or pointer on another Mac. Called right before
    ///     every activation, raise, warp and click, from any thread; it must be cheap and must not block.
    ///   - layout: the current display arrangement (for example `DisplayTopology.layoutProvider`), called from any thread.
    ///   - lastUserPointerActivity: when the user last used this Mac's mouse or trackpad (Sightline's own events
    ///     excluded; a held button counts as now). A command stops before its next side effect once this is later than
    ///     its start. Called from any thread; it must be cheap and must not block.
    public init(isInputRemote: @escaping @Sendable () -> Bool, layout: @escaping @Sendable () -> DisplayLayout,
                lastUserPointerActivity: @escaping @Sendable () -> Timestamp? = { nil }, ownPID: pid_t = getpid()) {
        let executor = AXExecutor()
        let capabilities = AXCapabilities()
        let windowList = WindowListProvider(ownPID: ownPID)
        let registry = AXWindowRegistry(executor: executor, windowList: windowList, layout: layout, capabilities: capabilities)
        let events = DispatchQueue(label: "dev.sightline.app.focus.events", qos: .userInitiated)
        let tracker = WindowTracker(executor: executor, registry: registry, windowList: windowList, layout: layout,
                                    events: events, ownPID: ownPID)
        let pointer = PointerController(isInputRemote: isInputRemote)
        let panes = PaneResolver(executor: executor, registry: registry, windowList: windowList, pointer: pointer,
                                 layout: layout, isInputRemote: isInputRemote)
        self.executor = executor
        self.capabilities = capabilities
        self.windowList = windowList
        self.registry = registry
        self.layoutProvider = layout
        self.tracker = tracker
        self.pointer = pointer
        self.panes = panes
        self.controller = FocusController(executor: executor, registry: registry, windowList: windowList, tracker: tracker,
                                          pointer: pointer, panes: panes, isInputRemote: isInputRemote,
                                          lastUserPointerActivity: lastUserPointerActivity, ownPID: ownPID)
        tracker.setGeometryHandler { pid, windowID in panes.invalidate(pid: pid, windowID: windowID) }
        tracker.setTerminationHandler { pid in panes.forget(pid: pid) }
    }

    /// Starts tracking. Call once at launch after NSApplication is initialized (any thread). Checks the private
    /// backend's crash guard and logs which private symbols resolved. Never prompts for permissions.
    public func start() {
        PrivateFocusGuard.checkAtLaunch()
        FocusPrivateSymbols.logAvailability()
        if !AXTrust.isTrusted { Log.focus.notice("Accessibility is not granted yet; focus commands will fail until it is") }
        tracker.start()
    }

    /// Stops tracking and releases the Accessibility observers.
    public func stop() {
        tracker.stop()
        controller.cancelInFlight()
    }

    /// `FocusPort`: where focus and the pointer are now, for the per-frame pipeline. Same as `snapshot()`, and also
    /// learns the user's pointer position per display from the reads (Sightline's own warps, remote input and points
    /// near Universal Control edges excluded), which later display warps return to. Synchronous; never blocks.
    public func focusSnapshot() -> FocusSnapshot {
        let snapshot = snapshot()
        if let location = snapshot.pointer {
            pointer.observePointer(location, at: FocusClock.now(), layout: layoutProvider())
        }
        return snapshot
    }

    /// `FocusPort`: eligible on-screen windows front to back, with displays from the current layout (~100 ms cache).
    public func eligibleWindows() -> [SightlineCore.WindowRef] {
        windowList.windows(layout: layoutProvider())
    }

    /// `FocusPort`: the cached pane layout of `window` (call only for windows in pane mode), and a background refresh
    /// when it is stale or `point` lies outside its panes. Returns immediately; nil until the first resolution lands.
    public func paneLayout(for window: SightlineCore.WindowRef, near point: CGPoint) -> PaneLayout? {
        panes.requestLayout(for: window, at: point)
        return panes.cachedLayout(for: window)
    }

    /// `FocusPort`: makes an in-flight command stop at its next checkpoint (pause, lock, sleep).
    public func cancelInFlight() {
        controller.cancelInFlight()
    }

    /// `FocusPort`: allows the pane click fallback in allowlisted apps (`SightlineSettings.allowClickFallback`).
    public func setAllowClickFallback(_ allowed: Bool) {
        controller.allowClickFallback = allowed
    }

    /// `FocusPort`: apps set to "Ignore" (`SightlineSettings.ignoredBundleIDs`); no command focuses their windows,
    /// screen switches included.
    public func setIgnoredBundleIDs(_ ids: Set<String>) {
        controller.ignoredBundleIDs = ids
    }

    /// `FocusPort`: the display sides Universal Control links to another Mac. Pointer warps keep 64 pt away from them
    /// and pointer memory is never recorded near them.
    public func setLinkedEdges(_ edges: [(DisplayKey, SharedEdge.Side)]) {
        pointer.setLinkedEdges(edges)
    }

    /// Where focus and the pointer are now, with the focused pane when a fresh pane layout of the focused window knows
    /// it. Synchronous and cheap; safe on the camera's video queue. Has no side effects (unlike `focusSnapshot()`).
    public func snapshot() -> FocusSnapshot {
        var snapshot = tracker.snapshot()
        if let window = snapshot.focusedWindow, let layout = panes.cachedLayout(for: window) {
            snapshot.focusedPaneID = layout.focusedPaneID
        }
        return snapshot
    }

    /// Eligible on-screen windows front to back (the input to `GazeTargetPicker`). Synchronous; safe on any thread.
    public func windows(layout: DisplayLayout) -> [SightlineCore.WindowRef] {
        windowList.windows(layout: layout)
    }

    /// Executes a focus command (see `FocusController.execute`).
    public func execute(_ command: FocusCommand, layout: DisplayLayout) async -> ExecutionResult {
        await controller.execute(command, layout: layout)
    }

    /// Receives focus changes and permission loss on a private serial queue.
    public func setEventHandler(_ handler: (@Sendable (FocusPlatformEvent) -> Void)?) {
        tracker.setEventHandler(handler)
    }

    /// Which private symbols resolved on this system.
    public var privateSymbolAvailability: [String: Bool] { FocusPrivateSymbols.availability }
}
