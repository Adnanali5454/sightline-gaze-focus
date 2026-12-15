import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os
import SightlineCore

/// Outcome of moving focus to a pane.
public struct PaneFocusOutcome: Sendable, Equatable {
    /// Whether the pane has keyboard focus (verified).
    public var succeeded: Bool
    /// `.publicAX` (AXFocused), `.clickFallback`, or `.none` when nothing was tried.
    public var backend: ExecutionResult.Backend
    /// A `FocusFailureReason` value when not succeeded.
    public var failureReason: String?

    /// An outcome; `failureReason` is ignored by callers when `succeeded`.
    public init(succeeded: Bool, backend: ExecutionResult.Backend, failureReason: String? = nil) {
        self.succeeded = succeeded
        self.backend = backend
        self.failureReason = failureReason
    }
}

/// Finds split panes in terminal and editor windows through Accessibility (the generic path of spec §3.7) and moves
/// focus between them.
///
/// Resolution runs on the AX executor: hit-test the app at the gaze point, walk up to the window, find the split
/// container (AXSplitGroup, or for Electron apps a group whose children tile it), and list its panes with stable ids
/// (child-index paths from the window). Layouts are cached per window for about a second, invalidated when the window
/// moves or resizes, and read synchronously from any thread with `cachedLayout(for:)`. Callers never wait: the camera
/// pipeline calls `requestLayout(for:at:)` and reads the cache on later frames.
public final class PaneResolver: Sendable {
    /// Target time for one resolution; longer ones are logged.
    public static let resolutionBudget: Double = 0.02
    /// A resolution gives up after this long (a slow or huge Accessibility tree).
    static let resolutionLimit: Double = 0.08
    /// Messaging timeout for elements read during resolution.
    static let elementTimeout: Double = 0.15
    /// A window is not re-resolved sooner than this, even when the gaze leaves its known panes.
    static let minimumResolveInterval: Double = 0.3

    private let executor: AXExecutor
    private let registry: AXWindowRegistry
    private let windowList: WindowListProvider
    private let pointer: PointerController
    private let layoutProvider: @Sendable () -> DisplayLayout
    private let isInputRemote: @Sendable () -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let ax = PaneAXState()

    private struct State: Sendable {
        var cache = PaneLayoutCache(lifetime: 1.0)
        var inFlight: Set<String> = []
        var lastPrune: Timestamp = 0
    }

    init(executor: AXExecutor, registry: AXWindowRegistry, windowList: WindowListProvider, pointer: PointerController,
         layout: @escaping @Sendable () -> DisplayLayout, isInputRemote: @escaping @Sendable () -> Bool) {
        self.executor = executor
        self.registry = registry
        self.windowList = windowList
        self.pointer = pointer
        self.layoutProvider = layout
        self.isInputRemote = isInputRemote
    }

    // MARK: - Public API

    /// The cached layout of `window` if fresh: under about a second old and the window has not moved or resized.
    /// Lock-protected and never blocks on Accessibility, so the camera's video queue can call it every frame.
    public func cachedLayout(for window: SightlineCore.WindowRef) -> PaneLayout? {
        let now = FocusClock.now()
        return state.withLock { $0.cache.layout(for: window, now: now) }
    }

    /// Starts resolving the panes of `window` around `point` (the gaze point, desktop space) unless a fresh layout
    /// already covers the point or a resolution is running. Returns immediately. Only call it for windows whose app is
    /// in pane mode (`SightlineSettings.focusMode(forBundleID:) == .pane`).
    public func requestLayout(for window: SightlineCore.WindowRef, at point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        let now = FocusClock.now()
        let key = window.key
        let start = state.withLock { s -> Bool in
            if let cached = s.cache.layout(for: window, now: now) {
                if cached.panes.isEmpty || cached.panes.contains(where: { $0.frame.contains(point) }) { return false }
                if now - cached.resolvedAt < Self.minimumResolveInterval { return false }
            }
            guard !s.inFlight.contains(key) else { return false }
            s.inFlight.insert(key)
            return true
        }
        guard start else { return }
        executor.post { [self] in
            _ = resolveOnExecutor(window: window, at: point)
            state.withLock { _ = $0.inFlight.remove(key) }
        }
    }

    /// Resolves the panes of `window` around `point` now (on the AX executor) and caches the result. Nil when the
    /// point is not on that window or the tree could not be read.
    public func resolveLayout(for window: SightlineCore.WindowRef, at point: CGPoint) async -> PaneLayout? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return await executor.run { [self] in resolveOnExecutor(window: window, at: point) }
    }

    /// Drops the cached layout of `window`.
    public func invalidate(_ window: SightlineCore.WindowRef) {
        state.withLock { $0.cache.invalidate(windowKey: window.key) }
    }

    func invalidate(pid: pid_t, windowID: UInt32) {
        state.withLock { $0.cache.invalidate(pid: pid, windowID: windowID) }
    }

    /// Forgets a process that quit.
    func forget(pid: pid_t) {
        state.withLock { $0.cache.invalidateAll(pid: pid) }
        executor.post { [self] in
            ax.manualAccessibility.remove(pid)
            ax.elements = ax.elements.filter { $0.value.pid != pid }
        }
    }

    // MARK: - Resolution (AX executor)

    private struct Node {
        let element: AXUIElement
        let info: AXNodeInfo
        let children: [AXUIElement]
    }

    private func resolveOnExecutor(window: SightlineCore.WindowRef, at point: CGPoint) -> PaneLayout? {
        assert(executor.isCurrent)
        let start = FocusClock.now()
        let electron = ElectronApps.contains(window.bundleID)
        let app = registry.appElement(window.pid)
        if electron { enableManualAccessibility(app, pid: window.pid, bundleID: window.bundleID) }
        defer { pruneIfDue(now: start) }

        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hitRef) == .success, let hit = hitRef else {
            return store(empty(window, electron: electron, at: start))
        }

        // Walk up to the window, one message per level.
        var chain: [Node] = []
        var current: AXUIElement? = hit
        while let element = current, chain.count < 48 {
            element.setTimeout(Self.elementTimeout)
            let v = element.values([kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                                    kAXParentAttribute, kAXChildrenAttribute])
            guard let role = AXDecode.string(v[kAXRoleAttribute]) else { break }
            let info = AXNodeInfo(role: role, subrole: AXDecode.string(v[kAXSubroleAttribute]),
                                  frame: AXDecode.frame(position: v[kAXPositionAttribute], size: v[kAXSizeAttribute]))
            chain.append(Node(element: element, info: info, children: AXDecode.elements(v[kAXChildrenAttribute])))
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            if FocusClock.now() - start > Self.resolutionLimit { break }
            current = AXDecode.element(v[kAXParentAttribute])
        }
        guard let windowNode = chain.last, windowNode.info.role == kAXWindowRole,
              isSameWindow(windowNode, as: window) else {
            return store(empty(window, electron: electron, at: start))
        }

        // Child-index path of each chain element inside its parent (nil when the tree is inconsistent).
        let indexInParent: [Int?] = chain.indices.map { i in
            i + 1 < chain.count ? chain[i + 1].children.firstIndex(where: { $0 == chain[i].element }) : nil
        }
        func path(to i: Int) -> [Int]? {
            var reversed: [Int] = []
            for j in i..<(chain.count - 1) {
                guard let index = indexInParent[j] else { return nil }
                reversed.append(index)
            }
            return reversed.reversed()
        }

        // Children of chain elements, fetched lazily (Electron split inference) and only for large containers.
        let windowArea = windowNode.info.frame.map { Double($0.width * $0.height) } ?? 0
        var childInfos: [Int: [AXNodeInfo]] = [:]
        func children(of i: Int) -> [AXNodeInfo]? {
            if let known = childInfos[i] { return known }
            guard let f = chain[i].info.frame, Double(f.width * f.height) >= 0.25 * windowArea,
                  chain[i].children.count <= 12, FocusClock.now() - start <= Self.resolutionLimit else { return nil }
            let infos = chain[i].children.map(nodeInfo)
            childInfos[i] = infos
            return infos
        }

        let infos = chain.map(\.info)
        let splitIndex = electron
            ? PaneRules.splitContainerIndex(in: infos, electron: true, children: children)
            : PaneRules.outermostSplitGroupIndex(in: infos)
        guard let splitIndex else { return store(empty(window, electron: electron, at: start)) }

        // List the panes (flattening nested native split groups).
        let inferred = chain[splitIndex].info.role != PaneRules.splitGroupRole
        var panes: [PaneRef] = []
        var elements: [String: AXUIElement] = [:]
        func collect(_ kids: [AXUIElement], known: [AXNodeInfo]?, path: [Int]?, depth: Int) {
            for (index, child) in kids.prefix(16).enumerated() {
                guard FocusClock.now() - start <= Self.resolutionLimit else { return }
                let info = known.flatMap { index < $0.count ? $0[index] : nil } ?? nodeInfo(child)
                guard PaneRules.isPaneCandidate(info, inferred: inferred), let frame = info.frame else { continue }
                let childPath = path.map { $0 + [index] }
                if !inferred, info.role == PaneRules.splitGroupRole, depth < 3 {
                    collect(child.elements(kAXChildrenAttribute), known: nil, path: childPath, depth: depth + 1)
                    continue
                }
                let id = childPath.map(PaneRules.paneID(path:))
                    ?? "axr:\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))"
                panes.append(PaneRef(window: window, paneID: id, frame: frame))
                elements[id] = child
            }
        }
        collect(chain[splitIndex].children, known: childInfos[splitIndex], path: path(to: splitIndex), depth: 0)
        guard panes.count >= 2 else { return store(empty(window, electron: electron, at: start)) }

        // Which pane has keyboard focus: the one containing the app's focused element.
        var focusedPaneID: String?
        if let focused = app.element(kAXFocusedUIElementAttribute) {
            focused.setTimeout(Self.elementTimeout)
            if let frame = focused.frame {
                focusedPaneID = panes.first { $0.frame.contains(frame.center) }?.paneID
            }
        }

        ax.elements[window.key] = PaneElements(pid: window.pid, elements: elements, resolvedAt: FocusClock.now())
        let layout = PaneLayout(window: window, panes: panes, focusedPaneID: focusedPaneID, resolvedAt: FocusClock.now(),
                                method: electron ? "electron-ax" : "ax")
        let elapsed = FocusClock.now() - start
        if elapsed > Self.resolutionBudget {
            Log.panes.debug("pane resolution for \(window.key, privacy: .public) took \(Int(elapsed * 1000)) ms")
        }
        return store(layout)
    }

    private func nodeInfo(_ element: AXUIElement) -> AXNodeInfo {
        element.setTimeout(Self.elementTimeout)
        let v = element.values([kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute])
        return AXNodeInfo(role: AXDecode.string(v[kAXRoleAttribute]) ?? "", subrole: AXDecode.string(v[kAXSubroleAttribute]),
                          frame: AXDecode.frame(position: v[kAXPositionAttribute], size: v[kAXSizeAttribute]))
    }

    private func isSameWindow(_ node: Node, as window: SightlineCore.WindowRef) -> Bool {
        let id = registry.windowID(of: node.element, pid: window.pid, frame: node.info.frame)
        if id != 0 && window.windowID != 0 { return id == window.windowID }
        guard let frame = node.info.frame else { return false }
        return WindowMatching.framesMatch(frame, window.frame)
    }

    private func empty(_ window: SightlineCore.WindowRef, electron: Bool, at t: Timestamp) -> PaneLayout {
        PaneLayout(window: window, panes: [], focusedPaneID: nil, resolvedAt: t, method: electron ? "electron-ax" : "ax")
    }

    @discardableResult
    private func store(_ layout: PaneLayout) -> PaneLayout {
        state.withLock { $0.cache.store(layout) }
        return layout
    }

    private func pruneIfDue(now: Timestamp) {
        let due = state.withLock { s -> Bool in
            guard now - s.lastPrune > 5 else { return false }
            s.lastPrune = now
            s.cache.prune(now: now)
            return true
        }
        if due { ax.elements = ax.elements.filter { now - $0.value.resolvedAt < 10 } }
    }

    /// Chromium builds its Accessibility tree for Electron apps only once asked (research focus: set once per process;
    /// never AXEnhancedUserInterface). Never retried, even after kAXErrorCannotComplete: every set re-emits the app's
    /// accessibility-support-changed event (see `ElectronApps`).
    private func enableManualAccessibility(_ app: AXUIElement, pid: pid_t, bundleID: String?) {
        guard !ax.manualAccessibility.contains(pid) else { return }
        ax.manualAccessibility.insert(pid)
        let error = app.setBool(AXPrivateAttribute.manualAccessibility, true)
        registry.noteUnsupported(error, feature: AXPrivateAttribute.manualAccessibility, pid: pid, bundleID: bundleID)
        Log.panes.info("AXManualAccessibility on \(bundleID ?? "pid \(pid)", privacy: .public): \(error.rawValue)")
    }

    // MARK: - Focusing a pane

    private enum AXStep: Sendable, Equatable {
        /// AXFocused was set; `textTarget` when on a text area (a terminal or editor), not the pane itself or a list.
        case set(AXErrorKind, textTarget: Bool)
        case notFound
        case refused(String)
    }

    /// Moves keyboard focus to `pane`, whose window must already be focused. Sets AXFocused on the pane's focusable
    /// element and verifies through the app's kAXFocusedUIElement. If that does not take, `allowClickFallback` is on,
    /// the app is on the pane allowlist and the pane's focus target is a text area (never a sidebar, tree or
    /// inspector), clicks a safe, uncovered point inside the pane (tagged with `SyntheticEventTag`) and moves the
    /// pointer back. `checkpoint` (remote input, superseded, user pointer activity) is re-checked right before every
    /// side effect.
    func focus(_ pane: PaneRef, allowClickFallback: Bool, verifyDelay: Double,
               checkpoint: @escaping @Sendable () -> String?) async -> PaneFocusOutcome {
        let step = await executor.run { [self] in setFocusOnExecutor(pane, checkpoint: checkpoint) }
        if case .refused(let reason) = step { return PaneFocusOutcome(succeeded: false, backend: .none, failureReason: reason) }
        if case .set = step {
            await FocusClock.sleep(verifyDelay)
            if await executor.run({ [self] in verifyOnExecutor(pane) }) {
                markFocused(pane)
                return PaneFocusOutcome(succeeded: true, backend: .publicAX)
            }
        }
        let axFailure = step == .notFound ? FocusFailureReason.paneNotFound : FocusFailureReason.paneFocusRefused
        guard allowClickFallback, case .set(_, textTarget: true) = step, let bundleID = pane.window.bundleID,
              PaneAllowlist.contains(bundleID) else {
            return PaneFocusOutcome(succeeded: false, backend: .publicAX, failureReason: axFailure)
        }
        return await clickFallback(pane, checkpoint: checkpoint)
    }

    private func clickFallback(_ pane: PaneRef, checkpoint: @escaping @Sendable () -> String?) async -> PaneFocusOutcome {
        let layout = layoutProvider()
        let windows = windowList.windows(layout: layout, maxAge: 0)
        let liveWindow = windows.first { $0.isSameWindow(as: pane.window) }?.frame ?? pane.window.frame
        let occluders = windowList.windowsInFront(of: pane.window, layout: layout).map(\.frame)
        guard let point = PaneClickPoint.choose(pane: pane.frame, window: liveWindow, occluders: occluders) else {
            return PaneFocusOutcome(succeeded: false, backend: .clickFallback, failureReason: FocusFailureReason.clickFallbackUnsafe)
        }
        // The point must lie inside this pane's own element right now: floating panels, menus, popovers and sheets are
        // not in the window list, and the app's own ones have its pid.
        let pid = pane.window.pid
        let safe = await executor.run { [self] () -> Bool in
            guard let container = ax.elements[pane.window.key]?.elements[pane.paneID] else { return false }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(registry.systemWide, Float(point.x), Float(point.y), &hit) == .success,
                  var current = hit, current.pid == pid else { return false }
            let stops: Set<String> = [kAXMenuRole, kAXMenuItemRole, kAXMenuBarRole, kAXMenuBarItemRole, kAXPopoverRole,
                                      kAXSheetRole, kAXWindowRole, kAXApplicationRole]
            for _ in 0..<32 {
                if current == container { return true }  // The point is inside this pane's own subtree.
                current.setTimeout(Self.elementTimeout)
                let v = current.values([kAXRoleAttribute, kAXParentAttribute])
                // A menu, popover or sheet over the pane, or the walk left the pane without meeting it.
                if stops.contains(AXDecode.string(v[kAXRoleAttribute]) ?? "") { return false }
                guard let parent = AXDecode.element(v[kAXParentAttribute]) else { return false }
                current = parent
            }
            return false
        }
        guard safe else {
            return PaneFocusOutcome(succeeded: false, backend: .clickFallback, failureReason: FocusFailureReason.clickFallbackUnsafe)
        }
        if let reason = checkpoint() { return PaneFocusOutcome(succeeded: false, backend: .none, failureReason: reason) }
        let restore = pointer.currentLocation()
        guard await pointer.click(at: point, restore: restore, pid: pid, bundleID: pane.window.bundleID, paneID: pane.paneID) else {
            let reason = isInputRemote() ? FocusFailureReason.gatedRemoteInput : FocusFailureReason.clickFallbackUnsafe
            return PaneFocusOutcome(succeeded: false, backend: .none, failureReason: reason)
        }
        await FocusClock.sleep(0.08)
        if await executor.run({ [self] in verifyOnExecutor(pane) }) {
            markFocused(pane)
            return PaneFocusOutcome(succeeded: true, backend: .clickFallback)
        }
        return PaneFocusOutcome(succeeded: false, backend: .clickFallback, failureReason: FocusFailureReason.paneFocusFailed)
    }

    private func setFocusOnExecutor(_ pane: PaneRef, checkpoint: @Sendable () -> String?) -> AXStep {
        assert(executor.isCurrent)
        guard let container = paneElement(pane) else { return .notFound }
        let found = focusableElement(in: container, deep: ElectronApps.contains(pane.window.bundleID))
        let target = found?.element ?? container
        if let reason = checkpoint() { return .refused(reason) }
        let error = AXRetry.run { target.setBool(kAXFocusedAttribute, true) }
        registry.noteUnsupported(error, feature: kAXFocusedAttribute, pid: pane.window.pid, bundleID: pane.window.bundleID)
        return .set(AXErrorKind(error), textTarget: found?.rank == 0)
    }

    /// The pane's element from the last resolution, or from a fresh one at the pane's centre.
    private func paneElement(_ pane: PaneRef) -> AXUIElement? {
        if let element = ax.elements[pane.window.key]?.elements[pane.paneID] { return element }
        _ = resolveOnExecutor(window: pane.window, at: pane.frame.center)
        return ax.elements[pane.window.key]?.elements[pane.paneID]
    }

    /// The best element to give keyboard focus inside a pane (a text area first) with its `PaneRules.focusRank`,
    /// searched breadth-first a few levels deep, or deeper (`deep`) in Electron apps, whose editor input sits under
    /// many groups. Nil when nothing in the pane can take focus.
    private func focusableElement(in container: AXUIElement, deep: Bool) -> (element: AXUIElement, rank: Int)? {
        let start = FocusClock.now()
        let maxDepth = deep ? 9 : 4, maxVisited = deep ? 80 : 40
        var best: (element: AXUIElement, rank: Int)?
        var queue: [(AXUIElement, Int)] = [(container, 0)]
        var visited = 0
        while !queue.isEmpty, visited < maxVisited, FocusClock.now() - start < 0.06 {
            let (element, depth) = queue.removeFirst()
            visited += 1
            element.setTimeout(Self.elementTimeout)
            let v = element.values([kAXRoleAttribute, kAXChildrenAttribute])
            let role = AXDecode.string(v[kAXRoleAttribute]) ?? ""
            if PaneRules.focusRank(AXNodeInfo(role: role, canFocus: true)) != nil {
                let info = AXNodeInfo(role: role, canFocus: element.isSettable(kAXFocusedAttribute))
                if let rank = PaneRules.focusRank(info), rank < (best?.rank ?? .max) {
                    best = (element, rank)
                    if rank == 0 { break }
                }
            }
            if depth < maxDepth {
                for child in AXDecode.elements(v[kAXChildrenAttribute]).prefix(12) { queue.append((child, depth + 1)) }
            }
        }
        return best
    }

    /// Whether the app is frontmost and its focused element lies in the pane (by ancestry, else by position).
    private func verifyOnExecutor(_ pane: PaneRef) -> Bool {
        assert(executor.isCurrent)
        guard registry.frontmostPID() == pane.window.pid,
              let focused = registry.appElement(pane.window.pid).element(kAXFocusedUIElementAttribute) else { return false }
        focused.setTimeout(Self.elementTimeout)
        if let container = ax.elements[pane.window.key]?.elements[pane.paneID] {
            var current: AXUIElement? = focused
            for _ in 0..<16 {
                guard let element = current else { break }
                if element == container { return true }
                let v = element.values([kAXRoleAttribute, kAXParentAttribute])
                if AXDecode.string(v[kAXRoleAttribute]) == kAXWindowRole { break }
                current = AXDecode.element(v[kAXParentAttribute])
                current?.setTimeout(Self.elementTimeout)
            }
        }
        guard let frame = focused.frame else { return false }
        return pane.frame.contains(frame.center)
    }

    /// Updates the cached layout's focused pane after Sightline moved focus.
    private func markFocused(_ pane: PaneRef) {
        let now = FocusClock.now()
        state.withLock { s in
            guard var layout = s.cache.layout(for: pane.window, now: now) else { return }
            layout.focusedPaneID = pane.paneID
            s.cache.store(layout)
        }
    }
}

/// Pane elements from the latest resolution of one window.
private struct PaneElements {
    var pid: pid_t
    var elements: [String: AXUIElement]
    var resolvedAt: Timestamp
}

/// Accessibility state of the pane resolver. Confined to the AX executor thread (only touched inside work submitted to
/// the executor), hence @unchecked Sendable.
private final class PaneAXState: @unchecked Sendable {
    var elements: [String: PaneElements] = [:]
    var manualAccessibility: Set<pid_t> = []
}
