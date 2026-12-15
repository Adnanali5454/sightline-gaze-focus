import SightlineCore
import SightlineRuntime
import SwiftUI

/// Other Mac: how Sightline behaves with a Mac driven through Universal Control, and whether its screen is
/// calibrated as an "Other Mac" zone (recognized, never acted on).
struct OtherMacPane: View {
    let env: UIEnvironment

    var body: some View {
        let model = env.model
        Form {
            Section {
                InfoRow(symbol: "pause.circle",
                        text: "While your keyboard or pointer is on your other Mac, Sightline pauses.")
                InfoRow(symbol: "cursorarrow.click",
                        text: "When you come back, click once on this Mac before typing. Universal Control returns the keyboard only after a click.")
                InfoRow(symbol: "eye",
                        text: "Sightline recognizes the other Mac's screen, so looking at it never moves focus here.")
            } header: {
                PaneHeader("Other Mac", "For a Mac you use through Universal Control, like a other Mac above this screen.")
            }

            Section("Status") {
                LabeledContent("Universal Control") {
                    Text(model.otherMacLinked ? "Linked" : "Not seen yet")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Keyboard and pointer") {
                    Text(model.status == .inputOnOtherMac ? "On your other Mac" : "On this Mac")
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Other Mac screen") {
                    zoneDescription(model)
                }
                HStack {
                    Spacer()
                    Button(model.otherMacZone == nil ? "Calibrate Including Other Mac…" : "Recalibrate Including Other Mac…") {
                        env.startCalibration(includeOtherMac: true)
                    }
                    .disabled(env.isCalibrating)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func zoneDescription(_ model: AppModel) -> some View {
        if let zone = model.otherMacZone {
            VStack(alignment: .trailing, spacing: 2) {
                Text("Calibrated: \(zone.name)")
                if let neighbor = zone.neighbor.flatMap({ model.layout.display($0) }) {
                    Text("\(Fmt.relation(zone.direction)) \(neighbor.name)")
                        .foregroundStyle(.secondary)
                }
                if let score = model.calibrationSummary?.zones.first(where: { $0.name == zone.name })?.score {
                    ScoreBadge(score: score)
                }
            }
        } else {
            Text("Not calibrated")
                .foregroundStyle(.secondary)
        }
    }
}
