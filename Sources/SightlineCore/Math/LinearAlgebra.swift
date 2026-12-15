import Foundation

/// Cholesky-based routines for the small symmetric positive-definite systems Sightline solves
/// (ridge normal equations, covariance inverses, Mahalanobis distances).
public enum LinearAlgebra {
    /// Lower-triangular Cholesky factor L with A = L Lᵀ, or nil if A is not (numerically) positive definite.
    public static func cholesky(_ a: Matrix) -> Matrix? {
        precondition(a.isSquare, "Cholesky needs a square matrix")
        let n = a.rows
        var l = Matrix(rows: n, cols: n)
        for j in 0..<n {
            var diag = a[j, j]
            for k in 0..<j { diag -= l[j, k] * l[j, k] }
            // Relative tolerance so badly scaled but valid matrices still factor.
            let scale = max(1e-300, abs(a[j, j]))
            guard diag > 1e-14 * scale, diag.isFinite else { return nil }
            let ljj = diag.squareRoot()
            l[j, j] = ljj
            for i in (j + 1)..<n where i < n {
                var s = a[i, j]
                for k in 0..<j { s -= l[i, k] * l[j, k] }
                l[i, j] = s / ljj
            }
        }
        return l
    }

    /// Solves L y = b for lower-triangular L.
    public static func forwardSubstitute(_ l: Matrix, _ b: [Double]) -> [Double] {
        let n = l.rows
        var y = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var s = b[i]
            for k in 0..<i { s -= l[i, k] * y[k] }
            y[i] = s / l[i, i]
        }
        return y
    }

    /// Solves Lᵀ x = y for lower-triangular L.
    public static func backSubstituteTransposed(_ l: Matrix, _ y: [Double]) -> [Double] {
        let n = l.rows
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var s = y[i]
            for k in (i + 1)..<n where k < n { s -= l[k, i] * x[k] }
            x[i] = s / l[i, i]
        }
        return x
    }

    /// Solves A x = b for symmetric positive-definite A given its Cholesky factor.
    public static func choleskySolve(_ l: Matrix, _ b: [Double]) -> [Double] {
        backSubstituteTransposed(l, forwardSubstitute(l, b))
    }

    /// Solves A x = b for SPD A; nil if A is not positive definite.
    public static func solveSPD(_ a: Matrix, _ b: [Double]) -> [Double]? {
        guard let l = cholesky(a) else { return nil }
        return choleskySolve(l, b)
    }

    /// Inverse of an SPD matrix; nil if not positive definite.
    public static func inverseSPD(_ a: Matrix) -> Matrix? {
        guard let l = cholesky(a) else { return nil }
        let n = a.rows
        var inv = Matrix(rows: n, cols: n)
        for j in 0..<n {
            var e = [Double](repeating: 0, count: n)
            e[j] = 1
            let col = choleskySolve(l, e)
            for i in 0..<n { inv[i, j] = col[i] }
        }
        return inv.symmetrized
    }

    /// log det(A) from A's Cholesky factor.
    public static func logDeterminant(cholesky l: Matrix) -> Double {
        var s = 0.0
        for i in 0..<l.rows { s += log(l[i, i]) }
        return 2 * s
    }

    /// Squared Mahalanobis distance (x-μ)ᵀ Σ⁻¹ (x-μ) using Σ's Cholesky factor.
    public static func mahalanobisSquared(_ x: [Double], mean: [Double], cholesky l: Matrix) -> Double {
        let d = Vector.subtract(x, mean)
        let y = forwardSubstitute(l, d)
        return Vector.dot(y, y)
    }
}
