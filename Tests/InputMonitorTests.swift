import Foundation

@main
struct InputMonitorTests {
    static func main() {
        var filter = KeyRepeatFilter()
        precondition(filter.shouldAcceptKeyDown(12, isAutoRepeat: false, suppressionEnabled: true))
        precondition(!filter.shouldAcceptKeyDown(12, isAutoRepeat: false, suppressionEnabled: true))
        precondition(!filter.shouldAcceptKeyDown(12, isAutoRepeat: true, suppressionEnabled: true))
        precondition(filter.handleKeyUp(12))
        precondition(filter.shouldAcceptKeyDown(12, isAutoRepeat: false, suppressionEnabled: true))
        func checks(_ sleeping: Bool, _ dark: Bool, _ sounds: Bool, _ access: Bool) -> Bool {
            KeyboardAccessPolicy.shouldCheckAgain(systemSleeping: sleeping, displayAsleep: dark, soundEnabled: sounds, hasAccess: access)
        }
        precondition(checks(false, false, true, false), "Missing permission is noticed once granted")
        precondition(!checks(true, false, true, false), "No permission checks while the Mac sleeps")
        precondition(!checks(false, true, true, false), "No permission checks while the screen is off")
        precondition(!checks(false, false, false, false), "No permission checks with sounds off")
        precondition(!checks(false, false, true, true), "No permission checks once granted")
        precondition(!GlobalKeyboardMonitor { _ in }.isListening, "A monitor that was never started is not listening")
        print("PASS: held-key repeat suppression and release tracking")
    }
}
