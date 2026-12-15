import SightlineCore
import SightlineRuntime
import SwiftUI

/// The welcome guide (spec §1.2 H): welcome and privacy, camera, Accessibility, calibration, try it. About two
/// minutes. Every step reads live state from the model and moves on by itself once its permission is granted or
/// calibration finishes.
struct OnboardingView: View {
    let env: UIEnvironment
    @Bindable var state: OnboardingState
    let onFinish: () -> Void
    /// Calibration reached its summary since it last started, so returning to idle means it completed.
    @State private var calibrationCompleted = false

    var body: some View {
        let model = env.model
        VStack(spacing: 0) {
            Group {
                switch state.step {
                case .welcome: WelcomeStep(env: env)
                case .camera: CameraStep(model: model)
                case .accessibility: AccessibilityStep(model: model)
                case .calibrate: CalibrateStep(env: env)
                case .tryIt: TryItStep(env: env)
                }
            }
            .id(state.step)
            .transition(.opacity)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 48)
            .padding(.top, 36)

            footer
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
        }
        .frame(width: 600, height: 520)
        .onChange(of: model.cameraAuthorized) { _, granted in
            if granted { advance(from: .camera, after: .milliseconds(900)) }
        }
        .onChange(of: model.accessibilityTrusted) { _, trusted in
            if trusted { advance(from: .accessibility, after: .milliseconds(900)) }
        }
        .onChange(of: model.calibration.stage) { _, stage in
            switch stage {
            case .intro, .running:
                break
            case .finished:
                calibrationCompleted = true
            case .failed:
                calibrationCompleted = false
            case .idle:
                if calibrationCompleted {
                    calibrationCompleted = false
                    advance(from: .calibrate, after: .milliseconds(400))
                }
            }
        }
    }

    private var footer: some View {
        let step = state.step
        let done = isDone(step)
        return ZStack {
            ProgressDots(count: OnboardingStep.allCases.count, current: step.rawValue)
            HStack {
                if let previous = OnboardingStep(rawValue: step.rawValue - 1) {
                    Button("Back") { go(to: previous) }
                }
                Spacer()
                if step == .tryIt {
                    Button("Done", action: onFinish)
                        .keyboardShortcut(.defaultAction)
                } else if let next = OnboardingStep(rawValue: step.rawValue + 1) {
                    if done {
                        Button("Continue") { go(to: next) }
                            .keyboardShortcut(.defaultAction)
                    } else {
                        // The step's own button is the default until its permission or calibration is done.
                        Button("Not Now") { go(to: next) }
                    }
                }
            }
        }
    }

    private func isDone(_ step: OnboardingStep) -> Bool {
        let model = env.model
        switch step {
        case .welcome, .tryIt: return true
        case .camera: return model.cameraAuthorized
        case .accessibility: return model.accessibilityTrusted
        case .calibrate: return model.calibrationSummary != nil
        }
    }

    private func go(to step: OnboardingStep) {
        withAnimation(.easeInOut(duration: 0.2)) {
            state.step = step
        }
    }

    /// Moves on from `step` after a short pause (so the granted state is seen), unless the user already moved.
    private func advance(from step: OnboardingStep, after delay: Duration) {
        guard state.step == step, let next = OnboardingStep(rawValue: step.rawValue + 1) else { return }
        let state = self.state
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard state.step == step else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                state.step = next
            }
        }
    }
}

// MARK: - Steps

private struct WelcomeStep: View {
    let env: UIEnvironment

    var body: some View {
        StepLayout(symbol: "eye", title: "Welcome to Sightline",
                   message: "Look at a screen and start typing. Sightline moves keyboard focus to the screen, window or pane you're looking at.") {
            VStack(alignment: .leading, spacing: 12) {
                InfoRow(symbol: "lock.shield",
                        text: "Camera frames stay in memory and are never saved. Sightline never uses the network.")
                InfoRow(symbol: "video",
                        text: "The green camera light stays on while Sightline is tracking.")
                InfoRow(symbol: "pause.circle",
                        text: "Pause any time with \(env.pauseShortcutText). The camera turns off and the light goes out.")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 10))
        }
    }
}

private struct CameraStep: View {
    let model: AppModel

    var body: some View {
        StepLayout(symbol: "video", title: "Camera",
                   message: "Sightline watches the position of your head and eyes to tell which screen you're facing.") {
            VStack(spacing: 14) {
                GrantStatus(granted: model.cameraAuthorized, grantedText: "Camera access is on",
                            waitingText: "Camera access is off")
                if !model.cameraAuthorized {
                    Button("Allow Camera Access") { model.actions.requestCameraAccess() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                    Button("Open Privacy Settings…") { model.actions.openCameraSettings() }
                        .buttonStyle(.link)
                    Text("If you declined before, turn on Sightline in Privacy & Security > Camera.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
    }
}

private struct AccessibilityStep: View {
    let model: AppModel
    @State private var requested = false

    var body: some View {
        StepLayout(symbol: "accessibility", title: "Accessibility",
                   message: "Sightline needs Accessibility access to bring windows forward and move keyboard focus.") {
            VStack(spacing: 14) {
                GrantStatus(granted: model.accessibilityTrusted, grantedText: "Accessibility access is on",
                            waitingText: requested ? "Waiting for access…" : "Accessibility access is off",
                            showsProgress: requested)
                if !model.accessibilityTrusted {
                    Button("Open System Settings") {
                        requested = true
                        model.actions.requestAccessibility()
                        model.actions.openAccessibilitySettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    Text("Turn on the switch next to Sightline. This guide moves on by itself once it's on.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Text("If Sightline is already on but doesn't work, turn it off and on again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
    }
}

private struct CalibrateStep: View {
    let env: UIEnvironment

    var body: some View {
        let model = env.model
        let summary = model.calibrationSummary
        StepLayout(symbol: "scope", title: "Calibrate",
                   message: "A dot moves across each screen. Follow it with your eyes and head, the way you normally would.") {
            VStack(spacing: 14) {
                Text(extraStepsSentence(model))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let summary {
                    HStack(spacing: 8) {
                        Text("Calibrated")
                        ScoreBadge(score: summary.overall)
                    }
                }
                if !model.cameraAuthorized {
                    Label("Allow camera access first.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if summary == nil {
                    Button("Start Calibration") { env.startCalibration(includeOtherMac: true) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.cameraAuthorized || env.isCalibrating)
                } else {
                    Button("Calibrate Again") { env.startCalibration(includeOtherMac: true) }
                        .controlSize(.large)
                        .disabled(!model.cameraAuthorized || env.isCalibrating)
                }
                Text("Takes a minute or two. Sit the way you usually work. Press Esc to stop.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func extraStepsSentence(_ model: AppModel) -> String {
        guard let zone = model.otherMacZone else {
            return "There's also a short step for your other Mac's screen, and a quick look at your keyboard."
        }
        let place: String
        switch zone.direction {
        case .above: place = "above"
        case .below: place = "below"
        case .left: place = "to the left"
        case .right: place = "to the right"
        }
        return "There's also a short step for the \(zone.name) \(place), and a quick look at your keyboard."
    }
}

private struct TryItStep: View {
    let env: UIEnvironment
    @State private var faced: Set<String> = []

    var body: some View {
        let model = env.model
        StepLayout(symbol: "display.2", title: "Try it",
                   message: "Turn to each screen. The menu bar icon and status follow what you face.") {
            VStack(spacing: 18) {
                VStack(spacing: 4) {
                    Text("Now facing")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(model.facingName ?? "—")
                        .font(.title2.weight(.medium))
                    Text(model.status.title)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(zoneNames(model), id: \.self) { name in
                        Label {
                            Text(name)
                        } icon: {
                            Image(systemName: faced.contains(name) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(faced.contains(name) ? Color.green : Color.secondary)
                        }
                        .accessibilityValue(Text(faced.contains(name) ? "Seen" : "Not yet"))
                    }
                }

                Text("Pause with \(env.pauseShortcutText). Recalibrate from the menu bar if you move a screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .onChange(of: model.facingName, initial: true) { _, name in
            if let name {
                faced.insert(name)
            }
        }
    }

    private func zoneNames(_ model: AppModel) -> [String] {
        var names = model.layout.displays.map(\.name)
        if let zone = model.otherMacZone {
            names.append(zone.name)
        }
        return names
    }
}

// MARK: - Layout

/// Icon, title and message, then the step's own content.
private struct StepLayout<Content: View>: View {
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
                .frame(height: 56)
                .accessibilityHidden(true)
            Text(title)
                .font(.title.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            content
                .padding(.top, 10)
        }
        .frame(maxWidth: 480)
    }
}

private struct ProgressDots: View {
    let count: Int
    let current: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(index == current ? Color.accentColor : Color.secondary.opacity(0.35))
                    .frame(width: 7, height: 7)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Step \(current + 1) of \(count)"))
    }
}
