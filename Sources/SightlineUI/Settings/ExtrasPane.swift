import ServiceManagement
import SightlineCore
import SightlineRuntime
import SwiftUI

/// Extras: gaze dot, pause shortcut, learning from clicks, launch at login.
struct ExtrasPane: View {
    @Bindable var model: AppModel
    let env: UIEnvironment

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.settings.showGazeDot) {
                    Text("Show gaze dot")
                    Text("Draws a dot where Sightline thinks you're looking. A testing aid.")
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        ShortcutRecorder(env: env)
                        if model.settings.pauseShortcut != PauseShortcut.defaultPause {
                            Button("Reset") {
                                model.actions.setPauseShortcut(PauseShortcut.defaultPause)
                            }
                            .help("Use \(PauseShortcut.defaultPause.displayString)")
                        }
                    }
                } label: {
                    Text("Pause shortcut")
                    Text("Pauses tracking and turns the camera off. Works in any app.")
                }
                Toggle(isOn: $model.settings.learnFromClicks) {
                    Text("Learn from clicks")
                    Text("Uses where you click to refine calibration over time. Numbers only.")
                }
                Toggle(isOn: launchAtLogin) {
                    Text("Launch at login")
                    if model.launchAtLoginNeedsApproval {
                        Text("Waiting for approval in System Settings > General > Login Items.")
                    }
                }
                if model.launchAtLoginNeedsApproval {
                    HStack {
                        Spacer()
                        Button("Open Login Items…") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                }
            } header: {
                PaneHeader("Extras")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }

    /// Shows the login item's real state; changes go through the runtime (SMAppService).
    private var launchAtLogin: Binding<Bool> {
        let model = self.model
        return Binding(get: { model.launchAtLoginEnabled },
                       set: { model.actions.setLaunchAtLogin($0) })
    }
}
