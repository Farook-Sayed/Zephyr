import Foundation
import IOKit

/// Flags macOS publishes on the power-management root domain. Reading them needs no privileges.
enum PowerRoot {
    static func bool(_ key: String) -> Bool? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }
}
