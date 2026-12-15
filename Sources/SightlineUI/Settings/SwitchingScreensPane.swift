import SightlineCore
import SightlineRuntime
import SwiftUI

/// Switching screens: dwell, where the boundary sits, and the switch-back margin; plus calibration status.
struct SwitchingScreensPane: View {
    @Bindable var model: AppModel
    let env: UIEnvironment

    var body: some View {
        Form {
            Section {
                SliderRow(title: "Screen dwell",
                          detail: "How long you face another screen before focus moves there.",
                          value: $model.settings.screenDwell, range: 0.1...1.5, step: 0.05, format: .milliseconds)
                SliderRow(title: "Head turn needed",
                          detail: "How far you turn toward the next screen before it counts. 50% is the bezel.",
                          value: $model.settings.headTurnNeeded, range: 0.40...0.85, step: 0.01, format: .percent)
                SliderRow(title: "Switch-back margin",
                          detail: "Extra turn needed to switch back, so looking at the bezel doesn't flip focus.",
                          value: $model.settings.switchBackMargin, range: 0.05...0.30, step: 0.01, format: .percent)
            } header: {
                PaneHeader("Switching screens", "Face another screen and keyboard focus moves there.")
            }

            Section("Calibration") {
                CalibrationStatusRows(model: model)
                HStack {
                    Spacer()
                    Button(model.calibrationSummary == nil ? "Calibrate…" : "Recalibrate…") {
                        env.recalibrate()
                    }
                    .disabled(env.isCalibrating)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Quality and date of the current calibration, and whether every connected display is covered.
struct CalibrationStatusRows: View {
    let model: AppModel

    var body: some View {
        if let summary = model.calibrationSummary {
            LabeledContent("Quality") {
                ScoreBadge(score: summary.overall)
            }
            LabeledContent("Calibrated") {
                Text("\(summary.date.formatted(date: .abbreviated, time: .shortened)) · \(summary.cameraName)")
                    .foregroundStyle(.secondary)
            }
            if !model.calibrationCoversDisplays {
                Label("A connected display isn't calibrated yet.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        } else {
            Text("Not calibrated yet. Calibration takes a minute or two.")
                .foregroundStyle(.secondary)
        }
    }
}
