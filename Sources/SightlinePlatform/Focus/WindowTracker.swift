import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import SightlineCore

/// Events the focus platform reports to the runtime. Delivered on a private serial queue, never on the AX executor.
public enum FocusPlatformEvent: Sendable {
    /// The focused window (or the frontmost app) changed.
    case focusChanged(FocusSnapshot)
    /// Accessibility calls are refused and AXIsProcessTrusted() is false: permission was revoked.
    case accessibilityDenied
}

/// Tracks which window has keyboard focus and which windows were used recently on each display (research focus-10,
/// -11). One AXObserver per regular app, on the application element, runs on the AX executor; NSWorkspace activation,
/// launch, termination, hide and Space changes trigger re-reads. The result is a lock-protected snapshot readable
/// synchronously from any thread, including the camera's video queue.
///
/// Ignored: Sightline's own process, Universal Control, Stage Manager, the Dock, the window server and other system
/// UI (`FocusExclusions`); their activations never change the tracked focus.
public final class WindowTracker: Sendable {
    /// Notifications registered on each app element.
    static let notifications = [
        kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
        kAXWindowMovedNotification, kAXWindowResizedNotification,
    ]

    /// Sightline's own process, never tracked.
    public let ownPID: pid_t
    private let executor: AXExecutor
    private let registry: AXWindowRegistry
    private let windowList: WindowListProvider
    private let layoutProvider: @Sendable () -> DisplayLayout
    private let events: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let ax = TrackerAXState()
    private let tokens = OSAllocatedUnfairLock<[any NSObjectProtocol]>(uncheckedState: [])

    private struct State: Sendable {
        var running = false
        var frontmostPID: pid_t?
        var focusedWindow: SightlineCore.WindowRef?
        var mru = DisplayWindowMRU()
        var stripWindowIDs: Set<UInt32> = []
        var lastReconcile: Timestamp = -.infinity
        var lastRegistryPrune: Timestamp = -.infinity
        var lastStripRead: Timestamp = -.infinity
        var lastDeniedReport: Timestamp = -.infinity
        var eventHandler: (@Sendable (FocusPlatformEvent) -> Void)?
        var geometryHandler: (@Sendable (pid_t, UInt32) -> Void)?
        var terminationHandler: (@Sendable (pid_t) -> Void)?
    }

    init(executor: AXExecutor, registry: AXWindowRegistry, windowList: WindowListProvider,
         layout: @escaping @Sendable () -> DisplayLayout, events: DispatchQueue, ownPID: pid_t) {
        self.executor = executor
        self.registry = registry
        self.windowList = windowList
        self.layoutProvider = layout
        self.events = events
        self.ownPID = ownPID
    }

    // MARK: - Public API

    /// Starts observing. Call once, after NSApplication is initialized (any thread).
    public func start() {
        let wasRunning = state.withLock { s -> Bool in
            defer { s.running = true }
            return s.running
        }
        guard !wasRunning else { return }
        let center = NSWorkspace.shared.notificationCenter
        var observers: [any NSObjectProtocol] = []
        func observe(_ name: Notification.Name, _ handler: @escaping @Sendable (NSRunningApplication?) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { note in
                handler(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            })
        }
        observe(NSWorkspace.didActivateApplicationNotification) { [weak self] app in self?.appActivated(app) }
        observe(NSWorkspace.didLaunchApplicationNotification) { [weak self] app in self?.appLaunched(app) }
        observe(NSWorkspace.didTerminateApplicationNotification) { [weak self] app in self?.appTerminated(app) }
        observe(NSWorkspace.activeSpaceDidChangeNotification) { [weak self] _ in self?.refresh() }
        observe(NSWorkspace.didHideApplicationNotification) { [weak self] _ in self?.refresh() }
        observe(NSWorkspace.didUnhideApplicationNotification) { [weak self] _ in self?.refresh() }
        tokens.withLockUnchecked { $0 = observers }

        let running = NSWorkspace.shared.runningApplications
        executor.post { [self] in
            refreshOnExecutor()
            for app in running { observeApp(app) }
            Log.focus.info("window tracker started: observing \(self.ax.observations.count) apps")
        }
    }

    /// Stops observing and releases every observer.
    public func stop() {
        state.withLock { $0.running = false }
        let observers = tokens.withLockUnchecked { current -> [any NSObjectProtocol] in
            defer { current = [] }
            return current
        }
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        executor.post { [self] in
            for pid in Array(ax.observations.keys) { unobserveApp(pid) }
        }
    }

    /// Where keyboard focus and the pointer are now. Lock-protected, never blocks on Accessibility: safe on the
    /// camera's video queue. The focused display is the one the frontmost app's focused window overlaps most, else the
    /// pointer's display; `focusedPaneID` is filled in by `FocusPlatform.snapshot()`.
    public func snapshot() -> FocusSnapshot {
        let window = state.withLock { $0.focusedWindow }
        let pointer = CGEvent(source: nil)?.location
        let layout = layoutProvider()
        var focused = window
        if let frame = window?.frame {
            focused?.display = WindowListFilter.display(for: frame, in: layout) ?? layout.display(bestOverlapping: frame)?.key
        }
        let display = focused?.display ?? pointer.flatMap { layout.nearestDisplay(to: $0)?.key }
        return FocusSnapshot(focusedDisplay: display, focusedWindow: focused, focusedPaneID: nil, pointer: pointer)
    }

    /// Windows used on `display`, most recent first (CGWindowIDs; not necessarily still eligible).
    public func recentWindowIDs(on display: DisplayKey) -> [UInt32] {
        state.withLock { $0.mru.windowIDs(on: display) }
    }

    /// The per-display recently-used lists.
    public var recentWindows: DisplayWindowMRU { state.withLock { $0.mru } }

    /// Windows in a Stage Manager side strip at the last read (empty when Stage Manager is off).
    public var stageManagerStripWindowIDs: Set<UInt32> { state.withLock { $0.stripWindowIDs } }

    /// The frontmost app Sightline tracks (excluded apps such as Universal Control never replace it).
    public var frontmostPID: pid_t? { state.withLock { $0.frontmostPID } }

    /// Sets the handler for focus changes and permission loss (called on a private serial queue).
    public func setEventHandler(_ handler: (@Sendable (FocusPlatformEvent) -> Void)?) {
        state.withLock { $0.eventHandler = handler }
    }

    /// Re-reads the frontmost app and its focused window (asynchronously, on the AX executor).
    public func refresh() {
        executor.post { [self] in refreshOnExecutor() }
    }

    // MARK: - Internal hooks

    /// Called on the AX executor when a window moved, resized, minimized or closed (for the pane cache).
    func setGeometryHandler(_ handler: (@Sendable (pid_t, UInt32) -> Void)?) {
        state.withLock { $0.geometryHandler = handler }
    }

    /// Called on the AX executor when an app quit.
    func setTerminationHandler(_ handler: (@Sendable (pid_t) -> Void)?) {
        state.withLock { $0.terminationHandler = handler }
    }

    // MARK: - Workspace notifications (main thread) → executor

    private func appActivated(_ app: NSRunningApplication?) {
        guard let app else { return }
        let pid = app.processIdentifier, bundleID = app.bundleIdentifier
        executor.post { [self] in handleActivation(pid: pid, bundleID: bundleID) }
    }

    private func appLaunched(_ app: NSRunningApplication?) {
        guard let app else { return }
        executor.post { [self] in observeApp(app) }
    }

    private func appTerminated(_ app: NSRunningApplication?) {
        guard let app else { return }
        let pid = app.processIdentifier
        windowList.forget(pid: pid)
        executor.post { [self] in
            unobserveApp(pid)
            registry.forget(pid: pid)
            let handler = state.withLock { s -> (@Sendable (pid_t) -> Void)? in
                s.mru.removeAll(pid: pid)
                if s.focusedWindow?.pid == pid { s.focusedWindow = nil }
                if s.frontmostPID == pid { s.frontmostPID = nil }
                return s.terminationHandler
            }
            handler?(pid)
        }
    }

    // MARK: - Executor work

    private func refreshOnExecutor() {
        assert(executor.isCurrent)
        guard let pid = registry.frontmostPID() else { return }
        handleActivation(pid: pid, bundleID: windowList.bundleID(for: pid))
    }

    private func handleActivation(pid: pid_t, bundleID: String?) {
        assert(executor.isCurrent)
        guard pid != ownPID, !FocusExclusions.isExcluded(bundleID: bundleID) else { return }
        state.withLock { $0.frontmostPID = pid }
        if ax.observations[pid] == nil, let app = NSRunningApplication(processIdentifier: pid) { observeApp(app) }
        readFocus(pid: pid)
        reconcileIfDue()
        readStageManagerStripIfDue()
    }

    /// Reads the focused window of `pid` and publishes it if `pid` is still the tracked frontmost app.
    private func readFocus(pid: pid_t, attempt: Int = 0) {
        assert(executor.isCurrent)
        let (error, value) = registry.appElement(pid).copyValue(kAXFocusedWindowAttribute)
        var window: SightlineCore.WindowRef?
        if let element = AXDecode.element(value) {
            if let frame = element.frame {
                let id = registry.windowID(of: element, pid: pid, frame: frame)
                let layout = layoutProvider()
                let display = WindowListFilter.display(for: frame, in: layout) ?? layout.display(bestOverlapping: frame)?.key
                window = SightlineCore.WindowRef(pid: pid, windowID: id, bundleID: windowList.bundleID(for: pid), frame: frame, display: display)
            }
        } else {
            switch AXErrorKind(error) {
            case .cannotComplete where attempt < 2:
                // Busy right after activation: try again shortly instead of reporting "no focused window".
                executor.post(after: 0.25) { [self] in readFocus(pid: pid, attempt: attempt + 1) }
                return
            case .apiDisabled:
                if !AXTrust.isTrusted { reportAccessibilityDenied() }
            default:
                break
            }
        }
        publish(window, for: pid)
    }

    private func publish(_ window: SightlineCore.WindowRef?, for pid: pid_t) {
        let (changed, handler) = state.withLock { s -> (Bool, (@Sendable (FocusPlatformEvent) -> Void)?) in
            guard s.frontmostPID == pid else { return (false, nil) }
            let changed = s.focusedWindow != window
            s.focusedWindow = window
            if let w = window, w.windowID != 0, let display = w.display {
                s.mru.touch(windowID: w.windowID, pid: w.pid, display: display)
            }
            return (changed, s.eventHandler)
        }
        guard changed else { return }
        Log.focus.debug("focused window \(window?.key ?? "none", privacy: .public) on \(window?.display?.uuid ?? "-", privacy: .public)")
        if let handler {
            let snapshot = snapshot()
            events.async { handler(.focusChanged(snapshot)) }
        }
    }

    /// Handles an AXObserver notification (delivered on the executor's run loop).
    fileprivate func handle(notification: String, element: AXUIElement, pid: pid_t) {
        assert(executor.isCurrent)
        switch notification {
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            if state.withLock({ $0.frontmostPID }) == pid { readFocus(pid: pid) }
        case kAXWindowCreatedNotification:
            _ = registry.windowID(of: element, pid: pid, frame: nil)
        case kAXUIElementDestroyedNotification:
            // Fires for every destroyed element of the app: only windows we already know cost anything.
            guard let known = registry.knownIdentity(of: element) else { return }
            registry.forget(element)
            windowGone(pid: known.pid, windowID: known.windowID)
        case kAXWindowMiniaturizedNotification:
            if let known = registry.knownIdentity(of: element) { geometryChanged(pid: pid, windowID: known.windowID) }
            if state.withLock({ $0.frontmostPID }) == pid { readFocus(pid: pid) }
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            let id = registry.knownIdentity(of: element)?.windowID ?? registry.windowID(of: element, pid: pid, frame: nil)
            guard id != 0 else { return }
            geometryChanged(pid: pid, windowID: id)
            if state.withLock({ $0.focusedWindow?.windowID == id && $0.focusedWindow?.pid == pid }) {
                scheduleFocusRefresh(pid: pid)
            }
        default:
            break
        }
    }

    private func windowGone(pid: pid_t, windowID: UInt32) {
        let wasFocused = state.withLock { s -> Bool in
            s.mru.remove(windowID: windowID)
            return s.focusedWindow?.windowID == windowID && s.focusedWindow?.pid == pid
        }
        geometryChanged(pid: pid, windowID: windowID)
        if wasFocused { readFocus(pid: pid) }
    }

    private func geometryChanged(pid: pid_t, windowID: UInt32) {
        state.withLock { $0.geometryHandler }?(pid, windowID)
    }

    /// Moves and resizes arrive many times per second during a drag: re-read the focused frame once they settle.
    private func scheduleFocusRefresh(pid: pid_t) {
        guard !ax.focusRefreshPending else { return }
        ax.focusRefreshPending = true
        executor.post(after: 0.1) { [self] in
            ax.focusRefreshPending = false
            if state.withLock({ $0.frontmostPID }) == pid { readFocus(pid: pid) }
        }
    }

    /// Drops remembered windows that no longer exist or whose app quit (destroy notifications are unreliable in
    /// Chromium, Electron, Qt and JVM apps). At most every 2 s.
    private func reconcileIfDue() {
        let now = FocusClock.now()
        let ids = state.withLock { s -> [UInt32]? in
            guard now - s.lastReconcile >= 2 else { return nil }
            s.lastReconcile = now
            return s.mru.allWindowIDs
        }
        let pruneRegistry = state.withLock { s -> Bool in
            guard now - s.lastRegistryPrune >= 10 else { return false }
            s.lastRegistryPrune = now
            return true
        }
        if pruneRegistry { registry.pruneDeadWindows() }
        guard let ids, !ids.isEmpty else { return }
        let existing = windowList.existingWindowIDs(ids)
        let running = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        state.withLock { s in
            s.mru.removeAll { !existing.contains($0.windowID) || !running.contains($0.pid) }
        }
    }

    /// Re-reads the Stage Manager side strips, at most every second.
    private func readStageManagerStripIfDue() {
        let now = FocusClock.now()
        guard state.withLock({ s -> Bool in
            guard now - s.lastStripRead >= 1 else { return false }
            s.lastStripRead = now
            return true
        }) else { return }
        let ids = StageManagerStrip.isEnabled ? StageManagerStrip.stripWindowIDs() : []
        state.withLock { $0.stripWindowIDs = ids }
    }

    // MARK: - Observers

    private func observeApp(_ app: NSRunningApplication, attempt: Int = 0) {
        assert(executor.isCurrent)
        let pid = app.processIdentifier
        guard state.withLock({ $0.running }), pid > 0, pid != ownPID, !app.isTerminated, app.activationPolicy == .regular,
              !FocusExclusions.isExcluded(bundleID: app.bundleIdentifier), ax.observations[pid] == nil else { return }
        var created: AXObserver?
        let createError = AXObserverCreate(pid, trackerObserverCallback, &created)
        guard createError == .success, let observer = created else {
            retryObserve(app, attempt: attempt, reason: "\(createError.rawValue)")
            return
        }
        let element = registry.appElement(pid)
        let context = ObserverContext(tracker: self, pid: pid)
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        var registered: [String] = []
        for name in Self.notifications {
            let error = AXObserverAddNotification(observer, element, name as CFString, refcon)
            if error == .notificationAlreadyRegistered { registered.append(name); continue }
            switch AXErrorKind(error) {
            case .success:
                registered.append(name)
            case .cannotComplete:
                // Busy or still launching. Every further call would wait out the same timeout on this thread, so roll
                // back and retry the whole registration later.
                for done in registered { _ = AXObserverRemoveNotification(observer, element, done as CFString) }
                retryObserve(app, attempt: attempt, reason: "cannotComplete")
                return
            case .unsupported:
                registry.capabilities.recordMissing(name, app: AXCapabilities.appKey(bundleID: app.bundleIdentifier, pid: pid))
            case .apiDisabled:
                if !AXTrust.isTrusted { reportAccessibilityDenied() }
            default:
                break
            }
        }
        guard !registered.isEmpty else { return }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .commonModes)
        ax.observations[pid] = AppObservation(element: element, observer: observer, context: context, registered: registered)
    }

    /// Apps that are still launching refuse registration: retry with backoff (0.25 s … 4 s).
    private func retryObserve(_ app: NSRunningApplication, attempt: Int, reason: String) {
        guard attempt < 5, !app.isTerminated else {
            Log.focus.info("not observing pid \(app.processIdentifier): \(reason, privacy: .public)")
            return
        }
        executor.post(after: 0.25 * pow(2, Double(attempt))) { [self] in observeApp(app, attempt: attempt + 1) }
    }

    private func unobserveApp(_ pid: pid_t) {
        assert(executor.isCurrent)
        guard let observation = ax.observations.removeValue(forKey: pid) else { return }
        for name in observation.registered {
            _ = AXObserverRemoveNotification(observation.observer, observation.element, name as CFString)
        }
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observation.observer), .commonModes)
    }

    private func reportAccessibilityDenied() {
        let now = FocusClock.now()
        let handler = state.withLock { s -> (@Sendable (FocusPlatformEvent) -> Void)? in
            guard now - s.lastDeniedReport >= 10 else { return nil }
            s.lastDeniedReport = now
            return s.eventHandler
        }
        guard let handler else { return }
        Log.focus.error("Accessibility calls refused and the process is not trusted")
        events.async { handler(.accessibilityDenied) }
    }
}

/// C callback for every tracker AXObserver; `refcon` is the app's `ObserverContext`. Runs on the AX executor thread,
/// whose run loop holds the observer sources.
private let trackerObserverCallback: AXObserverCallback = { _, element, notification, refcon in
    guard let refcon else { return }
    let context = Unmanaged<ObserverContext>.fromOpaque(refcon).takeUnretainedValue()
    context.tracker?.handle(notification: notification as String, element: element, pid: context.pid)
}

/// Observer bookkeeping. Confined to the AX executor thread: touched only inside work submitted to the executor and in
/// AXObserver callbacks, which that thread's run loop delivers. Hence @unchecked Sendable.
private final class TrackerAXState: @unchecked Sendable {
    var observations: [pid_t: AppObservation] = [:]
    var focusRefreshPending = false
}

/// One app's observer. Releasing it (with its context) after removing the run-loop source stops its callbacks.
private final class AppObservation {
    let element: AXUIElement
    let observer: AXObserver
    let context: ObserverContext
    let registered: [String]

    init(element: AXUIElement, observer: AXObserver, context: ObserverContext, registered: [String]) {
        self.element = element
        self.observer = observer
        self.context = context
        self.registered = registered
    }
}

/// The refcon of an app's observer. The weak reference means a callback after teardown does nothing.
private final class ObserverContext {
    weak var tracker: WindowTracker?
    let pid: pid_t

    init(tracker: WindowTracker, pid: pid_t) {
        self.tracker = tracker
        self.pid = pid
    }
}

/// Stage Manager has no public API (research focus-2). Detection reads com.apple.WindowManager's GloballyEnabled; the
/// strips are read from the WindowManager process's Accessibility tree.
enum StageManagerStrip {
    static let bundleID = "com.apple.WindowManager"

    /// Whether Stage Manager is on.
    static var isEnabled: Bool {
        UserDefaults(suiteName: bundleID)?.bool(forKey: "GloballyEnabled") ?? false
    }

    /// CGWindowIDs shown in the side strips. VERIFY: undocumented layout (WindowManager app → AXGroup per display →
    /// AXList → AXButton carrying "AXWindowsIDs", after Rectangle's StageUtil); an empty set when it changes. Call on
    /// the AX executor thread.
    static func stripWindowIDs() -> Set<UInt32> {
        guard let manager = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return [] }
        let root = AXUIElementCreateApplication(manager.processIdentifier)
        root.setTimeout(0.2)
        var ids = Set<UInt32>()
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        let start = FocusClock.now()
        while !queue.isEmpty, visited < 80, FocusClock.now() - start < 0.05 {
            let (element, depth) = queue.removeFirst()
            visited += 1
            let values = element.values([kAXChildrenAttribute, AXPrivateAttribute.windowsIDs])
            if let numbers = values[AXPrivateAttribute.windowsIDs] as? [NSNumber] {
                ids.formUnion(numbers.map(\.uint32Value))
            }
            guard depth < 4 else { continue }
            for child in AXDecode.elements(values[kAXChildrenAttribute]).prefix(32) {
                child.setTimeout(0.2)
                queue.append((child, depth + 1))
            }
        }
        return ids
    }
}
