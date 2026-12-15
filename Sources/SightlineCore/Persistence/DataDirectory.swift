import Foundation

/// Sightline's data folder (settings, calibration, learned samples, optional diagnostics and recordings).
/// Everything stored is numbers and settings; never images.
///
/// Writes are atomic (write to a temporary file, then rename). A file that fails to decode is renamed
/// aside ("<name>.corrupt-<unix time>") so a bad file never blocks startup and is never silently lost.
public struct DataDirectory: Sendable {
    public let url: URL

    public static let settingsFile = "settings.json"
    public static let calibrationFile = "calibration.json"
    public static let learningFile = "learning.json"
    public static let diagnosticsFile = "diagnostics.jsonl"
    public static let recordingsFolder = "recordings"

    public init(url: URL) {
        self.url = url
    }

    /// ~/Library/Application Support/<bundleID>, created if needed.
    public static func applicationSupport(bundleID: String) throws -> DataDirectory {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = DataDirectory(url: base.appendingPathComponent(bundleID, isDirectory: true))
        try dir.ensureExists()
        return dir
    }

    public func ensureExists() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func fileURL(_ name: String) -> URL { url.appendingPathComponent(name) }

    public enum LoadResult<T> {
        case missing
        case loaded(T)
        /// The file existed but could not be decoded; it was moved to `movedTo`.
        case corrupt(movedTo: URL?, error: String)

        public var value: T? {
            if case .loaded(let v) = self { return v }
            return nil
        }
    }

    public func load<T: Decodable>(_ type: T.Type, from name: String) -> LoadResult<T> {
        let file = fileURL(name)
        guard let data = try? Data(contentsOf: file) else { return .missing }
        do {
            return .loaded(try Self.decoder.decode(T.self, from: data))
        } catch {
            return .corrupt(movedTo: quarantine(name), error: String(describing: error))
        }
    }

    public func save<T: Encodable>(_ value: T, to name: String) throws {
        try ensureExists()
        let data = try Self.encoder.encode(value)
        try data.write(to: fileURL(name), options: .atomic)
    }

    public func remove(_ name: String) {
        try? FileManager.default.removeItem(at: fileURL(name))
    }

    /// Deletes the whole data folder ("Delete all data").
    public func removeAll() throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try ensureExists()
    }

    @discardableResult
    public func quarantine(_ name: String) -> URL? {
        let source = fileURL(name)
        let destination = fileURL("\(name).corrupt-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }

    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }
}
