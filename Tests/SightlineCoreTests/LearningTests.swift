import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Learning from clicks")
struct LearningTests {
    /// Feeds the history with frames of a steady gaze at `unit` on `zone`, then clicks there.
    static func click(at unit: CGPoint, on key: DisplayKey, user: inout SyntheticUser, history: inout FeatureHistory,
                      t: inout Double, gazeUnit: CGPoint? = nil) -> ClickEvent {
        for _ in 0..<8 {
            t += 1.0 / 15
            history.append(user.features(zone: .display(key), unit: gazeUnit ?? unit, t: t))
        }
        t += 0.1
        let display = CalibrationTests.layout.display(key)!
        return ClickEvent(t: t, location: display.frame.point(atUnit: unit))
    }

    @Test func clicksCorrectABiasAndImproveAccuracy() throws {
        var user = SyntheticUser()
        let profile = PipelineTests.calibratedProfile(user: &user)
        let model = try #require(profile.gazeModel(for: SyntheticUser.builtin))
        // After calibration the user sits a little differently: every gaze reads ~1.5° off to one side and 1° vertically.
        user.zones[0].center.0 -= 0.026
        user.zones[0].center.1 -= 0.017
        var learner = ClickLearner()
        var history = FeatureHistory()
        var t = 0.0
        func error(_ learner: ClickLearner) -> Double {
            var e: [Double] = []
            var probe = user
            for i in 0..<60 {
                let target = CGPoint(x: 0.15 + 0.7 * Double(i % 10) / 9, y: 0.2 + 0.6 * Double(i / 10) / 5)
                let p = model.predict(probe.features(zone: .display(SyntheticUser.builtin), unit: target, t: 0))
                let o = learner.offset(for: SyntheticUser.builtin)
                e.append(CGPoint(x: Double(p.unit.x) + o.dx, y: Double(p.unit.y) + o.dy).distance(to: target))
            }
            return Stats.mean(e)
        }
        let before = error(learner)
        var used = 0, taught = 0
        for i in 0..<80 {
            let target = CGPoint(x: 0.1 + 0.8 * user.rng.nextUnit(), y: 0.15 + 0.7 * user.rng.nextUnit())
            let c = Self.click(at: target, on: SyntheticUser.builtin, user: &user, history: &history, t: &t)
            let r = learner.learn(click: c, history: history, layout: CalibrationTests.layout,
                                  classifier: PreparedClassifier(profile.classifier), gazeModel: { profile.gazeModel(for: $0) },
                                  date: Date(timeIntervalSince1970: 1_790_000_000 + Double(i)))
            if r?.usedForLearning == true { used += 1 }
            if r?.taughtClassifier == true { taught += 1 }
        }
        let after = error(learner)
        #expect(used > 40)
        #expect(after < 0.9 * before, "error before \(before), after \(after)")
        #expect(taught > 40)
        #expect(learner.state.samples.count == taught)
    }

    @Test func clicksWhileFacingAnotherScreenDoNotTeachTheClassifier() throws {
        var user = SyntheticUser()
        let profile = PipelineTests.calibratedProfile(user: &user)
        let classifier = PreparedClassifier(profile.classifier)
        var learner = ClickLearner()
        var history = FeatureHistory()
        var t = 0.0
        // Looking at the external display while clicking on the built-in (trackpad click without looking).
        for i in 0..<10 {
            for _ in 0..<8 {
                t += 1.0 / 15
                history.append(user.features(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.5, y: 0.5), t: t))
            }
            t += 0.1
            let location = CalibrationTests.layout.display(SyntheticUser.builtin)!.frame.point(atUnit: CGPoint(x: 0.5, y: 0.5))
            let r = learner.learn(click: ClickEvent(t: t, location: location), history: history, layout: CalibrationTests.layout,
                                  classifier: classifier, gazeModel: { profile.gazeModel(for: $0) },
                                  date: Date(timeIntervalSince1970: 1_790_000_000 + Double(i)))
            #expect(r?.taughtClassifier == false)
        }
        #expect(learner.state.samples.isEmpty)
        // Looking where they click does teach it.
        let c = Self.click(at: CGPoint(x: 0.4, y: 0.6), on: SyntheticUser.builtin, user: &user, history: &history, t: &t)
        let r = learner.learn(click: c, history: history, layout: CalibrationTests.layout, classifier: classifier,
                              gazeModel: { profile.gazeModel(for: $0) }, date: Date(timeIntervalSince1970: 1_790_000_100))
        #expect(r?.taughtClassifier == true)
        #expect(learner.state.samples.count == 1)
    }

    @Test func clicksMadeWithoutLookingDoNotMoveTheOffset() throws {
        var user = SyntheticUser()
        let profile = PipelineTests.calibratedProfile(user: &user)
        var learner = ClickLearner()
        var history = FeatureHistory()
        var t = 0.0
        for i in 0..<30 {
            // The user looks at the left side but clicks the far right (muscle memory).
            let c = Self.click(at: CGPoint(x: 0.95, y: 0.9), on: SyntheticUser.builtin, user: &user, history: &history, t: &t,
                               gazeUnit: CGPoint(x: 0.1, y: 0.2))
            _ = learner.learn(click: c, history: history, layout: CalibrationTests.layout, classifier: PreparedClassifier(profile.classifier),
                              gazeModel: { profile.gazeModel(for: $0) }, date: Date(timeIntervalSince1970: 1_790_000_000 + Double(i)))
        }
        let o = learner.offset(for: SyntheticUser.builtin)
        #expect(abs(o.dx) < 0.02 && abs(o.dy) < 0.02)
    }

    @Test func movingGazeDisqualifiesAClick() throws {
        var user = SyntheticUser()
        let profile = PipelineTests.calibratedProfile(user: &user)
        var learner = ClickLearner()
        var history = FeatureHistory()
        var t = 0.0
        for k in 0..<8 {  // A fast sweep right before the click.
            t += 1.0 / 15
            history.append(user.features(zone: .display(SyntheticUser.external), unit: CGPoint(x: Double(k) / 8, y: 0.5), t: t))
        }
        let c = ClickEvent(t: t + 0.1, location: CalibrationTests.layout.display(SyntheticUser.external)!.frame.center)
        let result = learner.learn(click: c, history: history, layout: CalibrationTests.layout, classifier: PreparedClassifier(profile.classifier),
                                   gazeModel: { profile.gazeModel(for: $0) }, date: Date())
        #expect(result == nil)
    }
}

@Suite("Drift detection")
struct DriftTests {
    @Test func movedMonitorTriggersAnAlertWithinSixtyClicks() {
        var detector = DriftDetector()
        let external = SyntheticUser.external
        var rng = SplitMix64(seed: 9)
        var alertAt: Int?
        // 40 healthy clicks (5% mismatch), then the monitor moves: 60% of clicks now disagree.
        for i in 0..<140 {
            let mismatch = i < 40 ? rng.nextUnit() < 0.05 : rng.nextUnit() < 0.6
            if let alert = detector.record(display: external, mismatch: mismatch, date: Date(timeIntervalSince1970: Double(i) * 30), uptime: Double(i) * 30) {
                alertAt = i
                #expect(alert.display == external)
                break
            }
        }
        let at = try? #require(alertAt)
        #expect(at.map { $0 >= 40 && $0 < 100 } == true, "alert at click \(String(describing: alertAt))")
    }

    @Test func tenPercentBaselineNeverAlerts() {
        var detector = DriftDetector()
        var rng = SplitMix64(seed: 11)
        var alerts = 0
        for i in 0..<20_000 {
            if detector.record(display: SyntheticUser.builtin, mismatch: rng.nextUnit() < 0.10,
                               date: Date(timeIntervalSince1970: Double(i) * 10), uptime: Double(i) * 10) != nil { alerts += 1 }
        }
        #expect(alerts == 0)
    }

    @Test func burstsCountOnceAndAlertsAreRateLimited() {
        var detector = DriftDetector()
        let d = SyntheticUser.builtin
        var alerts = 0
        for i in 0..<100 {  // 100 mismatching clicks within 50 s: only one counts per 2 s.
            if detector.record(display: d, mismatch: true, date: Date(timeIntervalSince1970: Double(i) * 0.5), uptime: Double(i) * 0.5) != nil { alerts += 1 }
        }
        #expect(detector.displays[d]!.window.count == 25)
        for i in 0..<400 {
            if detector.record(display: d, mismatch: true, date: Date(timeIntervalSince1970: 100 + Double(i) * 60), uptime: 100 + Double(i) * 60) != nil { alerts += 1 }
        }
        #expect(alerts == 1)  // One alert; then disarmed (and rate-limited to one per 24 h)
    }
}
