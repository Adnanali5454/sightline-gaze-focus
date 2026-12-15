import Foundation

/// Every undocumented or private *name* the activity and system-integration code depends on, kept in one
/// file so they can be audited after each macOS update. None of these is a linked symbol: each is a string
/// passed to a public API (libnotify, CGSession, IOPM, distributed notifications, CFPreferences), and every
/// caller degrades gracefully when a name stops working.
enum UndocumentedSystemNames {
    // VERIFY: private Darwin notify name that Universal Control publishes on every routing change. State bit 0
    // = keyboard routed to another Mac, bit 1 = pointer routed to another Mac; the default state is 0.
    // Observed in UniversalControl's logs and read live on macOS 27.0 (26A428) only.
    static func universalControlInputState(uid: uid_t) -> String {
        "user.uid.\(uid).com.apple.universalcontrol.inputstate"
    }

    // VERIFY: name of the power assertion (type PreventUserIdleDisplaySleep) that Universal Control holds
    // while it forwards this Mac's input to another Mac. Seen while input was actively used remotely, absent
    // while the remote side sat idle (macOS 27.0), so it signals activity, not routing.
    static let universalControlActivityAssertion = "com.apple.universalcontrol.userActivity"

    /// Universal Control's bundle identifier. It can become the frontmost app, so focus memory must ignore it.
    static let universalControlBundleID = "com.apple.universalcontrol"

    // VERIFY: CGSessionCopyCurrentDictionary() key, present and true only while the screen is locked.
    // Absent while unlocked on macOS 27.0; its presence while locked is not yet observed.
    static let sessionScreenIsLocked = "CGSSessionScreenIsLocked"

    // VERIFY: CGSessionCopyCurrentDictionary() key naming the process that turned secure event input on,
    // present only while secure input is on (absent in a probe with secure input off).
    static let sessionSecureInputPID = "kCGSSessionSecureInputPID"

    // VERIFY: distributed notifications posted when the screen locks and unlocks and the screensaver starts
    // and stops. Long-standing but undocumented; reported to be delivered only to signed apps on macOS 15+.
    static let screenIsLocked = "com.apple.screenIsLocked"
    static let screenIsUnlocked = "com.apple.screenIsUnlocked"
    static let screensaverDidStart = "com.apple.screensaver.didstart"
    static let screensaverDidStop = "com.apple.screensaver.didstop"

    // VERIFY: Stage Manager has no public API. Its settings live in this preference domain (the method
    // Rectangle uses): GloballyEnabled = on/off; AppWindowGroupingBehavior = "Show windows from an
    // application" (All at Once / One at a Time; which value means which is unconfirmed).
    static let windowManagerDomain = "com.apple.WindowManager"
    static let stageManagerEnabledKey = "GloballyEnabled"
    static let stageManagerGroupingKey = "AppWindowGroupingBehavior"
}
