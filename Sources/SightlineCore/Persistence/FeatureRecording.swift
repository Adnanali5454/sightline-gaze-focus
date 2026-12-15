import CoreGraphics
import Foundation

/// A numbers-only recording of what Sightline saw and what the user did, as JSON Lines. Used for replay
/// tests (Tests/SightlineCoreTests/Fixtures) and for diagnosing misfires. Contains no images, no key codes
/// or characters, and no window titles.
public enum RecordingEvent: Codable, Sendable, Equatable {
    case header(RecordingHeader)
    /// Raw (unsmoothed) features of the tracked face.
    case frame(FaceFeatures)
    case noFace(t: Timestamp)
    /// A key press happened (timestamp only).
    case key(t: Timestamp)
    /// The user moved/scrolled the mouse or trackpad (timestamp only).
    case mouse(t: Timestamp)
    /// The user clicked at a desktop-space point.
    case click(t: Timestamp, x: Double, y: Double)
    /// Keyboard focus is on this display (ground truth while recording).
    case focus(t: Timestamp, display: DisplayKey?)
    /// A labelled moment, e.g. "looking at left monitor" during a guided recording.
    case marker(t: Timestamp, label: String, zone: ZoneID?)
    /// Universal Control routed the keyboard and/or pointer to another Mac (or back).
    case remote(t: Timestamp, keyboard: Bool, pointer: Bool)

    public var time: Timestamp? {
        switch self {
        case .header: return nil
        case .frame(let f): return f.t
        case .noFace(let t), .key(let t), .mouse(let t): return t
        case .click(let t, _, _), .focus(let t, _), .marker(let t, _, _), .remote(let t, _, _): return t
        }
    }
}

public struct RecordingHeader: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public var schemaVersion: Int
    public var createdAt: Date
    public var layout: DisplayLayout
    public var cameraModel: String
    public var frameRate: Double
    public var note: String

    public init(schemaVersion: Int = RecordingHeader.currentVersion, createdAt: Date, layout: DisplayLayout,
                cameraModel: String, frameRate: Double, note: String = "") {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.layout = layout
        self.cameraModel = cameraModel
        self.frameRate = frameRate
        self.note = note
    }
}

public enum FeatureRecording {
    /// Encodes events as JSON Lines (one compact JSON object per line).
    public static func encode(_ events: [RecordingEvent]) throws -> Data {
        let encoder = DataDirectory.encoder
        var out = Data()
        for event in events {
            out.append(try encoder.encode(event))
            out.append(0x0A)
        }
        return out
    }

    /// Decodes JSON Lines; blank lines are skipped, a malformed line is an error (fixtures must be exact).
    public static func decode(_ data: Data) throws -> [RecordingEvent] {
        let decoder = DataDirectory.decoder
        return try data.split(separator: 0x0A, omittingEmptySubsequences: true).map {
            try decoder.decode(RecordingEvent.self, from: Data($0))
        }
    }
}
