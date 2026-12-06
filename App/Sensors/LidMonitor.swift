import Foundation
import IOKit

/// Whether the display lid is closed (a MacBook running in clamshell mode, for example with an external display).
/// macOS publishes this on the power-management root domain; reading it needs no privileges.
enum LidMonitor {
    static var isClosed: Bool {
        #if DEBUG
        // Test hook, compiled out of release builds: `ZEPHYR_FAKE_LID=closed`.
        if ProcessInfo.processInfo.environment["ZEPHYR_FAKE_LID"] == "closed" { return true }
        #endif
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        let value = IORegistryEntryCreateCFProperty(entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }
}
