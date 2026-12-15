import AppKit
import QuartzCore
import SightlineCore
import SightlineRuntime

/// The gaze dot debug overlay (spec §3.9), driven by `model.gazeDot` and `model.settings.showGazeDot`: a
/// translucent dot where Sightline thinks the user is looking, with a faint circle of radius sigma.
///
/// Panels exist only while the setting is on (and no calibration is running), one click-through panel per screen;
/// only the panel of the screen that holds the dot is ordered in.
@MainActor
final class GazeDotOverlayController {
    private let env: UIEnvironment
    private var panels: [GazeDotPanel] = []
    private var loop: ObservationLoop<DotState>?
    private var screenObserver: (any NSObjectProtocol)?
    private var lastState: DotState?

    /// Everything the overlay shows, read from the model in one place.
    private struct DotState {
        /// The setting is on and no calibration is running.
        var enabled: Bool
        /// Desktop-space point to draw, or nil to hide the dot.
        var point: CGPoint?
        var sigma: Double?
        var label: String?

        @MainActor
        init(_ model: AppModel) {
            enabled = model.settings.showGazeDot && model.calibration.stage == .idle
            let status = model.status
            let tracking = status != .paused && status != .systemInactive && status != .calibrating
            let dot = model.gazeDot
            point = dot.visible && tracking ? dot.point : nil
            sigma = dot.sigma
            label = dot.facingName
        }
    }

    init(env: UIEnvironment) {
        self.env = env
    }

    func start() {
        let model = env.model
        loop = ObservationLoop(read: {
            DotState(model)
        }, apply: { [weak self] state in
            self?.sync(state)
        })
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.panels.isEmpty, let state = self.lastState else { return }
                self.removePanels()
                self.sync(state)
            }
        }
    }

    private func sync(_ state: DotState) {
        lastState = state
        guard state.enabled else {
            removePanels()
            return
        }
        if panels.isEmpty {
            buildPanels()
        }
        for panel in panels {
            panel.show(point: state.point, sigma: state.sigma, label: state.label)
        }
    }

    private func buildPanels() {
        for screen in NSScreen.screens {
            let panel = GazeDotPanel(contentRect: OverlayPanelStyle.contentRect(for: screen),
                                     styleMask: OverlayPanelStyle.styleMask, backing: .buffered, defer: false)
            OverlayPanelStyle.configure(panel, covering: screen, ignoresMouse: true)
            panel.title = "Sightline Gaze Dot"
            panel.desktopFrame = ScreenGeometry.desktopFrame(of: screen)
            let view = GazeDotView(frame: NSRect(origin: .zero, size: screen.frame.size))
            panel.contentView = view
            panel.dotView = view
            panels.append(panel)
        }
    }

    private func removePanels() {
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
    }
}

/// A click-through panel covering one screen.
final class GazeDotPanel: NSPanel {
    var desktopFrame = CGRect.zero
    var dotView: GazeDotView?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Shows the dot if `point` (desktop space) is on this screen; otherwise takes the panel off screen.
    func show(point: CGPoint?, sigma: Double?, label: String?) {
        guard let point, desktopFrame.contains(point) else {
            if isVisible {
                orderOut(nil)
            }
            return
        }
        let wasVisible = isVisible
        let local = ScreenGeometry.viewPoint(point, inScreenWithDesktopFrame: desktopFrame)
        dotView?.update(center: local, sigma: sigma, label: label, animated: wasVisible)
        if !wasVisible {
            orderFrontRegardless()
        }
    }
}

/// Draws the dot, the sigma circle and the facing label with Core Animation layers. Moves are animated over
/// about one camera frame so the dot glides instead of jumping.
final class GazeDotView: NSView {
    private let spread = CAShapeLayer()
    private let dot = CAShapeLayer()
    private let label = CATextLayer()
    private static let dotRadius: CGFloat = 8

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let accent = NSColor.controlAccentColor
        spread.fillColor = accent.withAlphaComponent(0.08).cgColor
        spread.strokeColor = accent.withAlphaComponent(0.35).cgColor
        spread.lineWidth = 1
        dot.fillColor = accent.withAlphaComponent(0.6).cgColor
        dot.strokeColor = NSColor.white.withAlphaComponent(0.85).cgColor
        dot.lineWidth = 1.5
        dot.path = CGPath(ellipseIn: CGRect(x: -Self.dotRadius, y: -Self.dotRadius,
                                            width: Self.dotRadius * 2, height: Self.dotRadius * 2), transform: nil)
        label.fontSize = 11
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.foregroundColor = NSColor.white.cgColor
        label.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        label.cornerRadius = 4
        label.alignmentMode = .center
        for layer in [spread, dot, label] as [CALayer] {
            self.layer?.addSublayer(layer)
        }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("GazeDotView is created in code")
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
        for layer in [spread, dot, label] as [CALayer] {
            layer.contentsScale = scale
        }
    }

    func update(center: CGPoint, sigma: Double?, label text: String?, animated: Bool) {
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.08)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        } else {
            CATransaction.setDisableActions(true)
        }
        defer { CATransaction.commit() }

        let radius = CGFloat(min(max(sigma ?? 0, 0), 800))
        spread.isHidden = radius < Self.dotRadius
        spread.path = CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2),
                             transform: nil)
        spread.position = center
        dot.position = center

        if let text, !text.isEmpty {
            let font = NSFont.systemFont(ofSize: 11, weight: .medium)
            let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 12
            label.string = text
            label.bounds = CGRect(x: 0, y: 0, width: width, height: 17)
            label.position = CGPoint(x: center.x, y: center.y - Self.dotRadius - 16)
            label.isHidden = false
        } else {
            label.isHidden = true
        }
    }
}
