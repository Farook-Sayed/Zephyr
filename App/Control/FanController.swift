import Foundation
import Observation
@preconcurrency import UserNotifications

/// Decides what every fan should be doing and talks to the helper. All policy lives here (and in
/// `FanPolicy`); the helper only executes writes and enforces its own independent safety limits.
@MainActor
@Observable
final class FanController {
    // MARK: User settings
    private(set) var mode: FanMode = .automatic
    var syncAll: Bool {
        didSet {
            defaults.set(syncAll, forKey: "syncAll")
            if syncAll { unifyManualPercent() } // otherwise a fan would keep a speed the single slider doesn't show
        }
    }
    var manualPercent: [Double] { didSet { defaults.set(manualPercent, forKey: "manualPercent") } }
    var curveNodes: [CurveNode]
    /// With the lid closed and the Mac cool, give the fans back to macOS whatever mode is selected.
    var lidCoolDownEnabled: Bool { didSet { defaults.set(lidCoolDownEnabled, forKey: "lidCoolEnabled") } }
    /// "Cool" means the hottest of CPU, GPU and SSD is at or below this (°C).
    var lidCoolThreshold: Double { didSet { defaults.set(lidCoolThreshold, forKey: "lidCoolThreshold") } }
    var curveSensor: CurveSensor { didSet { defaults.set(curveSensor.rawValue, forKey: "curveSensor") } }

    // MARK: State
    private(set) var failsafeActive = false
    private(set) var coolDownActive = false
    /// Set by `LidAwakeController`: the lid is closed with no monitor and Zephyr is keeping the Mac awake.
    @ObservationIgnored var lidClosedAwake = false
    /// Fan assist for that case while the mode is Automatic.
    private(set) var lidCooling = false
    private(set) var helperState: HelperState = .notInstalled
    private(set) var helperNotice: String?
    private(set) var lastError: String?
    private(set) var lastTargets: [Double] = []

    @ObservationIgnored private let helper: HelperClient
    private(set) var helperVersion: String?
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var slewState: [Int: Double] = [:]
    /// Last target computed for each fan, by hardware index, for polls where that fan can't be read.
    @ObservationIgnored private var lastTargetByFan: [Int: Double] = [:]
    @ObservationIgnored private var missedPings = 0
    @ObservationIgnored private var lastSentTargets: [Double] = []
    @ObservationIgnored private var lastSendDate: ContinuousClock.Instant?
    @ObservationIgnored private var overriding = false
    @ObservationIgnored private var lastHelperCheck: ContinuousClock.Instant?
    @ObservationIgnored private var lastUpdate = ContinuousClock.now
    /// Helper commands run strictly in order; `generation` invalidates anything queued before a mode change.
    @ObservationIgnored private var commandChain: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    static let failsafeTrip = HelperConstants.criticalTemperature
    static let failsafeRelease = HelperConstants.criticalRelease
    static let lidResumeMargin = 5.0

    init(helper: HelperClient) {
        self.helper = helper
        syncAll = defaults.object(forKey: "syncAll") as? Bool ?? true
        var saved = defaults.array(forKey: "manualPercent") as? [Double] ?? []
        if defaults.object(forKey: "syncAll") as? Bool ?? true, let first = saved.first {
            saved = Array(repeating: first, count: saved.count)
        }
        manualPercent = saved
        curveSensor = CurveSensor(rawValue: defaults.string(forKey: "curveSensor") ?? "") ?? .cpu
        if let data = defaults.data(forKey: "curveNodes"), let nodes = try? JSONDecoder().decode([CurveNode].self, from: data), nodes.count >= 2 {
            curveNodes = nodes
        } else {
            curveNodes = FanPolicy.defaultCurve
        }
        lidCoolDownEnabled = defaults.object(forKey: "lidCoolEnabled") as? Bool ?? true
        let storedThreshold = defaults.double(forKey: "lidCoolThreshold")
        #if DEBUG
        let thresholdCeiling = 99.0 // tests can treat a warm Mac as cool; release builds are capped at 60 °C
        #else
        let thresholdCeiling = 60.0
        #endif
        lidCoolThreshold = storedThreshold > 0 ? min(max(storedThreshold, 30), thresholdCeiling) : 45
        curveNodes = FanPolicy.normalized(curveNodes)
        #if DEBUG
        // Launch argument for testing: `--mode manual`. Not available in release builds.
        if let i = CommandLine.arguments.firstIndex(of: "--mode"), i + 1 < CommandLine.arguments.count,
           let m = FanMode(rawValue: CommandLine.arguments[i + 1]) { mode = m }
        #endif
    }

    /// Called when an edit finishes (not on every drag frame).
    func persistCurve() {
        if let data = try? JSONEncoder().encode(curveNodes) { defaults.set(data, forKey: "curveNodes") }
    }

    // MARK: Intent

    private static let helperUnavailableSuffix = ", which isn't available right now."

    func setMode(_ new: FanMode) {
        guard new != mode else { return }
        // Don't arm an override that would only take effect later, when the helper turns up.
        guard new == .automatic || helperState.isReady else {
            lastError = "\(new.title) needs the fan helper\(Self.helperUnavailableSuffix)"
            return
        }
        mode = new
        generation += 1
        slewState.removeAll()
        lastTargetByFan.removeAll()
        lastSentTargets = []
        lastError = nil
        if new == .automatic { releaseToSystem() }
    }

    func cycleMode() {
        let order: [FanMode] = [.automatic, .performance, .manual, .fullBlast]
        let i = order.firstIndex(of: mode) ?? -1
        setMode(order[(i + 1) % order.count])
    }

    func percent(forFan i: Int, fan: FanReading?) -> Double {
        if i < manualPercent.count { return manualPercent[i] }
        return fan.map { max($0.minRPM / max($0.maxRPM, 1) * 100, 50) } ?? 50
    }

    func setManualPercent(_ value: Double, fan: Int, fans: [FanReading]) {
        ensureManualCapacity(max(fans.count, fan + 1))
        if syncAll {
            for i in manualPercent.indices { manualPercent[i] = value }
        } else if fan < manualPercent.count {
            manualPercent[fan] = value
        }
    }

    private func ensureManualCapacity(_ n: Int) {
        while manualPercent.count < n { manualPercent.append(syncAll ? manualPercent.first ?? 50 : 50) }
    }

    private func unifyManualPercent() {
        guard let first = manualPercent.first else { return }
        manualPercent = Array(repeating: first, count: manualPercent.count)
    }

    // MARK: Helper lifecycle

    /// Never trust the registration record alone: macOS can say "enabled" while the helper rejects this copy of
    /// the app (wrong location for an ad-hoc install, outdated helper). A real XPC round trip is the truth.
    func refreshHelperState() {
        let registered = helper.registrationState
        Task {
            let version = await helper.ping()
            helperVersion = version
            if let version {
                missedPings = 0
                if lastError?.hasSuffix(Self.helperUnavailableSuffix) == true { lastError = nil }
                let pendingMessage = "The fan helper is still trying to hand the fans back to macOS."
                if await helper.releasePending() {
                    lastError = pendingMessage
                } else if lastError == pendingMessage {
                    lastError = nil
                }
                helperState = .ready
                helperNotice = version == HelperConstants.helperVersion ? nil
                    : "The installed fan helper (v\(version)) is out of date. Download install-helper.sh from github.com/Farook-Sayed/Zephyr/releases and run it again to update it."
            } else {
                // One missed ping changes nothing. After two, forget the chosen mode, so it can't silently
                // come back to life whenever the helper does.
                missedPings += 1
                if missedPings >= 2, mode != .automatic {
                    setMode(.automatic)
                    lastError = "The fan helper stopped answering, so Zephyr went back to Automatic."
                }
                helperNotice = nil
                switch registered {
                case .requiresApproval: helperState = .requiresApproval
                case .ready: helperState = .unreachable("The fan helper is installed but refused or didn't answer this copy of Zephyr. Reinstall it with install-helper.sh from github.com/Farook-Sayed/Zephyr/releases.")
                default: helperState = .notFound
                }
            }
        }
    }

    /// For `--selftest`: the helper's version string, or nil if it can't be reached.
    func pingHelper() async -> String? { await helper.ping() }

    func installHelper() {
        do {
            try helper.register()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refreshHelperState()
        if helper.registrationState == .requiresApproval { helper.openApprovalSettings() }
    }

    func uninstallHelper() {
        setMode(.automatic)
        Task {
            // Hand everything back first, and keep the helper if that fails: it is what retries.
            if helperState.isReady {
                var error = await helper.setKeepAwake(false, externalDisplay: false, sleepIfLidClosed: false)
                if error == nil { error = await helper.restoreAutomatic() }
                if let error {
                    lastError = "The helper was not removed: \(error)"
                    return
                }
            }
            do {
                try await helper.unregister()
                lastError = nil
            } catch {
                lastError = "Couldn't remove the helper: \(error.localizedDescription). If you installed it with install-helper.sh, run uninstall-helper.sh."
            }
            refreshHelperState()
        }
    }

    func openApprovalSettings() { helper.openApprovalSettings() }

    /// Called as the app terminates; the helper also restores automatic control when we disconnect.
    func restoreForQuit() async {
        generation += 1
        releaseToSystem()
        await commandChain?.value
    }

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = commandChain
        commandChain = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    private func releaseToSystem() {
        if LidScreen.dryRun { return NSLog("dry run: fans back to macOS") }
        guard overriding || helperState.isReady else { return }
        overriding = false
        lastTargets = []
        lastSentTargets = []
        enqueue { [self] in
            if let error = await helper.restoreAutomatic(), helperState.isReady { lastError = error }
        }
    }

    // MARK: Control loop

    func update(with snap: Snapshot) {
        let now = ContinuousClock.now
        let dt = (now - lastUpdate) / .seconds(1)
        lastUpdate = now
        if lastHelperCheck.map({ now - $0 > .seconds(30) }) ?? true { lastHelperCheck = now; refreshHelperState() }
        // With no fan readable, nothing is sent and the helper's heartbeat timeout hands the fans back.
        guard !snap.fans.isEmpty else { return }
        let fanCount = max(snap.fanCount, snap.fans.map { $0.id + 1 }.max() ?? 0)
        ensureManualCapacity(fanCount)
        updateFailsafe(snap)
        updateCoolDown(snap)
        updateLidCooling(snap)

        // Lid closed and cool: macOS has the fans. The safety limits above still apply if that changes.
        guard !coolDownActive else { return }
        guard wantsControl else { return }

        let controlTemp = [snap.cpuMax, snap.gpuTemp].compactMap { $0 }.max()
        for fan in snap.fans where fan.hasValidRange {
            let span = max(fan.maxRPM, 1)
            var wantPercent: Double
            var immediate = true
            switch mode {
            case .automatic where lidCooling && !failsafeActive:
                immediate = false
                wantPercent = controlTemp.map { FanPolicy.performancePercent(temp: $0, minPercent: fan.minRPM / span * 100) } ?? 100
            case .automatic, .fullBlast:
                wantPercent = 100
            case .manual:
                wantPercent = percent(forFan: fan.id, fan: fan)
            case .performance:
                immediate = false
                wantPercent = controlTemp.map { FanPolicy.performancePercent(temp: $0, minPercent: fan.minRPM / span * 100) } ?? 100
            case .curve:
                immediate = false
                wantPercent = curveSensor.temperature(in: snap).map { FanPolicy.curvePercent(temp: $0, nodes: curveNodes) } ?? 100
            }
            if failsafeActive { wantPercent = 100; immediate = true }

            let raw = min(max(wantPercent / 100 * span, fan.minRPM), fan.maxRPM)
            let previous = slewState[fan.id] ?? fan.rpm
            let next = immediate ? raw : FanPolicy.slew(current: previous, target: raw, dt: dt, up: 700, down: 220)
            slewState[fan.id] = next
            lastTargetByFan[fan.id] = min(max(next, fan.minRPM), fan.maxRPM)
        }
        // Indexed by hardware fan number, so a missing reading can never shift a speed onto another fan.
        // A fan never read stays with macOS (-1); one that drops out keeps its last target.
        let targets = (0..<fanCount).map { lastTargetByFan[$0] ?? -1 }
        lastTargets = targets
        send(targets)
    }

    private func updateCoolDown(_ snap: Snapshot) {
        let next = FanPolicy.coolDown(active: coolDownActive, lidClosed: snap.lidClosed,
                                      enabled: lidCoolDownEnabled && mode != .automatic && !failsafeActive,
                                      hottest: snap.hottestCore, threshold: lidCoolThreshold, margin: Self.lidResumeMargin)
        guard next != coolDownActive else { return }
        coolDownActive = next
        slewState.removeAll()
        lastSentTargets = []
        if next {
            generation += 1 // drop any fan command still queued from before the hand-over
            releaseToSystem()
        }
    }

    /// Whether Zephyr, not macOS, should be driving the fans right now.
    private var wantsControl: Bool { mode != .automatic || failsafeActive || lidCooling }

    private func updateLidCooling(_ snap: Snapshot) {
        let next = lidClosedAwake && mode == .automatic
            && AwakePolicy.lidCooling(active: lidCooling, hottest: snap.hottestCore, low: lidCoolThreshold)
        guard next != lidCooling else { return }
        lidCooling = next
        slewState.removeAll()
        lastSentTargets = []
        if !next, mode == .automatic, !failsafeActive {
            generation += 1
            releaseToSystem()
        }
    }

    private func updateFailsafe(_ snap: Snapshot) {
        guard let hot = snap.safetyMax else { return }
        if !failsafeActive, hot >= Self.failsafeTrip, mode != .automatic || lidCooling {
            failsafeActive = true
            notifyFailsafe(temp: hot)
        } else if failsafeActive, hot < Self.failsafeRelease {
            // The helper keeps the fans at maximum until the Mac has cooled, whatever mode is selected, so the
            // app mirrors that instead of announcing "Automatic" while the fans are still forced.
            failsafeActive = false
            if mode == .automatic, !lidCooling { releaseToSystem() } // we were only holding them for the failsafe
        }
    }

    private func notifyFailsafe(temp: Double) {
        let body = String(format: "A sensor reached %.0f °C, so Zephyr overrode your fan setting. It returns to normal below %.0f °C.", temp, Self.failsafeRelease)
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = "Fans raised to protect your Mac"
            content.body = body
            content.interruptionLevel = .timeSensitive
            try? await center.add(UNNotificationRequest(identifier: "zephyr.failsafe", content: content, trigger: nil))
        }
    }

    private func send(_ targets: [Double]) {
        if LidScreen.dryRun { return NSLog("%@", "dry run: would set fans to \(targets.map { Int($0) })") }
        guard helperState.isReady else { return }
        let now = ContinuousClock.now
        let changed = zip(targets, lastSentTargets).contains { abs($0 - $1) > 25 } || targets.count != lastSentTargets.count
        // Resend periodically even when unchanged: it doubles as the helper's heartbeat.
        guard changed || lastSendDate.map({ now - $0 > .seconds(5) }) ?? true else { return }
        lastSentTargets = targets
        lastSendDate = now
        overriding = true
        let gen = generation
        enqueue { [self] in
            guard gen == generation, wantsControl else { return } // superseded by a mode change
            if let error = await helper.setFanTargets(targets) {
                lastError = error
                lastSentTargets = []
            } else {
                lastError = nil
            }
        }
    }

    var statusLine: String {
        if failsafeActive { return "Safety override active" }
        if coolDownActive { return "Lid closed and cool: macOS has the fans" }
        if lidCooling { return "Lid closed: cooling while awake" }
        if mode != .automatic, !helperState.isReady { return "Fan helper required" }
        return mode == .automatic ? "Handled by macOS" : mode.title
    }
}
