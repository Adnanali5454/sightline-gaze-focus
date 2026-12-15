import AppKit
import SightlineCore
import SightlineRuntime
import SwiftUI

/// Sightline's shortcut type (SwiftUI has its own `KeyboardShortcut`).
typealias PauseShortcut = SightlineCore.KeyboardShortcut

/// Records the pause shortcut. Clicking it starts recording; the next key combination typed into Sightline's own
/// window (read by a local keyDown monitor that exists only while recording) becomes the shortcut. It must use at
/// least one of ⌘ ⌃ ⌥; Esc cancels. Only this file and the hotkey module read key codes (privacy check).
struct ShortcutRecorder: View {
    let env: UIEnvironment
    @State private var recording = ShortcutRecording()

    var body: some View {
        let current = env.model.settings.pauseShortcut
        let model = env.model
        Button {
            if recording.isRecording {
                recording.stop()
            } else if !recording.justStoppedByClick {
                recording.start(onRecord: { model.actions.setPauseShortcut($0) }, onActive: { model.actions.setShortcutRecording($0) })
            }
        } label: {
            Text(recording.isRecording ? recording.prompt : current.displayString)
                .monospacedDigit()
                .frame(minWidth: 110)
        }
        .buttonStyle(.bordered)
        .tint(recording.isRecording ? .accentColor : nil)
        .help(recording.isRecording ? "Press the new shortcut, or Esc to cancel" : "Click to record a new shortcut")
        .onDisappear { recording.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            recording.stop()
        }
        .accessibilityLabel(Text("Pause shortcut"))
        .accessibilityValue(Text(recording.isRecording ? "Recording" : current.displayString))
        .accessibilityHint(Text("Press to record a new shortcut. Escape cancels."))
    }
}

/// One recording session: installs the monitors on start and removes them on stop. Any click ends recording, so a
/// later keystroke is never captured by accident.
@MainActor
@Observable
final class ShortcutRecording {
    private(set) var isRecording = false
    private(set) var prompt = ShortcutRecording.initialPrompt
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var clickMonitor: Any?
    @ObservationIgnored private var onRecord: (@MainActor (PauseShortcut) -> Void)?
    @ObservationIgnored private var onActive: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var clickStopTime: TimeInterval = -1

    private static let initialPrompt = "Type shortcut…"

    /// A click just ended recording; that same click on the recorder must not start it again.
    var justStoppedByClick: Bool {
        ProcessInfo.processInfo.systemUptime - clickStopTime < 0.5
    }

    func start(onRecord: @escaping @MainActor (PauseShortcut) -> Void,
               onActive: @escaping @MainActor (Bool) -> Void = { _ in }) {
        stop()
        self.onRecord = onRecord
        self.onActive = onActive
        prompt = Self.initialPrompt
        isRecording = true
        // The global pause hotkey would swallow the current combination; suspend it while recording.
        onActive(true)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let press = KeyPress(event)
            let consumed = MainActor.assumeIsolated { self?.handle(press) ?? false }
            return consumed ? nil : event
        }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.stopForClick() }
            return event
        }
    }

    func stop() {
        for monitor in [keyMonitor, clickMonitor].compactMap({ $0 }) {
            NSEvent.removeMonitor(monitor)
        }
        keyMonitor = nil
        clickMonitor = nil
        onRecord = nil
        if isRecording {
            isRecording = false
            onActive?(false)
        }
        onActive = nil
        prompt = Self.initialPrompt
    }

    private func stopForClick() {
        guard isRecording else { return }
        stop()
        clickStopTime = ProcessInfo.processInfo.systemUptime
    }

    /// Returns true when the key press was used (and must not reach the window).
    private func handle(_ press: KeyPress) -> Bool {
        guard isRecording else { return false }
        // Auto-repeat of a held key: swallow it quietly.
        if press.isRepeat {
            return true
        }
        if press.keyCode == KeyNames.escape && press.modifiers.isEmpty {
            stop()
            return true
        }
        guard !press.modifiers.isDisjoint(with: [.command, .control, .option]) else {
            prompt = "Add ⌘, ⌃ or ⌥"
            NSSound.beep()
            return true
        }
        let shortcut = PauseShortcut(virtualKey: UInt32(press.keyCode), modifiers: press.modifiers, keyName: press.name)
        let record = onRecord
        stop()
        record?(shortcut)
        return true
    }
}

/// The parts of a key event the recorder needs, read once on the event's thread.
struct KeyPress: Sendable {
    let keyCode: UInt16
    let modifiers: ShortcutModifiers
    let name: String
    let isRepeat: Bool

    init(_ event: NSEvent) {
        keyCode = event.keyCode
        isRepeat = event.isARepeat
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: ShortcutModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        self.modifiers = modifiers
        name = KeyNames.name(keyCode: event.keyCode, layoutCharacters: event.characters(byApplyingModifiers: []))
    }
}

/// Readable names for macOS virtual key codes (Carbon kVK_* values).
enum KeyNames {
    static let escape: UInt16 = 0x35

    /// Keys whose name does not depend on the keyboard layout.
    private static let special: [UInt16: String] = [
        0x24: "↩", 0x30: "⇥", 0x31: "Space", 0x33: "⌫", 0x35: "⎋", 0x4C: "⌤", 0x47: "⌧", 0x75: "⌦",
        0x73: "↖", 0x77: "↘", 0x74: "⇞", 0x79: "⇟", 0x72: "Help",
        0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6", 0x62: "F7", 0x64: "F8",
        0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12", 0x69: "F13", 0x6B: "F14", 0x71: "F15",
        0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20",
        0x41: "Keypad .", 0x43: "Keypad *", 0x45: "Keypad +", 0x4B: "Keypad /", 0x4E: "Keypad -",
        0x51: "Keypad =", 0x52: "Keypad 0", 0x53: "Keypad 1", 0x54: "Keypad 2", 0x55: "Keypad 3",
        0x56: "Keypad 4", 0x57: "Keypad 5", 0x58: "Keypad 6", 0x59: "Keypad 7", 0x5B: "Keypad 8",
        0x5C: "Keypad 9",
    ]

    /// US (ANSI) names, used when the current layout gives no printable character.
    private static let ansi: [UInt16: String] = [
        0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G", 0x06: "Z", 0x07: "X", 0x08: "C",
        0x09: "V", 0x0A: "§", 0x0B: "B", 0x0C: "Q", 0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y", 0x11: "T",
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=", 0x19: "9", 0x1A: "7",
        0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1E: "]", 0x1F: "O", 0x20: "U", 0x21: "[", 0x22: "I", 0x23: "P",
        0x25: "L", 0x26: "J", 0x27: "'", 0x28: "K", 0x29: ";", 0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2D: "N",
        0x2E: "M", 0x2F: ".", 0x32: "`",
    ]

    /// The name to show for a key: a fixed name for special keys, else the character the current layout prints
    /// on that key (so an AZERTY "A" shows as "A"), else the US name.
    static func name(keyCode: UInt16, layoutCharacters: String?) -> String {
        if let name = special[keyCode] { return name }
        if let characters = layoutCharacters?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)),
           characters.count == 1 {
            return characters.uppercased()
        }
        return ansi[keyCode] ?? "Key \(keyCode)"
    }
}
