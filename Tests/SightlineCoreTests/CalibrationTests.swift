import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Calibration")
struct CalibrationTests {
    /// This Mac's layout with the synthetic user's display keys.
    static let layout = DisplayLayout(displays: [
        DisplayDescriptor(key: SyntheticUser.builtin, displayID: 1, name: "Built-in Retina Display",
                          frame: CGRect(x: 0, y: 0, width: 1800, height: 1169),
                          visibleFrame: CGRect(x: 0, y: 39, width: 1800, height: 1130), scale: 2, isBuiltin: true, isMain: true,
                          vendorID: 1552, modelID: 41039),
        DisplayDescriptor(key: SyntheticUser.external, displayID: 2, name: "External Display",
                          frame: CGRect(x: -1920, y: 89, width: 1920, height: 1080),
                          visibleFrame: CGRect(x: -1920, y: 119, width: 1920, height: 1050), vendorID: 1138, modelID: 2810),
    ], separateSpaces: true)
    static let studio = ForeignZoneSpec(id: "other-mac", name: "other Mac's screen", neighbor: SyntheticUser.builtin, direction: .above)

    @Test func planCoversDisplaysEdgesOtherMacAndDesk() {
        let targets = CalibrationPlan.targets(layout: Self.layout, foreignZones: [Self.studio])
        #expect(targets.count == 14 * 2 + 6 + 3 + 6 + 3)
        #expect(Set(targets.map(\.id)).count == targets.count)
        for t in targets where t.zoneKind == .display {
            let display = Self.layout.display(t.zone.displayKey!)!
            let p = t.desktopPoint!
            #expect(display.frame.contains(p))
            #expect(p.y > display.visibleFrame.minY)  // never under the menu bar or notch
            #expect(abs(display.frame.point(atUnit: t.unit).x - p.x) < 1e-6)
        }
        let edges = targets.filter { $0.kind == .edge }
        #expect(edges.filter { $0.edgePartner == .foreign("other-mac") }.count == 3)
        #expect(edges.filter { $0.edgePartner == .display(SyntheticUser.external) }.count == 3)
        #expect(targets.filter { $0.kind == .blind }.allSatisfy { $0.instruction?.contains("other Mac's screen") == true })
        #expect(targets.first?.zone == .display(SyntheticUser.builtin))  // starts on the main display
    }

    /// Runs a whole session with a synthetic user who looks where asked (and sometimes blinks).
    static func runSession(user: inout SyntheticUser, blinkEvery: Int = 17) -> (CalibrationSession, Double) {
        let targets = CalibrationPlan.targets(layout: layout, foreignZones: [studio])
        var session = CalibrationSession(targets: targets)
        var t = 100.0
        session.start(at: t)
        var frame = 0
        while !session.isFinished && t < 400 {
            t += 1.0 / 15
            frame += 1
            var features: FaceFeatures?
            if let target = session.currentTarget {
                var f = user.features(zone: target.zone, unit: target.unit, t: t)
                if frame % blinkEvery == 0 { f.isBlink = true }
                features = f
            }
            _ = session.advance(to: t, frame: features)
        }
        return (session, t - 100)
    }

    @Test func sessionCollectsEveryTargetInAboutTheExpectedTime() {
        var user = SyntheticUser()
        let (session, duration) = Self.runSession(user: &user)
        #expect(session.isFinished)
        #expect(session.skipped.isEmpty)
        #expect(session.accepted.count == 14 * 2 + 6 + 3 + 6 + 3)
        #expect(session.accepted.values.allSatisfy { $0.count >= 3 && !$0.contains(where: \.isBlink) })
        // 34 dots ≈ 1.4 s each plus 9 instruction targets ≈ 3.2 s each: roughly 75–90 s in total.
        #expect(duration > 60 && duration < 110, "calibration took \(duration) s")
    }

    @Test func sessionRequeuesThenSkipsATargetWithoutAFace() {
        let targets = Array(CalibrationPlan.targets(layout: Self.layout, foreignZones: []).prefix(2))
        var session = CalibrationSession(targets: targets)
        var user = SyntheticUser()
        var t = 0.0
        session.start(at: t)
        while !session.isFinished && t < 60 {
            t += 1.0 / 15
            // No face for the first target; perfect frames for the second.
            let target = session.currentTarget
            let f: FaceFeatures? = target?.id == targets[0].id ? nil : target.map { user.features(zone: $0.zone, unit: $0.unit, t: t) }
            _ = session.advance(to: t, frame: f)
        }
        #expect(session.isFinished)
        #expect(session.skipped == [targets[0].id])
        #expect(session.accepted.keys.sorted() == [targets[1].id])
    }

    @Test func trainingOnASessionGivesHighQualityAndUsableModels() throws {
        var user = SyntheticUser()
        let (session, _) = Self.runSession(user: &user)
        let output = try #require(ModelTrainer.train(poses: session.labeledPoses(), targets: session.queue, layout: Self.layout))
        #expect(output.gazeModels.count == 2)
        for key in [SyntheticUser.builtin, SyntheticUser.external] {
            let score = output.quality.zoneScores[.display(key)] ?? 0
            #expect(score > 85, "zone score \(key): \(score)")
            #expect((output.quality.gazeScores[key] ?? 0) > 50)
        }
        #expect((output.quality.zoneScores[.foreign("other-mac")] ?? 0) > 80)
        #expect(output.quality.overall > 80)
        // The Studio/built-in boundary came from edge rows, so it is calibrated rather than a midpoint.
        #expect(output.classifier.boundaries.contains { Set([$0.a, $0.b]) == Set([ZoneID.display(SyntheticUser.builtin), .foreign("other-mac")]) && $0.edgeFull != nil })
    }

    @Test func profileCoversLayoutAndSurvivesADisplayUUIDChange() throws {
        var user = SyntheticUser()
        let (session, _) = Self.runSession(user: &user)
        let output = try #require(ModelTrainer.train(poses: session.labeledPoses(), targets: session.queue, layout: Self.layout))
        let profile = CalibrationProfile(
            createdAt: Date(timeIntervalSince1970: 1_790_000_000),
            camera: CameraIdentity(uniqueID: "cam", modelID: "FaceTime HD Camera", name: "FaceTime HD Camera", captureWidth: 1280, captureHeight: 720),
            displays: Self.layout.displays.map(CalibratedDisplay.init), foreignZones: [Self.studio], targets: session.queue,
            poses: session.labeledPoses(), classifier: output.classifier, gazeModels: output.gazeModels, quality: output.quality)
        #expect(profile.covers(Self.layout))
        // The external display moves to another port and gets a new UUID.
        var displays = Self.layout.displays
        displays[displays.firstIndex { $0.key == SyntheticUser.external }!].key = DisplayKey("external-on-another-port")
        let moved = DisplayLayout(displays: displays, separateSpaces: true)
        #expect(!profile.covers(moved))
        let remapped = profile.remapped(to: moved)
        #expect(remapped.covers(moved))
        #expect(remapped.gazeModel(for: DisplayKey("external-on-another-port")) != nil)
        let classifier = PreparedClassifier(remapped.classifier)
        let f = user.features(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.5, y: 0.5), t: 0)
        #expect(classifier.evaluate(f, useEyes: true).best == .display(DisplayKey("external-on-another-port")))
        // Round trip through JSON.
        let decoded = try DataDirectory.decoder.decode(CalibrationProfile.self, from: DataDirectory.encoder.encode(profile))
        #expect(decoded == profile)
    }
}
