import AppKit
import QuartzCore
import SightlineCore

/// What a calibration panel needs to know about its screen.
struct CalibrationScreenInfo: Equatable {
    /// The screen's frame in desktop space.
    var desktopFrame: CGRect
    /// The layout's key for this screen, when the runtime's layout knows it.
    var displayKey: DisplayKey?
    var name: String
    /// The screen that shows the intro, summary and failure cards (the main display).
    var isPrimary: Bool
    var primaryName: String
    /// Keys of all screens that have a panel (an instruction for any other key goes to the primary screen).
    var panelDisplayKeys: Set<DisplayKey>
    /// Height hidden by the camera housing at the top (the notch), in points.
    var safeAreaTop: CGFloat
}

/// A full-screen calibration panel. Only the primary panel can become key, so Esc and Return reach it while the
/// other screens simply swallow clicks.
final class CalibrationPanel: NSPanel {
    var acceptsKey = false
    var info: CalibrationScreenInfo?
    var dotView: CalibrationDotView?

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }

    /// Esc that reaches the window (the root view normally handles it first).
    override func cancelOperation(_ sender: Any?) {
        (contentView as? CalibrationRootView)?.onCancel?()
    }
}

/// The panel's content view: the dark translucent backdrop, and the first responder that turns Esc into a cancel.
/// Esc arrives as `cancelOperation(_:)` through the standard key bindings, so no key codes are read here.
final class CalibrationRootView: NSView {
    var onCancel: (@MainActor () -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.02, alpha: 0.8).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CalibrationRootView is created in code")
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(cancelOperation(_:)) {
            cancelOperation(nil)
        }
        // Every other key command is ignored, without a beep.
    }

    override func insertText(_ insertString: Any) {}

    override func mouseDown(with event: NSEvent) {}
}

/// One frame of the calibration dot, in the dot view's coordinates.
struct CalibrationDotFrame {
    var center: CGPoint
    var ringRadius: CGFloat
    var ringOpacity: CGFloat
    var scale: CGFloat
    var opacity: CGFloat
}

/// Draws the calibration dot and its sampling ring with Core Animation layers, updated at display rate by the
/// overlay controller. Mouse events pass through to the SwiftUI cards underneath.
final class CalibrationDotView: NSView {
    nonisolated static let dotRadius: CGFloat = 9
    nonisolated static let pupilRadius: CGFloat = 2.5

    private let ring = CAShapeLayer()
    private let dot = CAShapeLayer()
    private let pupil = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        ring.fillColor = nil
        ring.strokeColor = NSColor.white.cgColor
        ring.lineWidth = 2.5
        dot.fillColor = NSColor.white.cgColor
        dot.path = CGPath(ellipseIn: CGRect(x: -Self.dotRadius, y: -Self.dotRadius,
                                            width: Self.dotRadius * 2, height: Self.dotRadius * 2), transform: nil)
        pupil.fillColor = NSColor(white: 0.05, alpha: 1).cgColor
        pupil.path = CGPath(ellipseIn: CGRect(x: -Self.pupilRadius, y: -Self.pupilRadius,
                                              width: Self.pupilRadius * 2, height: Self.pupilRadius * 2), transform: nil)
        for shape in [ring, dot, pupil] {
            shape.isHidden = true
            layer?.addSublayer(shape)
        }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CalibrationDotView is created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    private func updateContentsScale() {
        let scale = window?.backingScaleFactor ?? 2
        for shape in [ring, dot, pupil] {
            shape.contentsScale = scale
        }
    }

    func render(_ frame: CalibrationDotFrame?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let frame else {
            for shape in [ring, dot, pupil] {
                shape.isHidden = true
            }
            return
        }
        let r = frame.ringRadius
        ring.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2), transform: nil)
        ring.opacity = Float(frame.ringOpacity)
        for shape in [ring, dot, pupil] {
            shape.position = frame.center
            shape.isHidden = false
        }
        let scale = CATransform3DMakeScale(frame.scale, frame.scale, 1)
        dot.transform = scale
        pupil.transform = scale
        dot.opacity = Float(frame.opacity)
        pupil.opacity = Float(frame.opacity)
    }
}
