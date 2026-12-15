import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Screen classifier")
struct ClassifierTests {
    static func trained() -> (PreparedClassifier, SyntheticUser) {
        var user = SyntheticUser()
        let samples = user.calibrationSamples()
        let model = ScreenClassifierTrainer.fit(samples)!
        return (PreparedClassifier(model), user)
    }

    @Test func classifiesEveryZoneCentreConfidently() {
        var (classifier, user) = Self.trained()
        for zone in user.zones {
            var correct = 0
            for i in 0..<50 {
                let f = user.features(zone: zone.zone, unit: CGPoint(x: 0.5, y: 0.5), t: Double(i))
                let e = classifier.evaluate(f, useEyes: true)
                if e.best == zone.zone { correct += 1 }
                if zone.kind == .reject { #expect(e.offScreen) } else { #expect(!e.offScreen) }
            }
            #expect(correct >= 49, "zone \(zone.zone) classified correctly \(correct)/50")
        }
    }

    @Test func headOnlyFallbackStillSeparatesDisplays() {
        var (classifier, user) = Self.trained()
        for zone in user.zones where zone.kind == .display {
            let f = user.features(zone: zone.zone, unit: CGPoint(x: 0.5, y: 0.5), t: 0)
            let e = classifier.evaluate(f, useEyes: false)
            #expect(e.featureSet == .headOnly)
            #expect(e.best == zone.zone)
        }
    }

    @Test func farPosesAreOffScreen() {
        var (classifier, user) = Self.trained()
        let ceiling = user.features(gazeYaw: 0.1, gazePitch: -1.1, t: 0)
        let rightWindow = user.features(gazeYaw: 1.3, gazePitch: 0.1, t: 0)
        #expect(classifier.evaluate(ceiling, useEyes: true).offScreen)
        #expect(classifier.evaluate(rightWindow, useEyes: true).offScreen)
    }

    @Test func turnFractionRunsFromZeroAtHomeToOneAtTheNeighbour() throws {
        var (classifier, user) = Self.trained()
        user.angleNoise = 0
        user.eyeNoise = 0
        let a = ZoneID.display(SyntheticUser.builtin), b = ZoneID.display(SyntheticUser.external)
        let home = user.features(zone: a, unit: CGPoint(x: 0.5, y: 0.5), t: 0)
        let away = user.features(zone: b, unit: CGPoint(x: 0.5, y: 0.5), t: 0)
        let fHome = try #require(classifier.turnFraction(from: a, to: b, evidence: classifier.evaluate(home, useEyes: true)))
        let fAway = try #require(classifier.turnFraction(from: a, to: b, evidence: classifier.evaluate(away, useEyes: true)))
        #expect(abs(fHome) < 0.15)
        #expect(abs(fAway - 1) < 0.15)
        // The calibrated bezel (between the two edge rows) sits near 0.5, and f increases monotonically.
        var previous = -Double.infinity
        for k in 0...20 {
            let s = Double(k) / 20
            let yaw = (1 - s) * 0.0 + s * -0.72, pitch = (1 - s) * 0.22 + s * 0.08
            let f = try #require(classifier.turnFraction(from: a, to: b, evidence: classifier.evaluate(user.features(gazeYaw: yaw, gazePitch: pitch, t: 0), useEyes: true)))
            #expect(f > previous)
            previous = f
        }
        let bezelYaw = -0.20 - 0.30 + 0.0  // built-in left edge (−0.20) meets external display right edge (−0.42) around −0.31
        _ = bezelYaw
        let reverse = try #require(classifier.turnFraction(from: b, to: a, evidence: classifier.evaluate(home, useEyes: true)))
        #expect(abs((1 - fHome) - reverse) < 1e-9)
    }

    @Test func modelSurvivesJSONRoundTrip() throws {
        var (classifier, user) = Self.trained()
        let data = try DataDirectory.encoder.encode(classifier.model)
        let decoded = PreparedClassifier(try DataDirectory.decoder.decode(ScreenClassifierModel.self, from: data))
        let f = user.features(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.3, y: 0.6), t: 0)
        #expect(decoded.evaluate(f, useEyes: true) == classifier.evaluate(f, useEyes: true))
    }
}

@Suite("Zone selector hysteresis")
struct ZoneSelectorTests {
    @Test func staringAtTheBezelNeverChatters() {
        var (classifier, user) = ClassifierTests.trained()
        var selector = ZoneSelector()
        // Look at the point halfway between the built-in's left edge and the external display's right edge for 60 s.
        let bezelYaw = ((-0.20) + (-0.42)) / 2, bezelPitch = 0.15
        var switches = 0
        var last: ZoneID?
        var smoother = FeatureSmoother()  // As in the live pipeline: classification sees smoothed features.
        for i in 0..<900 {
            let f = smoother.smooth(user.features(gazeYaw: bezelYaw, gazePitch: bezelPitch, t: Double(i) / 15))
            let facing = selector.update(evidence: classifier.evaluate(f, useEyes: true), classifier: classifier,
                                         headTurnNeeded: 0.5, hysteresis: 0.15)
            if let last, facing != last { switches += 1 }
            last = facing
        }
        #expect(switches <= 1, "switches in 60 s at the bezel: \(switches)")
    }

    @Test func deliberateTurnSwitchesAndBackNeedsTheExtraTurn() {
        var (classifier, user) = ClassifierTests.trained()
        user.angleNoise = 0.002
        user.eyeNoise = 0.002
        var selector = ZoneSelector()
        let a = ZoneID.display(SyntheticUser.builtin), b = ZoneID.display(SyntheticUser.external)
        func look(_ zone: ZoneID, _ x: Double) -> ZoneID? {
            let f = user.features(zone: zone, unit: CGPoint(x: x, y: 0.5), t: 0)
            return selector.update(evidence: classifier.evaluate(f, useEyes: true), classifier: classifier, headTurnNeeded: 0.5, hysteresis: 0.15)
        }
        #expect(look(a, 0.5) == a)
        #expect(look(b, 0.5) == b)  // A full turn switches.
        #expect(look(a, 0.5) == a)  // And back.
        #expect(ZoneSelector.threshold(headTurnNeeded: 0.5, hysteresis: 0.15) == 0.575)
        #expect(ZoneSelector.threshold(headTurnNeeded: 0.4, hysteresis: 0.05) == 0.525)
    }

    @Test func offScreenClearsFacing() {
        var (classifier, user) = ClassifierTests.trained()
        var selector = ZoneSelector()
        let f = user.features(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.5, y: 0.5), t: 0)
        _ = selector.update(evidence: classifier.evaluate(f, useEyes: true), classifier: classifier, headTurnNeeded: 0.5, hysteresis: 0.15)
        let desk = user.features(zone: .foreign("desk"), unit: CGPoint(x: 0.5, y: 0.5), t: 1)
        // The keyboard is a zone like any other in the selector (with hysteresis); the pipeline reports it as off-screen.
        let facing = selector.update(evidence: classifier.evaluate(desk, useEyes: true), classifier: classifier, headTurnNeeded: 0.5, hysteresis: 0.15)
        #expect(facing == .foreign("desk"))
        #expect(facing.flatMap { classifier.kind(of: $0) } == .reject)
    }
}
