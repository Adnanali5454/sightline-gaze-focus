import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

/// Developer analysis of real recordings (numbers only), skipped unless SIGHTLINE_CALIBRATION points to a
/// calibration.json and SIGHTLINE_RECORDINGS to a recording (or a folder of them). Replays the recorded raw
/// features through the real pipeline under several classifier variants and scores each against the labels a
/// recording carries for free: the display of every click, and Universal Control periods (input on the other
/// Mac, so the user is most likely looking at its screen).
@Suite("Real recording analysis (optional)")
struct RealRecordingTests {
    struct Variant {
        var name: String
        var options = ClassifierOptions()
        var eyeOn = ClassifierFeatures.eyeQualityOn
        var eyeOff = ClassifierFeatures.eyeQualityOff
        var transform: @Sendable (FaceFeatures) -> FaceFeatures = { $0 }
        /// Zones whose calibration frames are left out.
        var dropZones: Set<ZoneID> = []
    }

    struct Recording {
        var name: String
        var layout: DisplayLayout
        var events: [RecordingEvent]
    }

    struct Frame {
        var t: Timestamp
        var facing: ZoneID?
        var best: ZoneID?
        var offScreen: Bool
        /// Off-screen because the closest zone is a reject zone (keyboard), not because the pose is far from all.
        var offDesk: Bool
        var faceFound: Bool
        var eyes: Bool
        var confidence: Double
    }

    static let otherMac = ZoneID.foreign("other-mac")

    static func loadRecordings(_ path: String) throws -> [Recording] {
        var files: [URL] = []
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else {
            files = [URL(fileURLWithPath: path)]
        }
        return try files.compactMap { url in
            // A recording still being written may end in a partial line: drop it.
            var data = try Data(contentsOf: url)
            if let last = data.lastIndex(of: 0x0A) { data = data[..<(last + 1)] }
            let events = try FeatureRecording.decode(data)
            guard case .header(let header)? = events.first else { return nil }
            return Recording(name: url.lastPathComponent, layout: header.layout, events: events)
        }
    }

    static func loadProfile(_ path: String) throws -> CalibrationProfile {
        struct Store: Decodable { var profiles: [String: CalibrationProfile] }
        let store = try DataDirectory.decoder.decode(Store.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        return try #require(store.profiles.values.first)
    }

    /// Retrains the profile's classifier from its stored frames under `variant`.
    static func profile(_ base: CalibrationProfile, variant: Variant) -> CalibrationProfile? {
        var p = base
        let poses = base.poses.filter { !variant.dropZones.contains($0.zone) }.map { pose -> LabeledPose in
            var q = pose
            q.features = variant.transform(pose.features)
            return q
        }
        guard let model = ScreenClassifierTrainer.fit(poses, options: variant.options) else { return nil }
        p.classifier = model
        return p
    }

    /// Per-frame CSV for offline inspection (numbers only), written when SIGHTLINE_DUMP names a file and the
    /// variant's name matches SIGHTLINE_DUMP_VARIANT.
    static func dump(_ recording: Recording, profile: CalibrationProfile, variant: Variant, to path: String) throws {
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: recording.layout, profile: profile)
        pipeline.eyeQualityOn = variant.eyeOn
        pipeline.eyeQualityOff = variant.eyeOff
        var csv = "t,facing,best,off,offDesk,eyes,conf,yaw,pitch,fw,fx,fy,eyeH,eyeV,open,eq,blink\n"
        for event in recording.events {
            guard case .frame(let raw) = event else { continue }
            let o = pipeline.process(recorded: variant.transform(raw), t: raw.t)
            let f = o.smoothed ?? raw
            let fields: [String] = [String(format: "%.3f", raw.t), label(o.sample.facing, recording.layout), label(o.evidence?.best, recording.layout),
                                    o.sample.offScreen ? "1" : "0", o.evidence?.bestKind == .reject ? "1" : "0",
                                    o.evidence?.featureSet == .full ? "1" : "0", String(format: "%.2f", o.sample.zoneConfidence)]
                + [f.yaw * 180 / .pi, f.pitch * 180 / .pi, raw.faceWidth, raw.faceX, raw.faceY, f.eyeH, f.eyeV, f.eyeOpenness, f.eyeQuality].map { String(format: "%.4f", $0) }
                + [raw.isBlink ? "1" : "0"]
            csv += fields.joined(separator: ",") + "\n"
        }
        try Data(csv.utf8).write(to: URL(fileURLWithPath: path))
    }

    static func replay(_ recording: Recording, profile: CalibrationProfile, variant: Variant) -> [Frame] {
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: recording.layout, profile: profile)
        pipeline.eyeQualityOn = variant.eyeOn
        pipeline.eyeQualityOff = variant.eyeOff
        var out: [Frame] = []
        for event in recording.events {
            let o: PipelineOutput
            switch event {
            case .frame(let f): o = pipeline.process(recorded: variant.transform(f), t: f.t)
            case .noFace(let t): o = pipeline.process(recorded: nil, t: t)
            default: continue
            }
            out.append(Frame(t: o.sample.t, facing: o.sample.facing, best: o.evidence?.best, offScreen: o.sample.offScreen,
                             offDesk: o.evidence?.bestKind == .reject, faceFound: o.sample.faceFound, eyes: o.evidence?.featureSet == .full, confidence: o.sample.zoneConfidence))
        }
        return out
    }

    /// Periods with input on the other Mac, from `remote` events.
    static func remoteIntervals(_ events: [RecordingEvent]) -> [(Timestamp, Timestamp)] {
        var out: [(Timestamp, Timestamp)] = []
        var start: Timestamp?
        var lastT: Timestamp = 0
        for e in events {
            if let t = e.time { lastT = max(lastT, t) }
            guard case .remote(let t, let k, let p) = e else { continue }
            if k || p { if start == nil { start = t } } else if let s = start { out.append((s, t)); start = nil }
        }
        if let s = start { out.append((s, lastT)) }
        return out
    }

    static func label(_ zone: ZoneID?, _ layout: DisplayLayout) -> String {
        guard let zone else { return "none" }
        switch zone {
        case .display(let key): return layout.display(key)?.isBuiltin == true ? "builtin" : "external"
        case .foreign(let id): return id == "other-mac" ? "studio" : id
        }
    }

    struct Score {
        var clicks = 0, clickRight = 0, clickOff = 0, clickWrong = 0
        var remoteFrames = 0, remoteStudio = 0, remoteOff = 0, remoteBuiltin = 0, remoteExternal = 0
        /// Frames just after the pointer crossed to the other Mac (the user is looking at its screen).
        var crossFrames = 0, crossStudio = 0, crossOff = 0
        var localFrames = 0, localOff = 0, localStudio = 0, localDesk = 0
        var switches = 0
        /// Transitions between facing a display and not (off-screen, keyboard, none): flicker.
        var onOffFlips = 0
        var minutes = 0.0
        var eyesOn = 0, faceFrames = 0
        /// Frames facing a display, and those confident enough for the engine to act (≥ 0.7).
        var displayFrames = 0, confidentFrames = 0
        /// Frames while the mouse is moving (the user looks at a screen, not the keyboard) classified as keyboard.
        var mouseFrames = 0, mouseDesk = 0
        /// Frames while typing, classified as keyboard.
        var keyFrames = 0, keyDesk = 0

        var summary: String {
            func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "  -  " : String(format: "%5.1f", 100 * Double(a) / Double(b)) }
            return "clicks \(clicks): right \(pct(clickRight, clicks)) off \(pct(clickOff, clicks)) wrong \(pct(clickWrong, clicks))"
                + " | cross \(crossFrames)f: studio \(pct(crossStudio, crossFrames)) off \(pct(crossOff, crossFrames))"
                + " | remote \(remoteFrames)f: studio \(pct(remoteStudio, remoteFrames)) off \(pct(remoteOff, remoteFrames))"
                + " built \(pct(remoteBuiltin, remoteFrames)) external \(pct(remoteExternal, remoteFrames))"
                + " | local off \(pct(localOff, localFrames)) (desk \(pct(localDesk, localFrames))) studio \(pct(localStudio, localFrames))"
                + " | sw/min \(String(format: "%.1f", Double(switches) / max(minutes, 1e-9)))"
                + " flip/min \(String(format: "%.1f", Double(onOffFlips) / max(minutes, 1e-9)))"
                + " | eyes \(pct(eyesOn, faceFrames))"
                + " | conf≥.7 \(pct(confidentFrames, displayFrames))"
                + " | desk@mouse \(pct(mouseDesk, mouseFrames)) of \(mouseFrames) desk@keys \(pct(keyDesk, keyFrames)) of \(keyFrames)"
        }
    }

    static func score(_ recording: Recording, frames: [Frame]) -> Score {
        var s = Score()
        let layout = recording.layout
        let remote = remoteIntervals(recording.events)
        func inRemote(_ t: Timestamp, settle: Double) -> Bool { remote.contains { t >= $0.0 + settle && t <= $0.1 } }
        func nearRemote(_ t: Timestamp) -> Bool { remote.contains { t >= $0.0 - 1.5 && t <= $0.1 + 1.5 } }
        // Clicks: the majority facing over the 0.5 s before the click.
        for e in recording.events {
            guard case .click(let t, let x, let y) = e, !nearRemote(t),
                  let display = layout.display(containing: CGPoint(x: x, y: y)) else { continue }
            let window = frames.filter { $0.t >= t - 0.5 && $0.t <= t - 0.05 && $0.faceFound }
            guard !window.isEmpty else { continue }
            s.clicks += 1
            let right = window.filter { $0.facing == .display(display.key) }.count
            let off = window.filter { $0.offScreen || $0.facing == nil }.count
            if right * 2 > window.count { s.clickRight += 1 } else if off * 2 > window.count { s.clickOff += 1 } else { s.clickWrong += 1 }
        }
        let mouseTimes = recording.events.compactMap { e -> Timestamp? in if case .mouse(let t) = e { return t } else { return nil } }
        let keyTimes = recording.events.compactMap { e -> Timestamp? in if case .key(let t) = e { return t } else { return nil } }
        func near(_ times: [Timestamp], _ t: Timestamp, _ w: Double) -> Bool {
            // times are sorted: binary search for the first ≥ t - w.
            var lo = 0, hi = times.count
            while lo < hi { let mid = (lo + hi) / 2; if times[mid] < t - w { lo = mid + 1 } else { hi = mid } }
            return lo < times.count && times[lo] <= t + w
        }
        var last: ZoneID?
        var lastOn: Bool?
        for f in frames where f.faceFound {
            let on: Bool = { if case .display? = f.facing, !f.offScreen { return true } else { return false } }()
            if let l = lastOn, l != on { s.onOffFlips += 1 }
            lastOn = on
            if near(mouseTimes, f.t, 0.25) { s.mouseFrames += 1; if f.offDesk && f.offScreen { s.mouseDesk += 1 } }
            if near(keyTimes, f.t, 0.25) { s.keyFrames += 1; if f.offDesk && f.offScreen { s.keyDesk += 1 } }
            if remote.contains(where: { f.t >= $0.0 + 0.2 && f.t <= min($0.0 + 2.5, $0.1) }) {
                s.crossFrames += 1
                if f.facing == otherMac { s.crossStudio += 1 } else if f.offScreen || f.facing == nil { s.crossOff += 1 }
            }
            s.faceFrames += 1
            if f.eyes { s.eyesOn += 1 }
            if case .display? = f.facing {
                s.displayFrames += 1
                if f.confidence >= 0.7 { s.confidentFrames += 1 }
            }
            if inRemote(f.t, settle: 1.0) {
                s.remoteFrames += 1
                switch label(f.facing, layout) {
                case "studio": s.remoteStudio += 1
                case "builtin": s.remoteBuiltin += 1
                case "external": s.remoteExternal += 1
                default: s.remoteOff += 1
                }
            } else if !nearRemote(f.t) {
                s.localFrames += 1
                if f.offScreen || f.facing == nil { s.localOff += 1; if f.offDesk { s.localDesk += 1 } }
                if f.facing == otherMac { s.localStudio += 1 }
            }
            if let z = f.facing {
                if let l = last, l != z { s.switches += 1 }
                last = z
            }
        }
        if let a = frames.first?.t, let b = frames.last?.t { s.minutes = (b - a) / 60 }
        return s
    }

    /// Posture-invariant head features: the point the head points at on the camera plane, in face widths.
    /// `c` weights the camera-to-face ray (0 = ignore where the face is in the image), `hfov` in degrees.
    static func geometric(c: Double, hfov: Double, eyesScaled: Bool) -> @Sendable (FaceFeatures) -> FaceFeatures {
        let tx = tan(hfov / 2 * .pi / 180), ty = tx * 9 / 16
        return { f in
            var g = f
            let fw = max(f.faceWidth, 0.05)
            let rx = (f.faceX - 0.5) * 2 * tx, ry = (f.faceY - 0.5) * 2 * ty
            g.yaw = (c * rx + tan(f.yaw)) / fw * 0.31
            g.pitch = (c * ry + tan(f.pitch)) / fw * 0.31
            if eyesScaled { g.eyeH = f.eyeH / fw * 0.31; g.eyeV = f.eyeV / fw * 0.31 }
            g.faceX = 0.5
            g.faceY = 0.5
            return g
        }
    }

    static let variants: [Variant] = {
        var v: [Variant] = []
        if let spec = ProcessInfo.processInfo.environment["SIGHTLINE_VARIANTS"], spec == "tune" {
            let noPos: @Sendable (FaceFeatures) -> FaceFeatures = { var f = $0; f.faceX = 0.5; f.faceY = 0.5; return f }
            let noPosNoOpen: @Sendable (FaceFeatures) -> FaceFeatures = { var f = $0; f.faceX = 0.5; f.faceY = 0.5; f.eyeOpenness = 0.3; return f }
            for (openName, transform) in [("open", noPos), ("noOpen", noPosNoOpen)] {
                for spread in [1.0, 2.0, 4.0] {
                    for (offName, scale, level) in [("off1.25", 1.25, 0.99), ("off1.5", 1.5, 0.995), ("off2", 2.0, 0.999)] {
                        for (eyeName, on, off) in [("e.5", 0.5, 0.5), ("e.5/.4", 0.5, 0.4)] {
                            var x = Variant(name: "\(openName) s\(Int(spread)) \(offName) \(eyeName)")
                            x.transform = transform
                            x.options.otherComputerSpread = spread
                            x.options.otherComputerMinimumHeadSD = spread > 1 ? 6 * .pi / 180 : 0
                            x.options.offScreenQuantileScale = scale
                            x.options.offScreenLevel = level
                            x.eyeOn = on
                            x.eyeOff = off
                            v.append(x)
                        }
                    }
                }
            }
            return v
        }
        if let spec = ProcessInfo.processInfo.environment["SIGHTLINE_VARIANTS"], spec == "geometric" {
            for c in [0.0, 1.0, 2.0] {
                for hfov in [55.0, 70.0] {
                    for eyes in [false, true] {
                        var g = Variant(name: "geo c\(Int(c)) f\(Int(hfov))\(eyes ? " e" : "")")
                        g.transform = geometric(c: c, hfov: hfov, eyesScaled: eyes)
                        v.append(g)
                    }
                }
            }
            var noPos = Variant(name: "noPosition")
            noPos.transform = { var f = $0; f.faceX = 0.5; f.faceY = 0.5; return f }
            v.append(noPos)
            return v
        }
        v.append(Variant(name: "current"))
        var keepStray = Variant(name: "keepStrayDesk")
        keepStray.options.rejectTargetTolerance = .infinity
        v.append(keepStray)
        var noDesk = Variant(name: "noDeskZone")
        noDesk.dropZones = [.foreign("desk")]
        v.append(noDesk)
        var eyes = Variant(name: "eyes.35/.25")
        eyes.eyeOn = 0.35
        eyes.eyeOff = 0.25
        v.append(eyes)
        var spread1 = Variant(name: "studioSpread1")
        spread1.options.otherComputerSpread = 1
        spread1.options.otherComputerMinimumHeadSD = 0
        v.append(spread1)
        var wide = Variant(name: "wideOff")
        wide.options.offScreenQuantileScale = 2
        wide.options.offScreenLevel = 0.999
        v.append(wide)
        return v
    }()

    struct EngineScore {
        var minutes = 0.0
        var commands = 0
        /// Commands issued while the user was typing (a key within the last 2 s).
        var duringTyping = 0
        /// A command followed within 3 s by a command to a different display.
        var reversals = 0
        /// Clicks on a display other than the one clicked before: Sightline had focused it already, or not.
        var switchClicks = 0, anticipated = 0
        /// Clicks on the display focused by Sightline's last command within 5 s, when a different display was clicked
        /// before that command (a switch the user confirmed), and clicks elsewhere right after a command (overruled).
        var confirmed = 0, overruled = 0

        var summary: String {
            func per(_ a: Int) -> String { String(format: "%.1f", Double(a) / max(minutes, 1e-9)) }
            return "cmd/min \(per(commands)) typing \(duringTyping) reversals \(reversals) | switch clicks \(switchClicks): anticipated \(anticipated)"
                + " | confirmed \(confirmed) overruled \(overruled)"
        }
    }

    /// Replays the pipeline and the real decision engine against the recorded activity: keys, mouse, clicks and
    /// Universal Control. Focus follows every click and every command (after 0.3 s), as it would live.
    static func engine(_ rec: Recording, profile: CalibrationProfile, variant: Variant) -> EngineScore {
        var s = EngineScore()
        var pipeline = GazePipeline(settings: SightlineSettings(), layout: rec.layout, profile: profile)
        pipeline.eyeQualityOn = variant.eyeOn
        pipeline.eyeQualityOff = variant.eyeOff
        var engine = FocusDecisionEngine()
        var activity = ActivitySnapshot()
        var focused: DisplayKey?
        var pending: (due: Timestamp, command: FocusCommand)?
        var feedback: ExecutionFeedback?
        var lastCommand: (t: Timestamp, display: DisplayKey, previous: DisplayKey?)?
        var lastClickDisplay: DisplayKey?
        var first: Timestamp?, lastT: Timestamp = 0
        for event in rec.events {
            guard let t = event.time else { continue }
            if first == nil { first = t }
            lastT = t
            if let p = pending, p.due <= t {
                if case .focusDisplay(let d, _) = p.command { focused = d }
                feedback = ExecutionFeedback(command: p.command, succeeded: true, finishedAt: p.due)
                pending = nil
            }
            switch event {
            case .key(let k):
                activity.lastKeyActivity = k
            case .mouse(let m):
                activity.lastUserMouseActivity = m
            case .remote(let r, let k, let p):
                activity.remoteInput = RemoteInputState(keyboardRemote: k, pointerRemote: p, changedAt: r)
            case .focus(_, let d):
                if focused == nil { focused = d }
            case .click(let c, let x, let y):
                activity.lastUserClick = c
                activity.lastUserMouseActivity = c
                guard let d = rec.layout.display(containing: CGPoint(x: x, y: y))?.key, !activity.remoteInput.isRemote else { continue }
                if let previous = lastClickDisplay, previous != d {
                    s.switchClicks += 1
                    if focused == d { s.anticipated += 1 }
                }
                if let cmd = lastCommand, c - cmd.t < 5 {
                    if d == cmd.display, cmd.previous != d { s.confirmed += 1 } else if d != cmd.display { s.overruled += 1 }
                    lastCommand = nil
                }
                lastClickDisplay = d
                focused = d
            case .frame, .noFace:
                let out: PipelineOutput
                if case .frame(let raw) = event { out = pipeline.process(recorded: variant.transform(raw), t: t) } else { out = pipeline.process(recorded: nil, t: t) }
                let d = engine.step(EngineInput(now: t, gaze: out.sample, activity: activity, focus: FocusSnapshot(focusedDisplay: focused),
                                                feedback: feedback))
                feedback = nil
                if let command = d.command, case .focusDisplay(let target, _) = command {
                    s.commands += 1
                    if let k = activity.lastKeyActivity, t - k < 2 { s.duringTyping += 1 }
                    if let cmd = lastCommand, t - cmd.t < 3, cmd.display != target { s.reversals += 1 }
                    lastCommand = (t, target, focused)
                    pending = (t + 0.3, command)
                }
            default:
                continue
            }
        }
        s.minutes = (lastT - (first ?? lastT)) / 60
        return s
    }

    struct OnlineScore {
        var clicks = 0, right = 0, off = 0, wrong = 0, taught = 0, refits = 0
        var summary: String {
            func pct(_ a: Int) -> String { clicks == 0 ? "  -  " : String(format: "%5.1f", 100 * Double(a) / Double(clicks)) }
            return "clicks \(clicks): right \(pct(right)) off \(pct(off)) wrong \(pct(wrong)) | taught \(taught) refits \(refits)"
        }
    }

    /// Replays with online click learning, as the app runs it: clicks teach the classifier through `gate` and the
    /// classifier is refit every `refitEvery` taught clicks; each click is scored with the classifier in use just
    /// before it (prequential evaluation), so learning only helps later clicks.
    static func online(_ recs: [Recording], base: CalibrationProfile, variant: Variant, gate: ClickLearner.ClassifierGate,
                       refitEvery: Int, split: Double? = nil) -> (OnlineScore, OnlineScore) {
        var early = OnlineScore(), late = OnlineScore()
        guard let profile = profile(base, variant: variant) else { return (early, late) }
        var learner = ClickLearner()
        learner.classifierGate = gate
        var taughtSinceRefit = 0
        var model = profile.classifier
        for rec in recs {
            var pipeline = GazePipeline(settings: SightlineSettings(), layout: rec.layout, profile: profile)
            pipeline.update(classifier: model)
            pipeline.eyeQualityOn = variant.eyeOn
            pipeline.eyeQualityOff = variant.eyeOff
            var history = FeatureHistory()
            var frames: [Frame] = []
            let remote = remoteIntervals(rec.events)
            let start = rec.events.compactMap(\.time).min() ?? 0, end = rec.events.compactMap(\.time).max() ?? 0
            let splitTime = split.map { start + $0 * (end - start) }
            for event in rec.events {
                switch event {
                case .frame(let raw):
                    let f = variant.transform(raw)
                    let o = pipeline.process(recorded: f, t: f.t)
                    history.append(o.smoothed ?? f)
                    frames.append(Frame(t: f.t, facing: o.sample.facing, best: o.evidence?.best, offScreen: o.sample.offScreen,
                                        offDesk: o.evidence?.bestKind == .reject, faceFound: true, eyes: o.evidence?.featureSet == .full,
                                        confidence: o.sample.zoneConfidence))
                case .noFace(let t):
                    _ = pipeline.process(recorded: nil, t: t)
                case .click(let t, let x, let y):
                    guard !remote.contains(where: { t >= $0.0 - 1.5 && t <= $0.1 + 1.5 }),
                          let display = rec.layout.display(containing: CGPoint(x: x, y: y)) else { continue }
                    let window = frames.suffix(40).filter { $0.t >= t - 0.5 && $0.t <= t - 0.05 }
                    if !window.isEmpty {
                        let isLate = splitTime.map { t >= $0 } ?? false
                        var s = isLate ? late : early
                        s.clicks += 1
                        let right = window.filter { $0.facing == .display(display.key) }.count
                        let off = window.filter { $0.offScreen || $0.facing == nil }.count
                        if right * 2 > window.count { s.right += 1 } else if off * 2 > window.count { s.off += 1 } else { s.wrong += 1 }
                        if isLate { late = s } else { early = s }
                    }
                    let p = pipeline
                    guard let result = learner.learn(click: ClickEvent(t: t, location: CGPoint(x: x, y: y)), history: history,
                                                     layout: rec.layout, classifier: p.classifier,
                                                     gazeModel: { p.gazeModel(for: $0) }, date: Date()) else { continue }
                    if result.taughtClassifier {
                        early.taught += 1
                        taughtSinceRefit += 1
                        if taughtSinceRefit >= refitEvery, let m = ScreenClassifierTrainer.fit(profile.poses + learner.state.samples, options: variant.options) {
                            taughtSinceRefit = 0
                            model = m
                            pipeline.update(classifier: m)
                            early.refits += 1
                        }
                    }
                default:
                    continue
                }
            }
        }
        return (early, late)
    }

    @Test func analyzeRealRecordings() throws {
        let env = ProcessInfo.processInfo.environment
        guard let calibration = env["SIGHTLINE_CALIBRATION"], let recordings = env["SIGHTLINE_RECORDINGS"] else { return }
        let base = try Self.loadProfile(calibration)
        let recs = try Self.loadRecordings(recordings)
        for rec in recs {
            let remote = Self.remoteIntervals(rec.events)
            print("REC \(rec.name): \(rec.events.count) events, remote periods \(remote.count) totalling \(String(format: "%.0f", remote.reduce(0) { $0 + $1.1 - $1.0 })) s")
        }
        if env["SIGHTLINE_VARIANTS"] == "online" {
            let variant = Variant(name: "current")
            for gate in [ClickLearner.ClassifierGate.none, .agreeing, .notContradicted, .any] {
                for every in [5, 10, 25] where gate != .none || every == 5 {
                    let (a, b) = Self.online(recs, base: base, variant: variant, gate: gate, refitEvery: every, split: 0.5)
                    print("VAR online \(gate.rawValue) every \(every): first half \(a.summary) || second half \(b.summary)")
                }
            }
            return
        }
        for variant in Self.variants {
            guard let profile = Self.profile(base, variant: variant) else { print("VAR \(variant.name): fit failed"); continue }
            var total = Score()
            if let path = env["SIGHTLINE_DUMP"], env["SIGHTLINE_DUMP_VARIANT"] == variant.name, let rec = recs.last {
                try Self.dump(rec, profile: profile, variant: variant, to: path)
            }
            for rec in recs {
                let s = Self.score(rec, frames: Self.replay(rec, profile: profile, variant: variant))
                total.clicks += s.clicks; total.clickRight += s.clickRight; total.clickOff += s.clickOff; total.clickWrong += s.clickWrong
                total.crossFrames += s.crossFrames; total.crossStudio += s.crossStudio; total.crossOff += s.crossOff
                total.remoteFrames += s.remoteFrames; total.remoteStudio += s.remoteStudio; total.remoteOff += s.remoteOff
                total.remoteBuiltin += s.remoteBuiltin; total.remoteExternal += s.remoteExternal
                total.localFrames += s.localFrames; total.localOff += s.localOff; total.localStudio += s.localStudio
                total.localDesk += s.localDesk
                total.switches += s.switches; total.minutes += s.minutes; total.onOffFlips += s.onOffFlips
                total.eyesOn += s.eyesOn; total.faceFrames += s.faceFrames
                total.displayFrames += s.displayFrames; total.confidentFrames += s.confidentFrames
                total.mouseFrames += s.mouseFrames; total.mouseDesk += s.mouseDesk; total.keyFrames += s.keyFrames; total.keyDesk += s.keyDesk
            }
            print("VAR \(variant.name.padding(toLength: 24, withPad: " ", startingAt: 0)) \(total.summary)")
            var e = EngineScore()
            for rec in recs {
                let x = Self.engine(rec, profile: profile, variant: variant)
                e.minutes += x.minutes; e.commands += x.commands; e.duringTyping += x.duringTyping; e.reversals += x.reversals
                e.switchClicks += x.switchClicks; e.anticipated += x.anticipated; e.confirmed += x.confirmed; e.overruled += x.overruled
            }
            print("ENG \(variant.name.padding(toLength: 24, withPad: " ", startingAt: 0)) \(e.summary)")
        }
    }
}
