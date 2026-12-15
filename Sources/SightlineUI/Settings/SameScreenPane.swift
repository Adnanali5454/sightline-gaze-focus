import SightlineCore
import SightlineRuntime
import SwiftUI

/// Within the same screen: window and pane focus from eye position, click fallback, per-app overrides.
struct SameScreenPane: View {
    @Bindable var model: AppModel

    var body: some View {
        let enabled = model.settings.windowPaneFocusEnabled
        Form {
            Section {
                Toggle(isOn: $model.settings.windowPaneFocusEnabled) {
                    Text("Focus the window or pane I look at")
                    Text("Uses your eyes to pick a window or pane. Works with one screen too.")
                }
                SliderRow(title: "Pane dwell",
                          detail: "How long you look at another window or pane before it takes focus.",
                          value: $model.settings.paneDwell, range: 0.1...1.5, step: 0.05, format: .milliseconds)
                    .disabled(!enabled)
                Toggle(isOn: $model.settings.allowClickFallback) {
                    Text("Allow click fallback")
                        .foregroundStyle(enabled ? .primary : .tertiary)
                    Text("If a terminal or editor won't take focus for a pane, click the pane's center.")
                        .foregroundStyle(enabled ? .secondary : .tertiary)
                }
                .disabled(!enabled)
            } header: {
                PaneHeader("Within the same screen",
                           "Most apps switch whole windows. Terminals and editors can switch split panes.")
            }

            // Not tied to the switch above: "Ignore" also keeps screen switching out of an app's windows.
            AppOverridesSection(model: model)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }
}
