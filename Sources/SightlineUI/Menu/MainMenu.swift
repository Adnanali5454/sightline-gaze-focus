import AppKit

/// A main menu that is never shown (Sightline is a menu bar app) but gives its windows the standard key
/// equivalents: ⌘, Settings, ⌘Q Quit, ⌘W Close, ⌘M Minimize, and the Edit commands (copy from Diagnostics, paste
/// into fields). Installed only when the app has no main menu of its own.
@MainActor
enum MainMenu {
    /// Receives the two app-specific commands.
    final class Target: NSObject {
        var openSettings: () -> Void = {}
        var quit: () -> Void = {}

        @objc func openSettingsAction(_ sender: Any?) { openSettings() }
        @objc func quitAction(_ sender: Any?) { quit() }
    }

    static func installIfNeeded(target: Target) {
        if let existing = NSApp.mainMenu, !existing.items.isEmpty { return }
        let main = NSMenu()

        let appMenu = NSMenu(title: "Sightline")
        appMenu.addItem(item("Settings…", #selector(Target.openSettingsAction(_:)), ",", target: target))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Quit Sightline", #selector(Target.quitAction(_:)), "q", target: target))
        main.addItem(submenuItem(appMenu))

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(item("Undo", Selector(("undo:")), "z"))
        let redo = item("Redo", Selector(("redo:")), "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(item("Cut", #selector(NSText.cut(_:)), "x"))
        editMenu.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        editMenu.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        editMenu.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
        main.addItem(submenuItem(editMenu))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
        windowMenu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        main.addItem(submenuItem(windowMenu))

        NSApp.mainMenu = main
    }

    private static func item(_ title: String, _ action: Selector, _ key: String, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target
        return item
    }

    private static func submenuItem(_ submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }
}
