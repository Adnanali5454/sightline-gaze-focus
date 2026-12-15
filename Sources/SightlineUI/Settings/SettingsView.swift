import SightlineRuntime
import SwiftUI

/// The Settings window: a sidebar of the spec's groups and the selected pane.
struct SettingsRootView: View {
    let env: UIEnvironment
    @Bindable var state: SettingsWindowState

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $state.selectedPane)
                .frame(width: 216)
            Divider()
            SettingsDetail(env: env, state: state)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, minHeight: 500)
    }
}

private struct SettingsSidebar: View {
    @Binding var selection: SettingsPane

    var body: some View {
        let binding = $selection
        List(selection: Binding<SettingsPane?>(get: { binding.wrappedValue },
                                               set: { if let pane = $0 { binding.wrappedValue = pane } })) {
            ForEach(SettingsPane.allCases) { pane in
                Label(pane.title, systemImage: pane.symbolName)
                    .tag(pane)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel(Text("Settings sections"))
    }
}

private struct SettingsDetail: View {
    let env: UIEnvironment
    let state: SettingsWindowState

    var body: some View {
        switch state.selectedPane {
        case .switchingScreens:
            SwitchingScreensPane(model: env.model, env: env)
        case .sameScreen:
            SameScreenPane(model: env.model)
        case .whileTyping:
            WhileTypingPane(model: env.model)
        case .camera:
            CameraPane(model: env.model, windowState: state)
        case .otherMac:
            OtherMacPane(env: env)
        case .extras:
            ExtrasPane(model: env.model, env: env)
        case .diagnostics:
            DiagnosticsPane(model: env.model)
        }
    }
}
