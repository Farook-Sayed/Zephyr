import Foundation

/// Checks for the safety rules, run by `--selftest`. The fan checks use fake registers, so faults that real
/// hardware can't be made to produce on demand (refused writes, unreadable keys) are exercised safely.
enum RuleTests {
    /// Returns a description of every failed check.
    static func run() -> [String] {
        var failures: [String] = []
        fanSupervisor(&failures)
        stayAwake(&failures)
        curve(&failures)
        data(&failures)
        return failures
    }

    // MARK: Fans

    private final class FakeSMC: FanRegisters {
        var values: [String: Double] = [
            "FNum": 2,
            "F0md": 0, "F0Mn": 2000, "F0Mx": 7000, "F0Tg": 0,
            "F1md": 0, "F1Mn": 2000, "F1Mx": 7000, "F1Tg": 0,
            "Tp01": 50,
        ]
        /// Writes to these keys throw.
        var refused = Set<String>()
        /// Writes to these keys succeed but change nothing.
        var ignored = Set<String>()

        func number(_ key: String) -> Double? { values[key] }
        func exists(_ key: String) -> Bool { values[key] != nil }
        func dataType(_ key: String) -> String? { values[key] == nil ? nil : "flt " }
        func allKeys() -> [String] { Array(values.keys) }
        private func store(_ key: String, _ value: Double) throws {
            if refused.contains(key) { throw SMCError.notPermitted(key) }
            if !ignored.contains(key) { values[key] = value }
        }
        func write(_ key: String, bytes: [UInt8]) throws { try store(key, bytes.reduce(0) { $0 * 256 + Double($1) }) }
        func writeByte(_ key: String, _ value: UInt8) throws { try store(key, Double(value)) }
        func writeNumber(_ key: String, _ value: Double) throws { try store(key, value) }
    }

    private final class Clock {
        var now = ContinuousClock.now
        func advance(_ seconds: Int) { now = now + .seconds(seconds) }
    }

    private static func fanSupervisor(_ failures: inout [String]) {
        func check(_ name: String, _ ok: Bool) { if !ok { failures.append("fans: \(name)") } }
        func make(_ prepare: (FakeSMC) -> Void = { _ in }) -> (FakeSMC, FanSupervisor, Clock) {
            let smc = FakeSMC(), clock = Clock()
            prepare(smc)
            return (smc, FanSupervisor(registers: smc, now: { clock.now }), clock)
        }

        do {
            let (smc, fans, _) = make { $0.values["F0md"] = 1; $0.refused = ["F0md"] }
            fans.tick()
            check("a refused release stays pending", fans.hasUnconfirmedRelease)
            smc.refused = []
            fans.tick(); fans.tick()
            check("a refused release is retried", !fans.hasUnconfirmedRelease && smc.values["F0md"] == 0)
        }
        do {
            let (smc, fans, _) = make()
            _ = fans.apply([3000, 3000], client: 1)
            smc.ignored = ["F0md"]
            _ = fans.release(client: 1)
            fans.tick(); fans.tick()
            check("an unconfirmed release stays pending", fans.hasUnconfirmedRelease)
            smc.values["Tp01"] = 96
            fans.tick()
            check("an unreleased fan is still protected from heat", fans.failsafe && smc.values["F0Tg"] == 7000)
        }
        do {
            let (smc, fans, _) = make()
            _ = fans.apply([2000, 2000], client: 1)
            smc.refused = ["F1md"]
            let message = fans.release(client: 1)
            check("a refused release is reported", message != nil && fans.hasUnconfirmedRelease && smc.values["F0md"] == 0)
        }
        do {
            let (smc, fans, _) = make { $0.values["F1md"] = 1; $0.values["F1Mx"] = nil }
            fans.tick()
            check("a fan without limits is still released", smc.values["F1md"] == 0)
        }
        do {
            let (smc, fans, _) = make { $0.values["F0md"] = 1; $0.values["FNum"] = nil }
            check("an unknown fan count is not zero fans", fans.hasUnconfirmedRelease)
            check("no override while fans are unknown", fans.apply([3000, 3000], client: 1) != nil)
            smc.values["FNum"] = 2
            fans.tick(); fans.tick()
            check("recovery resumes once fans are known", smc.values["F0md"] == 0 && !fans.hasUnconfirmedRelease)
        }
        do {
            let (smc, fans, _) = make()
            smc.refused = ["F1Tg"]
            let message = fans.apply([4000, 4000], client: 1)
            fans.tick()
            check("a partial failure is reported", message != nil)
            check("only the failed fan goes back to macOS", smc.values["F1md"] == 0 && smc.values["F0md"] == 1 && fans.desired == [4000, -1])
        }
        do {
            let (smc, fans, _) = make()
            _ = fans.apply([-1, 4000], client: 1)
            check("targets stay with their fan", smc.values["F0md"] == 0 && smc.values["F1Tg"] == 4000)
        }
        do {
            let (smc, fans, _) = make()
            _ = fans.apply([4000, 4000], client: 1)
            fans.shutdown(pause: {})
            check("shutdown releases every fan", smc.values["F0md"] == 0 && smc.values["F1md"] == 0)
            check("nothing is written after shutdown", fans.apply([5000, 5000], client: 1) != nil && smc.values["F0md"] == 0)
            smc.values["Tp01"] = 99
            fans.tick()
            check("no failsafe write after shutdown", smc.values["F0md"] == 0)
        }
        do {
            let (smc, fans, clock) = make()
            _ = fans.apply([4000, 4000], client: 1)
            clock.advance(19); fans.tick()
            check("heartbeat: holds before the timeout", smc.values["F0md"] == 1)
            clock.advance(2); fans.tick(); fans.tick()
            check("heartbeat: releases after it", smc.values["F0md"] == 0 && fans.desired == nil)
        }
        do {
            let (smc, fans, _) = make()
            _ = fans.apply([4000, 4000], client: 1)
            check("a second copy can't take over", fans.apply([2000, 2000], client: 2) != nil && smc.values["F0Tg"] == 4000)
            _ = fans.release(client: 2)
            check("a second copy can't cancel", smc.values["F0md"] == 1)
            fans.clientGone(2)
            check("another copy leaving changes nothing", smc.values["F0md"] == 1)
            fans.clientGone(1)
            check("the owner leaving releases", smc.values["F0md"] == 0)
        }
        do {
            let (smc, fans, _) = make { $0.values["Tp01"] = 96 }
            _ = fans.apply([2000, 2000], client: 1)
            check("too hot: a low speed is never written", fans.failsafe && smc.values["F0Tg"] == 7000)
            smc.values["Tp01"] = 80
            fans.tick()
            check("cooled: the chosen speed returns", !fans.failsafe && smc.values["F0Tg"] == 2000)
        }
        do {
            let (smc, fans, _) = make()
            _ = fans.apply([4000, 4000], client: 1)
            smc.values["Tp01"] = nil
            fans.tick(); fans.tick()
            check("blind sensors: fans go back to macOS", smc.values["F0md"] == 0 && fans.desired == nil)
        }
    }

    // MARK: Stay awake

    private static func stayAwake(_ failures: inout [String]) {
        let base = AwakePolicy.Input(holding: false, stale: false, appRunning: true, lidClosed: false, externalDisplay: false,
                                     hasBattery: true, batteryPercent: 60, onAC: true, draining: false, floor: 20,
                                     onlyWhileCharging: false, overheated: false)
        func expect(_ name: String, _ want: AwakePolicy.Block?, _ change: (inout AwakePolicy.Input) -> Void) {
            var i = base
            change(&i)
            if AwakePolicy.block(i) != want { failures.append("awake: \(name): got \(String(describing: AwakePolicy.block(i)))") }
        }
        expect("lid open, on AC", nil) { _ in }
        expect("no recent readings", .noData) { $0.stale = true; $0.holding = true }
        expect("no chosen app open", .appNotRunning) { $0.appRunning = false }
        expect("low battery on AC still holds", nil) { $0.batteryPercent = 5 }
        expect("weak charger below floor", .batteryLow) { $0.batteryPercent = 18; $0.draining = true }
        expect("on battery above margin", nil) { $0.onAC = false }
        expect("won't start just above floor", .batteryLow) { $0.onAC = false; $0.batteryPercent = 22 }
        expect("keeps holding just above floor", nil) { $0.onAC = false; $0.batteryPercent = 22; $0.holding = true }
        expect("releases at floor", .batteryLow) { $0.onAC = false; $0.batteryPercent = 20; $0.holding = true }
        expect("only while charging", .onBattery) { $0.onAC = false; $0.onlyWhileCharging = true }
        expect("never starts with lid closed", .lidAlreadyClosed) { $0.lidClosed = true }
        expect("keeps holding when lid closes", nil) { $0.lidClosed = true; $0.holding = true }
        expect("too hot, closed", .tooHot) { $0.lidClosed = true; $0.holding = true; $0.overheated = true }
        expect("too hot, lid open", nil) { $0.overheated = true }
        expect("monitor attached, closed", nil) { $0.lidClosed = true; $0.externalDisplay = true; $0.overheated = true }

        let t = ContinuousClock.now
        func open(_ name: String, _ want: [RemoteApp], chosen: [RemoteApp], seen: [RemoteApp: Int], holding: Bool = false) {
            let got = AwakePolicy.openApps(chosen: chosen, lastSeen: seen.mapValues { t - .seconds($0) }, now: t, holding: holding)
            if got != want { failures.append("awake apps: \(name): got \(got)") }
        }
        let both = RemoteApp.allCases
        open("ChatGPT alone", [.chatGPT], chosen: [.chatGPT], seen: [.chatGPT: 0])
        open("Claude open but unticked", [], chosen: [.chatGPT], seen: [.claude: 0])
        open("unticking drops a held app at once", [.chatGPT], chosen: [.chatGPT], seen: [.claude: 0, .chatGPT: 0], holding: true)
        open("both open", both, chosen: both, seen: [.claude: 0, .chatGPT: 0])
        open("nothing ticked", [], chosen: [], seen: [.claude: 0, .chatGPT: 0], holding: true)
        open("never seen", [], chosen: both, seen: [:])
        open("restart while holding", [.chatGPT], chosen: both, seen: [.chatGPT: 59], holding: true)
        open("gone for good", [], chosen: both, seen: [.chatGPT: 61], holding: true)
        open("seen too long ago to start", [], chosen: both, seen: [.chatGPT: 6])

        if AwakePolicy.overheated(hotSince: t - .seconds(119), now: t, critical: false) { failures.append("heat: released before 2 min") }
        if !AwakePolicy.overheated(hotSince: t - .seconds(121), now: t, critical: false) { failures.append("heat: not released after 2 min") }
        if !AwakePolicy.overheated(hotSince: nil, now: t, critical: true) { failures.append("heat: critical pressure ignored") }
        if !AwakePolicy.isHot(nil) || !AwakePolicy.isHot(91) || AwakePolicy.isHot(90) { failures.append("heat: threshold") }
        if AwakePolicy.lidCooling(active: false, hottest: 50, low: 45) || !AwakePolicy.lidCooling(active: false, hottest: 51, low: 45)
            || !AwakePolicy.lidCooling(active: true, hottest: 46, low: 45) || AwakePolicy.lidCooling(active: true, hottest: 45, low: 45)
            || AwakePolicy.lidCooling(active: true, hottest: nil, low: 45) { failures.append("closed-lid fan hysteresis") }

        // One GPU hotspot must not be averaged away for safety decisions.
        var s = Snapshot()
        s.temps = [TempReading(id: "a", label: "", group: .gpu, celsius: 94), TempReading(id: "b", label: "", group: .gpu, celsius: 68)]
        if s.safetyMax != 94 { failures.append("heat: hotspot hidden by an average") }
    }

    private static func curve(_ failures: inout [String]) {
        let nodes = [(40.0, 30.0), (60, 90), (60.2, 30), (85, 100)].map { CurveNode(temperature: $0.0, percent: $0.1) }
        if FanPolicy.normalized(nodes).map(\.temperature) != [40, 60, 85] { failures.append("curve: duplicate temperatures kept") }
        if FanPolicy.normalized([]).count != FanPolicy.defaultCurve.count { failures.append("curve: empty curve not replaced") }
    }

    // MARK: Data

    private static func data(_ failures: inout [String]) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zephyr-rules-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        // A conversation resumed days later keeps writing to its original, older folder.
        func rollout(_ day: String, used: Int, at time: String) {
            let folder = root.appendingPathComponent("2026/01/\(day)")
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let line = #"{"timestamp":"\#(time)","payload":{"rate_limits":{"primary":{"used_percent":\#(used),"window_minutes":300}}}}"# + "\n"
            try? line.write(to: folder.appendingPathComponent("rollout-\(day).jsonl"), atomically: true, encoding: .utf8)
        }
        rollout("01", used: 90, at: "2026-01-05T00:00:00Z")
        rollout("02", used: 10, at: "2026-01-02T00:00:00Z")
        rollout("03", used: 20, at: "2026-01-03T00:00:00Z")
        if CodexSessionLog(root: root).latest()?.windows.first?.usedPercent != 90 { failures.append("codex: resumed conversation missed") }

        let big = root.appendingPathComponent("big")
        try? Data(count: 2_000).write(to: big)
        if ClaudeUsageRecorder.boundedFile(big, limit: 1_000) != nil { failures.append("input: oversized file accepted") }
        if ClaudeUsageRecorder.boundedFile(big, limit: 4_000)?.count != 2_000 { failures.append("input: valid file rejected") }

        var memory = MemoryInfo()
        memory.totalBytes = 16 << 30
        memory.swapUsedBytes = 4 << 30
        memory.topProcesses = [ProcessMemory(id: "/Applications/Xcode.app", name: "Xcode", bytes: 4 << 30, processCount: 1, appPath: "/Applications/Xcode.app")]
        let tips = MemoryAdvisor.tips(for: memory)
        if tips.first(where: { $0.quitName == "Xcode" })?.detail.hasPrefix("Development tools") != true { failures.append("memory: Xcode mistaken for another app") }
        if tips.contains(where: { $0.id == "swap" || $0.id == "restart" }) { failures.append("memory: swap advice without pressure") }
    }
}
