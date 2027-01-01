import AppKit

/// AppKit delivers Command-V and the other editing shortcuts through the main
/// menu. A menu-bar app shows none, so without this its text fields can't paste.
@MainActor
enum EditMenu {
    static func install(in application: NSApplication) {
        guard application.mainMenu == nil else { return }
        let main = NSMenu()
        main.addItem(NSMenuItem()) // macOS reserves the first slot for the app menu.
        main.items[0].submenu = NSMenu()
        let edit = NSMenuItem()
        edit.submenu = make()
        main.addItem(edit)
        application.mainMenu = main
    }

    static func make() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        menu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return menu
    }
}
