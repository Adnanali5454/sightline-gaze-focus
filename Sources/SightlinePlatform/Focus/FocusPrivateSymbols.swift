import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import os
import SightlineCore

/// Every private or undocumented symbol the focus module uses, resolved at runtime with dlsym and never linked, so a
/// symbol that disappears in a macOS update disables one feature instead of preventing launch. This is the only file
/// in the module that touches private symbols; each one is optional and callers degrade when it is missing.
public enum FocusPrivateSymbols {
    typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    typealias SetFrontProcessWithOptionsFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    typealias PostEventRecordToFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError

    static let hiServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices"
    static let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"

    // VERIFY: exported by HIServices on macOS 27.0 (26A428). Maps an AXWindow element to its CGWindowID. For descendant
    // elements it returns the containing window's id (AltTab #5849), so call it only on role AXWindow; Finder's desktop
    // element yields 0.
    static let axUIElementGetWindow: AXUIElementGetWindowFn? = resolve("_AXUIElementGetWindow", in: hiServicesPath)

    // VERIFY: deprecated Carbon call (unavailable in Swift), present in HIServices on 27.0. Needed for a
    // ProcessSerialNumber to pass to the SkyLight calls below.
    static let getProcessForPID: GetProcessForPIDFn? = resolve("GetProcessForPID", in: hiServicesPath)

    // VERIFY: SkyLight private call used by AltTab, yabai and Amethyst. With a window id and kCPSUserGenerated it brings
    // the process to the front raising only that window.
    static let slpsSetFrontProcessWithOptions: SetFrontProcessWithOptionsFn? =
        resolve("_SLPSSetFrontProcessWithOptions", in: skyLightPath)

    // VERIFY: SkyLight private call; posts the synthesized event record that makes the window key.
    static let slpsPostEventRecordTo: PostEventRecordToFn? = resolve("SLPSPostEventRecordTo", in: skyLightPath)

    /// Which private symbols resolved on this system, for the launch log and diagnostics.
    public static var availability: [String: Bool] {
        [
            "_AXUIElementGetWindow": axUIElementGetWindow != nil,
            "GetProcessForPID": getProcessForPID != nil,
            "_SLPSSetFrontProcessWithOptions": slpsSetFrontProcessWithOptions != nil,
            "SLPSPostEventRecordTo": slpsPostEventRecordTo != nil,
        ]
    }

    /// Whether the private focus backend has every symbol it needs.
    public static var skyLightFocusAvailable: Bool {
        getProcessForPID != nil && slpsSetFrontProcessWithOptions != nil && slpsPostEventRecordTo != nil
    }

    /// Logs which symbols resolved (research focus M8: regression watch after macOS updates).
    public static func logAvailability() {
        let summary = availability.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value ? "yes" : "MISSING")" }
            .joined(separator: " ")
        Log.focus.info("private symbols: \(summary, privacy: .public)")
    }

    private static func resolve<T>(_ name: String, in path: String) -> T? {
        // The framework is normally loaded already; RTLD_NOLOAD avoids loading anything new, RTLD_DEFAULT is the
        // fallback if the path ever moves.
        let handle = dlopen(path, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(path, RTLD_LAZY)
        guard let symbol = handle.flatMap({ dlsym($0, name) }) ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else {
            return nil
        }
        return unsafeBitCast(symbol, to: T.self)
    }

    /// CGWindowID of an AXWindow element: nil when the symbol is missing, the call fails, or the id is 0.
    /// Call on the AX executor thread.
    static func windowID(of window: AXUIElement) -> CGWindowID? {
        guard let getWindow = axUIElementGetWindow else { return nil }
        var id: CGWindowID = 0
        guard getWindow(window, &id) == .success, id != 0 else { return nil }
        return id
    }

    /// Outcome of the private focus call sequence.
    enum SkyLightFocusOutcome: Sendable, Equatable {
        case posted
        /// A symbol is missing on this macOS version.
        case unavailable
        /// The crash guard disabled the backend after a previous run died inside it.
        case disabled
        case failed(String)
    }

    /// Brings `windowID` of `pid` to the front and makes it key, exactly per AltTab's recipe (research focus-16):
    /// GetProcessForPID, then `_SLPSSetFrontProcessWithOptions(psn, wid, kCPSUserGenerated 0x200)`, then one
    /// left-mouse-down event record (see `SkyLightEventRecord`) via `SLPSPostEventRecordTo`. The caller raises the
    /// window with AXRaise afterwards. Guarded by `PrivateFocusGuard`. Call on the AX executor thread.
    static func skyLightFocus(pid: pid_t, windowID: CGWindowID) -> SkyLightFocusOutcome {
        guard let getPSN = getProcessForPID, let setFront = slpsSetFrontProcessWithOptions,
              let postRecord = slpsPostEventRecordTo else { return .unavailable }
        guard !PrivateFocusGuard.isDisabled else { return .disabled }
        guard windowID != 0 else { return .failed("no window id") }
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        let status = getPSN(pid, &psn)
        guard status == 0 else { return .failed("GetProcessForPID \(status)") }

        PrivateFocusGuard.begin()
        defer { PrivateFocusGuard.end() }
        let front = setFront(&psn, windowID, SkyLightEventRecord.userGeneratedMode)
        guard front == .success else { return .failed("SLPSSetFrontProcessWithOptions \(front.rawValue)") }
        var record = SkyLightEventRecord.mouseDownRecord(windowID: windowID)
        let posted = record.withUnsafeMutableBufferPointer { buffer -> CGError in
            guard let base = buffer.baseAddress else { return .failure }
            return postRecord(&psn, base)
        }
        guard posted == .success else { return .failed("SLPSPostEventRecordTo \(posted.rawValue)") }
        return .posted
    }
}

/// Crash guard for the private focus backend (research focus-16, AeroSpace's proposal). A UserDefaults flag is set
/// right before the private calls and cleared right after. If a launch finds it still set, the previous run died
/// inside them, so the backend stays disabled until `reenable()` is called.
public enum PrivateFocusGuard {
    static let inFlightKey = "focus.privateBackend.inFlight"
    static let disabledKey = "focus.privateBackend.disabled"
    static let disabledOSKey = "focus.privateBackend.disabledOnOS"

    /// Call once at launch, before any focus command. Returns true when the backend is (now) disabled.
    @discardableResult
    public static func checkAtLaunch() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: inFlightKey) {
            defaults.set(false, forKey: inFlightKey)
            defaults.set(true, forKey: disabledKey)
            defaults.set(ProcessInfo.processInfo.operatingSystemVersionString, forKey: disabledOSKey)
            _ = defaults.synchronize()
            Log.focus.error("private focus backend disabled: the previous run ended inside a private SkyLight call")
        }
        if defaults.bool(forKey: disabledKey) {
            let os = defaults.string(forKey: disabledOSKey) ?? "?"
            Log.focus.notice("private focus backend is disabled (crash guard tripped on \(os, privacy: .public))")
            return true
        }
        return false
    }

    /// Whether the crash guard disabled the backend.
    public static var isDisabled: Bool { UserDefaults.standard.bool(forKey: disabledKey) }

    /// Re-enables the backend after the user chose to try it again (for example after a macOS update).
    public static func reenable() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: disabledKey)
        defaults.removeObject(forKey: disabledOSKey)
        _ = defaults.synchronize()
        Log.focus.notice("private focus backend re-enabled")
    }

    static func begin() {
        UserDefaults.standard.set(true, forKey: inFlightKey)
        // Flushed before the call: the flag only helps if it survives a crash inside it.
        _ = UserDefaults.standard.synchronize()
    }

    static func end() {
        UserDefaults.standard.set(false, forKey: inFlightKey)
        // Flushed too, so a later unrelated crash is never blamed on this call.
        _ = UserDefaults.standard.synchronize()
    }
}
