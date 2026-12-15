import Foundation

/// Something the user can look at that Sightline recognizes.
///
/// - `display`: one of this Mac's displays. Looking at it can move focus there.
/// - `foreign`: a calibrated area that is NOT this Mac's display (for example the other Mac's monitor
///   driven through Universal Control). Sightline recognizes it so that looking there is never mistaken for
///   the nearest local display, and never moves local focus or the pointer because of it.
public enum ZoneID: Hashable, Sendable, Comparable, CustomStringConvertible {
    case display(DisplayKey)
    case foreign(String)

    public var displayKey: DisplayKey? {
        if case .display(let key) = self { return key }
        return nil
    }

    public var isForeign: Bool {
        if case .foreign = self { return true }
        return false
    }

    /// Stable string form, also used as the JSON representation: "display:<uuid>" or "foreign:<id>".
    public var rawValue: String {
        switch self {
        case .display(let key): return "display:\(key.uuid)"
        case .foreign(let id): return "foreign:\(id)"
        }
    }

    public init?(rawValue: String) {
        if rawValue.hasPrefix("display:") {
            self = .display(DisplayKey(String(rawValue.dropFirst("display:".count))))
        } else if rawValue.hasPrefix("foreign:") {
            self = .foreign(String(rawValue.dropFirst("foreign:".count)))
        } else {
            return nil
        }
    }

    public var description: String { rawValue }

    public static func < (a: ZoneID, b: ZoneID) -> Bool { a.rawValue < b.rawValue }
}

extension ZoneID: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let zone = ZoneID(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid zone id \(raw)")
        }
        self = zone
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension ZoneID: CodingKeyRepresentable {
    public var codingKey: any CodingKey { ZoneCodingKey(stringValue: rawValue) }

    public init?<T: CodingKey>(codingKey: T) { self.init(rawValue: codingKey.stringValue) }

    private struct ZoneCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}
