import SightlineCore
import SightlineRuntime
import SwiftUI

/// The SwiftUI layer of one calibration panel: the start card, blind-step instructions, the "can't see you" note,
/// progress, and the summary or failure card. Always dark, whatever the system appearance.
struct CalibrationPanelContent: View {
    let env: UIEnvironment
    let screen: CalibrationScreenInfo

    var body: some View {
        ZStack {
            switch env.model.calibration.stage {
            case .idle:
                Color.clear
            case .intro:
                if screen.isPrimary {
                    IntroCard(env: env)
                } else {
                    ScreenNote(text: "Calibration starts on \(screen.primaryName).")
                }
            case .running:
                RunningLayer(env: env, screen: screen)
            case .finished(let summary):
                if screen.isPrimary {
                    SummaryCard(env: env, summary: summary)
                } else {
                    ScreenNote(text: "Results are on \(screen.primaryName).")
                }
            case .failed(let message):
                if screen.isPrimary {
                    FailedCard(env: env, message: message)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Running

private struct RunningLayer: View {
    let env: UIEnvironment
    let screen: CalibrationScreenInfo

    var body: some View {
        let calibration = env.model.calibration
        let instruction = showsInstruction(calibration) ? calibration.instruction : nil
        ZStack {
            if let instruction {
                InstructionCard(env: env, text: instruction, direction: calibration.instructionDirection,
                                safeAreaTop: screen.safeAreaTop)
            }
            FaceWarning(env: env, screen: screen, instructionHere: instruction != nil)
            VStack {
                Spacer()
                ProgressFooter(env: env)
            }
        }
    }

    /// Instructions go to the display the runtime names, or to the primary screen when that display has no panel.
    private func showsInstruction(_ calibration: CalibrationPresentation) -> Bool {
        guard calibration.instruction != nil else { return false }
        guard let key = calibration.instructionDisplay, screen.panelDisplayKeys.contains(key) else {
            return screen.isPrimary
        }
        return key == screen.displayKey
    }
}

/// A blind step: large text, an arrow toward where to look, and a countdown.
private struct InstructionCard: View {
    let env: UIEnvironment
    let text: String
    let direction: ForeignZoneSpec.Direction?
    let safeAreaTop: CGFloat

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .padding(.top, direction == .above ? safeAreaTop + 56 : 0)
            .padding(.bottom, direction == .below ? 132 : 0)
            .padding(.horizontal, 72)
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        switch direction {
        case .above:
            VStack(spacing: 22) {
                arrow("arrow.up")
                message
                CountdownBadge(env: env)
            }
        case .below:
            VStack(spacing: 22) {
                CountdownBadge(env: env)
                message
                arrow("arrow.down")
            }
        case .left:
            HStack(spacing: 36) {
                arrow("arrow.left")
                VStack(spacing: 22) {
                    message
                    CountdownBadge(env: env)
                }
            }
        case .right:
            HStack(spacing: 36) {
                VStack(spacing: 22) {
                    message
                    CountdownBadge(env: env)
                }
                arrow("arrow.right")
            }
        case nil:
            VStack(spacing: 22) {
                message
                CountdownBadge(env: env)
            }
        }
    }

    private var alignment: Alignment {
        switch direction {
        case .above: return .top
        case .below: return .bottom
        case .left: return .leading
        case .right: return .trailing
        case nil: return .center
        }
    }

    private var message: some View {
        Text(text)
            .font(.system(size: 34, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 760)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func arrow(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 64, weight: .regular))
            .foregroundStyle(.white.opacity(0.9))
            .accessibilityHidden(true)
    }
}

/// Seconds left on a blind step, with a ring that fills while samples are taken.
private struct CountdownBadge: View {
    let env: UIEnvironment

    var body: some View {
        let calibration = env.model.calibration
        let progress = calibration.dotIsSampling ? min(max(calibration.dotProgress, 0), 1) : 0
        let seconds = calibration.secondsLeft.map { max(0, Int($0.rounded(.up))) }
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.18), lineWidth: 4)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(Color.white.opacity(0.9), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if let seconds {
                Text("\(seconds)")
                    .font(.system(size: 26, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 72, height: 72)
        .animation(.linear(duration: 0.1), value: progress)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(seconds.map { "\($0) seconds left" } ?? "Hold your gaze there"))
    }
}

/// "Can't see you — face the camera", shown after the face has been missing for a moment, near where the user
/// should be looking (the dot, the instruction, or the middle of the main screen).
private struct FaceWarning: View {
    let env: UIEnvironment
    let screen: CalibrationScreenInfo
    let instructionHere: Bool
    @State private var isShown = false

    var body: some View {
        let calibration = env.model.calibration
        let faceVisible = calibration.faceVisible
        let dotPoint = calibration.dotPoint
        let dotHere = dotPoint.map { screen.desktopFrame.contains($0) } ?? false
        let nothingShown = dotPoint == nil && calibration.instruction == nil
        let showsHere = dotHere || instructionHere || (nothingShown && screen.isPrimary)
        GeometryReader { proxy in
            if isShown && showsHere {
                note
                    .position(position(in: proxy.size, dot: dotHere ? dotPoint : nil))
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isShown)
        .task(id: faceVisible) {
            if faceVisible {
                isShown = false
            } else {
                // Brief detection gaps (blinks, turning) are normal; only a lasting loss is worth a note.
                try? await Task.sleep(for: .milliseconds(700))
                if !Task.isCancelled {
                    isShown = true
                }
            }
        }
    }

    private var note: some View {
        Label("Can't see you — face the camera", systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.yellow)
            .fixedSize()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Capsule().fill(Color(white: 0.16)))
    }

    private func position(in size: CGSize, dot: CGPoint?) -> CGPoint {
        if let dot {
            let local = ScreenGeometry.swiftUIPoint(dot, inScreenWithDesktopFrame: screen.desktopFrame)
            let below = local.y + 64
            let y = below < size.height - 150 ? below : local.y - 64
            return CGPoint(x: min(max(local.x, 180), size.width - 180), y: y)
        }
        if instructionHere {
            return CGPoint(x: size.width / 2, y: size.height - 170)
        }
        return CGPoint(x: size.width / 2, y: size.height / 2)
    }
}

/// Overall progress and the way out.
private struct ProgressFooter: View {
    let env: UIEnvironment

    var body: some View {
        let progress = min(max(env.model.calibration.overallProgress, 0), 1)
        VStack(spacing: 8) {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .tint(.white.opacity(0.85))
                .frame(width: 240)
                .accessibilityLabel(Text("Calibration progress"))
            Text("Esc to stop")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.5))
        }
        .padding(.bottom, 40)
        .animation(.linear(duration: 0.15), value: progress)
    }
}

// MARK: - Cards

private struct IntroCard: View {
    let env: UIEnvironment

    var body: some View {
        let model = env.model
        OverlayCard {
            Image(systemName: "scope")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.white.opacity(0.9))
                .accessibilityHidden(true)
            Text("Calibration")
                .font(.system(size: 28, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Follow the dot with your eyes and head, the way you normally look at your screens.")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.85))
            Text("Some steps have no dot. They ask you to look somewhere else, like your keyboard. A soft tick means the next step is ready.")
                .foregroundStyle(.white.opacity(0.6))
            HStack(spacing: 12) {
                Button("Cancel") { model.actions.cancelCalibration() }
                    .keyboardShortcut(.cancelAction)
                Button("Start") { model.actions.beginCalibrationDots() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .padding(.top, 6)
            Text("Takes a minute or two. Press Esc to stop at any time.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.5))
        }
    }
}

private struct SummaryCard: View {
    let env: UIEnvironment
    let summary: CalibrationSummary

    var body: some View {
        let model = env.model
        OverlayCard {
            Image(systemName: summary.overall >= 60 ? "checkmark.circle" : "exclamationmark.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(ScoreBadge.color(for: summary.overall))
                .accessibilityHidden(true)
            Text("Calibration complete")
                .font(.system(size: 26, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 10) {
                Text("Overall")
                    .foregroundStyle(.white.opacity(0.7))
                ScoreBadge(score: summary.overall)
            }
            .font(.title3)

            VStack(alignment: .leading, spacing: 14) {
                if !summary.zones.isEmpty {
                    ResultGroup(title: "Telling screens apart") {
                        ForEach(summary.zones) { zone in
                            ResultRow(name: zone.name, detail: nil, score: zone.score)
                        }
                    }
                }
                if !summary.gaze.isEmpty {
                    ResultGroup(title: "Gaze within each screen") {
                        ForEach(summary.gaze) { gaze in
                            ResultRow(name: gaze.name,
                                      detail: "Panes wider than \(Int(gaze.reliablePaneWidth.rounded())) pt",
                                      score: gaze.score)
                        }
                    }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.05)))

            if summary.overall < 60 {
                Text("Calibrating again in even light, facing the camera, usually helps.")
                    .foregroundStyle(.white.opacity(0.7))
            }
            HStack(spacing: 12) {
                Button("Calibrate Again") { env.calibrateAgain() }
                Button("Done") { model.actions.finishCalibration() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            Text("Camera: \(summary.cameraName)")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.45))
        }
    }
}

private struct ResultGroup<Rows: View>: View {
    let title: String
    @ViewBuilder var rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.5))
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            rows
        }
    }
}

private struct ResultRow: View {
    let name: String
    let detail: String?
    let score: Double

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            Spacer(minLength: 16)
            ScoreBadge(score: score)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .combine)
    }
}

private struct FailedCard: View {
    let env: UIEnvironment
    let message: String

    var body: some View {
        let model = env.model
        OverlayCard {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
            Text("Calibration stopped")
                .font(.system(size: 26, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(.title3)
                .foregroundStyle(.white.opacity(0.8))
            HStack(spacing: 12) {
                Button("Close") { model.actions.cancelCalibration() }
                    .keyboardShortcut(.cancelAction)
                Button("Try Again") { env.calibrateAgain() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .padding(.top, 6)
        }
    }
}

private struct ScreenNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.title3)
            .foregroundStyle(.white.opacity(0.55))
            .multilineTextAlignment(.center)
            .padding(40)
    }
}

/// The dark rounded card the overlay's messages sit on.
private struct OverlayCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 16) {
            content
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(36)
        .frame(width: 520)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color(white: 0.12)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.45), radius: 30, y: 12)
    }
}
