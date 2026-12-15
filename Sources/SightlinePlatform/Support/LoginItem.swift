import Foundation
import os
import ServiceManagement

/// Launch at login through `SMAppService.mainApp` (macOS 13+). The user sees and can revoke the entry in
/// System Settings > General > Login Items. Only works from the installed, signed app bundle; from anywhere
/// else registration fails and the error is logged.
///
/// Threading: any thread. `register()` and `unregister()` talk to a system daemon and can take a moment, so
/// call them off the main thread when convenient.
public enum LoginItem {
    /// Registration state of the login item.
    public enum Status: String, Sendable, Equatable {
        /// Registered and allowed to launch at login.
        case enabled
        /// Registered, but the user must allow it in System Settings > General > Login Items.
        case requiresApproval
        case notRegistered
        /// The system cannot find the app's login-item configuration (for example not running from a bundle).
        case notFound

        /// Registered, whether or not the user still has to approve it.
        public var isRegistered: Bool { self == .enabled || self == .requiresApproval }
        /// Registered but waiting for the user's approval in System Settings.
        public var needsApproval: Bool { self == .requiresApproval }
    }

    /// Current state.
    public static var status: Status {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    /// Registers or unregisters to match `enabled`; returns the resulting state.
    @discardableResult
    public static func setEnabled(_ enabled: Bool) -> Status {
        _ = enabled ? register() : unregister()
        return status
    }

    /// Registers the app to launch at login. Returns true when it is registered afterwards (possibly still
    /// awaiting the user's approval).
    @discardableResult
    public static func register() -> Bool {
        do {
            try SMAppService.mainApp.register()
        } catch {
            let nsError = error as NSError
            Log.system.error("Login item registration failed: \(nsError.domain, privacy: .public) \(nsError.code) \(nsError.localizedDescription, privacy: .public)")
        }
        let now = status
        Log.system.info("Login item status: \(now.rawValue, privacy: .public)")
        return now.isRegistered
    }

    /// Stops launching at login. Returns true when it is no longer registered.
    @discardableResult
    public static func unregister() -> Bool {
        do {
            try SMAppService.mainApp.unregister()
        } catch {
            let nsError = error as NSError
            Log.system.error("Login item removal failed: \(nsError.domain, privacy: .public) \(nsError.code) \(nsError.localizedDescription, privacy: .public)")
        }
        let now = status
        Log.system.info("Login item status: \(now.rawValue, privacy: .public)")
        return now == .notRegistered || now == .notFound
    }

    /// Opens System Settings > General > Login Items (for `.requiresApproval`).
    public static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
