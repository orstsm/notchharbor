import AppKit

@main
enum NotchHarborApp {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        EditMenu.install(in: application)
        withExtendedLifetime(delegate) { application.run() }
    }
}
