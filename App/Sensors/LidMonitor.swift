import Foundation

/// Whether the display lid is closed (a MacBook running in clamshell mode, for example with an external display).
/// macOS publishes this on the power-management root domain; reading it needs no privileges.
enum LidMonitor {
    /// False on a desktop Mac, which has no lid to keep awake behind.
    static var hasLid: Bool { PowerRoot.bool("AppleClamshellState") != nil }

    #if DEBUG
    private static let launched = Date()
    #endif

    static var isClosed: Bool {
        #if DEBUG
        // Test hook, compiled out of release builds: `ZEPHYR_FAKE_LID=closed`, or `closes` to shut after 8 s.
        switch ProcessInfo.processInfo.environment["ZEPHYR_FAKE_LID"] {
        case "closed": return true
        case "closes": return Date().timeIntervalSince(launched) > 8
        default: break
        }
        #endif
        return PowerRoot.bool("AppleClamshellState") ?? false
    }
}
