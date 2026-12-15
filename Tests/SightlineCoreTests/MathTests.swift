import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Linear algebra")
struct LinearAlgebraTests {
    @Test func choleskyReconstructsSPDMatrix() throws {
        let a = Matrix([[4, 12, -16], [12, 37, -43], [-16, -43, 98]])
        let l = try #require(LinearAlgebra.cholesky(a))
        #expect(l.isApproximatelyEqual(to: Matrix([[2, 0, 0], [6, 1, 0], [-8, 5, 3]])))
        #expect((l * l.transposed).isApproximatelyEqual(to: a))
    }

    @Test func choleskyRejectsIndefiniteMatrix() {
        #expect(LinearAlgebra.cholesky(Matrix([[1, 2], [2, 1]])) == nil)
        #expect(LinearAlgebra.cholesky(Matrix([[0, 0], [0, 1]])) == nil)
    }

    @Test func solveAndInverse() throws {
        let a = Matrix([[4, 1], [1, 3]])
        let x = try #require(LinearAlgebra.solveSPD(a, [1, 2]))
        #expect(abs(x[0] - 1.0 / 11) < 1e-12)
        #expect(abs(x[1] - 7.0 / 11) < 1e-12)
        let inv = try #require(LinearAlgebra.inverseSPD(a))
        #expect((a * inv).isApproximatelyEqual(to: .identity(2), tolerance: 1e-12))
    }

    @Test func mahalanobisMatchesExplicitInverse() throws {
        let cov = Matrix([[2, 0.3], [0.3, 0.5]])
        let l = try #require(LinearAlgebra.cholesky(cov))
        let inv = try #require(LinearAlgebra.inverseSPD(cov))
        let d = [0.7, -1.1]
        let explicit = Vector.dot(d, inv * d)
        #expect(abs(LinearAlgebra.mahalanobisSquared([0.7, -1.1], mean: [0, 0], cholesky: l) - explicit) < 1e-12)
        #expect(abs(LinearAlgebra.logDeterminant(cholesky: l) - log(2 * 0.5 - 0.09)) < 1e-12)
    }
}

@Suite("Statistics")
struct StatisticsTests {
    @Test func basicMoments() {
        let xs = [2.0, 4, 4, 4, 5, 5, 7, 9]
        #expect(Stats.mean(xs) == 5)
        #expect(abs(Stats.variance(xs) - 32.0 / 7) < 1e-12)
        #expect(Stats.median(xs) == 4.5)
        #expect(Stats.percentile([1, 2, 3, 4], 25) == 1.75)
        #expect(Stats.mad([1, 1, 2, 2, 4, 6, 9]) == 1)
    }

    @Test func inliersDropGrossOutliers() {
        let xs = [1.0, 1.1, 0.9, 1.05, 0.95, 25.0]
        #expect(Stats.inlierIndices(xs, k: 3) == [0, 1, 2, 3, 4])
        #expect(Stats.inlierIndices([3, 3, 3, 3], k: 3) == [0, 1, 2, 3])
        #expect(Stats.inlierIndices([3, 3, 3, 3, 3, 40], k: 3) == [0, 1, 2, 3, 4])
    }

    @Test func covarianceMatchesSampleCovarianceForEqualWeights() {
        let s: [[Double]] = [[1, 2], [2, 4.5], [3, 5.5], [4, 9]]
        let c = Stats.covariance(s)
        let xs = s.map { $0[0] }, ys = s.map { $0[1] }
        #expect(abs(c[0, 0] - Stats.variance(xs)) < 1e-12)
        #expect(abs(c[1, 1] - Stats.variance(ys)) < 1e-12)
        let mx = Stats.mean(xs), my = Stats.mean(ys)
        let cxy = zip(xs, ys).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) } / 3
        #expect(abs(c[0, 1] - cxy) < 1e-12)
        #expect(c[0, 1] == c[1, 0])
    }

    @Test func regularizedCovarianceFloorsAndShrinks() throws {
        let c = Matrix([[1e-8, 1e-9], [1e-9, 4]])
        let r = Stats.regularizedCovariance(c, shrinkage: 0.5, minVariance: [0.01, 0.01])
        #expect(r[0, 0] == 0.01)
        #expect(r[1, 1] == 4)
        #expect(r[0, 1] == 0.5e-9)
        #expect(LinearAlgebra.cholesky(r) != nil)
    }

    @Test func softmaxIsStableAndNormalized() {
        let p = Stats.softmax([1000, 1001, 999])
        #expect(abs(p.reduce(0, +) - 1) < 1e-12)
        #expect(p[1] > p[0] && p[0] > p[2])
    }

    @Test func distributionHelpers() {
        #expect(abs(Stats.normalCDF(0) - 0.5) < 1e-12)
        #expect(abs(Stats.normalCDF(1.959964) - 0.975) < 1e-6)
        #expect(abs(Stats.normalQuantile(0.975) - 1.959964) < 1e-5)
        #expect(abs(Stats.chiSquare2Quantile(0.95) - 5.991465) < 1e-5)
        #expect(abs(Stats.chiSquareQuantile(0.99, degreesOfFreedom: 4) - 13.2767) < 0.1)
    }
}

@Suite("Ridge regression")
struct RidgeRegressionTests {
    @Test func recoversExactLinearModelWithTinyLambda() throws {
        var rng = SplitMix64(seed: 7)
        var x: [[Double]] = [], y: [Double] = []
        for _ in 0..<50 {
            let a = rng.nextUnit() * 2 - 1, b = rng.nextUnit() * 2 - 1
            x.append([1, a, b, a * b])
            y.append(0.5 + 2 * a - 3 * b + 0.25 * a * b)
        }
        let beta = try #require(RidgeRegression.fit(design: x, targets: y, lambda: 1e-9))
        for (got, want) in zip(beta, [0.5, 2, -3, 0.25]) { #expect(abs(got - want) < 1e-6) }
    }

    @Test func lambdaShrinksSlopesButNotIntercept() throws {
        let x: [[Double]] = (0..<20).map { [1, Double($0) / 10] }
        let y = x.map { 3 + 1 * $0[1] }
        let small = try #require(RidgeRegression.fit(design: x, targets: y, lambda: 1e-6))
        let big = try #require(RidgeRegression.fit(design: x, targets: y, lambda: 100))
        #expect(abs(big[1]) < abs(small[1]))
        // With the slope shrunk, the unpenalized intercept moves toward the target mean instead of zero.
        #expect(abs(big[0] - Stats.mean(y)) < abs(small[0] - Stats.mean(y)) + 1e-9)
    }

    @Test func weightsActLikeRepetition() throws {
        let x: [[Double]] = [[1, 0], [1, 1], [1, 2]]
        let y = [0.0, 1.5, 1.8]
        let weighted = try #require(RidgeRegression.fit(design: x, targets: y, weights: [1, 3, 1], lambda: 0.01))
        let repeated = try #require(RidgeRegression.fit(design: [[1, 0], [1, 1], [1, 1], [1, 1], [1, 2]],
                                                      targets: [0, 1.5, 1.5, 1.5, 1.8], lambda: 0.01))
        for (a, b) in zip(weighted, repeated) { #expect(abs(a - b) < 1e-12) }
    }

    @Test func incrementalStatisticsEqualBatchAndDecayScalesEverything() throws {
        var a = RidgeSufficientStatistics(dimension: 2)
        var b = RidgeSufficientStatistics(dimension: 2)
        a.add([1, 0.2], 1.0)
        a.add([1, 0.8], 2.0)
        b.add([1, 0.5], 1.4, weight: 2)
        let merged = a + b
        let batch = try #require(RidgeRegression.fit(design: [[1, 0.2], [1, 0.8], [1, 0.5]], targets: [1, 2, 1.4],
                                                   weights: [1, 1, 2], lambda: 0.1))
        let incremental = try #require(merged.solve(lambda: 0.1))
        for (p, q) in zip(batch, incremental) { #expect(abs(p - q) < 1e-12) }
        var decayed = merged
        decayed.scale(by: 0.5)
        #expect(abs(decayed.totalWeight - merged.totalWeight / 2) < 1e-12)
        #expect(merged.count == 3)
    }

    @Test func degenerateDesignStillSolves() throws {
        // All samples identical: intercept-only information, slope unidentifiable without ridge.
        let beta = try #require(RidgeRegression.fit(design: [[1, 0.5], [1, 0.5]], targets: [2, 2], lambda: 0))
        #expect(abs(beta[0] + 0.5 * beta[1] - 2) < 1e-6)
    }
}

@Suite("One Euro filter")
struct OneEuroFilterTests {
    @Test func firstSamplePassesThroughAndConstantStaysConstant() {
        var f = OneEuroFilter(minCutoff: 1, beta: 0.01)
        #expect(f.filter(0.3, at: 10) == 0.3)
        for i in 1...30 { #expect(abs(f.filter(0.3, at: 10 + Double(i) / 15) - 0.3) < 1e-12) }
    }

    @Test func reducesJitterAtRest() {
        var rng = SplitMix64(seed: 3)
        var f = OneEuroFilter(minCutoff: 0.8, beta: 0.05)
        var raw: [Double] = [], out: [Double] = []
        for i in 0..<300 {
            let x = 0.01 * rng.nextGaussian()
            raw.append(x)
            out.append(f.filter(x, at: Double(i) / 15))
        }
        #expect(Stats.standardDeviation(Array(out.dropFirst(30))) < 0.5 * Stats.standardDeviation(raw))
    }

    @Test func betaCutsLagDuringFastMotion() {
        func lagAfterStep(beta: Double) -> Double {
            var f = OneEuroFilter(minCutoff: 0.5, beta: beta)
            for i in 0..<15 { _ = f.filter(0, at: Double(i) / 15) }
            var y = 0.0
            for i in 15..<20 { y = f.filter(1, at: Double(i) / 15) }
            return 1 - y
        }
        #expect(lagAfterStep(beta: 5) < lagAfterStep(beta: 0))
    }

    @Test func resetForgetsHistoryAndBadTimestampsAreTolerated() {
        var f = OneEuroFilter()
        _ = f.filter(1, at: 1)
        _ = f.filter(2, at: 1)  // same timestamp → nominal dt
        f.reset()
        #expect(f.value == nil)
        #expect(f.filter(5, at: 0.5) == 5)
        #expect(f.filter(.nan, at: 0.6) == 5)
    }

    @Test func alphaMatchesDefinition() {
        let dt = 1.0 / 15, fc = 1.0
        let tau = 1 / (2 * Double.pi * fc)
        #expect(abs(OneEuroFilter.alpha(cutoff: fc, dt: dt) - 1 / (1 + tau / dt)) < 1e-15)
    }
}

@Suite("Geometry")
struct GeometryTests {
    // This Mac: built-in 1800×1169 is primary; the ED320QR (1920×1080) sits to its left, bottom-aligned.
    @Test func appKitToDesktopConversionMatchesQuartzBounds() {
        let primaryHeight = 1169.0
        let external = CGRect(x: -1920, y: 0, width: 1920, height: 1080)  // AppKit frame
        let desktop = DesktopGeometry.desktopRect(fromAppKit: external, primaryHeight: primaryHeight)
        #expect(desktop == CGRect(x: -1920, y: 89, width: 1920, height: 1080))  // CGDisplayBounds
        #expect(DesktopGeometry.appKitRect(fromDesktop: desktop, primaryHeight: primaryHeight) == external)
        let builtin = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        #expect(DesktopGeometry.desktopRect(fromAppKit: builtin, primaryHeight: primaryHeight) == builtin)
    }

    @Test(arguments: [
        // (AppKit rect, primary height, expected desktop rect): stacked above, laptop below, mixed sizes.
        (CGRect(x: 0, y: 1169, width: 2560, height: 1440), 1169.0, CGRect(x: 0, y: -1440, width: 2560, height: 1440)),
        (CGRect(x: 380, y: -1169, width: 1800, height: 1169), 1440.0, CGRect(x: 380, y: 1440, width: 1800, height: 1169)),
        (CGRect(x: 1800, y: 200, width: 1280, height: 720), 1169.0, CGRect(x: 1800, y: 249, width: 1280, height: 720)),
    ])
    func conversionVectors(appKit: CGRect, primaryHeight: Double, expected: CGRect) {
        #expect(DesktopGeometry.desktopRect(fromAppKit: appKit, primaryHeight: primaryHeight) == expected)
        let p = CGPoint(x: appKit.minX + 10, y: appKit.minY + 20)
        let back = DesktopGeometry.appKitPoint(fromDesktop: DesktopGeometry.desktopPoint(fromAppKit: p, primaryHeight: primaryHeight),
                                               primaryHeight: primaryHeight)
        #expect(back == p)
    }

    @Test func unitMappingRoundTrips() {
        let r = CGRect(x: -1920, y: 89, width: 1920, height: 1080)
        let p = r.point(atUnit: CGPoint(x: 0.25, y: 0.5))
        #expect(p == CGPoint(x: -1440, y: 629))
        #expect(r.unitPoint(of: p) == CGPoint(x: 0.25, y: 0.5))
        #expect(r.overlapArea(with: CGRect(x: -100, y: 89, width: 200, height: 10)) == 1000)
    }
}
