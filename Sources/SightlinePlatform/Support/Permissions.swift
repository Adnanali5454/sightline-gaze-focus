import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import os

/// Checks, requests and deep-links the permissions Sightline needs: Accessibility (focus other apps' windows),
/// Camera (tracking) and Notifications (drift alerts), plus a read-only check of Input Monitoring for
/// diagnostics. Nothing here prompts unless the method name says so.
///
/// TCC grants are tied to the code signature and to the responsible process: test through the signed .app
/// launched with `open`, never through a binary started from a terminal.
public enum Permissions {
    /// Camera permission for this app.
    public enum CameraAuthorization: String, Sendable, Equatable {
        case notDetermined
        /// Blocked by a device-management profile or parental controls.
        case restricted
        case denied
        case authorized
    }

    /// Documented string value of `kAXTrustedCheckOptionPrompt` (the global itself is not usable from
    /// Swift 6: it is a mutable C global).
    static let axTrustedCheckOptionPrompt = "AXTrustedCheckOptionPrompt"

    // MARK: Accessibility

    /// Whether Sightline may control other apps through Accessibility. Any thread; no prompt.
    public static func accessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Shows the system "allow Accessibility" prompt when not yet trusted, and returns the current trust. The
    /// grant itself happens in System Settings; poll `accessibilityTrusted()` afterwards.
    @discardableResult
    public static func promptForAccessibility() -> Bool {
        let options = [axTrustedCheckOptionPrompt: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    // MARK: Camera

    /// Current camera permission. Any thread; no prompt.
    public static func cameraAuthorization() -> CameraAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorized: return .authorized
        @unknown default: return .denied
        }
    }

    /// Prompts for camera access when it has not been decided yet; returns whether access is granted.
    /// Call with Sightline active (after `NSApp.activate()`) so the prompt appears in front.
    public static func requestCameraAccess() async -> Bool {
        switch cameraAuthorization() {
        case .authorized: return true
        case .denied, .restricted: return false
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            Log.system.info("Camera access \(granted ? "granted" : "denied", privacy: .public)")
            return granted
        }
    }

    // MARK: Input Monitoring (diagnostics)

    /// Whether Input Monitoring is granted, without prompting. Sightline does not normally need it: it never
    /// receives key events, it only reads keyboard idle time (see `LocalInput`). Shown in Diagnostics in case
    /// that read turns out to be restricted without it.
    public static func inputMonitoringGranted() -> Bool {
        CGPreflightListenEventAccess()
    }

    // MARK: Notifications

    /// Current notification permission (`.unavailable` outside an app bundle).
    public static func notificationAuthorization() async -> Notifier.Authorization {
        await Notifier.shared.authorization()
    }

    /// Prompts for notification permission the first time; returns whether alerts are allowed.
    public static func requestNotificationAuthorization() async -> Bool {
        await Notifier.shared.requestAuthorization()
    }

    // MARK: System Settings

    /// Opens Privacy & Security > Accessibility.
    @MainActor @discardableResult
    public static func openAccessibilitySettings() -> Bool {
        openPrivacyPane("Privacy_Accessibility")
    }

    /// Opens Privacy & Security > Camera.
    @MainActor @discardableResult
    public static func openCameraSettings() -> Bool {
        openPrivacyPane("Privacy_Camera")
    }

    /// Opens Privacy & Security > Input Monitoring.
    @MainActor @discardableResult
    public static func openInputMonitoringSettings() -> Bool {
        openPrivacyPane("Privacy_ListenEvent")
    }

    /// Opens Notifications settings, on Sightline's entry when the system supports it.
    @MainActor @discardableResult
    public static func openNotificationSettings() -> Bool {
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        return open([
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)",
            "x-apple.systempreferences:com.apple.preference.notifications",
        ])
    }

    /// Opens a Privacy & Security pane: the macOS 13+ URL form first, then the legacy one.
    @MainActor
    static func openPrivacyPane(_ anchor: String) -> Bool {
        open([
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
            "x-apple.systempreferences:com.apple.preference.security?\(anchor)",
        ])
    }

    @MainActor
    private static func open(_ candidates: [String]) -> Bool {
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            if NSWorkspace.shared.open(url) { return true }
        }
        Log.system.error("Could not open System Settings (\(candidates.first ?? "", privacy: .public))")
        return false
    }
}
