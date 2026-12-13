import AppKit
import Observation

/// "Stay awake for Claude": keeps the Mac awake with the lid closed while Claude is open, within the limits in
/// `AwakePolicy`. The root helper flips the sleep setting; locking and dimming happen here.
@MainActor
@Observable
final class LidAwakeController {
    static let claudeBundleID = "com.anthropic.claudefordesktop"

    // MARK: User settings
    var enabled: Bool { didSet { defaults.set(enabled, forKey: "awakeEnabled"); changed() } }
    var onlyWhileCharging: Bool { didSet { defaults.set(onlyWhileCharging, forKey: "awakeOnlyCharging"); changed() } }
    var batteryFloor: Double { didSet { defaults.set(batteryFloor, forKey: "awakeBatteryFloor"); changed() } }

    // MARK: State
    private(set) var holding = false
    private(set) var block: AwakePolicy.Block?
    private(set) var lastError: String?
    /// Lid closed on its own (no monitor) while Zephyr is keeping the Mac awake.
    private(set) var closedAndAwake = false

    @ObservationIgnored private let helper: HelperClient
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var snapshot = Snapshot.empty
    @ObservationIgnored private var helperSupported = false
    // Monotonic times throughout: changing the clock must not stretch a safety limit.
    @ObservationIgnored private var claudeLastSeen: ContinuousClock.Instant?
    @ObservationIgnored private var hotSince: ContinuousClock.Instant?
    @ObservationIgnored private var lastRenewal: ContinuousClock.Instant?
    @ObservationIgnored private var lockRequested: ContinuousClock.Instant?
    @ObservationIgnored private var snapshotAt: ContinuousClock.Instant?
    /// The last battery reading that succeeded, and when.
    @ObservationIgnored private var power: (battery: BatteryInfo, adapter: AdapterInfo, at: ContinuousClock.Instant)?
    @ObservationIgnored private var lockFailed = false
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var commandChain: Task<Void, Never>?
    @ObservationIgnored private var renewing = false
    @ObservationIgnored private var poweringOff = false
    @ObservationIgnored private var quitting = false

    init(helper: HelperClient) {
        self.helper = helper
        enabled = defaults.bool(forKey: "awakeEnabled")
        onlyWhileCharging = defaults.bool(forKey: "awakeOnlyCharging")
        let floor = defaults.double(forKey: "awakeBatteryFloor")
        batteryFloor = floor > 0 ? min(max(floor, 10), 50) : 20
    }

    /// Call once at launch: undo a dimmed screen left by a crash, and notice a restart or shutdown.
    func start() {
        if !LidMonitor.isClosed { LidScreen.restore() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.poweringOff = true }
        }
    }

    /// `helperVersion` is nil when the last ping failed. One missed ping must not put a closed Mac to sleep, so an
    /// existing hold carries on; if the helper really is gone, the hold expires there by itself.
    func update(with snap: Snapshot, helperVersion: String?) {
        snapshot = snap
        let now = ContinuousClock.now
        snapshotAt = now
        if snap.battery.present { power = (snap.battery, snap.adapter, now) }
        helperSupported = helperVersion == HelperConstants.helperVersion || (holding && helperVersion == nil) || LidScreen.dryRun
        evaluate()
    }

    private func changed() {
        lockFailed = false
        evaluate()
    }

    private func evaluate() {
        guard !quitting else { return }
        guard enabled, helperSupported, !lockFailed else {
            block = nil
            return stop()
        }
        let now = ContinuousClock.now
        if !NSRunningApplication.runningApplications(withBundleIdentifier: Self.claudeBundleID).isEmpty { claudeLastSeen = now }
        let lidClosed = LidMonitor.isClosed
        let external = LidScreen.hasExternalDisplay

        if lidClosed, !external, AwakePolicy.isHot(snapshot.safetyMax) {
            if hotSince == nil { hotSince = now }
        } else {
            hotSince = nil
        }
        // A missed sample or two is tolerated; a longer silence means the limits can't be checked.
        let gap = Duration.seconds(AwakePolicy.dataGap)
        let laptop = LidMonitor.hasLid
        let stale = snapshotAt.map { now - $0 > gap } ?? true || (laptop && (power.map { now - $0.at > gap } ?? true))
        let battery = power?.battery ?? snapshot.battery
        let adapter = power?.adapter ?? snapshot.adapter
        let claudeWindow = Duration.seconds(holding ? AwakePolicy.claudeGrace : 5)
        let input = AwakePolicy.Input(
            holding: holding,
            stale: stale,
            claudeRunning: claudeLastSeen.map { now - $0 <= claudeWindow } ?? false,
            lidClosed: lidClosed,
            externalDisplay: external,
            hasBattery: laptop,
            batteryPercent: battery.percent,
            onAC: adapter.connected,
            draining: adapter.connected && (battery.amperage ?? 0) < -0.05,
            floor: batteryFloor,
            onlyWhileCharging: onlyWhileCharging,
            overheated: AwakePolicy.overheated(hotSince: hotSince, now: now, critical: snapshot.pressure == .critical))
        let next = AwakePolicy.block(input)
        // "Too hot" stays on screen after the release, until the lid is opened again.
        if !(block == .tooHot && next == .lidAlreadyClosed) { block = next }
        if next == nil { begin() } else { stop() }
    }

    // MARK: Holding

    private func begin() {
        if !holding {
            if LidScreen.dryRun { NSLog("dry run: holding") }
            holding = true
            lastRenewal = nil
            // App Nap would slow the timers that lock the screen and renew the hold once the lid is closed.
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Keeping the Mac reachable with the lid closed")
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.tick()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private func stop() {
        closedAndAwake = false
        lockRequested = nil
        // Restore even with the lid shut when letting go: Zephyr may not be around when it opens.
        if holding || !LidMonitor.isClosed { LidScreen.restore() }
        guard holding else { return }
        if LidScreen.dryRun { NSLog("%@", "dry run: releasing (\(block.map { "\($0)" } ?? "switched off or quitting"))") }
        holding = false
        ticker?.cancel()
        ticker = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        send(false, sleepIfLidClosed: !poweringOff)
    }

    /// Once a second while holding: re-check every limit, react to the lid quickly, and renew the hold.
    private func tick() {
        // Renewal depends on this passing now, not on whenever the sensor loop last happened to run.
        evaluate()
        guard holding else { return }
        let lidClosed = LidMonitor.isClosed
        let external = LidScreen.hasExternalDisplay
        let now = ContinuousClock.now
        if lidClosed, !external {
            // Also covers a monitor being unplugged while closed, and a lock that was lifted again.
            if !closedAndAwake || (lockRequested == nil && !LidScreen.isLocked && !LidScreen.dryRun) {
                closedAndAwake = true
                LidScreen.lock()
                lockRequested = now
            }
            LidScreen.dim()
            // Never stay awake, closed and unlocked: if the lock didn't take, let the Mac sleep instead.
            if let asked = lockRequested, now - asked > .seconds(4) {
                lockRequested = nil
                if !LidScreen.isLocked, !LidScreen.dryRun {
                    lockFailed = true
                    lastError = "Zephyr couldn't lock the screen, so it stopped keeping the Mac awake. Switch the option off and on to try again."
                    return stop()
                }
            }
        } else {
            closedAndAwake = false
            lockRequested = nil
            if !lidClosed { LidScreen.restore() }
        }
        if !renewing, lastRenewal.map({ now - $0 >= .seconds(10) }) ?? true {
            lastRenewal = now
            send(true, sleepIfLidClosed: true)
        }
    }

    private func send(_ on: Bool, sleepIfLidClosed: Bool) {
        let external = LidScreen.hasExternalDisplay
        if LidScreen.dryRun { return NSLog("%@", "dry run: keep awake \(on), sleep if closed \(sleepIfLidClosed)") }
        let previous = commandChain
        if on { renewing = true }
        commandChain = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            defer { if on { self.renewing = false } }
            guard !on || self.holding else { return } // released since this renewal was queued
            let error = await self.helper.setKeepAwake(on, externalDisplay: external, sleepIfLidClosed: sleepIfLidClosed)
            self.lastError = error
            if error != nil, on { self.lastRenewal = ContinuousClock.now - .seconds(5) } // try again in 5 s
        }
    }

    /// Called as the app terminates; the helper also releases the hold if we simply vanish.
    func releaseForQuit() async {
        quitting = true
        stop()
        await commandChain?.value
    }

    var statusLine: String? {
        guard enabled else { return nil }
        if holding {
            if closedAndAwake { return "Awake with the lid closed for Claude" }
            // With a monitor attached this is ordinary clamshell use: no lock, dimming or heat cut-off.
            if LidScreen.hasExternalDisplay { return "Staying awake; with a monitor attached Zephyr won't lock or heat-limit" }
            return "Will stay awake for Claude if you close the lid"
        }
        if !helperSupported { return "Stay awake needs the updated fan helper" }
        if lockFailed { return "Stopped: the screen couldn't be locked" }
        return block?.message
    }
}
