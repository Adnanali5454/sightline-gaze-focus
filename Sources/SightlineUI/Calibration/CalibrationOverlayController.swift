import AppKit
import QuartzCore
import SightlineCore
import SightlineRuntime
import SwiftUI

/// The calibration overlay (spec §1.2 D), driven by `model.calibration` and `model.layout`.
///
/// While the stage is not idle there is one full-screen panel per screen (recipe displays-17). The dot and its
/// sampling ring are Core Animation layers refreshed at display rate by a `CADisplayLink` (the runtime updates the
/// model about 30 times a second; the dot glides between targets and the ring shrinks smoothly in between). Cards
/// and instructions are SwiftUI views that observe the model directly. All panels are torn down when the stage
/// returns to idle.
@MainActor
final class CalibrationOverlayController {
    /// Called once the overlay has closed, so our windows can take focus back.
    var onDismiss: (() -> Void)?

    private let env: UIEnvironment
    private var model: AppModel { env.model }
    private var panels: [CalibrationPanel] = []
    private var builtLayout: DisplayLayout?
    private var shownStage: StageKind = .idle
    private var stageLoop: ObservationLoop<(CalibrationPresentation.Stage, DisplayLayout)>?
    private var cueLoop: ObservationLoop<(String?, StageKind)>?
    private var screenObserver: (any NSObjectProtocol)?
    private let linkTarget = DisplayLinkTarget()
    private var displayLink: CADisplayLink?
    private var dot = DotAnimator()
    private var lastInstruction: String?

    private enum StageKind: Equatable {
        case idle, intro, running, finished, failed

        init(_ stage: CalibrationPresentation.Stage) {
            switch stage {
            case .idle: self = .idle
            case .intro: self = .intro
            case .running: self = .running
            case .finished: self = .finished
            case .failed: self = .failed
            }
        }
    }

    init(env: UIEnvironment) {
        self.env = env
        linkTarget.onTick = { [weak self] in
            self?.tick()
        }
    }

    func start() {
        let model = self.model
        stageLoop = ObservationLoop(read: {
            (model.calibration.stage, model.layout)
        }, apply: { [weak self] stage, layout in
            self?.syncStage(stage, layout: layout)
        })
        cueLoop = ObservationLoop(read: {
            (model.calibration.instruction, StageKind(model.calibration.stage))
        }, apply: { [weak self] instruction, kind in
            self?.syncInstructionCue(instruction: instruction, kind: kind)
        })
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.screensChanged()
            }
        }
    }

    // MARK: Stage

    private func syncStage(_ stage: CalibrationPresentation.Stage, layout: DisplayLayout) {
        let kind = StageKind(stage)
        guard kind != .idle else {
            if shownStage != .idle || !panels.isEmpty {
                close()
            }
            return
        }
        let rebuilt = panels.isEmpty || layout != builtLayout
        if rebuilt {
            buildPanels(layout: layout)
        }
        if kind != shownStage {
            enter(kind)
        } else if rebuilt {
            resumeAfterRebuild()
        }
    }

    private func enter(_ kind: StageKind) {
        shownStage = kind
        switch kind {
        case .running:
            dot.reset()
            startDisplayLink()
            NSCursor.setHiddenUntilMouseMoves(true)
        case .intro, .finished, .failed, .idle:
            stopDisplayLink()
            renderDots(nil)
        }
        makePrimaryKey()
    }

    private func screensChanged() {
        guard shownStage != .idle else { return }
        buildPanels(layout: model.layout)
        resumeAfterRebuild()
    }

    /// New panels replaced the old ones mid-stage (a display was added, removed or rearranged).
    private func resumeAfterRebuild() {
        if shownStage == .running {
            dot.reset()
            startDisplayLink()
        }
        makePrimaryKey()
    }

    // MARK: Panels

    private func buildPanels(layout: DisplayLayout) {
        removePanels()
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let descriptors = screens.map { ScreenGeometry.descriptor(for: $0, in: layout) }
        let panelKeys = Set(descriptors.compactMap { $0?.key })
        // Exactly one primary panel: the layout's main display, else the menu-bar screen.
        let mainKey = layout.mainDisplay?.key
        let primaryIndex = descriptors.firstIndex { mainKey != nil && $0?.key == mainKey } ?? 0
        let primaryName = descriptors[primaryIndex]?.name ?? screens[primaryIndex].localizedName

        for (index, screen) in screens.enumerated() {
            let descriptor = descriptors[index]
            let info = CalibrationScreenInfo(
                desktopFrame: ScreenGeometry.desktopFrame(of: screen),
                displayKey: descriptor?.key,
                name: descriptor?.name ?? screen.localizedName,
                isPrimary: index == primaryIndex,
                primaryName: primaryName,
                panelDisplayKeys: panelKeys,
                safeAreaTop: screen.safeAreaInsets.top)
            panels.append(makePanel(for: screen, info: info))
        }
        builtLayout = layout

        for panel in panels {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            for panel in panels {
                panel.animator().alphaValue = 1
            }
        }
    }

    private func makePanel(for screen: NSScreen, info: CalibrationScreenInfo) -> CalibrationPanel {
        let panel = CalibrationPanel(contentRect: OverlayPanelStyle.contentRect(for: screen),
                                     styleMask: OverlayPanelStyle.styleMask, backing: .buffered, defer: false)
        OverlayPanelStyle.configure(panel, covering: screen, ignoresMouse: false)
        panel.acceptsKey = info.isPrimary
        panel.info = info
        panel.title = "Sightline Calibration"

        let bounds = NSRect(origin: .zero, size: screen.frame.size)
        let root = CalibrationRootView(frame: bounds)
        root.onCancel = { [weak self] in
            self?.handleEscape()
        }
        let cards = NSHostingView(rootView: CalibrationPanelContent(env: env, screen: info))
        cards.sizingOptions = []
        cards.frame = bounds
        cards.autoresizingMask = [.width, .height]
        root.addSubview(cards)
        let dotView = CalibrationDotView(frame: bounds)
        dotView.autoresizingMask = [.width, .height]
        root.addSubview(dotView)

        panel.contentView = root
        panel.initialFirstResponder = root
        panel.dotView = dotView
        return panel
    }

    /// Gives the primary panel key status so Esc and Return reach it.
    private func makePrimaryKey() {
        guard let primary = panels.first(where: { $0.acceptsKey }) else { return }
        primary.makeKeyAndOrderFront(nil)
        if let root = primary.contentView {
            primary.makeFirstResponder(root)
        }
        Task { @MainActor [weak self, weak primary] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, let primary, self.panels.contains(primary), !primary.isKeyWindow else { return }
            // VERIFY: a non-activating panel normally becomes key without activating Sightline. If it did not,
            // activate Sightline so Esc and Return still reach the overlay (focus is handed back afterwards).
            WindowPresenter.rememberFrontmostApp()
            NSApp.activate()
            primary.makeKeyAndOrderFront(nil)
            if let root = primary.contentView {
                primary.makeFirstResponder(root)
            }
        }
    }

    private func handleEscape() {
        switch model.calibration.stage {
        case .idle:
            break
        case .finished:
            // Esc after the summary keeps the result, like Done.
            model.actions.finishCalibration()
        case .intro, .running, .failed:
            model.actions.cancelCalibration()
        }
    }

    private func removePanels() {
        stopDisplayLink()
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
    }

    /// Fades the panels out, then reports the dismissal.
    private func close() {
        shownStage = .idle
        stopDisplayLink()
        builtLayout = nil
        dot.reset()
        let closing = panels
        panels.removeAll()
        guard !closing.isEmpty else {
            onDismiss?()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            for panel in closing {
                panel.animator().alphaValue = 0
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            for panel in closing {
                panel.orderOut(nil)
                panel.close()
            }
            guard let self, self.shownStage == .idle else { return }
            self.onDismiss?()
        }
    }

    // MARK: Dot (display rate)

    private func startDisplayLink() {
        stopDisplayLink()
        guard let view = panels.first(where: { $0.acceptsKey })?.dotView ?? panels.first?.dotView else { return }
        let link = view.displayLink(target: linkTarget, selector: #selector(DisplayLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func tick() {
        let calibration = model.calibration
        guard case .running = calibration.stage else {
            renderDots(nil)
            return
        }
        let screens = panels.map { $0.info?.desktopFrame ?? .zero }
        let output = dot.advance(target: calibration.dotPoint, sampling: calibration.dotIsSampling,
                                 progress: calibration.dotProgress, screens: screens, now: CACurrentMediaTime())
        renderDots(output)
    }

    private func renderDots(_ output: DotAnimator.Output?) {
        for (index, panel) in panels.enumerated() {
            guard let output, output.screenIndex == index, let info = panel.info else {
                panel.dotView?.render(nil)
                continue
            }
            let center = ScreenGeometry.viewPoint(output.center, inScreenWithDesktopFrame: info.desktopFrame)
            panel.dotView?.render(CalibrationDotFrame(center: center, ringRadius: output.ringRadius,
                                                      ringOpacity: output.ringOpacity, scale: output.scale,
                                                      opacity: output.opacity))
        }
    }

    // MARK: Cue for steps without a dot

    /// Blind steps ask the user to look away (at the other Mac, or the keyboard), so a soft tick tells them when
    /// the next step, or the summary, is ready.
    private func syncInstructionCue(instruction: String?, kind: StageKind) {
        if let previous = lastInstruction, previous != instruction || kind != .running,
           kind == .running || kind == .finished {
            InstructionCue.play()
        }
        lastInstruction = kind == .running ? instruction : nil
    }
}

/// A quiet system sound for "look back at the screen".
@MainActor
private enum InstructionCue {
    private static let sound: NSSound? = {
        let sound = NSSound(named: NSSound.Name("Tink"))?.copy() as? NSSound
        sound?.volume = 0.5
        return sound
    }()

    static func play() {
        guard let sound else { return }
        sound.stop()
        sound.play()
    }
}

/// Moves the dot smoothly between targets and eases the sampling ring, from the model's ~30 Hz updates.
struct DotAnimator {
    struct Output {
        var screenIndex: Int
        /// Desktop-space center.
        var center: CGPoint
        var ringRadius: CGFloat
        var ringOpacity: CGFloat
        var scale: CGFloat
        var opacity: CGFloat
    }

    /// Short enough that the dot has arrived before sampling starts after the settle delay.
    static let moveDuration = 0.28
    static let appearDuration = 0.25
    static let ringMaxRadius: CGFloat = 30
    static let ringMinRadius: CGFloat = CalibrationDotView.dotRadius + 3.5

    private var target: CGPoint?
    private var targetScreen: Int?
    private var from = CGPoint.zero
    private var current = CGPoint.zero
    private var moveStart: CFTimeInterval = 0
    private var appearStart: CFTimeInterval = 0
    private var shownProgress = 0.0
    private var shownRingOpacity = 0.35
    private var lastTime: CFTimeInterval = 0

    mutating func reset() {
        self = DotAnimator()
    }

    mutating func advance(target rawTarget: CGPoint?, sampling: Bool, progress: Double, screens: [CGRect],
                          now: CFTimeInterval) -> Output? {
        let dt = lastTime == 0 ? 1.0 / 60 : min(max(now - lastTime, 0), 0.1)
        lastTime = now
        guard let rawTarget, let screen = Self.screenIndex(for: rawTarget, in: screens) else {
            target = nil
            targetScreen = nil
            return nil
        }
        let newTarget = screens[screen].clamping(rawTarget)
        if newTarget != target {
            if target != nil, targetScreen == screen {
                // Glide from where the dot is now.
                from = current
                moveStart = now
            } else {
                // First dot, or a dot on another screen: appear in place.
                from = newTarget
                current = newTarget
                moveStart = now - Self.moveDuration
                appearStart = now
            }
            target = newTarget
            targetScreen = screen
            shownProgress = 0
        }

        let t = min(max((now - moveStart) / Self.moveDuration, 0), 1)
        let eased = t * t * (3 - 2 * t)
        current = CGPoint(x: from.x + (newTarget.x - from.x) * eased, y: from.y + (newTarget.y - from.y) * eased)

        let goal = sampling ? min(max(progress, 0), 1) : 0
        if goal < shownProgress - 0.25 {
            shownProgress = goal
        } else {
            shownProgress += (goal - shownProgress) * (1 - exp(-dt / 0.06))
        }
        let opacityGoal = sampling ? 0.9 : 0.35
        shownRingOpacity += (opacityGoal - shownRingOpacity) * (1 - exp(-dt / 0.12))

        let a = min(max((now - appearStart) / Self.appearDuration, 0), 1)
        let appear = 1 - pow(1 - a, 3)
        let radius = Self.ringMaxRadius - (Self.ringMaxRadius - Self.ringMinRadius) * CGFloat(shownProgress)
        return Output(screenIndex: screen, center: current, ringRadius: radius,
                      ringOpacity: CGFloat(shownRingOpacity * appear), scale: CGFloat(0.4 + 0.6 * appear),
                      opacity: CGFloat(appear))
    }

    /// The screen containing the point, else the nearest one (a point a hair outside every screen).
    static func screenIndex(for point: CGPoint, in screens: [CGRect]) -> Int? {
        if let index = screens.firstIndex(where: { $0.contains(point) }) {
            return index
        }
        func distance(_ rect: CGRect) -> CGFloat {
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            return dx * dx + dy * dy
        }
        return screens.indices.min { distance(screens[$0]) < distance(screens[$1]) }
    }
}
