import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

/// End-to-end replays: numbers-only feature streams go through the real GazePipeline and FocusDecisionEngine
/// with a simulated platform that applies focus commands.
@Suite("Replay")
struct ReplayTests {
    struct Segment {
        var zone: ZoneID
        var unit: CGPoint
        var duration: Double
    }

    struct Outcome {
        var commands: [(t: Timestamp, command: FocusCommand)]
        var decisions: [DecisionReason]
    }

    static func replay(_ script: [Segment], user: inout SyntheticUser, profile: CalibrationProfile,
                       activity: (Timestamp) -> ActivitySnapshot = { _ in ActivitySnapshot() }) -> Outcome {
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: CalibrationTests.layout, profile: profile)
        var engine = FocusDecisionEngine()
        var focus = FocusSnapshot(focusedDisplay: SyntheticUser.builtin)
        var pending: [(due: Timestamp, command: FocusCommand)] = []
        var outcome = Outcome(commands: [], decisions: [])
        var t = 1000.0
        for segment in script {
            let end = t + segment.duration
            while t < end - 1e-9 {
                t += 1.0 / 15
                var feedback: ExecutionFeedback?
                if let first = pending.first, first.due <= t {
                    pending.removeFirst()
                    if case .focusDisplay(let d, _) = first.command { focus.focusedDisplay = d }
                    feedback = ExecutionFeedback(command: first.command, succeeded: true, finishedAt: first.due)
                }
                let features = user.features(zone: segment.zone, unit: segment.unit, t: t)
                let out = pipeline.process(SyntheticObservations.observation(for: features))
                let d = engine.step(EngineInput(now: t, gaze: out.sample, activity: activity(t), focus: focus, feedback: feedback))
                outcome.decisions.append(d.reason)
                if let c = d.command {
                    outcome.commands.append((t, c))
                    pending.append((t + 0.08, c))
                }
            }
        }
        return outcome
    }

    static func displays(_ o: Outcome) -> [DisplayKey] {
        o.commands.compactMap { if case .focusDisplay(let d, _) = $0.command { return d } else { return nil } }
    }

    @Test func turningBetweenScreensSwitchesOnceEachAndGlancesDoNot() {
        var user = SyntheticUser()
        let profile = PipelineTests.calibratedProfile(user: &user)
        let script: [Segment] = [
            .init(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.5, y: 0.5), duration: 2),
            .init(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.4, y: 0.5), duration: 1.5),   // switch
            .init(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.3, y: 0.4), duration: 0.2), // glance: no switch
            .init(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.6, y: 0.3), duration: 1.0),
            .init(zone: .foreign("other-mac"), unit: CGPoint(x: 0.5, y: 0.5), duration: 2.0),          // other Mac: nothing
            .init(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.5, y: 0.5), duration: 1.0),    // already focused
            .init(zone: .foreign("desk"), unit: CGPoint(x: 0.5, y: 0.5), duration: 1.0),                 // off-screen: nothing
            .init(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.6, y: 0.6), duration: 1.5), // switch
        ]
        let outcome = Self.replay(script, user: &user, profile: profile)
        #expect(Self.displays(outcome) == [SyntheticUser.external, SyntheticUser.builtin])
        #expect(outcome.decisions.contains(.facingOtherComputer("other-mac")))
        #expect(outcome.decisions.contains(.offScreen))
        // Latency: the first switch lands within dwell + one frame + filter lag of the turn.
        if let first = outcome.commands.first { #expect(first.t - (1000 + 2) < 0.3 + 0.35) }
    }

    @Test func typingDelaysAndUniversalControlBlocksSwitching() {
        var user = SyntheticUser()
        let profile = PipelineTests.calibratedProfile(user: &user)
        let script: [Segment] = [
            .init(zone: .display(SyntheticUser.builtin), unit: CGPoint(x: 0.5, y: 0.5), duration: 1),
            .init(zone: .display(SyntheticUser.external), unit: CGPoint(x: 0.5, y: 0.5), duration: 3),
        ]
        // Keyboard on the other Mac the whole time: nothing may happen.
        let remote = Self.replay(script, user: &user, profile: profile) { _ in
            ActivitySnapshot(remoteInput: RemoteInputState(keyboardRemote: true, changedAt: 900))
        }
        #expect(remote.commands.isEmpty)
        // Typing continuously: the switch still happens, but only after the 1 s typing dwell.
        let typing = Self.replay(script, user: &user, profile: profile) { t in ActivitySnapshot(lastKeyActivity: t - 0.05) }
        #expect(Self.displays(typing) == [SyntheticUser.external])
        if let first = typing.commands.first { #expect(first.t - 1001 >= 1.0) }
    }

    @Test func recordingFixtureReplaysDeterministically() throws {
        // The committed fixture (numbers only) decodes and replays through the pipeline.
        let url = try #require(Bundle.module.url(forResource: "synthetic-look-around-v1", withExtension: "jsonl", subdirectory: "Fixtures"))
        let events = try FeatureRecording.decode(Data(contentsOf: url))
        guard case .header(let header) = events.first else {
            Issue.record("fixture must start with a header")
            return
        }
        #expect(header.layout.displays.count == 2)
        var user = SyntheticUser()
        let profile = PipelineTests.calibratedProfile(user: &user)
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: header.layout, profile: profile)
        var facings: [ZoneID?] = []
        for case .frame(let f) in events {
            facings.append(pipeline.process(SyntheticObservations.observation(for: f)).sample.facing)
        }
        #expect(facings.count > 100)
        var markers: [(Timestamp, ZoneID?)] = []
        for case .marker(let t, _, let zone) in events { markers.append((t, zone)) }
        #expect(!markers.isEmpty)
        // Every frame after a marker's settle time (0.5 s) should face the marked zone.
        var frames: [FaceFeatures] = []
        for case .frame(let f) in events { frames.append(f) }
        var agree = 0, total = 0
        for (i, f) in frames.enumerated() {
            guard let marker = markers.last(where: { $0.0 <= f.t }), f.t - marker.0 > 0.5 else { continue }
            total += 1
            if facings[i] == marker.1 { agree += 1 }
        }
        #expect(Double(agree) / Double(max(total, 1)) > 0.95)
    }

    /// Regenerates the fixture: SIGHTLINE_WRITE_FIXTURES=1 make test
    @Test func writeFixtureWhenAsked() throws {
        guard ProcessInfo.processInfo.environment["SIGHTLINE_WRITE_FIXTURES"] == "1" else { return }
        var user = SyntheticUser()
        user.rng = SplitMix64(seed: 2026)
        var events: [RecordingEvent] = [.header(RecordingHeader(createdAt: Date(timeIntervalSince1970: 1_790_000_000),
                                                                layout: CalibrationTests.layout, cameraModel: "synthetic", frameRate: 15,
                                                                note: "Synthetic user looking around: built-in, external display, other Mac, desk"))]
        var t = 0.0
        let plan: [(ZoneID, CGPoint, Double)] = [
            (.display(SyntheticUser.builtin), CGPoint(x: 0.5, y: 0.5), 2),
            (.display(SyntheticUser.external), CGPoint(x: 0.3, y: 0.4), 2),
            (.foreign("other-mac"), CGPoint(x: 0.5, y: 0.5), 2),
            (.display(SyntheticUser.builtin), CGPoint(x: 0.8, y: 0.7), 2),
            (.display(SyntheticUser.external), CGPoint(x: 0.7, y: 0.6), 2),
        ]
        for (zone, unit, duration) in plan {
            events.append(.marker(t: t, label: "look at \(zone.rawValue)", zone: zone))
            let end = t + duration
            while t < end {
                t += 1.0 / 15
                events.append(.frame(user.features(zone: zone, unit: unit, t: t)))
            }
        }
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        try FeatureRecording.encode(events).write(to: dir.appendingPathComponent("synthetic-look-around-v1.jsonl"))
    }
}
