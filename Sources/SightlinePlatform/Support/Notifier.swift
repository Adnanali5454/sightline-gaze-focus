import Foundation
import os
import UserNotifications

/// Local notifications, used only for drift alerts ("accuracy dropped on <display>, recalibrate").
///
/// `UNUserNotificationCenter` raises an Objective-C exception when the process is not an app bundle (for
/// example under `swift run` or in tests), so every entry point checks `isAvailable` first and does nothing
/// otherwise.
///
/// Threading: every method is safe on any thread. `onActivate` is called on the main queue.
public final class Notifier: Sendable {
    /// Notification permission as Sightline cares about it.
    public enum Authorization: String, Sendable, Equatable {
        case notDetermined
        case denied
        case authorized
        /// Delivered quietly to Notification Center until the user chooses (treat as allowed).
        case provisional
        /// Not running from an app bundle, so notifications cannot be used at all.
        case unavailable
    }

    /// Receives the identifier of a notification the user clicked, on the main queue.
    public typealias ActivationHandler = @Sendable (String) -> Void

    /// The app-wide notifier.
    public static let shared = Notifier()

    private let delegate: NotifierDelegate

    /// Creates a notifier. The app uses `shared`: only the installed instance's delegate receives callbacks.
    public init() {
        delegate = NotifierDelegate()
    }

    /// Whether notifications can be used: the process must be an app bundle with a bundle identifier.
    public static var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Called when the user clicks one of Sightline's notifications (for example to open recalibration).
    public var onActivate: ActivationHandler? {
        get { delegate.handler.withLock { $0 } }
        set { delegate.handler.withLock { $0 = newValue } }
    }

    /// Installs the delegate that shows banners even while Sightline is the active app and reports clicks.
    /// Call once early at launch.
    public func install() {
        guard Self.isAvailable else {
            Log.system.notice("Notifications unavailable: not running from an app bundle")
            return
        }
        UNUserNotificationCenter.current().delegate = delegate
    }

    /// Current permission.
    public func authorization() async -> Authorization {
        guard Self.isAvailable else { return .unavailable }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized, .ephemeral: return .authorized
        case .provisional: return .provisional
        @unknown default: return .denied
        }
    }

    /// Asks for permission to show alerts (the system prompts only the first time). Returns whether granted.
    public func requestAuthorization() async -> Bool {
        guard Self.isAvailable else { return false }
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            Log.system.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Posts (or replaces, for the same identifier) a notification. Fire and forget; failures are logged.
    /// The title and body are never logged.
    public func post(title: String, body: String, identifier: String, sound: Bool = false) {
        guard Self.isAvailable else {
            Log.system.notice("Notification \(identifier, privacy: .public) not posted: not running from an app bundle")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if sound { content.sound = .default }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Log.system.error("Notification \(identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            } else {
                Log.system.info("Notification \(identifier, privacy: .public) posted")
            }
        }
    }

    /// Removes delivered notifications with these identifiers (for example after recalibrating that display).
    public func removeDelivered(identifiers: [String]) {
        guard Self.isAvailable else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

/// Presents banners while Sightline is active and forwards clicks. Stateless apart from the lock-protected
/// handler, so it is Sendable; UserNotifications calls it on arbitrary queues.
final class NotifierDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    let handler = OSAllocatedUnfairLock<Notifier.ActivationHandler?>(initialState: nil)

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let identifier = response.notification.request.identifier
        guard let handler = handler.withLock({ $0 }) else { return }
        DispatchQueue.main.async { handler(identifier) }
    }
}
