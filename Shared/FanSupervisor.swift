import Foundation

/// What fan supervision needs from the SMC. A protocol so `--selftest` can inject faults that real hardware
/// can't be made to produce on demand.
public protocol FanRegisters: AnyObject {
    func number(_ key: String) -> Double?
    func exists(_ key: String) -> Bool
    func dataType(_ key: String) -> String?
    func allKeys() -> [String]
    func write(_ key: String, bytes: [UInt8]) throws
    func writeByte(_ key: String, _ value: UInt8) throws
    func writeNumber(_ key: String, _ value: Double) throws
}

extension SMC: FanRegisters {
    public func dataType(_ key: String) -> String? { read(key)?.type }
}

/// The helper's fan state machine. One rule runs through it: a fan is only considered handed back to macOS
/// once its mode register has been read back as released. Until then it stays on the retry and safety lists,
/// whether or not any client is still connected.
///
/// Not thread-safe: the owner calls it from a single queue.
public final class FanSupervisor {
    private let smc: FanRegisters
    private let now: () -> ContinuousClock.Instant

    /// Targets by hardware fan index (negative: leave that fan to macOS). `nil` when nothing is overridden.
    private(set) public var desired: [Double]?
    /// Process that owns the current override.
    private(set) public var owner: Int32?
    private(set) public var failsafe = false
    /// Fans that were told to return to macOS and haven't confirmed it yet.
    private(set) public var pending = Set<Int>()
    private(set) public var lastMaxTemp = 0.0
    private(set) public var stopped = false
    /// A release was wanted while the fans couldn't be enumerated.
    private var recoverAll = false
    private var unlockPending = false
    private var lastContact: ContinuousClock.Instant
    private var knownFanCount: Int?
    private var limitCache: [Int: (min: Double, max: Double)] = [:]
    private var safetyKeys: [String] = []

    public init(registers: FanRegisters, now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        smc = registers
        self.now = now
        lastContact = now()
        // An earlier run may have died mid-override.
        requestReleaseAll()
    }

    public var hasUnconfirmedRelease: Bool { !pending.isEmpty || recoverAll }

    // MARK: Hardware

    /// `nil` means unknown, which is not the same as "no fans".
    private var fanCount: Int? {
        if let knownFanCount { return knownFanCount }
        guard let n = smc.number("FNum"), n >= 1, n <= 16 else { return nil }
        knownFanCount = Int(n)
        return knownFanCount
    }

    /// Limits are only needed to set a speed, never to release a fan, so they're read lazily and retried.
    private func limits(_ fan: Int) -> (min: Double, max: Double)? {
        if let cached = limitCache[fan] { return cached }
        guard let lo = smc.number("F\(fan)Mn"), let hi = smc.number("F\(fan)Mx"), lo >= 0, hi > 0, hi >= lo else { return nil }
        limitCache[fan] = (lo, hi)
        return (lo, hi)
    }

    /// Apple Silicon `F%dmd`, newer Intel `F%dMd`; older Intel only has the `FS! ` bitmask.
    private func modeKey(_ fan: Int) -> String? {
        ["F\(fan)md", "F\(fan)Md"].first { smc.exists($0) }
    }

    /// `nil` when it can't be read, which callers treat as "still forced".
    private func isForced(_ fan: Int) -> Bool? {
        if let key = modeKey(fan) { return smc.number(key).map { $0 == 1 } }
        guard let mask = smc.number("FS! ") else { return nil }
        return (Int(mask) >> fan) & 1 == 1
    }

    private func setMaskBit(_ fan: Int, on: Bool) throws {
        // Never write a mask built on a failed read: it would clear the other fans' bits.
        guard let current = smc.number("FS! ") else { throw SMCError.failed("FS! ", 0xFD) }
        let bit = UInt16(1) << UInt16(fan)
        let next = on ? (UInt16(current) | bit) : (UInt16(current) & ~bit)
        try smc.write("FS! ", bytes: [UInt8(next >> 8), UInt8(next & 0xFF)])
    }

    private func force(_ fan: Int) throws {
        guard let key = modeKey(fan) else { return try setMaskBit(fan, on: true) }
        if smc.number(key) == 1 { return }
        do {
            try smc.writeByte(key, 1)
        } catch {
            // Some Apple Silicon firmware needs the `Ftst` unlock first. Bounded: this runs on the safety queue.
            guard smc.exists("Ftst") else { throw error }
            try smc.writeByte("Ftst", 1)
            unlockPending = true
            var last: Error = error
            for _ in 0..<6 {
                Thread.sleep(forTimeInterval: 0.25)
                do { try smc.writeByte(key, 1); return } catch { last = error }
            }
            throw last
        }
    }

    private func setTarget(_ fan: Int, _ rpm: Double) throws {
        guard let limit = limits(fan) else { throw SMCError.failed("F\(fan)Mx", 0xFD) }
        try force(fan)
        try smc.writeNumber("F\(fan)Tg", min(max(rpm, limit.min), limit.max))
    }

    private func setAllMaximum() {
        for fan in 0..<(fanCount ?? 0) {
            if let limit = limits(fan) { try? setTarget(fan, limit.max) }
        }
    }

    /// Hottest core-class sensor, or `nil` when none could be read, so callers can tell "cool" from "blind".
    private func hottestSensor() -> Double? {
        if safetyKeys.isEmpty {
            safetyKeys = smc.allKeys().filter { key in
                ["Tp", "Tm", "Te", "Tg", "TH", "TC", "TG"].contains { key.hasPrefix($0) } && ["flt ", "sp78"].contains(smc.dataType(key) ?? "")
            }
        }
        var hottest: Double?
        for key in safetyKeys {
            if let v = smc.number(key), v > 0, v > (hottest ?? 0), v < 150 { hottest = v }
        }
        return hottest
    }

    // MARK: Release

    private func requestReleaseAll() {
        guard let count = fanCount else { recoverAll = true; return }
        recoverAll = false
        for fan in 0..<count where isForced(fan) != false { pending.insert(fan) }
        if smc.exists("Ftst"), smc.number("Ftst") != 0 { unlockPending = true }
        attemptRelease()
    }

    /// Writes "automatic" to every fan still pending. Confirmation is the read on a later pass.
    /// Returns a message only if a write was refused.
    @discardableResult
    private func attemptRelease() -> String? {
        guard !failsafe else { return nil } // while latched the fans are deliberately held at maximum
        var refused: String?
        for fan in pending {
            if isForced(fan) == false { pending.remove(fan); continue }
            do {
                if let key = modeKey(fan) { try smc.writeByte(key, 0) } else { try setMaskBit(fan, on: false) }
            } catch {
                refused = "Couldn't return fan \(fan + 1) to macOS; still retrying (\(error))"
            }
        }
        if unlockPending, pending.isEmpty {
            if smc.number("Ftst") == 0 { unlockPending = false } else { try? smc.writeByte("Ftst", 0) }
        }
        return refused
    }

    private func dropOverride() {
        desired = nil
        owner = nil
    }

    // MARK: Requests

    private static let busy = "Another copy of Zephyr is controlling the fans"

    /// Index-aligned targets; a negative or missing entry means that fan belongs to macOS.
    public func apply(_ values: [Double], client: Int32) -> String? {
        guard !stopped else { return "The fan helper is stopping" }
        guard values.allSatisfy(\.isFinite) else { return "Invalid fan target" }
        if desired != nil, let owner, owner != client { return Self.busy }
        lastContact = now()
        if values.allSatisfy({ $0 < 0 }) { return release(client: client) }
        guard let count = fanCount else {
            dropOverride()
            requestReleaseAll()
            return "The fans can't be identified yet, so they were left to macOS"
        }
        // Refuse to hold an override we cannot watch: with no readable temperature the 95 °C failsafe would be blind.
        guard let hot = hottestSensor() else {
            failsafe = false
            dropOverride()
            requestReleaseAll()
            return "Temperature sensors unreadable, so the fans were left to macOS"
        }
        lastMaxTemp = hot
        var targets = (0..<count).map { $0 < values.count ? values[$0] : -1 }
        owner = client
        // Trip before writing, so a low speed is never applied to a Mac that is already too hot.
        if failsafe || hot >= HelperConstants.criticalTemperature {
            failsafe = true
            desired = targets
            setAllMaximum()
            return nil
        }
        var error: String?
        for fan in 0..<count {
            if targets[fan] < 0 {
                if isForced(fan) != false { pending.insert(fan) }
                continue
            }
            pending.remove(fan)
            do {
                try setTarget(fan, targets[fan])
            } catch let failure {
                // It may have been forced before the speed was rejected: hand this one back.
                targets[fan] = -1
                pending.insert(fan)
                error = error ?? "\(failure)"
            }
        }
        if targets.allSatisfy({ $0 < 0 }) { dropOverride() } else { desired = targets }
        return attemptRelease() ?? error
    }

    public func release(client: Int32) -> String? {
        guard !stopped else { return nil }
        if desired != nil, let owner, owner != client { return nil } // not yours to cancel
        lastContact = now()
        dropOverride()
        guard !failsafe else { return nil } // stays at maximum until cool, then releases
        requestReleaseAll()
        return attemptRelease()
    }

    /// The owning process has no connection left.
    public func clientGone(_ client: Int32) {
        guard !stopped, owner == client else { return }
        dropOverride()
        if !failsafe { requestReleaseAll() }
    }

    // MARK: Safety loop (about once a second)

    public func tick() {
        guard !stopped else { return }
        // Idle: macOS owns thermals and there is nothing to guard, so skip the temperature sweep.
        guard desired != nil || failsafe || hasUnconfirmedRelease || unlockPending else { return }
        if recoverAll { requestReleaseAll() }
        attemptRelease()
        guard desired != nil || failsafe || hasUnconfirmedRelease else { return }
        guard let hot = hottestSensor() else {
            // Blind: holding an override or a latched failsafe would be unsafe, so hand the fans back.
            if desired != nil || failsafe {
                failsafe = false
                dropOverride()
                requestReleaseAll()
            }
            return
        }
        lastMaxTemp = hot
        if failsafe, hot < HelperConstants.criticalRelease {
            failsafe = false
            if let desired {
                for (fan, rpm) in desired.enumerated() where rpm >= 0 { try? setTarget(fan, rpm) }
                for (fan, rpm) in desired.enumerated() where rpm < 0 { if isForced(fan) != false { pending.insert(fan) } }
            } else {
                requestReleaseAll()
            }
        } else if !failsafe, hot >= HelperConstants.criticalTemperature, desired != nil || !pending.isEmpty {
            failsafe = true
        }
        if failsafe {
            setAllMaximum()
            return
        }
        if desired != nil, now() - lastContact > .seconds(HelperConstants.clientTimeout) {
            dropOverride()
            requestReleaseAll()
        }
    }

    // MARK: Shutdown

    /// Refuses all further writes, then hands every fan back, retrying briefly until each one confirms.
    public func shutdown(pause: () -> Void = { Thread.sleep(forTimeInterval: 0.2) }) {
        stopped = true
        failsafe = false
        dropOverride()
        requestReleaseAll()
        for _ in 0..<15 where hasUnconfirmedRelease || unlockPending {
            pause()
            if recoverAll { requestReleaseAll() } else { attemptRelease() }
        }
    }
}
