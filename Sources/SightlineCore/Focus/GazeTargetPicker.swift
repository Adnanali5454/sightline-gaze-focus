import CoreGraphics
import Foundation

/// Decides which window or pane the gaze falls on, accounting for the gaze estimate's uncertainty and for
/// windows covering each other.
///
/// The gaze is modelled as an isotropic Gaussian N(point, sigma²) in desktop space. The Gaussian is sampled
/// on a grid over ±3σ; each sample is assigned to the frontmost window containing it, and the normalized
/// sample weights give the probability mass per window. A window (or pane) is a target only when that mass
/// exceeds the engine's threshold, so a large error or a small target yields no target at all.
public enum GazeTargetPicker {
    /// Grid resolution per axis (odd, so the centre is sampled exactly).
    public static let gridSize = 15
    /// Sigma is never taken below this many points (the estimate is never that precise).
    public static let minimumSigma: Double = 12

    public struct Mass: Sendable, Equatable {
        public var window: WindowRef
        public var mass: Double
    }

    /// Probability mass of the gaze distribution on each window's visible area. `windows` must be in
    /// front-to-back order (index 0 is frontmost). The remainder (1 − Σ mass) fell on no window.
    public static func windowMasses(point: CGPoint, sigma: Double, windows: [WindowRef]) -> [Mass] {
        var masses = [Double](repeating: 0, count: windows.count)
        forEachSample(point: point, sigma: sigma) { sample, weight in
            if let index = windows.firstIndex(where: { $0.frame.contains(sample) }) {
                masses[index] += weight
            }
        }
        return zip(windows, masses).filter { $0.1 > 0 }.map { Mass(window: $0.0, mass: $0.1) }.sorted { $0.mass > $1.mass }
    }

    /// The window holding the most gaze mass, if any.
    public static func bestWindow(point: CGPoint, sigma: Double, windows: [WindowRef]) -> Mass? {
        windowMasses(point: point, sigma: sigma, windows: windows).first
    }

    /// Probability mass on each pane of `window`, counting only samples where that window is frontmost.
    public static func paneMasses(point: CGPoint, sigma: Double, panes: [PaneRef], windows: [WindowRef]) -> [(pane: PaneRef, mass: Double)] {
        guard let owner = panes.first?.window else { return [] }
        var masses = [Double](repeating: 0, count: panes.count)
        forEachSample(point: point, sigma: sigma) { sample, weight in
            guard let top = windows.first(where: { $0.frame.contains(sample) }), top.isSameWindow(as: owner) else { return }
            if let index = panes.firstIndex(where: { $0.frame.contains(sample) }) {
                masses[index] += weight
            }
        }
        return zip(panes, masses).filter { $0.1 > 0 }.map { ($0.0, $0.1) }.sorted { $0.1 > $1.1 }
    }

    /// Calls `body` for each grid sample with its normalized weight (weights sum to 1).
    static func forEachSample(point: CGPoint, sigma rawSigma: Double, _ body: (CGPoint, Double) -> Void) {
        let sigma = max(rawSigma.isFinite ? rawSigma : minimumSigma, minimumSigma)
        let n = gridSize
        let step = 6 * sigma / Double(n - 1)
        var samples: [(CGPoint, Double)] = []
        samples.reserveCapacity(n * n)
        var total = 0.0
        for i in 0..<n {
            let dx = -3 * sigma + Double(i) * step
            for j in 0..<n {
                let dy = -3 * sigma + Double(j) * step
                let w = exp(-(dx * dx + dy * dy) / (2 * sigma * sigma))
                samples.append((CGPoint(x: Double(point.x) + dx, y: Double(point.y) + dy), w))
                total += w
            }
        }
        for (p, w) in samples { body(p, w / total) }
    }
}
