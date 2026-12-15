import CoreGraphics
import Foundation
import SightlineCore

/// Number formats used across the UI. Diagnostics use fixed, locale-independent formats so columns line up.
enum Fmt {
    static func milliseconds(_ seconds: Double) -> String {
        "\(Int((seconds * 1000).rounded())) ms"
    }

    static func seconds(_ value: Double) -> String {
        String(format: "%.1f s", value)
    }

    static func percent(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    static func degrees(_ value: Double) -> String {
        String(format: "%+.1f°", value)
    }

    static func number(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }

    /// Picks a sensible precision for values of unknown scale (normalized ratios or pixels).
    static func measure(_ value: Double) -> String {
        abs(value) < 10 ? number(value, digits: 3) : number(value, digits: 1)
    }

    static func yesNo(_ value: Bool) -> String {
        value ? "Yes" : "No"
    }

    static func point(_ point: CGPoint?) -> String {
        guard let point else { return "—" }
        return String(format: "(%.0f, %.0f)", point.x, point.y)
    }

    static func score(_ score: Double) -> String {
        "\(Int(score.rounded()))"
    }

    /// "Good · 82".
    static func scoreWithLabel(_ score: Double) -> String {
        "\(CalibrationQuality.label(for: score)) · \(Fmt.score(score))"
    }

    /// "above", "left of" …, for sentences like "other Mac's screen, above Built-in Retina Display".
    static func relation(_ direction: ForeignZoneSpec.Direction) -> String {
        switch direction {
        case .above: return "above"
        case .below: return "below"
        case .left: return "left of"
        case .right: return "right of"
        }
    }
}
