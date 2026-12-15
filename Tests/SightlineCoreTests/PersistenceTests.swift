import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Persistence")
struct PersistenceTests {
    func temporaryDirectory() throws -> DataDirectory {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sightline-tests-\(UUID().uuidString)")
        let dir = DataDirectory(url: url)
        try dir.ensureExists()
        return dir
    }

    @Test func savesAndLoadsAtomically() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir.url) }
        var settings = SightlineSettings()
        settings.screenDwell = 0.5
        try dir.save(settings, to: DataDirectory.settingsFile)
        #expect(dir.load(SightlineSettings.self, from: DataDirectory.settingsFile).value == settings)
        guard case .missing = dir.load(SightlineSettings.self, from: "nope.json") else {
            Issue.record("expected missing")
            return
        }
    }

    @Test func corruptFileIsQuarantinedNotLost() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir.url) }
        try Data("{not json".utf8).write(to: dir.fileURL(DataDirectory.calibrationFile))
        let result = dir.load(SightlineSettings.self, from: DataDirectory.calibrationFile)
        guard case .corrupt(let moved, _) = result, let moved else {
            Issue.record("expected a quarantined corrupt file")
            return
        }
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(!FileManager.default.fileExists(atPath: dir.fileURL(DataDirectory.calibrationFile).path))
    }

    @Test func removeAllDeletesEverythingButKeepsTheFolder() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir.url) }
        try dir.save(SightlineSettings(), to: DataDirectory.settingsFile)
        try dir.removeAll()
        #expect(FileManager.default.fileExists(atPath: dir.url.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.url.path).isEmpty)
    }

    @Test func recordingRoundTripsAsJSONLinesWithNumbersOnly() throws {
        let layout = DisplayLayout(displays: [DisplayDescriptor(key: DisplayKey("A"), displayID: 1, name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1800, height: 1169), isMain: true)], separateSpaces: false)
        let events: [RecordingEvent] = [
            .header(RecordingHeader(createdAt: Date(timeIntervalSince1970: 1_790_000_000), layout: layout, cameraModel: "FaceTime HD Camera", frameRate: 15)),
            .frame(FaceFeatures(t: 10, yaw: 0.1, pitch: -0.05)),
            .noFace(t: 10.07),
            .key(t: 10.1),
            .mouse(t: 10.2),
            .click(t: 10.3, x: 400, y: 300),
            .focus(t: 10.4, display: DisplayKey("A")),
            .marker(t: 10.5, label: "looking at the other Mac", zone: .foreign("other-mac")),
        ]
        let data = try FeatureRecording.encode(events)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.split(separator: "\n").count == events.count)
        #expect(try FeatureRecording.decode(data) == events)
        #expect(events.compactMap(\.time).count == events.count - 1)
    }
}
