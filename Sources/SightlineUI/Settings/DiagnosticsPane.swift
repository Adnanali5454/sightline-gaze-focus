import AppKit
import SightlineCore
import SightlineRuntime
import SwiftUI

/// Diagnostics in Settings: the live readout plus data management.
struct DiagnosticsPane: View {
    let model: AppModel
    @State private var confirmsReset = false
    @State private var confirmsDelete = false

    var body: some View {
        Form {
            DiagnosticsSections(model: model, title: "Diagnostics",
                                subtitle: "Live numbers from the camera and the decision engine.")

            Section {
                if !model.dataFolderPath.isEmpty {
                    LabeledContent("Data folder") {
                        HStack(spacing: 8) {
                            Text(model.dataFolderPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .help(model.dataFolderPath)
                            Button("Show in Finder") {
                                showDataFolder()
                            }
                        }
                    }
                }
                LabeledContent {
                    Button("Export…") { model.actions.exportCalibrationCSV() }
                } label: {
                    Text("Calibration features")
                    Text("A CSV of the numbers calibration recorded. No images.")
                }
                LabeledContent {
                    Button("Reset…") { confirmsReset = true }
                } label: {
                    Text("Learned data")
                    Text("What Sightline learned from your clicks. Calibration is kept.")
                }
                LabeledContent {
                    Button("Delete All Data…", role: .destructive) { confirmsDelete = true }
                } label: {
                    Text("All data")
                    Text("Calibration, learned data and settings.")
                }
            } header: {
                Text("Data")
            } footer: {
                Text("Sightline stores numbers and settings only, never camera images, and makes no network connections.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Reset learned data?", isPresented: $confirmsReset) {
            Button("Reset Learned Data", role: .destructive) { model.actions.resetLearnedData() }
        } message: {
            Text("Adjustments learned from your clicks are removed. Your calibration is kept.")
        }
        .confirmationDialog("Delete all Sightline data?", isPresented: $confirmsDelete) {
            Button("Delete All Data", role: .destructive) { model.actions.deleteAllData() }
        } message: {
            Text("This removes your calibration, learned data and settings from this Mac. You'll need to calibrate again.")
        }
    }

    private func showDataFolder() {
        let url = URL(fileURLWithPath: model.dataFolderPath, isDirectory: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
