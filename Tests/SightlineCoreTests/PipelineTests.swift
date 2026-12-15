import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Feature extraction")
struct FeatureExtractionTests {
    @Test(arguments: [0.0, 0.15, -0.2])
    func recoversPupilOffsetsAtAnyRoll(roll: Double) throws {
        let truth = FaceFeatures(t: 1, yaw: 0.1, pitch: 0.2, roll: roll, faceX: 0.52, faceY: 0.47, faceWidth: 0.24,
                                 eyeH: 0.07, eyeV: -0.03, eyeOpenness: 0.32)
        let face = SyntheticObservations.face(for: truth)
        let f = try #require(FeatureExtractor.features(for: face, t: 1, imageWidth: 1280, imageHeight: 720))
        #expect(abs(f.eyeH - truth.eyeH) < 1e-6)
        #expect(abs(f.eyeV - truth.eyeV) < 1e-6)
        #expect(abs(f.eyeOpenness - truth.eyeOpenness) < 0.02)
        #expect(f.eyeQuality > 0.5)
        #expect(abs(f.faceWidth - 0.24) < 1e-9 && abs(f.faceX - 0.52) < 1e-9)
    }

    @Test func blinkIsDetectedAgainstTheUsersBaseline() {
        var detector = BlinkDetector()
        var results: [Bool] = []
        for _ in 0..<20 { results.append(detector.update(openness: 0.3, eyesMeasured: true)) }
        #expect(!results.contains(true))
        let closed = detector.update(openness: 0.12, eyesMeasured: true)
        let holdover = detector.update(openness: 0.3, eyesMeasured: true)  // one frame of holdover
        let open = detector.update(openness: 0.3, eyesMeasured: true)
        #expect(closed && holdover && !open)
    }

    @Test func trackerIgnoresSomeoneWalkingBehind() {
        var tracker = FaceTrackSelector()
        let user = FaceObservationData(boundingBox: CGRect(x: 0.4, y: 0.3, width: 0.22, height: 0.39), confidence: 0.99)
        let intruder = FaceObservationData(boundingBox: CGRect(x: 0.75, y: 0.2, width: 0.12, height: 0.2), confidence: 0.99)
        let first = tracker.select([user], at: 0)
        #expect(first?.boundingBox == user.boundingBox)
        for i in 1...10 {
            var moved = user
            moved.boundingBox.origin.x += 0.002 * Double(i)
            let chosen = tracker.select([intruder, moved], at: Double(i) / 15)
            #expect(chosen?.boundingBox == moved.boundingBox)
        }
        // The user ducks out of view briefly: no face, not the intruder.
        let hidden = tracker.select([intruder], at: 1.0)
        #expect(hidden == nil)
        // After the 1 s coast the track is dropped; a lone face is then acquired.
        let later = tracker.select([intruder], at: 2.5)
        #expect(later?.boundingBox == intruder.boundingBox)
    }
}

@Suite("Gaze pipeline")
struct PipelineTests {
    static func calibratedProfile(user: inout SyntheticUser) -> CalibrationProfile {
        let (session, _) = CalibrationTests.runSession(user: &user)
        let output = ModelTrainer.train(poses: session.labeledPoses(), targets: session.queue, layout: CalibrationTests.layout)!
        return CalibrationProfile(
            createdAt: Date(timeIntervalSince1970: 1_790_000_000),
            camera: CameraIdentity(uniqueID: "cam", modelID: "FaceTime HD Camera", name: "FaceTime HD Camera", captureWidth: 1280, captureHeight: 720),
            displays: CalibrationTests.layout.displays.map(CalibratedDisplay.init), foreignZones: [CalibrationTests.studio],
            targets: session.queue, poses: session.labeledPoses(), classifier: output.classifier, gazeModels: output.gazeModels,
            quality: output.quality)
    }

    @Test func facingTheExternalGivesTheExternalAndAPointNearWhereTheUserLooks() {
        var user = SyntheticUser()
        let profile = Self.calibratedProfile(user: &user)
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: CalibrationTests.layout, profile: profile)
        var last: PipelineOutput?
        for i in 0..<30 {
            let f = user.features(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.3, y: 0.6), t: Double(i) / 15)
            last = pipeline.process(SyntheticObservations.observation(for: f))
        }
        let sample = last!.sample
        #expect(sample.facing == .display(SyntheticUser.external))
        #expect(sample.zoneConfidence > 0.7)
        let external = CalibrationTests.layout.display(SyntheticUser.external)!
        let target = external.frame.point(atUnit: CGPoint(x: 0.3, y: 0.6))
        #expect(sample.point.map { $0.distance(to: target) < 0.2 * Double(external.frame.width) } == true)
        #expect((sample.pointSigma ?? 0) > 0)
    }

    @Test func lookingAtTheOtherMacOrDeskNeverFacesALocalDisplay() {
        var user = SyntheticUser()
        let profile = Self.calibratedProfile(user: &user)
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: CalibrationTests.layout, profile: profile)
        var studioFacing: ZoneID?
        for i in 0..<30 {
            let f = user.features(zone: .foreign("other-mac"), unit: CGPoint(x: 0.5, y: 0.6), t: Double(i) / 15)
            studioFacing = pipeline.process(SyntheticObservations.observation(for: f)).sample.facing
        }
        #expect(studioFacing == .foreign("other-mac"))
        var desk = pipeline.process(SyntheticObservations.observation(for: user.features(zone: .foreign("desk"), unit: CGPoint(x: 0.5, y: 0.5), t: 3)))
        for i in 0..<10 {
            desk = pipeline.process(SyntheticObservations.observation(for: user.features(zone: .foreign("desk"), unit: CGPoint(x: 0.5, y: 0.5), t: 3 + Double(i) / 15)))
        }
        #expect(desk.sample.offScreen)
        #expect(desk.sample.facing == nil)
    }

    @Test func blinkHoldsTheFacingZone() {
        var user = SyntheticUser()
        let profile = Self.calibratedProfile(user: &user)
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: CalibrationTests.layout, profile: profile)
        for i in 0..<20 {
            _ = pipeline.process(SyntheticObservations.observation(for: user.features(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.5, y: 0.5), t: Double(i) / 15)))
        }
        var blink = user.features(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.5, y: 0.5), t: 2)
        blink.eyeOpenness = 0.05
        let out = pipeline.process(SyntheticObservations.observation(for: blink))
        #expect(out.raw?.isBlink == true)
        #expect(out.sample.facing == .display(SyntheticUser.builtin))
        #expect(!out.sample.landmarksReliable)
    }

    @Test func uncalibratedPipelineReportsAFaceButNoZone() {
        var user = SyntheticUser()
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: CalibrationTests.layout, profile: nil)
        let out = pipeline.process(SyntheticObservations.observation(for: user.features(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.5, y: 0.5), t: 0)))
        #expect(out.sample.faceFound)
        #expect(out.sample.facing == nil)
        let empty = pipeline.process(FrameObservation(t: 1, imageWidth: 1280, imageHeight: 720, faces: []))
        #expect(empty.sample.faceFound == false)
    }
}
