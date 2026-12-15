import CoreGraphics
import Foundation

/// A user mouse-button press (never a Sightline-generated one), for click learning and drift detection.
public struct ClickEvent: Sendable, Equatable, Codable {
    public var t: Timestamp
    /// Desktop-space location of the click.
    public var location: CGPoint
    /// 0 = left, 1 = right, 2+ = other buttons.
    public var button: Int

    public init(t: Timestamp, location: CGPoint, button: Int = 0) {
        self.t = t
        self.location = location
        self.button = button
    }
}

/// Outcome of executing a `FocusCommand` on the platform.
public struct ExecutionResult: Sendable, Equatable {
    public enum Backend: String, Sendable, Codable {
        case publicAX
        case privateSkyLight
        case clickFallback
        case adapter
        case pointerOnly
        case none
    }

    public var command: FocusCommand
    public var succeeded: Bool
    public var backend: Backend
    public var attempts: Int
    /// Wall time spent executing, seconds.
    public var latency: Double
    /// Machine-readable failure class when not succeeded (e.g. "notFrontmost", "wrongWindow", "gatedRemoteInput").
    public var failureReason: String?
    public var finishedAt: Timestamp

    public init(command: FocusCommand, succeeded: Bool, backend: Backend, attempts: Int, latency: Double,
                failureReason: String? = nil, finishedAt: Timestamp) {
        self.command = command
        self.succeeded = succeeded
        self.backend = backend
        self.attempts = attempts
        self.latency = latency
        self.failureReason = failureReason
        self.finishedAt = finishedAt
    }

    public var feedback: ExecutionFeedback {
        ExecutionFeedback(command: command, succeeded: succeeded, finishedAt: finishedAt)
    }
}

/// Split panes of one window as resolved by the pane layer (generic Accessibility or an app adapter).
public struct PaneLayout: Sendable, Equatable {
    public var window: WindowRef
    public var panes: [PaneRef]
    /// Pane that currently has keyboard focus, when the app reports it.
    public var focusedPaneID: String?
    public var resolvedAt: Timestamp
    /// How the panes were found, e.g. "ax", "electron-ax", "wezterm-cli".
    public var method: String

    public init(window: WindowRef, panes: [PaneRef], focusedPaneID: String?, resolvedAt: Timestamp, method: String) {
        self.window = window
        self.panes = panes
        self.focusedPaneID = focusedPaneID
        self.resolvedAt = resolvedAt
        self.method = method
    }
}

/// Marker stored in `CGEventField.eventSourceUserData` of every event Sightline posts (click fallback), so
/// Sightline's own activity monitor never mistakes them for the user's mouse activity or clicks.
public enum SyntheticEventTag {
    /// "SGHTLN" in ASCII.
    public static let value: Int64 = 0x5347_4854_4C4E
}
