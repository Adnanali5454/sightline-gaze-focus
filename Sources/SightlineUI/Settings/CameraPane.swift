import AppKit
import QuartzCore
import SightlineCore
import SightlineRuntime
import SwiftUI

/// Camera: picker, access state, and a live preview. The preview layer comes from the runtime and is attached
/// only while this pane is showing in a visible window; it is removed as soon as either stops being true.
struct CameraPane: View {
    @Bindable var model: AppModel
    let windowState: SettingsWindowState
    @State private var showsPreview = true

    var body: some View {
        Form {
            Section {
                Picker("Camera", selection: cameraSelection) {
                    Text("Automatic (built-in)").tag(String?.none)
                    ForEach(model.cameras) { camera in
                        Text("\(camera.name) (\(camera.kind))").tag(String?.some(camera.uniqueID))
                    }
                    if let chosen = model.settings.cameraUniqueID, !model.cameras.contains(where: { $0.uniqueID == chosen }) {
                        Text("Chosen camera (not connected)").tag(String?.some(chosen))
                    }
                }
                LabeledContent("In use") {
                    Text(model.cameraRunning ? model.selectedCameraName : "\(model.selectedCameraName) (off)")
                        .foregroundStyle(.secondary)
                }
                if !model.cameraAuthorized {
                    Label("Sightline doesn't have camera access.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    HStack {
                        Spacer()
                        Button("Allow Access") { model.actions.requestCameraAccess() }
                        Button("Open Privacy Settings…") { model.actions.openCameraSettings() }
                    }
                }
            } header: {
                PaneHeader("Camera", "A camera that faces you works best. Frames stay in memory and are never saved.")
            }

            Section("Preview") {
                Toggle("Show live preview", isOn: $showsPreview)
                if showsPreview {
                    previewArea
                }
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }

    @ViewBuilder
    private var previewArea: some View {
        Group {
            if !windowState.isWindowVisible {
                PreviewPlaceholder(text: "")
            } else if !model.cameraAuthorized {
                PreviewPlaceholder(text: "No camera access")
            } else if !model.cameraRunning {
                PreviewPlaceholder(text: "The camera is off while tracking is paused.")
            } else {
                CameraPreview(makeLayer: model.actions.makePreviewLayer)
                    // A new camera means a new preview layer.
                    .id("\(model.settings.cameraUniqueID ?? "automatic")|\(model.selectedCameraName)")
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: 8))
        .accessibilityLabel(Text("Camera preview"))
    }

    /// Reads the saved choice; writes go through the runtime, which switches the camera and saves the setting.
    private var cameraSelection: Binding<String?> {
        let model = self.model
        return Binding(get: { model.settings.cameraUniqueID },
                       set: { model.actions.selectCamera($0) })
    }
}

private struct PreviewPlaceholder: View {
    let text: String

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.85))
            Text(text)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding()
        }
    }
}

/// Hosts the runtime's preview layer. Dismantling the view removes the layer, releasing the preview.
private struct CameraPreview: NSViewRepresentable {
    /// `AppActions.makePreviewLayer`, called on the main actor when the view is made.
    let makeLayer: () -> CALayer?

    func makeNSView(context: Context) -> PreviewHostView {
        let view = PreviewHostView()
        view.attach(makeLayer())
        return view
    }

    func updateNSView(_ view: PreviewHostView, context: Context) {}

    static func dismantleNSView(_ view: PreviewHostView, coordinator: ()) {
        view.detach()
    }
}

private final class PreviewHostView: NSView {
    private var previewLayer: CALayer?
    private let unavailableLabel = NSTextField(labelWithString: "Preview unavailable")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        unavailableLabel.textColor = NSColor.white.withAlphaComponent(0.7)
        unavailableLabel.alignment = .center
        unavailableLabel.translatesAutoresizingMaskIntoConstraints = false
        unavailableLabel.isHidden = true
        addSubview(unavailableLabel)
        NSLayoutConstraint.activate([
            unavailableLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            unavailableLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PreviewHostView is created in code")
    }

    func attach(_ layer: CALayer?) {
        detach()
        guard let layer, let host = self.layer else {
            unavailableLabel.isHidden = false
            return
        }
        unavailableLabel.isHidden = true
        layer.frame = host.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        host.addSublayer(layer)
        previewLayer = layer
    }

    func detach() {
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
    }

    override func layout() {
        super.layout()
        previewLayer?.frame = bounds
    }
}
