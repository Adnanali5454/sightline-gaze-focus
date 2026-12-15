import SightlineCore
import SightlineRuntime
import SwiftUI

/// The Diagnostics window: the live readout on its own.
struct DiagnosticsWindowView: View {
    let model: AppModel

    var body: some View {
        Form {
            DiagnosticsSections(model: model)
        }
        .formStyle(.grouped)
        .frame(minWidth: 400, minHeight: 420)
    }
}

/// Live readout of `model.diagnostics` (refreshed by the runtime about five times a second), as Form sections so
/// it can sit in the Diagnostics window or inside the Settings pane. Numbers use monospaced digits; every value
/// can be selected and copied.
struct DiagnosticsSections: View {
    let model: AppModel
    /// Title block for the first section (the Settings pane); nil shows a plain "Status" header.
    var title: String?
    var subtitle: String?

    var body: some View {
        Section {
            DiagnosticsRow("Status", model.statusLine)
            DiagnosticsRow("Camera", model.cameraRunning ? "On" : "Off")
            DiagnosticsRow("Permissions",
                           "Camera \(model.cameraAuthorized ? "allowed" : "not allowed") · Accessibility \(model.accessibilityTrusted ? "allowed" : "not allowed")")
            if let message = model.message, !message.isEmpty {
                DiagnosticsRow("Message", message)
            }
        } header: {
            if let title {
                PaneHeader(title, subtitle)
            } else {
                Text("Status")
            }
        }
        CameraSection(model: model)
        FaceSection(model: model)
        GazeSection(model: model)
        DecisionSection(model: model)
    }
}

private struct CameraSection: View {
    let model: AppModel

    var body: some View {
        let d = model.diagnostics
        Section("Camera") {
            DiagnosticsRow("Camera", d.cameraName)
            DiagnosticsRow("Format", d.cameraFormat)
            DiagnosticsRow("Frame rate", "\(Fmt.number(d.fps, digits: 1)) fps · \(d.droppedFrames) dropped")
            DiagnosticsRow("Processing", "\(Fmt.number(d.processingMilliseconds, digits: 1)) ms per frame")
            DiagnosticsRow("CPU", "\(Fmt.number(d.cpuPercent, digits: 1)) %")
        }
    }
}

private struct FaceSection: View {
    let model: AppModel

    var body: some View {
        let d = model.diagnostics
        Section("Face") {
            DiagnosticsRow("Faces", d.faceFound ? "\(d.faceCount) · tracking" : "\(d.faceCount)")
            DiagnosticsRow("Yaw · pitch · roll",
                           "\(Fmt.degrees(d.yawDegrees))  \(Fmt.degrees(d.pitchDegrees))  \(Fmt.degrees(d.rollDegrees))")
            DiagnosticsRow("Eyes h · v", "\(Fmt.number(d.eyeH, digits: 3))  \(Fmt.number(d.eyeV, digits: 3))")
            DiagnosticsRow("Eye quality", Fmt.number(d.eyeQuality, digits: 2))
            DiagnosticsRow("Landmark confidence", Fmt.number(d.landmarkConfidence, digits: 2))
            DiagnosticsRow("Blink", Fmt.yesNo(d.blink))
            DiagnosticsRow("Face width", Fmt.measure(d.faceWidth))
            DiagnosticsRow("Inter-pupil distance", Fmt.measure(d.interPupilDistance))
        }
    }
}

private struct GazeSection: View {
    let model: AppModel

    var body: some View {
        let d = model.diagnostics
        Section("Gaze") {
            DiagnosticsRow("Facing", "\(d.facing) · \(Fmt.number(d.confidence, digits: 2))")
            DiagnosticsRow("Off-screen", Fmt.yesNo(d.offScreen))
            DiagnosticsRow("Using eyes", Fmt.yesNo(d.usingEyes))
            DiagnosticsRow("Gaze point", gazePoint(d))
        }
    }

    private func gazePoint(_ d: DiagnosticsSnapshot) -> String {
        guard let point = d.gazePoint else { return "—" }
        guard let sigma = d.gazeSigma else { return Fmt.point(point) }
        return "\(Fmt.point(point)) ± \(Fmt.number(sigma, digits: 0)) pt"
    }
}

private struct DecisionSection: View {
    let model: AppModel

    var body: some View {
        let d = model.diagnostics
        Section("Decision") {
            DiagnosticsRow("Decision", d.decision)
            DiagnosticsRow("Universal Control", d.universalControl)
            DiagnosticsRow("Focused display", d.focusedDisplay)
            DiagnosticsRow("Last command", d.lastCommand)
            DiagnosticsRow("Result", d.lastCommandResult)
        }
    }
}

/// One label and value; the value uses monospaced digits and can be selected.
struct DiagnosticsRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        LabeledContent(label) {
            Text(value)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
