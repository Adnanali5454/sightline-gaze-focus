import Foundation

/// Descriptive and robust statistics used by calibration, filtering and learning.
public enum Stats {
    public static func mean(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return .nan }
        return xs.reduce(0, +) / Double(xs.count)
    }

    public static func weightedMean(_ xs: [Double], weights: [Double]) -> Double {
        precondition(xs.count == weights.count)
        let w = weights.reduce(0, +)
        guard w > 0 else { return .nan }
        return zip(xs, weights).reduce(0) { $0 + $1.0 * $1.1 } / w
    }

    /// Sample variance (n - 1 denominator); 0 for fewer than two values.
    public static func variance(_ xs: [Double]) -> Double {
        guard xs.count > 1 else { return 0 }
        let m = mean(xs)
        return xs.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(xs.count - 1)
    }

    public static func standardDeviation(_ xs: [Double]) -> Double { variance(xs).squareRoot() }

    /// Linear-interpolated percentile, p in [0, 100].
    public static func percentile(_ xs: [Double], _ p: Double) -> Double {
        guard !xs.isEmpty else { return .nan }
        let s = xs.sorted()
        if s.count == 1 { return s[0] }
        let rank = min(max(p, 0), 100) / 100 * Double(s.count - 1)
        let lo = Int(rank.rounded(.down))
        let hi = min(lo + 1, s.count - 1)
        let f = rank - Double(lo)
        return s[lo] + (s[hi] - s[lo]) * f
    }

    public static func median(_ xs: [Double]) -> Double { percentile(xs, 50) }

    /// Median absolute deviation (unscaled).
    public static func mad(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return .nan }
        let m = median(xs)
        return median(xs.map { abs($0 - m) })
    }

    /// Robust standard deviation estimate: 1.4826 × MAD (consistent for Gaussian data).
    public static func robustSigma(_ xs: [Double]) -> Double { 1.4826 * mad(xs) }

    /// Indices of values within `k` robust sigmas of the median. When more than half the values are
    /// identical (MAD = 0) the mean absolute deviation is used instead; if every value is identical,
    /// all indices are inliers.
    public static func inlierIndices(_ xs: [Double], k: Double) -> [Int] {
        guard xs.count > 2 else { return Array(xs.indices) }
        let m = median(xs)
        var s = robustSigma(xs)
        if !(s > 0) {
            s = 1.2533 * mean(xs.map { abs($0 - m) })  // mean absolute deviation → sigma for Gaussian data
        }
        guard s > 0 else { return Array(xs.indices) }
        return xs.indices.filter { abs(xs[$0] - m) <= k * s }
    }

    /// Weighted mean vector of d-dimensional samples.
    public static func meanVector(_ samples: [[Double]], weights: [Double]? = nil) -> [Double] {
        guard let d = samples.first?.count else { return [] }
        let w = weights ?? Array(repeating: 1, count: samples.count)
        precondition(w.count == samples.count)
        let total = w.reduce(0, +)
        var m = [Double](repeating: 0, count: d)
        guard total > 0 else { return m }
        for (x, wi) in zip(samples, w) {
            for j in 0..<d { m[j] += wi * x[j] }
        }
        return m.map { $0 / total }
    }

    /// Weighted covariance matrix. Uses the unbiased "reliability weights" correction
    /// V1 / (V1² − V2) so it matches the sample covariance when all weights are equal.
    public static func covariance(_ samples: [[Double]], weights: [Double]? = nil, mean providedMean: [Double]? = nil) -> Matrix {
        guard let d = samples.first?.count else { return Matrix(rows: 0, cols: 0) }
        let w = weights ?? Array(repeating: 1, count: samples.count)
        let mu = providedMean ?? meanVector(samples, weights: w)
        var c = Matrix(rows: d, cols: d)
        let v1 = w.reduce(0, +)
        let v2 = w.reduce(0) { $0 + $1 * $1 }
        guard v1 > 0 else { return c }
        for (x, wi) in zip(samples, w) {
            for i in 0..<d {
                let di = x[i] - mu[i]
                for j in i..<d {
                    c[i, j] += wi * di * (x[j] - mu[j])
                }
            }
        }
        let denom = v1 - v2 / v1
        let norm = denom > 1e-12 ? denom : v1
        for i in 0..<d {
            for j in i..<d {
                c[i, j] /= norm
                c[j, i] = c[i, j]
            }
        }
        return c
    }

    /// Shrinks a covariance toward its diagonal (intensity in [0, 1]) and floors each variance at
    /// `minVariance[i]`. Keeps small-sample covariances well conditioned and prevents a dimension with
    /// almost no calibration spread from making every new pose look like an outlier.
    public static func regularizedCovariance(_ c: Matrix, shrinkage: Double, minVariance: [Double]) -> Matrix {
        precondition(c.isSquare && minVariance.count == c.rows)
        let lambda = min(max(shrinkage, 0), 1)
        var out = c
        for i in 0..<c.rows {
            for j in 0..<c.cols where i != j {
                out[i, j] = (1 - lambda) * c[i, j]
            }
        }
        // Flooring a variance must not break positive definiteness: raising a diagonal entry of a PSD
        // matrix keeps it PSD, and the off-diagonals were only shrunk.
        for i in 0..<c.rows {
            out[i, i] = max(c[i, i], minVariance[i])
        }
        return out.symmetrized
    }

    /// Numerically stable softmax.
    public static func softmax(_ logits: [Double]) -> [Double] {
        guard let mx = logits.max(), mx.isFinite else {
            return logits.isEmpty ? [] : Array(repeating: 1 / Double(logits.count), count: logits.count)
        }
        let e = logits.map { exp($0 - mx) }
        let s = e.reduce(0, +)
        return e.map { $0 / s }
    }

    /// Standard normal CDF.
    public static func normalCDF(_ z: Double) -> Double { 0.5 * erfc(-z / 2.0.squareRoot()) }

    /// Upper quantile of the chi-square distribution with 2 degrees of freedom (closed form).
    public static func chiSquare2Quantile(_ p: Double) -> Double { -2 * log(1 - min(max(p, 0), 0.999_999_999)) }

    /// Approximate chi-square quantile for k degrees of freedom (Wilson–Hilferty).
    public static func chiSquareQuantile(_ p: Double, degreesOfFreedom k: Int) -> Double {
        if k == 2 { return chiSquare2Quantile(p) }
        let z = normalQuantile(p)
        let kk = Double(k)
        let t = 1 - 2 / (9 * kk) + z * (2 / (9 * kk)).squareRoot()
        return kk * t * t * t
    }

    /// Inverse of the standard normal CDF (Acklam's rational approximation, |error| < 1.2e-9).
    public static func normalQuantile(_ p: Double) -> Double {
        let p = min(max(p, 1e-15), 1 - 1e-15)
        let a = [-3.969683028665376e+01, 2.209460984245205e+02, -2.759285104469687e+02,
                 1.383577518672690e+02, -3.066479806614716e+01, 2.506628277459239e+00]
        let b = [-5.447609879822406e+01, 1.615858368580409e+02, -1.556989798598866e+02,
                 6.680131188771972e+01, -1.328068155288572e+01]
        let c = [-7.784894002430293e-03, -3.223964580411365e-01, -2.400758277161838e+00,
                 -2.549732539343734e+00, 4.374664141464968e+00, 2.938163982698783e+00]
        let d = [7.784695709041462e-03, 3.224671290700398e-01, 2.445134137142996e+00,
                 3.754408661907416e+00]
        let pLow = 0.02425
        if p < pLow {
            let q = (-2 * log(p)).squareRoot()
            return (((((c[0] * q + c[1]) * q + c[2]) * q + c[3]) * q + c[4]) * q + c[5]) /
                ((((d[0] * q + d[1]) * q + d[2]) * q + d[3]) * q + 1)
        }
        if p <= 1 - pLow {
            let q = p - 0.5
            let r = q * q
            return (((((a[0] * r + a[1]) * r + a[2]) * r + a[3]) * r + a[4]) * r + a[5]) * q /
                (((((b[0] * r + b[1]) * r + b[2]) * r + b[3]) * r + b[4]) * r + 1)
        }
        let q = (-2 * log(1 - p)).squareRoot()
        return -(((((c[0] * q + c[1]) * q + c[2]) * q + c[3]) * q + c[4]) * q + c[5]) /
            ((((d[0] * q + d[1]) * q + d[2]) * q + d[3]) * q + 1)
    }
}
