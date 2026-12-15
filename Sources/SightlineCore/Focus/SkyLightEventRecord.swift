import CoreGraphics
import Foundation

/// Byte layout of the synthesized window-server event record used by the private focus fallback, following AltTab's
/// recipe as of September 2026 (research focus-16). Pure data: the private calls that consume it are resolved at
/// runtime in the platform's FocusPrivateSymbols.swift.
///
/// The record makes the target window key after `_SLPSSetFrontProcessWithOptions` brought its process to the front
/// (measured by AltTab on 26.5: the front-process call alone does not make the window key; this event does).
public enum SkyLightEventRecord {
    /// Zero-filled buffer size. The record itself is 0xf8 bytes, but the window server reads past it: a 0xf8-byte
    /// buffer caused SIGABRT on macOS 14.7.4 and later.
    public static let bufferSize = 0x100
    /// Record length, stored at offset 0x04.
    public static let recordLength: UInt8 = 0xf8
    /// Event type at offset 0x08: 1 = left mouse down (the only event posted).
    public static let leftMouseDown: UInt8 = 0x01
    /// Flag stored at offset 0x3a.
    public static let flag: UInt8 = 0x10
    /// `_SLPSSetFrontProcessWithOptions` mode kCPSUserGenerated; with a window id it raises only that window.
    public static let userGeneratedMode: UInt32 = 0x200
    /// Window-relative click location, far outside any window, so nothing inside the window is clicked. NaN or (0, 0)
    /// got sanitized onto window content (AltTab #5381); a point just outside the frame hit the resize region on
    /// macOS 27 (#5900).
    public static let windowRelativePoint = CGPoint(x: 300_000, y: 300_000)

    /// Byte offsets inside the record.
    public static let lengthOffset = 0x04
    public static let typeOffset = 0x08
    public static let pointOffset = 0x20
    public static let flagOffset = 0x3a
    public static let windowIDOffset = 0x3c

    /// The zero-filled 0x100-byte buffer for a left-mouse-down record aimed at `windowID`: length 0xf8 at 0x04, type
    /// at 0x08, the window-relative point as two little-endian Float64 at 0x20, flag 0x10 at 0x3a, and the window id
    /// as a little-endian UInt32 at 0x3c.
    public static func mouseDownRecord(windowID: UInt32) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: bufferSize)
        bytes[lengthOffset] = recordLength
        bytes[typeOffset] = leftMouseDown
        write(Double(windowRelativePoint.x).bitPattern, at: pointOffset, into: &bytes)
        write(Double(windowRelativePoint.y).bitPattern, at: pointOffset + 8, into: &bytes)
        bytes[flagOffset] = flag
        write(UInt64(windowID), at: windowIDOffset, byteCount: 4, into: &bytes)
        return bytes
    }

    private static func write(_ value: UInt64, at offset: Int, byteCount: Int = 8, into bytes: inout [UInt8]) {
        for i in 0..<byteCount {
            bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(i)))
        }
    }
}

/// Decodes CoreGraphics display query results, which use sentinels instead of failing (research displays-4).
public enum CGDisplayValue {
    /// A `boolean_t` predicate such as CGDisplayIsBuiltin: 1 is true, 0 is false, and anything else (-1 for a display
    /// id that just went away) is nil, meaning "display gone". Testing `!= 0` would treat a vanished display as true.
    public static func flag(_ raw: Int32) -> Bool? {
        switch raw {
        case 1: return true
        case 0: return false
        default: return nil
        }
    }

    /// A UInt32 getter such as CGDisplayVendorNumber: 0xFFFFFFFF means the display id is invalid.
    public static func number(_ raw: UInt32) -> UInt32? {
        raw == UInt32.max ? nil : raw
    }

    /// CGDisplayMirrorsDisplay: `.some(nil)` when the display mirrors nothing, `.some(id)` for the display it mirrors,
    /// and nil when the display id is invalid (0xFFFFFFFF).
    public static func mirrorSource(_ raw: UInt32) -> UInt32?? {
        if raw == UInt32.max { return nil }
        return .some(raw == 0 ? nil : raw)
    }
}
