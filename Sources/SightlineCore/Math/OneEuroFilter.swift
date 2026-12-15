import Foundation

/// The 1€ filter (Casiez, Roussel & Vogel, CHI 2012): a first-order low-pass filter whose cutoff rises
/// with the signal's speed, so it is steady when the head is still and responsive when it turns.
///
///   cutoff = minCutoff + beta × |dx̂/dt|
///
/// `minCutoff` (Hz) sets jitter at rest; `beta` sets how quickly lag drops with speed; `derivativeCutoff`
/// (Hz) smooths the speed estimate. Handles variable frame intervals from the real timestamps.
public struct OneEuroFilter: Sendable, Equatable, Codable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double

    private var lastValue: Double?
    private var lastDerivative: Double = 0
    private var lastTime: Timestamp?

    public init(minCutoff: Double = 1.0, beta: Double = 0.0, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    public var value: Double? { lastValue }

    public mutating func reset() {
        lastValue = nil
        lastDerivative = 0
        lastTime = nil
    }

    /// Filters sample `x` taken at time `t` (seconds). Non-increasing timestamps reuse a nominal 1/30 s step.
    public mutating func filter(_ x: Double, at t: Timestamp) -> Double {
        guard x.isFinite else { return lastValue ?? x }
        guard let previous = lastValue, let previousTime = lastTime else {
            lastValue = x
            lastTime = t
            lastDerivative = 0
            return x
        }
        var dt = t - previousTime
        if !(dt > 0) { dt = 1.0 / 30.0 }
        let rawDerivative = (x - previous) / dt
        let aD = Self.alpha(cutoff: derivativeCutoff, dt: dt)
        let derivative = aD * rawDerivative + (1 - aD) * lastDerivative
        let cutoff = minCutoff + beta * abs(derivative)
        let a = Self.alpha(cutoff: cutoff, dt: dt)
        let filtered = a * x + (1 - a) * previous
        lastValue = filtered
        lastDerivative = derivative
        lastTime = t
        return filtered
    }

    /// Smoothing factor of an exponential filter with the given cutoff frequency: 1 / (1 + τ/dt), τ = 1/(2πf).
    public static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2 * Double.pi * max(cutoff, 1e-6))
        return 1.0 / (1.0 + tau / dt)
    }
}
