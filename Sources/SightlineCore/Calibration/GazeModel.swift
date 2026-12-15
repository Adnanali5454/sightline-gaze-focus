import CoreGraphics
import Foundation

/// One training row for a display's gaze model: robust (median) features at a target and where the target was.
public struct GazeRow: Codable, Sendable, Equatable {
    public var features: FaceFeatures
    /// Target in display-local unit coordinates (0…1, origin top-left).
    public var target: CGPoint
    public var weight: Double

    public init(features: FaceFeatures, target: CGPoint, weight: Double = 1) {
        self.features = features
        self.target = target
        self.weight = weight
    }
}

/// Predicted gaze point on a display with its expected error.
public struct GazePrediction: Sendable, Equatable {
    /// Display-local unit coordinates.
    public var unit: CGPoint
    /// Expected 1-sigma error per axis, in unit coordinates.
    public var sigmaU: Double
    public var sigmaV: Double
}

/// Per-display regression from face features to a point on the display (research methods-10).
///
/// Terms (all angle-like terms scaled by distance, Z/Z_cal = calibrated face width / face width):
///   M0 = [1, tan(yaw)', tan(pitch)', eyeH', eyeV', headX, headY]            (7)
///   M1 = M0 + [eyeH'², eyeV'², eyeH'·eyeV']                                 (10)
///   M2 = M1 + [eyeH'·tan(yaw)', eyeV'·tan(pitch)']                           (12)
/// Each axis (u, v) independently picks the term set and ridge λ (intercept unpenalized) by closed-form
/// leave-one-out error (r / (1 − H_ii), which equals leave-one-target-out with one row per target) using the
/// one-standard-error rule, preferring simpler models. Expected error is the robust spread of those
/// leave-one-out residuals, inflated by leverage for poses outside the calibrated range.
public struct GazeModelParams: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public struct Axis: Codable, Sendable, Equatable {
        public var termSet: Int
        public var lambda: Double
        /// Standardization of the non-intercept terms.
        public var termMean: [Double]
        public var termScale: [Double]
        public var coefficients: [Double]
        /// (XᵀWX + λD)⁻¹ in standardized units, row-major (for leverage).
        public var inverseNormal: [Double]
        /// Robust leave-one-out residual spread, unit coordinates.
        public var residualSigma: Double
    }

    public var version = GazeModelParams.currentVersion
    public var display: DisplayKey
    public var calibratedFaceWidth: Double
    public var targetCount: Int
    public var u: Axis
    public var v: Axis

    /// Error never reported below this (unit coordinates).
    public static let minimumSigma = 0.015

    public func predict(_ f: FaceFeatures) -> GazePrediction {
        let raw = GazeTerms.rawTerms(f, calibratedFaceWidth: calibratedFaceWidth)
        func axisPrediction(_ a: Axis) -> (Double, Double) {
            let x = GazeTerms.standardizedRow(raw, termSet: a.termSet, mean: a.termMean, scale: a.termScale)
            let value = Vector.dot(a.coefficients, x)
            let p = x.count
            let inv = Matrix(rows: p, cols: p, data: a.inverseNormal)
            let leverage = max(0, Vector.dot(x, inv * x))
            let sigma = max(a.residualSigma * (1 + leverage).squareRoot(), Self.minimumSigma)
            return (value, sigma)
        }
        let (u0, su) = axisPrediction(u)
        let (v0, sv) = axisPrediction(v)
        return GazePrediction(unit: CGPoint(x: u0.clamped(-0.5, 1.5), y: v0.clamped(-0.5, 1.5)), sigmaU: su, sigmaV: sv)
    }

    /// Fits a model for one display from per-target rows; nil with fewer than 5 rows.
    public static func fit(display: DisplayKey, rows: [GazeRow], calibratedFaceWidth: Double) -> GazeModelParams? {
        guard rows.count >= 5, calibratedFaceWidth > 0 else { return nil }
        let raws = rows.map { GazeTerms.rawTerms($0.features, calibratedFaceWidth: calibratedFaceWidth) }
        let weights = rows.map { max($0.weight, 1e-6) }
        guard let u = fitAxis(raws: raws, targets: rows.map { Double($0.target.x) }, weights: weights),
              let v = fitAxis(raws: raws, targets: rows.map { Double($0.target.y) }, weights: weights) else { return nil }
        return GazeModelParams(display: display, calibratedFaceWidth: calibratedFaceWidth, targetCount: rows.count, u: u, v: v)
    }

    static func fitAxis(raws: [[Double]], targets: [Double], weights: [Double]) -> Axis? {
        let n = raws.count
        struct Candidate { var axis: Axis; var rmse: Double; var se: Double }
        var candidates: [Candidate] = []
        for termSet in 0...2 {
            let p = GazeTerms.termCount(termSet)
            // Need a few more rows than terms for leave-one-out to mean anything.
            guard n >= p + 2 || termSet == 0 else { continue }
            let full = raws.map { GazeTerms.expand($0, termSet: termSet) }
            let cols = p - 1
            var mean = [Double](repeating: 0, count: cols), scale = [Double](repeating: 1, count: cols)
            for j in 0..<cols {
                let col = full.map { $0[j] }
                mean[j] = Stats.mean(col)
                let sd = Stats.standardDeviation(col)
                scale[j] = sd > 1e-9 ? sd : 1
            }
            let x = full.map { row in [1.0] + (0..<cols).map { (row[$0] - mean[$0]) / scale[$0] } }
            let wNorm = weights.map { $0 * Double(n) / weights.reduce(0, +) }
            for exponent in -4...2 {
                for mantissa in [1.0, 3.0] where !(exponent == 2 && mantissa == 3) {
                    let lambda = mantissa * pow(10, Double(exponent)) * Double(n)
                    var a = Matrix(rows: p, cols: p)
                    var b = [Double](repeating: 0, count: p)
                    for i in 0..<n {
                        for r in 0..<p {
                            b[r] += wNorm[i] * x[i][r] * targets[i]
                            for c in 0..<p { a[r, c] += wNorm[i] * x[i][r] * x[i][c] }
                        }
                    }
                    for j in 1..<p { a[j, j] += lambda }
                    guard let inv = LinearAlgebra.inverseSPD(a) else { continue }
                    let beta = inv * b
                    var loo = [Double](repeating: 0, count: n)
                    var valid = true
                    for i in 0..<n {
                        let h = wNorm[i] * Vector.dot(x[i], inv * x[i])
                        guard h < 0.999 else { valid = false; break }
                        loo[i] = (targets[i] - Vector.dot(beta, x[i])) / (1 - h)
                    }
                    guard valid else { continue }
                    let sq = loo.map { $0 * $0 }
                    let mse = Stats.mean(sq)
                    let rmse = mse.squareRoot()
                    let seMSE = Stats.standardDeviation(sq) / Double(n).squareRoot()
                    let seRMSE = rmse > 0 ? seMSE / (2 * rmse) : 0
                    let sigma = max(Stats.robustSigma(loo), rmse * 0.5)
                    candidates.append(Candidate(
                        axis: Axis(termSet: termSet, lambda: lambda, termMean: mean, termScale: scale, coefficients: beta,
                                   inverseNormal: inv.data, residualSigma: sigma),
                        rmse: rmse, se: seRMSE))
                }
            }
        }
        guard let best = candidates.min(by: { $0.rmse < $1.rmse }) else { return nil }
        // One-standard-error rule: the simplest term set, then the largest λ, within 1 SE of the best.
        let limit = best.rmse + best.se
        let acceptable = candidates.filter { $0.rmse <= limit }
        let chosen = acceptable.min {
            ($0.axis.termSet, -$0.axis.lambda) < ($1.axis.termSet, -$1.axis.lambda)
        } ?? best
        return chosen.axis
    }
}

/// Term construction for the gaze model.
public enum GazeTerms {
    /// [tan(yaw)', tan(pitch)', eyeH', eyeV', headX, headY]; primes are scaled by Z/Z_cal.
    public static func rawTerms(_ f: FaceFeatures, calibratedFaceWidth: Double) -> [Double] {
        let fw = max(f.faceWidth, 0.02)
        let distance = calibratedFaceWidth / fw  // Z / Z_cal
        let yaw = f.yaw.clamped(-1.4, 1.4), pitch = f.pitch.clamped(-1.4, 1.4)
        return [tan(yaw) * distance, tan(pitch) * distance, f.eyeH * distance, f.eyeV * distance,
                (f.faceX - 0.5) / fw, (f.faceY - 0.5) / fw]
    }

    public static func termCount(_ termSet: Int) -> Int { [7, 10, 12][termSet] }

    /// Non-intercept terms for a term set.
    public static func expand(_ r: [Double], termSet: Int) -> [Double] {
        var out = r  // hx, hy, eh, ev, px, py
        if termSet >= 1 { out += [r[2] * r[2], r[3] * r[3], r[2] * r[3]] }
        if termSet >= 2 { out += [r[2] * r[0], r[3] * r[1]] }
        return out
    }

    static func standardizedRow(_ raw: [Double], termSet: Int, mean: [Double], scale: [Double]) -> [Double] {
        let e = expand(raw, termSet: termSet)
        return [1.0] + (0..<e.count).map { (e[$0] - mean[$0]) / scale[$0] }
    }
}
