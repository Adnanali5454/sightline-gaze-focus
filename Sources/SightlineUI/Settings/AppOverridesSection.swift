import SightlineCore
import SightlineRuntime
import SwiftUI
import UniformTypeIdentifiers

/// Per-app overrides: bundle id → Pane / Window only / Ignore, written to `model.settings.appModes`.
struct AppOverridesSection: View {
    let model: AppModel
    @State private var isChoosingApp = false

    var body: some View {
        let modes = model.settings.appModes
        let bundleIDs = modes.keys.sorted {
            AppInfo.name(for: $0).localizedCaseInsensitiveCompare(AppInfo.name(for: $1)) == .orderedAscending
        }
        Section {
            if bundleIDs.isEmpty {
                Text("No overrides yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(bundleIDs, id: \.self) { bundleID in
                AppOverrideRow(bundleID: bundleID, mode: modeBinding(for: bundleID)) {
                    model.settings.appModes[bundleID] = nil
                }
            }
            HStack {
                addMenu(excluding: Set(modes.keys))
                Spacer()
            }
        } header: {
            Text("Per-app overrides")
        } footer: {
            Text("Without an override, terminals and editors get pane focus and other apps switch whole windows. Ignore keeps Sightline out of an app entirely.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fileImporter(isPresented: $isChoosingApp, allowedContentTypes: [.application]) { result in
            guard case .success(let url) = result, let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
            add(bundleID)
        }
    }

    private func addMenu(excluding existing: Set<String>) -> some View {
        let running = AppInfo.runningApps(excluding: existing)
        let editors = running.filter { PaneAllowlist.contains($0.bundleID) }
        let others = running.filter { !PaneAllowlist.contains($0.bundleID) }
        return Menu {
            if !editors.isEmpty {
                Section("Running terminals and editors") {
                    ForEach(editors) { app in
                        Button(app.name) { add(app.bundleID) }
                    }
                }
            }
            if !others.isEmpty {
                Section("Other running apps") {
                    ForEach(others) { app in
                        Button(app.name) { add(app.bundleID) }
                    }
                }
            }
            Divider()
            Button("Choose Application…") { isChoosingApp = true }
        } label: {
            Label("Add App", systemImage: "plus")
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .fixedSize()
    }

    /// New overrides start at the app's current behavior; the row's picker then changes it.
    private func add(_ bundleID: String) {
        guard model.settings.appModes[bundleID] == nil else { return }
        model.settings.appModes[bundleID] = model.settings.focusMode(forBundleID: bundleID)
    }

    private func modeBinding(for bundleID: String) -> Binding<AppFocusMode> {
        let model = self.model
        return Binding(get: { model.settings.appModes[bundleID] ?? model.settings.focusMode(forBundleID: bundleID) },
                       set: { model.settings.appModes[bundleID] = $0 })
    }
}

private struct AppOverrideRow: View {
    let bundleID: String
    @Binding var mode: AppFocusMode
    let onRemove: () -> Void

    var body: some View {
        let name = AppInfo.name(for: bundleID)
        HStack(spacing: 10) {
            Image(nsImage: AppInfo.icon(for: bundleID))
                .resizable()
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                if name != bundleID {
                    Text(bundleID)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            Picker("Focus mode for \(name)", selection: $mode) {
                ForEach(AppFocusMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .fixedSize()
            Button(action: onRemove) {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove override")
            .accessibilityLabel(Text("Remove override for \(name)"))
        }
    }
}
