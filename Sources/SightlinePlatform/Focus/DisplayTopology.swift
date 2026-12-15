import AppKit
import CoreGraphics
import Foundation
import os
import SightlineCore

/// This Mac's display arrangement as a `DisplayLayout`, kept current across reconfiguration (research displays-1, -3,
/// -4, -10, -11, -13, -16).
///
/// Create and start it on the main actor after NSApplication is initialized. `layout` is lock-protected and readable
/// from any thread; `onChange` runs on the main actor once a change has settled.
///
/// - Displays are keyed by CoreGraphics display UUID; frames are desktop space (CGDisplayBounds).
/// - Only targetable displays are listed: online, active, awake, not a mirror secondary (a mirror set is one display),
///   and backed by an NSScreen.
/// - `visibleFrame` is NSScreen.visibleFrame (menu bar, visible Dock) intersected with the notch safe area.
/// - CoreGraphics `boolean_t` predicates are decoded with `CGDisplayValue` (1 true, 0 false, anything else "gone").
/// - "Displays have separate Spaces" is read once from NSScreen.screensHaveSeparateSpaces after NSApplication exists
///   (it reads false before that); changing it needs a logout.
@MainActor
public final class DisplayTopology {
    /// Reconfiguration arrives in bursts; the snapshot is rebuilt after this long without a new trigger...
    public static let quietPeriod: Double = 0.5
    /// ...but no later than this after the first trigger.
    public static let maximumDelay: Double = 2.0

    nonisolated private let store = OSAllocatedUnfairLock(initialState: Store())
    /// Called on the main actor after the layout changed.
    public var onChange: ((DisplayLayout) -> Void)?
    /// "Displays have separate Spaces", read at `start()`.
    public private(set) var separateSpaces = true
    private var started = false
    private var firstTrigger: Timestamp?
    private var token = 0
    private var observers: [any NSObjectProtocol] = []

    private struct Store: Sendable {
        var layout = DisplayLayout.empty
        var reconfiguring = false
    }

    /// A topology with an empty layout; call `start()` to read the displays.
    public init() {}

    deinit {
        // Safety net if `stop()` was never called: the callback must not outlive the object it points to. Removing a
        // callback that is not registered is harmless.
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
    }

    /// The current layout. Lock-protected; any thread.
    public nonisolated var layout: DisplayLayout { store.withLock { $0.layout } }

    /// True from the start of a display reconfiguration until the new layout has settled; focus commands and pointer
    /// warps should wait meanwhile (display ids and frames are in flux).
    public nonisolated var isReconfiguring: Bool { store.withLock { $0.reconfiguring } }

    /// A closure returning the current layout, for components that read it from other threads.
    public nonisolated var layoutProvider: @Sendable () -> DisplayLayout {
        let store = self.store
        return { store.withLock { $0.layout } }
    }

    /// Reads the layout and starts following reconfiguration.
    public func start() {
        guard !started else { return }
        started = true
        _ = NSApplication.shared
        separateSpaces = NSScreen.screensHaveSeparateSpaces
        Log.displays.info("displays have separate Spaces: \(self.separateSpaces)")
        CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        let trigger: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleRebuild() }
        }
        observers = [
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                   object: nil, queue: .main, using: trigger),
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                              object: nil, queue: .main, using: trigger),
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                                              object: nil, queue: .main, using: trigger),
        ]
        rebuildNow()
    }

    /// Stops following reconfiguration.
    public func stop() {
        guard started else { return }
        started = false
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers = []
    }

    /// Rebuilds the layout immediately.
    public func rebuildNow() {
        publish(Self.readLayout(separateSpaces: separateSpaces).layout)
    }

    /// Marks a reconfiguration as started (from the CoreGraphics callback, on whatever thread it runs).
    fileprivate nonisolated func markReconfiguring() {
        store.withLock { $0.reconfiguring = true }
    }

    /// Called by the CoreGraphics callback on every per-display notification.
    fileprivate func handleReconfiguration() {
        scheduleRebuild()
    }

    private func scheduleRebuild() {
        guard started else { return }
        let now = FocusClock.now()
        let first = firstTrigger ?? now
        firstTrigger = first
        token += 1
        let current = token
        let delay = max(0, min(Self.quietPeriod, first + Self.maximumDelay - now))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.settle(current, attempt: 0) }
        }
    }

    private func settle(_ current: Int, attempt: Int) {
        guard current == token, started else { return }
        let (layout, consistent) = Self.readLayout(separateSpaces: separateSpaces)
        // NSScreen can lag or lead CoreGraphics around a change: retry a few times until they agree.
        if !consistent && attempt < 4 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                MainActor.assumeIsolated { self?.settle(current, attempt: attempt + 1) }
            }
            return
        }
        firstTrigger = nil
        publish(layout)
    }

    private func publish(_ layout: DisplayLayout) {
        let changed = store.withLock { s -> Bool in
            defer {
                s.layout = layout
                s.reconfiguring = false
            }
            return s.layout != layout
        }
        guard changed else { return }
        let summary = layout.displays.map { "\($0.key.uuid.prefix(8)) \(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height))\($0.isMain ? " main" : "")" }
            .joined(separator: "; ")
        Log.displays.info("layout: \(summary, privacy: .public)")
        onChange?(layout)
    }

    /// Builds a snapshot from CoreGraphics and NSScreen. `consistent` is false when an active display has no matching
    /// NSScreen yet (or its frame differs), which happens briefly during reconfiguration.
    public static func readLayout(separateSpaces: Bool) -> (layout: DisplayLayout, consistent: Bool) {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return (DisplayLayout(displays: [], separateSpaces: separateSpaces), false)
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return (DisplayLayout(displays: [], separateSpaces: separateSpaces), false)
        }
        let screens = NSScreen.screens
        // Desktop-space conversion uses the height of screens[0] (the menu-bar display), never NSScreen.main.
        let primaryHeight = Double(screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height)
        var screensByID: [CGDirectDisplayID: NSScreen] = [:]
        for screen in screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                screensByID[number.uint32Value] = screen
            }
        }
        var displays: [DisplayDescriptor] = []
        var consistent = true
        for id in ids.prefix(Int(count)) {
            guard let mirrorSource = CGDisplayValue.mirrorSource(CGDisplayMirrorsDisplay(id)) else { continue }  // gone
            guard mirrorSource == nil else { continue }  // mirror secondary: the set is its primary
            guard CGDisplayValue.flag(CGDisplayIsActive(id)) == true, CGDisplayValue.flag(CGDisplayIsAsleep(id)) == false,
                  let uuid = uuidString(of: id) else { continue }
            let frame = CGDisplayBounds(id)
            guard frame.width > 0, frame.height > 0 else { continue }
            guard let screen = screensByID[id] else {
                consistent = false
                continue
            }
            let screenFrame = DesktopGeometry.desktopRect(fromAppKit: screen.frame, primaryHeight: primaryHeight)
            if !WindowMatching.framesMatch(screenFrame, frame, tolerance: 1) { consistent = false }
            let visible = DesktopGeometry.desktopRect(fromAppKit: screen.visibleFrame, primaryHeight: primaryHeight)
            let insets = screen.safeAreaInsets
            let safe = CGRect(x: frame.minX + insets.left, y: frame.minY + insets.top,
                              width: frame.width - insets.left - insets.right, height: frame.height - insets.top - insets.bottom)
            var usable = visible.intersection(safe)
            if usable.isNull || usable.isEmpty { usable = visible.intersection(frame) }
            if usable.isNull || usable.isEmpty { usable = frame }
            displays.append(DisplayDescriptor(
                key: DisplayKey(uuid), displayID: id, name: screen.localizedName, frame: frame, visibleFrame: usable,
                scale: Double(screen.backingScaleFactor),
                isBuiltin: CGDisplayValue.flag(CGDisplayIsBuiltin(id)) ?? false,
                isMain: CGDisplayValue.flag(CGDisplayIsMain(id)) ?? (id == CGMainDisplayID()),
                vendorID: CGDisplayValue.number(CGDisplayVendorNumber(id)) ?? 0,
                modelID: CGDisplayValue.number(CGDisplayModelNumber(id)) ?? 0,
                serialNumber: CGDisplayValue.number(CGDisplaySerialNumber(id)) ?? 0))
        }
        return (DisplayLayout(displays: displays, separateSpaces: separateSpaces), consistent)
    }

    /// The display's UUID string, or nil for an invalid or removed id.
    nonisolated static func uuidString(of id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
    }
}

/// CoreGraphics display reconfiguration callback: once per display with the begin flag before a change, then once
/// per changed display after it. `userInfo` is the DisplayTopology. Must not reconfigure displays or block.
private let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
    guard let userInfo else { return }
    let topology = Unmanaged<DisplayTopology>.fromOpaque(userInfo).takeUnretainedValue()
    if flags.contains(.beginConfigurationFlag) { topology.markReconfiguring() }
    if Thread.isMainThread {
        MainActor.assumeIsolated { topology.handleReconfiguration() }
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated { topology.handleReconfiguration() } }
    }
}
