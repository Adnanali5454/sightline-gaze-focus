import SightlineCore
import SightlineRuntime
import SwiftUI

/// While typing: the typing hold and the longer screen-switch dwell during it.
struct WhileTypingPane: View {
    @Bindable var model: AppModel

    var body: some View {
        let hold = model.settings.typingHoldEnabled
        Form {
            Section {
                Toggle(isOn: $model.settings.typingHoldEnabled) {
                    Text("Wait while I'm typing")
                    Text("Windows and panes stay put while you type.")
                }
                SliderRow(title: "Typing pause",
                          detail: "How long after your last keystroke they stay put.",
                          value: $model.settings.typingPause, range: 0.5...10, step: 0.5, format: .seconds)
                    .disabled(!hold)
                SliderRow(title: "Screen switch while typing",
                          detail: "Switching screens still works, after this longer dwell.",
                          value: $model.settings.typingScreenDwell, range: 0.2...3, step: 0.1, format: .seconds)
                    .disabled(!hold)
            } header: {
                PaneHeader("While typing", "Keeps focus steady while your hands are on the keyboard.")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }
}
