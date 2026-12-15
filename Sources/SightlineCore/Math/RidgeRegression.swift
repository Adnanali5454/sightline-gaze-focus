import Foundation

/// Weighted ridge regression via normal equations and Cholesky.
///
/// Minimizes Σᵢ wᵢ (yᵢ − xᵢ·β)² + λ Σ_{j ∈ penalized} βⱼ². Column 0 is treated as the intercept and is
/// not penalized unless `penalizeIntercept` is true. Problems here are tiny (≤ ~30 coefficients), so
/// normal equations with a relative jitter fallback are accurate enough and simple to test.
public enum RidgeRegression {
    public static func fit(
        design x: [[Double]],
        targets y: [Double],
        weights: [Double]? = nil,
        lambda: Double,
        penalizeIntercept: Bool = false
    ) -> [Double]? {
        guard let p = x.first?.count, p > 0, x.count == y.count else { return nil }
        var stats = RidgeSufficientStatistics(dimension: p)
        let w = weights ?? Array(repeating: 1, count: x.count)
        precondition(w.count == x.count)
        for i in 0..<x.count where w[i] > 0 {
            stats.add(x[i], y[i], weight: w[i])
        }
        return stats.solve(lambda: lambda, penalizeIntercept: penalizeIntercept)
    }
}

/// Accumulated XᵀWX and XᵀWy, so models can be refit incrementally (click learning) and decayed by
/// scaling, without keeping every sample in memory.
public struct RidgeSufficientStatistics: Codable, Sendable, Equatable {
    public let dimension: Int
    public private(set) var xtwx: [Double]   // row-major p×p
    public private(set) var xtwy: [Double]   // p
    public private(set) var ytwy: Double
    public private(set) var totalWeight: Double
    public private(set) var count: Int

    public init(dimension: Int) {
        self.dimension = dimension
        self.xtwx = Array(repeating: 0, count: dimension * dimension)
        self.xtwy = Array(repeating: 0, count: dimension)
        self.ytwy = 0
        self.totalWeight = 0
        self.count = 0
    }

    public mutating func add(_ x: [Double], _ y: Double, weight w: Double = 1) {
        precondition(x.count == dimension)
        guard w > 0, w.isFinite, y.isFinite, x.allSatisfy(\.isFinite) else { return }
        for i in 0..<dimension {
            let wxi = w * x[i]
            xtwy[i] += wxi * y
            for j in 0..<dimension { xtwx[i * dimension + j] += wxi * x[j] }
        }
        ytwy += w * y * y
        totalWeight += w
        count += 1
    }

    /// Multiplies every accumulated term by `factor` (exponential forgetting).
    public mutating func scale(by factor: Double) {
        xtwx = xtwx.map { $0 * factor }
        xtwy = xtwy.map { $0 * factor }
        ytwy *= factor
        totalWeight *= factor
    }

    public static func + (a: RidgeSufficientStatistics, b: RidgeSufficientStatistics) -> RidgeSufficientStatistics {
        precondition(a.dimension == b.dimension)
        var out = a
        out.xtwx = zip(a.xtwx, b.xtwx).map { $0 + $1 }
        out.xtwy = zip(a.xtwy, b.xtwy).map { $0 + $1 }
        out.ytwy = a.ytwy + b.ytwy
        out.totalWeight = a.totalWeight + b.totalWeight
        out.count = a.count + b.count
        return out
    }

    public func solve(lambda: Double, penalizeIntercept: Bool = false) -> [Double]? {
        guard totalWeight > 0 else { return nil }
        var a = Matrix(rows: dimension, cols: dimension, data: xtwx)
        for j in 0..<dimension where j > 0 || penalizeIntercept {
            a[j, j] += lambda
        }
        if let beta = LinearAlgebra.solveSPD(a, xtwy) { return beta }
        // Rank-deficient without enough ridge (e.g. an unpenalized intercept with no data variation):
        // retry with a tiny relative jitter on every diagonal entry.
        let jitter = max(1e-9, 1e-9 * a.diagonalValues.map(abs).max()!)
        return LinearAlgebra.solveSPD(a.addingToDiagonal(jitter), xtwy)
    }
}
