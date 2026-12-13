import AppKit
import IOKit

/// With sleep disabled, closing the lid neither locks the Mac nor turns its screen off, so Zephyr does both.
/// Uses two private Apple interfaces (screen lock and built-in brightness), loaded at run time.
@MainActor
enum LidScreen {
    private static let savedKey = "lidSavedBrightness"

    /// DEBUG test hook (`ZEPHYR_AWAKE_DRYRUN=1`): report what would happen and change nothing.
    static var dryRun: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["ZEPHYR_AWAKE_DRYRUN"] == "1"
        #else
        false
        #endif
    }

    static var isLocked: Bool {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
    }

    static var hasExternalDisplay: Bool { onlineDisplays().contains { CGDisplayIsBuiltin($0) == 0 } }

    static func lock() {
        if dryRun { return NSLog("dry run: would lock the screen") }
        typealias Lock = @convention(c) () -> Void
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else { return }
        unsafeBitCast(symbol, to: Lock.self)()
    }

    /// Turns the built-in backlight off, remembering the level on disk first so a crash can't lose it.
    /// Safe to call repeatedly: macOS may raise it again, for example when the power source changes.
    static func dim() {
        if dryRun { return NSLog("dry run: would dim the built-in display") }
        guard let level = brightness(), level > 0.01 else { return }
        if UserDefaults.standard.object(forKey: savedKey) == nil { UserDefaults.standard.set(level, forKey: savedKey) }
        setBrightness(0)
    }

    /// Puts the brightness back, if Zephyr turned it down (also after a crash, at the next launch).
    static func restore() {
        guard let saved = UserDefaults.standard.object(forKey: savedKey) as? Float else { return }
        if setBrightness(saved) { UserDefaults.standard.removeObject(forKey: savedKey) }
    }

    // MARK: Built-in brightness

    private static let services = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private static var lastBuiltin: CGDirectDisplayID?

    /// The laptop's own panel. When it isn't listed and a monitor is, there is none to act on: falling back to
    /// the main display would change the monitor's brightness instead.
    private static var builtin: CGDirectDisplayID? {
        let displays = onlineDisplays()
        if let panel = displays.first(where: { CGDisplayIsBuiltin($0) != 0 }) {
            lastBuiltin = panel
            return panel
        }
        return displays.isEmpty ? lastBuiltin ?? CGMainDisplayID() : nil
    }

    static func brightness() -> Float? {
        typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        guard let builtin, let services, let symbol = dlsym(services, "DisplayServicesGetBrightness") else { return nil }
        var value: Float = 0
        return unsafeBitCast(symbol, to: Get.self)(builtin, &value) == 0 ? value : nil
    }

    @discardableResult
    private static func setBrightness(_ value: Float) -> Bool {
        typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
        guard let builtin, let services, let symbol = dlsym(services, "DisplayServicesSetBrightness") else { return false }
        return unsafeBitCast(symbol, to: Set.self)(builtin, value) == 0
    }
}
