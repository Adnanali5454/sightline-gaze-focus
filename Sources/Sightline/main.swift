import AppKit
import SightlineRuntime
import SightlineUI

/// Composition root: builds the platform services, the coordinator and the UI, then runs the app.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var assembly: AppAssembly?
    private var ui: SightlineUIController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let test = SelfTest.requested(CommandLine.arguments) {
            SelfTest.run(name: test.name, value: test.value)
            return
        }
        let assembly = AppAssembly()
        let ui = SightlineUIController(model: assembly.model)
        assembly.coordinator.onShowOnboarding = { [weak ui] in ui?.showOnboarding() }
        ui.start()
        assembly.start()
        // Developer option: `--record <seconds>` records numbers-only features to the recordings folder.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--record"), i + 1 < args.count, let seconds = Double(args[i + 1]), seconds > 0 {
            assembly.model.actions.recordFeatures(seconds)
        }
        self.assembly = assembly
        self.ui = ui
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Launching the app again (Finder, Spotlight) opens Settings, since there is no Dock icon.
        ui?.showSettings()
        return false
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
