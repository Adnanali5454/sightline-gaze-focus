import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Gaze model")
struct GazeModelTests {
    static let grid: [CGPoint] = [(0.25, 0.08), (0.5, 0.08), (0.75, 0.08),
                                  (0.08, 0.36), (0.36, 0.36), (0.64, 0.36), (0.92, 0.36),
                                  (0.25, 0.64), (0.5, 0.64), (0.75, 0.64),
                                  (0.08, 0.92), (0.36, 0.92), (0.64, 0.92), (0.92, 0.92)].map { CGPoint(x: $0.0, y: $0.1) }

    /// Per-target median features from a synthetic user.
    static func rows(user: inout SyntheticUser, zone: ZoneID, framesPerTarget: Int = 9) -> [GazeRow] {
        grid.map { target in
            let frames = (0..<framesPerTarget).map { user.features(zone: zone, unit: target, t: Double($0)) }
            var median = frames[0]
            median.yaw = Stats.median(frames.map(\.yaw))
            median.pitch = Stats.median(frames.map(\.pitch))
            median.eyeH = Stats.median(frames.map(\.eyeH))
            median.eyeV = Stats.median(frames.map(\.eyeV))
            median.faceX = Stats.median(frames.map(\.faceX))
            median.faceY = Stats.median(frames.map(\.faceY))
            median.faceWidth = Stats.median(frames.map(\.faceWidth))
            return GazeRow(features: median, target: target)
        }
    }

    @Test func recoversAccurateGazeOnSyntheticUser() throws {
        var user = SyntheticUser()
        let zone = ZoneID.display(SyntheticUser.builtin)
        let model = try #require(GazeModelParams.fit(display: SyntheticUser.builtin, rows: Self.rows(user: &user, zone: zone), calibratedFaceWidth: 0.22))
        var errors: [Double] = []
        for i in 0..<200 {
            let target = CGPoint(x: 0.1 + 0.8 * user.rng.nextUnit(), y: 0.1 + 0.8 * user.rng.nextUnit())
            let p = model.predict(user.features(zone: zone, unit: target, t: Double(i)))
            errors.append(p.unit.distance(to: target))
        }
        // Single unsmoothed frames with the synthetic noise (≈0.7° head, large eye noise) land within ~12%.
        #expect(Stats.median(errors) < 0.12, "median error \(Stats.median(errors))")
        let p = model.predict(user.features(zone: zone, unit: CGPoint(x: 0.5, y: 0.5), t: 0))
        #expect(p.sigmaU >= GazeModelParams.minimumSigma && p.sigmaU < 0.2)
    }

    @Test func noiselessLinearWorldIsRecoveredExactly() throws {
        var user = SyntheticUser()
        user.angleNoise = 0
        user.eyeNoise = 0
        let zone = ZoneID.display(SyntheticUser.external)
        let model = try #require(GazeModelParams.fit(display: SyntheticUser.external, rows: Self.rows(user: &user, zone: zone, framesPerTarget: 1), calibratedFaceWidth: 0.22))
        for target in [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.7, y: 0.8)] {
            let p = model.predict(user.features(zone: zone, unit: target, t: 0))
            #expect(p.unit.distance(to: target) < 0.03)  // face position keeps a little noise
        }
        // The synthetic user maps targets to angles linearly while the model uses tan(angle), so a
        // second-order term set may legitimately win; it must still be one of the nested sets.
        #expect((0...2).contains(model.u.termSet))
    }

    @Test func errorGrowsOutsideTheCalibratedRange() throws {
        var user = SyntheticUser()
        let zone = ZoneID.display(SyntheticUser.builtin)
        let model = try #require(GazeModelParams.fit(display: SyntheticUser.builtin, rows: Self.rows(user: &user, zone: zone), calibratedFaceWidth: 0.22))
        user.angleNoise = 0
        user.eyeNoise = 0
        let inside = model.predict(user.features(zone: zone, unit: CGPoint(x: 0.5, y: 0.5), t: 0))
        let farOutside = model.predict(user.features(gazeYaw: 0.9, gazePitch: -0.6, t: 0))
        #expect(farOutside.sigmaU > inside.sigmaU)
    }

    @Test func tooFewRowsGiveNoModel() {
        var user = SyntheticUser()
        let rows = Array(Self.rows(user: &user, zone: .display(SyntheticUser.builtin)).prefix(4))
        #expect(GazeModelParams.fit(display: SyntheticUser.builtin, rows: rows, calibratedFaceWidth: 0.22) == nil)
    }

    @Test func survivesJSONRoundTrip() throws {
        var user = SyntheticUser()
        let model = try #require(GazeModelParams.fit(display: SyntheticUser.builtin, rows: Self.rows(user: &user, zone: .display(SyntheticUser.builtin)), calibratedFaceWidth: 0.22))
        let decoded = try DataDirectory.decoder.decode(GazeModelParams.self, from: DataDirectory.encoder.encode(model))
        #expect(decoded == model)
    }
}
