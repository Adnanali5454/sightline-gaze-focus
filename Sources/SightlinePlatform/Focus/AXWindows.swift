import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import SightlineCore

/// Accessibility elements of apps and their windows, by CGWindowID and back, shared by the tracker, the focus
/// controller and the pane resolver.
///
/// Confined to the AX executor thread: every method must be called from work submitted to `executor`, and no
/// AXUIElement it holds ever leaves that thread. That is why this non-Sendable state may be marked @unchecked Sendable.
final class AXWindowRegistry: @unchecked Sendable {
    let executor: AXExecutor
    let windowList: WindowListProvider
    let layout: @Sendable () -> DisplayLayout
    let capabilities: AXCapabilities
    /// Per-element messaging timeout for app and window elements (focus path, research focus-12).
    var elementTimeout: Double = 0.3

    // No per-element timeout here: setting one on the system-wide element changes the process-wide timeout that
    // AXExecutor sets to 1 s.
    private lazy var systemWideElement: AXUIElement = AXUIElementCreateSystemWide()
    private var appElements: [pid_t: AXUIElement] = [:]
    private var windowsByID: [pid_t: [CGWindowID: AXUIElement]] = [:]
    private var idsByElement: [AXUIElement: (pid: pid_t, windowID: CGWindowID)] = [:]

    init(executor: AXExecutor, windowList: WindowListProvider, layout: @escaping @Sendable () -> DisplayLayout,
         capabilities: AXCapabilities) {
        self.executor = executor
        self.windowList = windowList
        self.layout = layout
        self.capabilities = capabilities
    }

    /// The system-wide element (focused application, element at a screen position).
    var systemWide: AXUIElement {
        assert(executor.isCurrent)
        return systemWideElement
    }

    /// The application element for `pid`, with the focus-path timeout.
    func appElement(_ pid: pid_t) -> AXUIElement {
        assert(executor.isCurrent)
        if let element = appElements[pid] { return element }
        let element = AXUIElementCreateApplication(pid)
        element.setTimeout(elementTimeout)
        appElements[pid] = element
        return element
    }

    /// The frontmost app's pid, from the system-wide element (current even while the main run loop is busy), falling
    /// back to NSWorkspace, which only updates when the main run loop runs.
    func frontmostPID() -> pid_t? {
        if let app = systemWide.element(kAXFocusedApplicationAttribute), let pid = app.pid { return pid }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// CGWindowID of a window element: `_AXUIElementGetWindow` when available, else the unique on-screen window of
    /// `pid` with the same frame (never guessed when ambiguous). 0 when unknown.
    func windowID(of window: AXUIElement, pid: pid_t, frame: CGRect?) -> CGWindowID {
        assert(executor.isCurrent)
        if let known = idsByElement[window] { return known.windowID }
        var id: CGWindowID = FocusPrivateSymbols.windowID(of: window) ?? 0
        if id == 0, let frame,
           let match = WindowMatching.uniqueMatch(pid: pid, frame: frame, in: windowList.windows(layout: layout())) {
            id = match.windowID
        }
        if id != 0 { remember(window, pid: pid, windowID: id) }
        return id
    }

    /// A window element already mapped to an id (for notifications, which must not cost messages).
    func knownIdentity(of element: AXUIElement) -> (pid: pid_t, windowID: CGWindowID)? {
        assert(executor.isCurrent)
        return idsByElement[element]
    }

    /// The element of `target`, from the cache or by enumerating the app's kAXWindows (current Space plus its key and
    /// main windows).
    func element(for target: SightlineCore.WindowRef) -> AXUIElement? {
        assert(executor.isCurrent)
        if target.windowID != 0, let cached = windowsByID[target.pid]?[target.windowID] { return cached }
        var frameMatches: [AXUIElement] = []
        for window in appElement(target.pid).elements(kAXWindowsAttribute) {
            window.setTimeout(elementTimeout)
            let id = FocusPrivateSymbols.windowID(of: window)
            if let id {
                remember(window, pid: target.pid, windowID: id)
                if target.windowID != 0 && id == target.windowID { return window }
            }
            // Frame matching when the id is unknown on either side (no private symbol, or a target without an id).
            if id == nil || target.windowID == 0, let frame = window.frame, WindowMatching.framesMatch(frame, target.frame) {
                frameMatches.append(window)
            }
        }
        guard frameMatches.count == 1 else { return nil }
        if target.windowID != 0 { remember(frameMatches[0], pid: target.pid, windowID: target.windowID) }
        return frameMatches[0]
    }

    func remember(_ window: AXUIElement, pid: pid_t, windowID: CGWindowID) {
        idsByElement[window] = (pid, windowID)
        windowsByID[pid, default: [:]][windowID] = window
    }

    /// Forgets a dead element.
    func forget(_ window: AXUIElement) {
        assert(executor.isCurrent)
        guard let known = idsByElement.removeValue(forKey: window) else { return }
        windowsByID[known.pid]?[known.windowID] = nil
    }

    /// Forgets a closed window.
    func forget(pid: pid_t, windowID: CGWindowID) {
        assert(executor.isCurrent)
        guard let element = windowsByID[pid]?.removeValue(forKey: windowID) else { return }
        idsByElement[element] = nil
    }

    /// Forgets window elements whose windows no longer exist anywhere (apps that post no destroy notifications).
    func pruneDeadWindows() {
        assert(executor.isCurrent)
        let known = Array(idsByElement.values.map(\.windowID))
        guard !known.isEmpty else { return }
        let existing = windowList.existingWindowIDs(known)
        for (element, identity) in idsByElement where !existing.contains(identity.windowID) {
            idsByElement[element] = nil
            windowsByID[identity.pid]?[identity.windowID] = nil
        }
    }

    /// Forgets everything about a process (it quit).
    func forget(pid: pid_t) {
        assert(executor.isCurrent)
        appElements[pid] = nil
        windowsByID[pid] = nil
        idsByElement = idsByElement.filter { $0.value.pid != pid }
    }

    // MARK: - Focus operations

    enum AssertOutcome: Sendable, Equatable {
        /// AXMain and AXRaise were sent (their codes are diagnostics only: success is judged from state).
        case asserted(main: AXErrorKind, raise: AXErrorKind)
        case windowNotFound
        /// The checkpoint refused right before the side effect (remote input, superseded).
        case refused(String)
    }

    /// Sets AXMain and performs AXRaise on `target`. `checkpoint` is evaluated immediately before the first side
    /// effect; a non-nil reason aborts. A dead cached element is re-resolved once (research: InvalidUIElement →
    /// re-resolve by CGWindowID through kAXWindows).
    func setMainAndRaise(_ target: SightlineCore.WindowRef, raise: Bool = true, checkpoint: @Sendable () -> String?) -> AssertOutcome {
        assert(executor.isCurrent)
        guard var window = element(for: target) else { return .windowNotFound }
        if let reason = checkpoint() { return .refused(reason) }
        var main = AXRetry.run { window.setBool(kAXMainAttribute, true) }
        if AXErrorKind(main) == .invalidElement {
            forget(window)
            guard let fresh = element(for: target) else { return .windowNotFound }
            window = fresh
            if let reason = checkpoint() { return .refused(reason) }
            main = AXRetry.run { window.setBool(kAXMainAttribute, true) }
        }
        var raised = AXError.success
        if raise {
            if let reason = checkpoint() { return .refused(reason) }
            raised = AXRetry.run { window.perform(kAXRaiseAction) }
        }
        noteUnsupported(main, feature: kAXMainAttribute, pid: target.pid, bundleID: target.bundleID)
        noteUnsupported(raised, feature: kAXRaiseAction, pid: target.pid, bundleID: target.bundleID)
        return .asserted(main: AXErrorKind(main), raise: AXErrorKind(raised))
    }

    /// Reads back where focus is: the frontmost pid and, when it is `pid`, that app's focused window (id and frame).
    func observe(pid: pid_t) -> FocusObservation {
        assert(executor.isCurrent)
        let front = frontmostPID()
        guard front == pid else { return FocusObservation(frontmostPID: front) }
        let (error, value) = appElement(pid).copyValue(kAXFocusedWindowAttribute)
        guard let focused = AXDecode.element(value) else {
            if AXErrorKind(error) == .apiDisabled && !AXTrust.isTrusted {
                Log.focus.error("Accessibility permission is not granted")
            }
            return FocusObservation(frontmostPID: front)
        }
        let frame = focused.frame
        let id = windowID(of: focused, pid: pid, frame: frame)
        return FocusObservation(frontmostPID: front, focusedWindowID: id == 0 ? nil : id, focusedWindowFrame: frame)
    }

    /// Records unsupported attributes and actions per app.
    func noteUnsupported(_ error: AXError, feature: String, pid: pid_t, bundleID: String?) {
        guard AXErrorKind(error) == .unsupported else { return }
        capabilities.recordMissing(feature, app: AXCapabilities.appKey(bundleID: bundleID, pid: pid))
    }
}
