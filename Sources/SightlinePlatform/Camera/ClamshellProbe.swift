import Foundation
import IOKit

/// Reads whether a laptop's lid is closed, to explain why the built-in camera is suspended or missing.
///
/// Uses the IOPMrootDomain property AppleClamshellState, documented in IOKit's pwr_mgt/IOPM.h ("true ==
/// clamshell is closed, false == open, not present == no clamshell on this hardware"). Public IOKit calls
/// only; no entitlement or prompt.
enum ClamshellProbe {
    /// true = lid closed, false = open, nil = no lid (desktop Mac) or unreadable.
    static func isLidClosed() -> Bool? {
        // VERIFY: which signals fire on this M3 Pro / macOS 27 when the lid closes with an external display
        // attached (built-in camera isSuspended, disappearing from discovery, AppleClamshellState), and how fast.
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        return (value as? NSNumber)?.boolValue
    }
}
