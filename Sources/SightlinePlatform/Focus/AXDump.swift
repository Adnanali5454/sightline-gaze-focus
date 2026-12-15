import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SightlineCore

/// What `AXDump` prints.
public struct AXDumpOptions: Sendable, Equatable {
    /// Process to dump; nil means the frontmost app.
    public var pid: pid_t?
    /// Levels below the root.
    public var maxDepth: Int
    /// Children listed per element (the rest are only counted).
    public var maxChildren: Int
    /// Stop after this many elements.
    public var maxElements: Int
    /// Also print titles, descriptions and string values. Off by default: they are private content.
    public var includeText: Bool
    /// Start at the app's focused window instead of the application element.
    public var focusedWindowOnly: Bool
    /// Instead of a tree, print the chain from the element at this desktop point up to its window (pane debugging).
    public var point: CGPoint?

    /// Defaults: frontmost app, 8 levels, 40 children per element, 2000 elements, no text.
    public init(pid: pid_t? = nil, maxDepth: Int = 8, maxChildren: Int = 40, maxElements: Int = 2000,
                includeText: Bool = false, focusedWindowOnly: Bool = false, point: CGPoint? = nil) {
        self.pid = pid
        self.maxDepth = maxDepth
        self.maxChildren = maxChildren
        self.maxElements = maxElements
        self.includeText = includeText
        self.focusedWindowOnly = focusedWindowOnly
        self.point = point
    }
}

/// Prints Accessibility trees: Sightline's stand-in for Xcode's Accessibility Inspector, used by the ax-dump tool and
/// by the app's self-test. Each line shows role/subrole, frame (desktop points), `focused` and `canFocus` (AXFocused
/// settable), the child count, and the CGWindowID of windows. Never prints titles or values unless asked.
public enum AXDump {
    /// Renders the dump as text. Run it where Accessibility work belongs: on the AX executor in the app
    /// (`run(_:on:)`), on the main thread in a command-line tool. Sightline's own process is dumped only on the main
    /// thread (Accessibility calls to your own process run AppKit on the calling thread).
    public static func render(_ options: AXDumpOptions) -> String {
        let systemWide = AXUIElementCreateSystemWide()
        // On the system-wide element this sets the process-wide timeout: keep it the app's value.
        systemWide.setTimeout(Double(AXExecutor.globalMessagingTimeout))
        guard let pid = options.pid ?? systemWide.element(kAXFocusedApplicationAttribute)?.pid
            ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return "ax-dump: no frontmost application"
        }
        if pid == getpid() && !Thread.isMainThread {
            return "ax-dump: refusing to dump Sightline's own process off the main thread"
        }
        let app = AXUIElementCreateApplication(pid)
        app.setTimeout(1)
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        var lines = ["pid \(pid) \(bundleID) (accessibility trusted: \(AXIsProcessTrusted()))"]

        if let point = options.point {
            var hit: AXUIElement?
            let error = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit)
            guard error == .success, var element = hit else {
                lines.append("no element at (\(Int(point.x)), \(Int(point.y))): AXError \(error.rawValue)")
                return lines.joined(separator: "\n")
            }
            lines.append("chain at (\(Int(point.x)), \(Int(point.y))), element first:")
            for level in 0..<48 {
                let (line, _) = describe(element, depth: 0, options: options)
                lines.append("[\(level)] " + line)
                if element.role == kAXWindowRole { break }
                guard let parent = element.element(kAXParentAttribute) else { break }
                parent.setTimeout(1)
                element = parent
            }
            return lines.joined(separator: "\n")
        }

        var root = app
        if options.focusedWindowOnly {
            guard let window = app.element(kAXFocusedWindowAttribute) else {
                lines.append("the app reports no focused window")
                return lines.joined(separator: "\n")
            }
            window.setTimeout(1)
            root = window
        }
        var budget = max(1, options.maxElements)
        walk(root, depth: 0, options: options, budget: &budget, into: &lines)
        if budget <= 0 { lines.append("… stopped after \(options.maxElements) elements") }
        return lines.joined(separator: "\n")
    }

    /// Renders on the AX executor (the app's self-test path).
    public static func run(_ options: AXDumpOptions, on executor: AXExecutor) async -> String {
        await executor.run { render(options) }
    }

    /// Permission state, private-symbol availability, Stage Manager and the frontmost app.
    public static func environmentReport() -> String {
        var lines = ["accessibility trusted: \(AXIsProcessTrusted())"]
        for (name, present) in FocusPrivateSymbols.availability.sorted(by: { $0.key < $1.key }) {
            lines.append("symbol \(name): \(present ? "present" : "MISSING")")
        }
        lines.append("stage manager enabled: \(StageManagerStrip.isEnabled)")
        if let front = NSWorkspace.shared.frontmostApplication {
            lines.append("frontmost: pid \(front.processIdentifier) \(front.bundleIdentifier ?? "?")")
        }
        return lines.joined(separator: "\n")
    }

    private static func walk(_ element: AXUIElement, depth: Int, options: AXDumpOptions, budget: inout Int,
                             into lines: inout [String]) {
        guard budget > 0 else { return }
        budget -= 1
        let (line, children) = describe(element, depth: depth, options: options)
        lines.append(line)
        guard depth < options.maxDepth else { return }
        for child in children.prefix(max(0, options.maxChildren)) {
            guard budget > 0 else { return }
            child.setTimeout(1)
            walk(child, depth: depth + 1, options: options, budget: &budget, into: &lines)
        }
        if children.count > options.maxChildren {
            lines.append(String(repeating: "  ", count: depth + 1) + "… \(children.count - options.maxChildren) more children")
        }
    }

    private static func describe(_ element: AXUIElement, depth: Int, options: AXDumpOptions) -> (String, [AXUIElement]) {
        var names = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXFocusedAttribute,
                     kAXChildrenAttribute]
        if options.includeText { names += [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] }
        let v = element.values(names)
        let role = AXDecode.string(v[kAXRoleAttribute]) ?? "?"
        var parts = [String(repeating: "  ", count: depth) + role + (AXDecode.string(v[kAXSubroleAttribute]).map { "/\($0)" } ?? "")]
        if let frame = AXDecode.frame(position: v[kAXPositionAttribute], size: v[kAXSizeAttribute]) {
            parts.append("frame=(\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height)))")
        }
        if AXDecode.bool(v[kAXFocusedAttribute]) == true { parts.append("focused") }
        if element.isSettable(kAXFocusedAttribute) { parts.append("canFocus") }
        let children = AXDecode.elements(v[kAXChildrenAttribute])
        parts.append("children=\(children.count)")
        if role == kAXWindowRole, let id = FocusPrivateSymbols.windowID(of: element) { parts.append("wid=\(id)") }
        if options.includeText {
            for (label, name) in [("title", kAXTitleAttribute), ("desc", kAXDescriptionAttribute), ("value", kAXValueAttribute)] {
                if let text = AXDecode.string(v[name]), !text.isEmpty { parts.append("\(label)=\(quoted(text))") }
            }
        }
        return (parts.joined(separator: " "), children)
    }

    private static func quoted(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: "\\n")
        return "\"" + (flat.count > 80 ? String(flat.prefix(80)) + "…" : flat) + "\""
    }
}
