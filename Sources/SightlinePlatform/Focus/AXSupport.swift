import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import os
import SightlineCore

// Accessibility helpers. Everything here that touches an AXUIElement must run on the AX executor thread (or, in the
// ax-dump command-line tool, on its main thread). Never call them for Sightline's own pid off the main thread.

/// Accessibility permission state. Never prompts: onboarding owns the permission request.
public enum AXTrust {
    /// AXIsProcessTrusted(), which is cheap and callable from any thread.
    public static var isTrusted: Bool { AXIsProcessTrusted() }
}

/// Undocumented attribute names, read or written only where noted.
enum AXPrivateAttribute {
    /// Set to true on Electron app elements so Chromium builds its Accessibility tree. Not side-effect free: Chromium
    /// treats it like AXEnhancedUserInterface (about 2 s later kAXModeComplete plus the screen-reader flag, and an
    /// accessibility-support-changed event), so it is only set for apps the user put in pane mode. It merely avoids
    /// AXEnhancedUserInterface's window-animation side effect.
    // VERIFY: undocumented Chromium/Electron attribute; check VS Code exposes editor groups after it is set.
    static let manualAccessibility = "AXManualAccessibility"
    /// Stage Manager strip buttons list the CGWindowIDs of the windows they stand for (Rectangle's StageUtil).
    static let windowsIDs = "AXWindowsIDs"
}

/// How the focus platform reacts to an Accessibility error (research focus-12).
enum AXErrorKind: Sendable, Equatable {
    case success
    /// Messaging failed or the app is busy or unresponsive. The call may even have worked, so retry within a budget and
    /// judge by state, never by the code.
    case cannotComplete
    /// The element no longer exists: re-resolve it (windows by CGWindowID through kAXWindows).
    case invalidElement
    /// Accessibility refused. Means "permission lost" only when AXIsProcessTrusted() is also false; some processes
    /// return it while Sightline is trusted.
    case apiDisabled
    /// The app does not implement the attribute, action or notification: record it as a per-app capability.
    case unsupported
    /// The attribute is absent.
    case noValue
    case other

    init(_ error: AXError) {
        switch error {
        case .success: self = .success
        case .cannotComplete: self = .cannotComplete
        case .invalidUIElement, .invalidUIElementObserver: self = .invalidElement
        case .apiDisabled: self = .apiDisabled
        case .attributeUnsupported, .actionUnsupported, .notificationUnsupported, .notImplemented,
             .parameterizedAttributeUnsupported:
            self = .unsupported
        case .noValue: self = .noValue
        default: self = .other
        }
    }
}

/// Accessibility features apps turned out not to implement, recorded instead of retried. Thread-safe.
public final class AXCapabilities: Sendable {
    private let missing = OSAllocatedUnfairLock(initialState: [String: Set<String>]())

    /// An empty registry.
    public init() {}

    /// Records that `app` (bundle id, or "pid:<n>") does not support `feature` (an attribute, action or notification).
    public func recordMissing(_ feature: String, app: String) {
        let isNew = missing.withLock { $0[app, default: []].insert(feature).inserted }
        if isNew { Log.focus.info("AX capability missing: \(app, privacy: .public) \(feature, privacy: .public)") }
    }

    /// Whether `app` is known not to support `feature`.
    public func isMissing(_ feature: String, app: String) -> Bool {
        missing.withLock { $0[app]?.contains(feature) ?? false }
    }

    /// Everything recorded so far, for diagnostics.
    public func snapshot() -> [String: Set<String>] { missing.withLock { $0 } }

    static func appKey(bundleID: String?, pid: pid_t) -> String { bundleID ?? "pid:\(pid)" }
}

enum AXRetry {
    /// Runs `operation`, retrying kAXErrorCannotComplete only while the app answers quickly (busy rather than hung) and
    /// the budget lasts. A hung app has already cost one full messaging timeout; waiting again would stall every other
    /// Accessibility task on the executor.
    static func run(budget: Double = 0.2, maxRetries: Int = 2, _ operation: () -> AXError) -> AXError {
        let start = FocusClock.now()
        var retries = 0
        while true {
            let callStart = FocusClock.now()
            let error = operation()
            guard error == .cannotComplete, retries < maxRetries else { return error }
            let now = FocusClock.now()
            guard now - callStart < 0.1, now - start < budget else { return error }
            retries += 1
            usleep(5_000)
        }
    }
}

/// Decoders for values returned by the AX API.
enum AXDecode {
    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func elements(_ value: CFTypeRef?) -> [AXUIElement] {
        guard let value, CFGetTypeID(value) == CFArrayGetTypeID(), let array = value as? NSArray else { return [] }
        return array.compactMap { element($0 as CFTypeRef) }
    }

    static func axValue(_ value: CFTypeRef?, _ type: AXValueType) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let ax = value as! AXValue
        return AXValueGetType(ax) == type ? ax : nil
    }

    /// Coordinates beyond this are garbage from a misbehaving app (no desktop is that large); rejecting them keeps
    /// every later integer conversion safe.
    static let coordinateLimit: CGFloat = 10_000_000

    static func point(_ value: CFTypeRef?) -> CGPoint? {
        guard let ax = axValue(value, .cgPoint) else { return nil }
        var p = CGPoint.zero
        guard AXValueGetValue(ax, .cgPoint, &p), p.x.isFinite, p.y.isFinite,
              abs(p.x) < coordinateLimit, abs(p.y) < coordinateLimit else { return nil }
        return p
    }

    static func size(_ value: CFTypeRef?) -> CGSize? {
        guard let ax = axValue(value, .cgSize) else { return nil }
        var s = CGSize.zero
        guard AXValueGetValue(ax, .cgSize, &s), s.width.isFinite, s.height.isFinite, s.width >= 0, s.height >= 0,
              s.width < coordinateLimit, s.height < coordinateLimit else { return nil }
        return s
    }

    static func frame(position positionValue: CFTypeRef?, size sizeValue: CFTypeRef?) -> CGRect? {
        guard let p = point(positionValue), let s = size(sizeValue) else { return nil }
        return CGRect(origin: p, size: s)
    }

    static func string(_ value: CFTypeRef?) -> String? {
        guard let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return value as? String
    }

    static func bool(_ value: CFTypeRef?) -> Bool? {
        guard let value else { return nil }
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return CFBooleanGetValue((value as! CFBoolean)) }
        return (value as? NSNumber)?.boolValue
    }

    /// The error carried by an entry of AXUIElementCopyMultipleAttributeValues, if the entry is one.
    static func error(_ value: CFTypeRef?) -> AXError? {
        guard let ax = axValue(value, .axError) else { return nil }
        var error = AXError.success
        return AXValueGetValue(ax, .axError, &error) ? error : nil
    }
}

extension AXUIElement {
    /// Copies one attribute.
    func copyValue(_ attribute: String) -> (error: AXError, value: CFTypeRef?) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(self, attribute as CFString, &value)
        return (error, error == .success ? value : nil)
    }

    func string(_ attribute: String) -> String? { AXDecode.string(copyValue(attribute).value) }
    func bool(_ attribute: String) -> Bool? { AXDecode.bool(copyValue(attribute).value) }
    func element(_ attribute: String) -> AXUIElement? { AXDecode.element(copyValue(attribute).value) }
    func elements(_ attribute: String) -> [AXUIElement] { AXDecode.elements(copyValue(attribute).value) }

    var role: String? { string(kAXRoleAttribute) }

    /// Desktop-space frame from kAXPosition and kAXSize, read in one message.
    var frame: CGRect? {
        let v = values([kAXPositionAttribute, kAXSizeAttribute])
        return AXDecode.frame(position: v[kAXPositionAttribute], size: v[kAXSizeAttribute])
    }

    var pid: pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(self, &pid) == .success && pid > 0 ? pid : nil
    }

    func childCount() -> Int? {
        var count: CFIndex = 0
        return AXUIElementGetAttributeValueCount(self, kAXChildrenAttribute as CFString, &count) == .success ? count : nil
    }

    func isSettable(_ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(self, attribute as CFString, &settable) == .success && settable.boolValue
    }

    func setBool(_ attribute: String, _ value: Bool) -> AXError {
        AXUIElementSetAttributeValue(self, attribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    func perform(_ action: String) -> AXError {
        AXUIElementPerformAction(self, action as CFString)
    }

    /// Per-element messaging timeout. Applies to this object only, not to equal elements obtained elsewhere.
    func setTimeout(_ seconds: Double) {
        _ = AXUIElementSetMessagingTimeout(self, Float(seconds))
    }

    /// Several attributes in one message; attributes that failed are left out.
    func values(_ attributes: [String]) -> [String: CFTypeRef] {
        var result: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(self, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &result)
        guard error == .success, let array = result as? [AnyObject], array.count == attributes.count else { return [:] }
        var values: [String: CFTypeRef] = [:]
        for (name, value) in zip(attributes, array) where AXDecode.error(value) == nil && !(value is NSNull) {
            values[name] = value
        }
        return values
    }
}
