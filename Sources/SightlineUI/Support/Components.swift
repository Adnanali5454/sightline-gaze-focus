import SightlineCore
import SwiftUI

/// Title block at the top of a Settings pane (used as the first section's header).
struct PaneHeader: View {
    let title: String
    let subtitle: String?

    init(_ title: String, _ subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.primary)
            if let subtitle {
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .textCase(nil)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// How a slider row shows its value.
enum SliderFormat {
    case milliseconds
    case percent
    case seconds

    func string(_ value: Double) -> String {
        switch self {
        case .milliseconds: return Fmt.milliseconds(value)
        case .percent: return Fmt.percent(value)
        case .seconds: return Fmt.seconds(value)
        }
    }
}

/// A slider row: title and current value on the first line, a one-line explanation, then a full-width slider
/// that snaps to `step` without drawing tick marks.
struct SliderRow: View {
    let title: String
    let detail: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: SliderFormat
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let binding = $value
        let range = self.range
        let step = self.step
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .foregroundStyle(isEnabled ? .primary : .tertiary)
                Spacer(minLength: 12)
                Text(format.string(value))
                    .monospacedDigit()
                    .foregroundStyle(isEnabled ? .secondary : .tertiary)
            }
            if let detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(isEnabled ? .secondary : .tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Label hidden so the grouped Form gives the slider the full row instead of a label column.
            Slider(value: Binding(get: { binding.wrappedValue },
                                  set: { binding.wrappedValue = Self.snap($0, in: range, step: step) }),
                   in: range) {
                Text(title)
            }
            .labelsHidden()
            .padding(.top, 5)
            .accessibilityValue(Text(format.string(value)))
        }
        .padding(.vertical, 2)
    }

    static func snap(_ raw: Double, in range: ClosedRange<Double>, step: Double) -> Double {
        let snapped = range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step
        return min(max(snapped, range.lowerBound), range.upperBound)
    }
}

/// "● Good · 82" for a calibration score.
struct ScoreBadge: View {
    let score: Double

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(Self.color(for: score))
                .frame(width: 8, height: 8)
            Text(Fmt.scoreWithLabel(score))
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    static func color(for score: Double) -> Color {
        if score >= 75 { return .green }
        if score >= 60 { return .yellow }
        return .red
    }
}

/// A line of explanation with a leading symbol.
struct InfoRow: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "✓ Camera access is on" / "Waiting…" for a permission.
struct GrantStatus: View {
    let granted: Bool
    let grantedText: String
    let waitingText: String
    var showsProgress = false

    var body: some View {
        HStack(spacing: 8) {
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if showsProgress {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "circle.dashed")
                    .foregroundStyle(.secondary)
            }
            Text(granted ? grantedText : waitingText)
                .foregroundStyle(granted ? .primary : .secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
