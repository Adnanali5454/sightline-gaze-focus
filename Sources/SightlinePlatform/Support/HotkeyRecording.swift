import AppKit
import Carbon
import SightlineCore

/// Turns a key press in Sightline's own Settings window into a `KeyboardShortcut` for the pause-shortcut
/// recorder. With HotkeyCenter.swift, this is the only code allowed to read key codes and characters
/// (scripts/check-privacy.sh), and it only ever sees keys the user presses in Sightline's own window while
/// recording. Nothing is logged or stored except the recorded shortcut itself.
public enum HotkeyRecording {
    /// What a key press means to the recorder.
    public enum Outcome: Sendable, Equatable {
        /// A usable shortcut.
        case recorded(KeyboardShortcut)
        /// The key had no Command, Control or Option modifier (Shift alone is not enough for a global
        /// shortcut: it would swallow ordinary typing).
        case needsModifier
        /// Escape with no modifier: stop recording and keep the current shortcut.
        case cancelled
        /// Delete or Forward Delete with no modifier: remove the shortcut.
        case cleared
        /// Not a fresh key-down (a repeat, or another event type); keep waiting.
        case ignored
    }

    private static let specialKeyNames: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_Escape: "⎋",
        kVK_ForwardDelete: "⌦", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_DownArrow: "↓", kVK_UpArrow: "↑", kVK_Help: "Help",
        kVK_ANSI_KeypadEnter: "⌤", kVK_ANSI_KeypadClear: "⌧",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
        kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19",
        kVK_F20: "F20",
    ]

    /// Interprets a key-down from Sightline's own window.
    @MainActor
    public static func outcome(for event: NSEvent) -> Outcome {
        guard event.type == .keyDown, !event.isARepeat else { return .ignored }
        let modifiers = shortcutModifiers(from: event.modifierFlags)
        let keyCode = event.keyCode
        if modifiers.isEmpty {
            switch Int(keyCode) {
            case kVK_Escape: return .cancelled
            case kVK_Delete, kVK_ForwardDelete: return .cleared
            default: break
            }
        }
        guard !modifiers.isDisjoint(with: [.command, .control, .option]) else { return .needsModifier }
        let name = keyName(forVirtualKey: keyCode)
            ?? event.charactersIgnoringModifiers.flatMap(displayable)
            ?? "Key \(keyCode)"
        return .recorded(KeyboardShortcut(virtualKey: UInt32(keyCode), modifiers: modifiers, keyName: name))
    }

    /// The shortcut a key-down records, or nil when it is not a usable shortcut (see `outcome(for:)`).
    @MainActor
    public static func shortcut(from event: NSEvent) -> KeyboardShortcut? {
        if case .recorded(let shortcut) = outcome(for: event) { return shortcut }
        return nil
    }

    /// The Sightline modifiers present in AppKit modifier flags (Caps Lock, Fn and others are ignored).
    public static func shortcutModifiers(from flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        let flags = flags.intersection(.deviceIndependentFlagsMask)
        var modifiers: ShortcutModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }

    /// Display name of a key: a symbol for special keys, otherwise the character the key types on the current
    /// keyboard layout without modifiers (so ⇧⌘1 shows "1", not "!"). Nil when it cannot be determined.
    @MainActor
    public static func keyName(forVirtualKey keyCode: UInt16) -> String? {
        if let special = specialKeyNames[Int(keyCode)] { return special }
        return translate(keyCode, source: TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue())
            ?? translate(keyCode, source: TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue())
    }

    /// The character `keyCode` produces with no modifiers on the layout of `source` (text input sources are
    /// main-thread only).
    @MainActor
    private static func translate(_ keyCode: UInt16, source: TISInputSource?) -> String? {
        guard let source, let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout -> String? in
            var deadKeyState: UInt32 = 0
            var characters = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState,
                                        characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            return displayable(String(utf16CodeUnits: characters, count: length))
        }
    }

    /// Upper-cased single visible characters ("g" → "G"); nil for control or whitespace characters.
    private static func displayable(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty else { return nil }
        let upper = trimmed.uppercased()
        return upper.count == trimmed.count ? upper : trimmed
    }
}
