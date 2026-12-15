import CoreGraphics
import Foundation
import os
import SightlineCore

/// What a display warp did.
public enum PointerWarpOutcome: Sendable, Equatable {
    /// The pointer was moved to this desktop point.
    case warped(CGPoint)
    /// The pointer was already on the target display; it was left alone.
    case alreadyOnDisplay
    /// Universal Control had input on another Mac; nothing moved.
    case gated
    /// The display is not in the layout, or the warp call failed.
    case failed
}

/// Moves the pointer for focus changes and remembers where the user left it on each display. Thread-safe.
///
/// Warps use CGWarpMouseCursorPosition followed by CGAssociateMouseAndMouseCursorPosition(1), which avoids the short
/// freeze after a warp. Every move Sightline makes (warps and the cursor jump of a synthetic click) is logged with its
/// time so the activity monitor can tell it from user input (`isOwnPointerEvent`). The remote-input gate is re-checked
/// immediately before each move.
public final class PointerController: Sendable {
    private let isInputRemote: @Sendable () -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Warps kept in the log.
    static let logCapacity = 64

    private struct State: Sendable {
        var memory = PointerMemory()
        var linkedEdges: [(DisplayKey, SharedEdge.Side)] = []
        var warps: [WarpRecord] = []
        var lastObserved: CGPoint?
    }

    init(isInputRemote: @escaping @Sendable () -> Bool) {
        self.isInputRemote = isInputRemote
    }

    // MARK: - Configuration

    /// Universal Control linked edges learned so far (warps keep 64 pt away from them).
    public var linkedEdges: [(DisplayKey, SharedEdge.Side)] { state.withLock { $0.linkedEdges } }

    /// Replaces the learned Universal Control linked edges.
    public func setLinkedEdges(_ edges: [(DisplayKey, SharedEdge.Side)]) {
        state.withLock { $0.linkedEdges = edges }
    }

    // MARK: - Pointer memory

    /// Records a user pointer position (desktop space), e.g. from the activity monitor's mouse events. Ignored while
    /// input is on another Mac, for Sightline's own moves, and near a linked Universal Control edge. Call only for real
    /// user events, never for events tagged with `SyntheticEventTag`.
    public func recordUserPointer(_ location: CGPoint, at t: Timestamp, layout: DisplayLayout) {
        guard !isInputRemote() else { return }
        state.withLock { s in
            guard !WarpMatcher.isOwnWarp(location: location, at: t, warps: s.warps) else { return }
            s.memory.record(location, layout: layout, linkedEdges: s.linkedEdges)
        }
    }

    /// Learns the user's pointer position from periodic reads (the focus snapshot runs on every camera frame): a read
    /// counts as user movement only when the pointer moved since the previous read, input is local, and the move is not
    /// one of Sightline's own (see `recordUserPointer` for the remaining rules).
    public func observePointer(_ location: CGPoint, at t: Timestamp, layout: DisplayLayout) {
        let moved = state.withLock { s -> Bool in
            defer { s.lastObserved = location }
            guard let last = s.lastObserved else { return false }
            return last.distance(to: location) > 0.5
        }
        if moved { recordUserPointer(location, at: t, layout: layout) }
    }

    /// The remembered user pointer position on `display`, in current desktop coordinates.
    public func rememberedPosition(on display: DisplayKey, layout: DisplayLayout) -> CGPoint? {
        state.withLock { $0.memory.remembered(on: display, layout: layout) }
    }

    /// Current pointer location in desktop space.
    public func currentLocation() -> CGPoint? { CGEvent(source: nil)?.location }

    // MARK: - Warps

    /// Where a focus-display warp would put the pointer: the remembered position if it lies inside `window`, else the
    /// window's centre on that display, clamped into the safe rect (see `PointerPlacement`).
    public func warpTarget(onto display: DisplayKey, window: SightlineCore.WindowRef?, layout: DisplayLayout) -> CGPoint? {
        guard let descriptor = layout.display(display) else { return nil }
        let (remembered, edges) = state.withLock { ($0.memory.remembered(on: display, layout: layout), $0.linkedEdges) }
        return PointerPlacement.warpTarget(on: descriptor, window: window, remembered: remembered, linkedEdges: edges)
    }

    /// Moves the pointer onto `display` unless it is already there.
    public func warp(onto display: DisplayKey, window: SightlineCore.WindowRef?, layout: DisplayLayout) -> PointerWarpOutcome {
        guard layout.display(display) != nil else { return .failed }
        if let current = currentLocation(), layout.display(containing: current)?.key == display { return .alreadyOnDisplay }
        guard let target = warpTarget(onto: display, window: window, layout: layout) else { return .failed }
        if isInputRemote() { return .gated }
        return warp(to: target) ? .warped(target) : (isInputRemote() ? .gated : .failed)
    }

    /// Moves the pointer to `point` (desktop space). Returns false when gated by remote input or when the call failed.
    @discardableResult
    public func warp(to point: CGPoint) -> Bool {
        guard Self.isSane(point), !isInputRemote() else { return false }
        record(point)
        guard CGWarpMouseCursorPosition(point) == .success else { return false }
        _ = CGAssociateMouseAndMouseCursorPosition(1)
        Log.focus.debug("warp to (\(Int(point.x)), \(Int(point.y)))")
        return true
    }

    /// Sightline's own pointer moves since `t`, oldest first.
    public func recentWarps(since t: Timestamp) -> [WarpRecord] {
        state.withLock { $0.warps.filter { $0.t >= t } }
    }

    /// Whether a pointer event at `location` and time `t` was caused by Sightline (for the activity monitor, together
    /// with the `SyntheticEventTag` check on posted events).
    public func isOwnPointerEvent(at location: CGPoint, time t: Timestamp) -> Bool {
        state.withLock { WarpMatcher.isOwnWarp(location: location, at: t, warps: $0.warps) }
    }

    /// A finite point within any plausible desktop.
    static func isSane(_ p: CGPoint) -> Bool {
        p.x.isFinite && p.y.isFinite && abs(p.x) < 10_000_000 && abs(p.y) < 10_000_000
    }

    private func record(_ point: CGPoint) {
        let t = FocusClock.now()
        state.withLock { s in
            s.warps.append(WarpRecord(point: point, t: t))
            if s.warps.count > Self.logCapacity { s.warps.removeFirst(s.warps.count - Self.logCapacity) }
        }
    }

    // MARK: - Synthetic click (pane click fallback only)

    /// Posts one left click at `point` tagged with `SyntheticEventTag.value`, then moves the pointer back to `restore`.
    /// The remote-input gate is checked right before the click and before the move back. Logged every time.
    func click(at point: CGPoint, restore: CGPoint?, pid: pid_t, bundleID: String?, paneID: String) async -> Bool {
        guard Self.isSane(point), !isInputRemote() else { return false }
        let source = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            return false
        }
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.value)
            event.setIntegerValueField(.mouseEventClickState, value: 1)
        }
        guard !isInputRemote() else { return false }
        record(point)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        Log.panes.notice("""
            synthetic click pid=\(pid) app=\(bundleID ?? "?", privacy: .public) pane=\(paneID, privacy: .public) \
            at (\(Int(point.x)), \(Int(point.y)))
            """)
        await FocusClock.sleep(0.02)
        if let restore { warp(to: restore) }
        return true
    }
}
