import AppKit
import SightlineCore
import UniformTypeIdentifiers

/// Names and icons for apps referenced by bundle identifier (per-app overrides). Launch Services lookups are
/// cached, because Settings views re-render on every settings change.
@MainActor
enum AppInfo {
    struct RunningApp: Identifiable, Hashable {
        var bundleID: String
        var name: String
        var id: String { bundleID }
    }

    private static var names: [String: String] = [:]
    private static var icons: [String: NSImage] = [:]

    static func name(for bundleID: String) -> String {
        if let cached = names[bundleID] { return cached }
        var name = bundleID
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let localized = running.localizedName {
            name = localized
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            name = FileManager.default.displayName(atPath: url.path)
            if name.hasSuffix(".app") {
                name = String(name.dropLast(4))
            }
        }
        names[bundleID] = name
        return name
    }

    static func icon(for bundleID: String) -> NSImage {
        if let cached = icons[bundleID] { return cached }
        let icon: NSImage
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.icon {
            icon = running
        } else {
            icon = NSWorkspace.shared.icon(for: .applicationBundle)
        }
        icons[bundleID] = icon
        return icon
    }

    /// Regular apps that are running now (Dock apps), minus Sightline and the given bundle ids, sorted by name.
    static func runningApps(excluding excluded: Set<String>) -> [RunningApp] {
        let ownID = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var apps: [RunningApp] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, id != ownID, !excluded.contains(id), seen.insert(id).inserted else { continue }
            apps.append(RunningApp(bundleID: id, name: app.localizedName ?? id))
        }
        return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

extension AppFocusMode {
    var title: String {
        switch self {
        case .pane: return "Pane"
        case .windowOnly: return "Window only"
        case .ignore: return "Ignore"
        }
    }
}
