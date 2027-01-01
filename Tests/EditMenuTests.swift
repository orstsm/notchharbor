import AppKit

@main struct EditMenuTests {
    /// Records editing commands instead of touching the user's clipboard.
    private final class Field: NSTextView {
        var received: [String] = []
        override func cut(_ sender: Any?) { received.append("cut") }
        override func copy(_ sender: Any?) { received.append("copy") }
        override func paste(_ sender: Any?) { received.append("paste") }
        override func selectAll(_ sender: Any?) { received.append("selectAll") }
    }

    @MainActor static func main() {
        let app = NSApplication.shared
        EditMenu.install(in: app)
        guard let main = app.mainMenu, main.items.count == 2, let edit = main.items[1].submenu else { preconditionFailure("No Edit menu") }
        EditMenu.install(in: app)
        precondition(app.mainMenu === main, "Installing twice must not replace the menu")
        let field = Field(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        for (key, command) in [("x", "cut"), ("c", "copy"), ("v", "paste"), ("a", "selectAll")] {
            let matches = edit.items.filter { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }
            precondition(matches.count == 1 && matches[0].target == nil, "Command-\(key) must reach the focused field")
            precondition(field.tryToPerform(matches[0].action!, with: nil) && field.received.last == command)
        }
        precondition(edit.items.contains { $0.keyEquivalent == "z" } && edit.items.contains { $0.keyEquivalent == "Z" })
        print("PASS: Command-X/C/V/A and undo reach text fields in the menu-bar app")
    }
}
