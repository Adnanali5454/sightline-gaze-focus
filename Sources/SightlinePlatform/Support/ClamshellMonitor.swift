import Foundation
import IOKit
import IOKit.pwr_mgt

/// Whether the laptop lid is closed (clamshell mode). With the lid closed the built-in camera is unavailable,
/// so the camera layer asks the user to pick another camera, and the built-in display leaves the topology.
///
/// Reads the documented IOPMrootDomain properties `AppleClamshellState` and `AppleClamshellCausesSleep`
/// (IOPM.h) on demand; no entitlement or permission is needed. Re-read on display reconfiguration and wake:
/// closing the lid always reconfigures the displays. Any thread; about 10 µs.
public enum ClamshellMonitor {
    /// Lid state as reported by power management.
    public struct State: Sendable, Equatable {
        /// True = closed, false = open, nil = this Mac has no lid or the value is unreadable.
        public var lidClosed: Bool?
        /// False when closing the lid does not sleep the Mac (external display, power and input attached).
        public var closingCausesSleep: Bool?

        public init(lidClosed: Bool?, closingCausesSleep: Bool?) {
            self.lidClosed = lidClosed
            self.closingCausesSleep = closingCausesSleep
        }
    }

    /// Reads the lid state now.
    public static func read() -> State {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return State(lidClosed: nil, closingCausesSleep: nil) }
        defer { IOObjectRelease(service) }
        return State(lidClosed: boolProperty(kAppleClamshellStateKey, of: service),
                     closingCausesSleep: boolProperty(kAppleClamshellCausesSleepKey, of: service))
    }

    /// True when the lid is closed, false when open, nil when there is no lid or it cannot be read.
    public static func isLidClosed() -> Bool? {
        read().lidClosed
    }

    private static func boolProperty(_ key: String, of service: io_service_t) -> Bool? {
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        return (value as? NSNumber)?.boolValue
    }
}
