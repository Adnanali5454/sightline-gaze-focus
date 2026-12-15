import AppKit
import Carbon
import os
import SightlineCore

/// A global keyboard shortcut (the pause/resume toggle) through Carbon's `RegisterEventHotKey`, the
/// mechanism the KeyboardShortcuts package also uses. Needs no permission and sees no other keystrokes: the
/// system reports only that the registered combination was pressed.
///
/// While the keyboard is on another Mac (Universal Control), the combination goes to that Mac instead and
/// never reaches this one.
///
/// Threading: main actor. The Carbon handler is installed once per process on the application event target;
/// actions run on the main thread. Call `unregister()` before discarding an instance. While the Settings
/// recorder is capturing a new shortcut, unregister first so pressing the current one records it instead of
/// firing it.
@MainActor
public final class HotkeyCenter {
    /// Four-character signature 'SGHT' identifying Sightline's hotkeys in Carbon events.
    nonisolated static let signature: OSType = 0x5347_4854

    private static var actions: [UInt32: @MainActor () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var handlerInstalled = false

    private let id: UInt32
    private var hotKeyRef: EventHotKeyRef?

    /// The shortcut currently registered by this instance.
    public private(set) var shortcut: KeyboardShortcut?

    /// Creates an instance with no shortcut registered.
    public init() {
        id = Self.nextID
        Self.nextID &+= 1
    }

    /// Registers `shortcut` (replacing this instance's previous one) and runs `action` on the main thread each
    /// time it is pressed. Returns false, and logs why, when Carbon refuses (for example the combination is
    /// already registered by this process).
    @discardableResult
    public func register(_ shortcut: KeyboardShortcut, action: @escaping @MainActor () -> Void) -> Bool {
        unregister()
        guard Self.installHandlerIfNeeded() else { return false }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(shortcut.virtualKey, Self.carbonModifiers(shortcut.modifiers), hotKeyID,
                                         GetApplicationEventTarget(), OptionBits(0), &ref)
        guard status == noErr, let ref else {
            Log.system.error("Could not register hotkey \(shortcut.displayString, privacy: .public) (OSStatus \(status))")
            return false
        }
        hotKeyRef = ref
        self.shortcut = shortcut
        Self.actions[id] = action
        Log.system.info("Registered hotkey \(shortcut.displayString, privacy: .public)")
        return true
    }

    /// Removes this instance's shortcut, if any. Idempotent.
    public func unregister() {
        if let hotKeyRef {
            let status = UnregisterEventHotKey(hotKeyRef)
            if status != noErr {
                Log.system.error("Could not unregister hotkey (OSStatus \(status))")
            }
        }
        hotKeyRef = nil
        shortcut = nil
        Self.actions[id] = nil
    }

    /// Carbon modifier mask (cmdKey, optionKey, controlKey, shiftKey) for `modifiers`.
    public nonisolated static func carbonModifiers(_ modifiers: ShortcutModifiers) -> UInt32 {
        var mask: UInt32 = 0
        if modifiers.contains(.command) { mask |= UInt32(cmdKey) }
        if modifiers.contains(.option) { mask |= UInt32(optionKey) }
        if modifiers.contains(.control) { mask |= UInt32(controlKey) }
        if modifiers.contains(.shift) { mask |= UInt32(shiftKey) }
        return mask
    }

    private static func installHandlerIfNeeded() -> Bool {
        guard !handlerInstalled else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            HotkeyCenter.handle(event)
        }, 1, &spec, nil, nil)
        guard status == noErr else {
            Log.system.error("Could not install the hotkey handler (OSStatus \(status))")
            return false
        }
        handlerInstalled = true
        return true
    }

    /// Carbon callback (main thread in practice). Looks the hotkey up by id, so no pointer to an instance is
    /// ever handed to Carbon.
    private nonisolated static func handle(_ event: EventRef?) -> OSStatus {
        guard let event else { return OSStatus(eventNotHandledErr) }
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
        guard status == noErr, hotKeyID.signature == signature else { return OSStatus(eventNotHandledErr) }
        let id = hotKeyID.id
        if Thread.isMainThread {
            MainActor.assumeIsolated { fire(id) }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { fire(id) } }
        }
        return noErr
    }

    private static func fire(_ id: UInt32) {
        guard let action = actions[id] else { return }
        Log.system.info("Hotkey pressed")
        action()
    }
}
