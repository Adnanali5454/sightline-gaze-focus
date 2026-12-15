import AppKit
import SightlineCore
import SightlineRuntime

/// The menu bar item (spec §1.2 G). Its icon follows `model.status`; the menu is rebuilt each time it opens, and
/// its status lines keep updating while it is open.
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let env: UIEnvironment
    private var model: AppModel { env.model }
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var statusLineItem: NSMenuItem?
    private var cameraLineItem: NSMenuItem?
    private var loop: ObservationLoop<IconState>?
    private var shownStatus: TrackingStatus?
    private var isMenuOpen = false

    /// What the menu bar button and the live menu lines show.
    private struct IconState {
        var status: TrackingStatus
        var line: String
        var cameraOn: Bool
    }

    init(env: UIEnvironment) {
        self.env = env
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        statusItem.autosaveName = "SightlineStatusItem"
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    func start() {
        let model = self.model
        loop = ObservationLoop(read: {
            IconState(status: model.status, line: model.statusLine, cameraOn: model.cameraRunning)
        }, apply: { [weak self] state in
            self?.refresh(state)
        })
    }

    // MARK: Icon and live lines

    private func refresh(_ state: IconState) {
        if let button = statusItem.button {
            if state.status != shownStatus || button.image == nil {
                button.image = Self.icon(for: state.status)
                shownStatus = state.status
            }
            button.toolTip = "Sightline: \(state.line)\n\(Self.cameraText(state.cameraOn))"
        }
        if isMenuOpen {
            statusLineItem?.title = state.line
            cameraLineItem?.title = Self.cameraText(state.cameraOn)
        }
    }

    private static func icon(for status: TrackingStatus) -> NSImage? {
        let description = "Sightline, \(status.title)"
        let image = NSImage(systemSymbolName: status.symbolName, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: "eye", accessibilityDescription: description)
        let configured = image?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        configured?.isTemplate = true
        return configured
    }

    private static func cameraText(_ on: Bool) -> String {
        on ? "Camera on" : "Camera off"
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuild()
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isMenuOpen = false
    }

    // MARK: Building

    private func rebuild() {
        menu.removeAllItems()
        let model = self.model
        let calibrating = model.calibration.stage != .idle

        let statusLine = Self.infoItem(model.statusLine)
        statusLineItem = statusLine
        menu.addItem(statusLine)
        if let message = model.message, !message.isEmpty {
            menu.addItem(Self.infoItem(message))
        }
        let cameraLine = Self.infoItem(Self.cameraText(model.cameraRunning))
        cameraLineItem = cameraLine
        menu.addItem(cameraLine)

        if let fix = fixItem(for: model.status) {
            menu.addItem(.separator())
            menu.addItem(fix)
        }
        menu.addItem(.separator())

        let pause = actionItem(model.status == .paused ? "Resume Tracking" : "Pause Tracking", #selector(togglePause))
        pause.isEnabled = !calibrating
        let calibrate = actionItem(model.calibrationSummary == nil ? "Calibrate…" : "Recalibrate…", #selector(recalibrate))
        calibrate.isEnabled = !calibrating
        let settings = actionItem("Settings…", #selector(openSettings))
        menu.addItem(pause)
        menu.addItem(calibrate)
        menu.addItem(settings)
        menu.addItem(actionItem("Diagnostics…", #selector(openDiagnostics)))
        menu.addItem(actionItem("Welcome Guide…", #selector(openWelcomeGuide)))
        menu.addItem(.separator())
        menu.addItem(debugItem(layout: model.layout, calibrating: calibrating))
        menu.addItem(.separator())
        let quit = actionItem("Quit Sightline", #selector(quit))
        menu.addItem(quit)

        // Key hints are text, not key equivalents: the pause shortcut is a global hotkey owned by the runtime, and
        // a real key equivalent here would fire a second time while the menu is open. ⌘, and ⌘Q work in
        // Sightline's windows through the (hidden) main menu.
        HintLayout.apply([
            (pause, model.settings.pauseShortcut.displayString),
            (settings, "⌘,"),
            (quit, "⌘Q"),
        ], in: menu)
    }

    private func fixItem(for status: TrackingStatus) -> NSMenuItem? {
        switch status {
        case .needsPermission(.camera):
            return actionItem("Set Up Camera Access…", #selector(fixCameraAccess))
        case .needsPermission(.accessibility):
            return actionItem("Set Up Accessibility Access…", #selector(fixAccessibilityAccess))
        case .cameraUnavailable:
            return actionItem("Choose a Camera…", #selector(chooseCamera))
        default:
            return nil
        }
    }

    private func debugItem(layout: DisplayLayout, calibrating: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: "Debug", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Debug")
        submenu.autoenablesItems = false
        if layout.displays.isEmpty {
            submenu.addItem(Self.infoItem("No displays found"))
        }
        var nameCounts: [String: Int] = [:]
        for display in layout.displays {
            nameCounts[display.name, default: 0] += 1
        }
        var seen: [String: Int] = [:]
        for display in layout.displays {
            var name = display.name
            if nameCounts[name, default: 0] > 1 {
                seen[name, default: 0] += 1
                name += " (\(seen[name, default: 0]))"
            }
            let focus = actionItem("Focus \(name) in 3 s", #selector(focusDisplay(_:)))
            focus.representedObject = display.key.uuid
            focus.isEnabled = !calibrating
            submenu.addItem(focus)
        }
        submenu.addItem(.separator())
        submenu.addItem(actionItem("Record 30 s of features", #selector(recordFeatures)))
        item.submenu = submenu
        return item
    }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private static func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: Actions

    @objc private func togglePause() { model.actions.togglePause() }
    @objc private func recalibrate() { env.recalibrate() }
    @objc private func openSettings() { env.showSettings() }
    @objc private func openDiagnostics() { env.showDiagnostics() }
    @objc private func openWelcomeGuide() { env.showOnboarding() }
    @objc private func fixCameraAccess() { env.showOnboarding(step: .camera) }
    @objc private func fixAccessibilityAccess() { env.showOnboarding(step: .accessibility) }
    @objc private func chooseCamera() { env.showSettings(.camera) }
    @objc private func recordFeatures() { model.actions.recordFeatures(30) }
    @objc private func quit() { model.actions.quit() }

    @objc private func focusDisplay(_ sender: NSMenuItem) {
        guard let uuid = sender.representedObject as? String else { return }
        model.actions.focusDisplayForTesting(DisplayKey(uuid), 3)
    }
}

/// Right-aligned key hints drawn as part of the item title (a right tab stop), lined up at the right edge of the
/// widest title in the menu.
@MainActor
private enum HintLayout {
    static func apply(_ items: [(NSMenuItem, String)], in menu: NSMenu) {
        let font = NSFont.menuFont(ofSize: 0)
        func width(_ text: String) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        let widestTitle = menu.items.map { width($0.title) }.max() ?? 0
        let widestHinted = items.map { width($0.0.title) + 28 + width($0.1) }.max() ?? 0
        let location = ceil(max(widestTitle, widestHinted))
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: location)]
        for (item, hint) in items {
            item.attributedTitle = NSAttributedString(string: "\(item.title)\t\(hint)",
                                                      attributes: [.font: font, .paragraphStyle: style])
        }
    }
}
