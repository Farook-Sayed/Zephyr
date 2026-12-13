import Foundation

/// Identifiers shared by the app and its privileged helper.
public enum HelperConstants {
    public static let appBundleID = "app.zephyr.Zephyr"
    public static let machService = "app.zephyr.Zephyr.helper"
    public static let daemonPlist = "app.zephyr.Zephyr.helper.plist"
    public static let helperVersion = "1.4"
    /// If the app stops talking to the helper for this long while fans are overridden, the helper
    /// hands fan control back to macOS on its own.
    public static let clientTimeout: TimeInterval = 20
    /// Independent hardware over-temperature limit enforced inside the helper (°C).
    public static let criticalTemperature: Double = 95
    public static let criticalRelease: Double = 88
    /// If the app stops renewing its keep-awake hold for this long, the helper re-enables sleep on its own.
    public static let keepAwakeTimeout: TimeInterval = 60
}

/// XPC surface exposed by the root helper: SMC fan registers, and the system-wide "disable sleep" setting. Nothing else.
@objc(ZephyrHelperProtocol)
public protocol ZephyrHelperProtocol {
    func version(reply: @escaping (String) -> Void)
    /// Index-aligned fan targets in RPM. A negative value returns that fan to automatic control.
    func setFanTargets(_ rpms: [NSNumber], reply: @escaping (String?) -> Void)
    func restoreAutomatic(reply: @escaping (String?) -> Void)
    /// `override` (0/1), `failsafe` (0/1), `maxTemp` (°C), `releasePending` (0/1: a fan hasn't confirmed it is back with macOS).
    func status(reply: @escaping ([String: NSNumber]) -> Void)
    /// Keeps the Mac awake with the lid closed (`on`), or lets it sleep again. Repeating `on` renews the hold.
    /// A lid-closed Mac driving an `externalDisplay` is in ordinary clamshell use and is never forced to sleep.
    /// `sleepIfLidClosed` applies when turning off: macOS does not sleep an already-closed Mac by itself.
    func setKeepAwake(_ on: Bool, externalDisplay: Bool, sleepIfLidClosed: Bool, reply: @escaping (String?) -> Void)
}
