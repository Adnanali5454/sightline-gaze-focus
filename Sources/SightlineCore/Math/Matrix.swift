import Foundation

/// A small dense row-major matrix of `Double`. Sized for Sightline's problems (at most a few dozen
/// rows/columns), so clarity beats BLAS here.
public struct Matrix: Equatable, Sendable, CustomStringConvertible {
    public let rows: Int
    public let cols: Int
    public var data: [Double]

    public init(rows: Int, cols: Int, repeating value: Double = 0) {
        precondition(rows >= 0 && cols >= 0)
        self.rows = rows
        self.cols = cols
        self.data = Array(repeating: value, count: rows * cols)
    }

    public init(rows: Int, cols: Int, data: [Double]) {
        precondition(data.count == rows * cols, "Matrix data count \(data.count) != \(rows)x\(cols)")
        self.rows = rows
        self.cols = cols
        self.data = data
    }

    /// Builds a matrix from an array of equally long rows.
    public init(_ rowArrays: [[Double]]) {
        let r = rowArrays.count
        let c = rowArrays.first?.count ?? 0
        precondition(rowArrays.allSatisfy { $0.count == c }, "ragged rows")
        self.init(rows: r, cols: c, data: rowArrays.flatMap { $0 })
    }

    public static func identity(_ n: Int) -> Matrix {
        var m = Matrix(rows: n, cols: n)
        for i in 0..<n { m[i, i] = 1 }
        return m
    }

    public static func diagonal(_ values: [Double]) -> Matrix {
        var m = Matrix(rows: values.count, cols: values.count)
        for (i, v) in values.enumerated() { m[i, i] = v }
        return m
    }

    @inlinable
    public subscript(row: Int, col: Int) -> Double {
        get { data[row * cols + col] }
        set { data[row * cols + col] = newValue }
    }

    public func row(_ r: Int) -> [Double] { Array(data[(r * cols)..<((r + 1) * cols)]) }

    public var rowArrays: [[Double]] { (0..<rows).map { row($0) } }

    public var transposed: Matrix {
        var t = Matrix(rows: cols, cols: rows)
        for r in 0..<rows {
            for c in 0..<cols { t[c, r] = self[r, c] }
        }
        return t
    }

    public var isSquare: Bool { rows == cols }

    public var diagonalValues: [Double] { (0..<min(rows, cols)).map { self[$0, $0] } }

    public static func + (a: Matrix, b: Matrix) -> Matrix {
        precondition(a.rows == b.rows && a.cols == b.cols)
        return Matrix(rows: a.rows, cols: a.cols, data: zip(a.data, b.data).map { $0 + $1 })
    }

    public static func - (a: Matrix, b: Matrix) -> Matrix {
        precondition(a.rows == b.rows && a.cols == b.cols)
        return Matrix(rows: a.rows, cols: a.cols, data: zip(a.data, b.data).map { $0 - $1 })
    }

    public static func * (s: Double, m: Matrix) -> Matrix {
        Matrix(rows: m.rows, cols: m.cols, data: m.data.map { $0 * s })
    }

    public static func * (a: Matrix, b: Matrix) -> Matrix {
        precondition(a.cols == b.rows, "matrix product shape mismatch")
        var out = Matrix(rows: a.rows, cols: b.cols)
        for i in 0..<a.rows {
            for k in 0..<a.cols {
                let aik = a[i, k]
                if aik == 0 { continue }
                for j in 0..<b.cols { out[i, j] += aik * b[k, j] }
            }
        }
        return out
    }

    /// Matrix-vector product.
    public static func * (a: Matrix, v: [Double]) -> [Double] {
        precondition(a.cols == v.count, "matrix-vector shape mismatch")
        var out = [Double](repeating: 0, count: a.rows)
        for i in 0..<a.rows {
            var s = 0.0
            for j in 0..<a.cols { s += a[i, j] * v[j] }
            out[i] = s
        }
        return out
    }

    /// Returns the matrix with `value` added to every diagonal entry.
    public func addingToDiagonal(_ value: Double) -> Matrix {
        var m = self
        for i in 0..<min(rows, cols) { m[i, i] += value }
        return m
    }

    /// Symmetrizes a nearly symmetric matrix: (A + Aᵀ) / 2. Guards against round-off drift.
    public var symmetrized: Matrix {
        precondition(isSquare)
        var m = self
        for i in 0..<rows {
            for j in (i + 1)..<cols where j < cols {
                let avg = (self[i, j] + self[j, i]) / 2
                m[i, j] = avg
                m[j, i] = avg
            }
        }
        return m
    }

    public func isApproximatelyEqual(to other: Matrix, tolerance: Double = 1e-9) -> Bool {
        rows == other.rows && cols == other.cols
            && zip(data, other.data).allSatisfy { abs($0 - $1) <= tolerance * max(1, abs($0), abs($1)) }
    }

    public var description: String {
        rowArrays.map { $0.map { String(format: "%10.4f", $0) }.joined(separator: " ") }.joined(separator: "\n")
    }
}

public enum Vector {
    public static func dot(_ a: [Double], _ b: [Double]) -> Double {
        precondition(a.count == b.count)
        var s = 0.0
        for i in 0..<a.count { s += a[i] * b[i] }
        return s
    }

    public static func subtract(_ a: [Double], _ b: [Double]) -> [Double] {
        precondition(a.count == b.count)
        return zip(a, b).map { $0 - $1 }
    }

    public static func add(_ a: [Double], _ b: [Double]) -> [Double] {
        precondition(a.count == b.count)
        return zip(a, b).map { $0 + $1 }
    }

    public static func scale(_ a: [Double], _ s: Double) -> [Double] { a.map { $0 * s } }

    public static func norm(_ a: [Double]) -> Double { dot(a, a).squareRoot() }

    /// Outer product a bᵀ.
    public static func outer(_ a: [Double], _ b: [Double]) -> Matrix {
        var m = Matrix(rows: a.count, cols: b.count)
        for i in 0..<a.count {
            for j in 0..<b.count { m[i, j] = a[i] * b[j] }
        }
        return m
    }
}
