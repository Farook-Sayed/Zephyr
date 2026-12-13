import Foundation
import Security

// Zephyr privileged helper.
//
// Runs as root under launchd (registered through SMAppService). It exposes two capabilities — writing SMC
// fan registers, and switching system sleep off while the lid is closed — and layers independent safety nets on top:
//   1. Only the Zephyr app may connect: same Team ID, or for ad-hoc builds the exact code hashes recorded at install.
//   2. If the app disappears or stops sending updates, fans go back to automatic control.
//   3. A hardware over-temperature failsafe that runs here, regardless of what the app asks for.
//   4. A keep-awake hold expires unless renewed, and only a setting Zephyr made is ever undone (see SleepHold).

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: - Sleep hold

/// Owns the system-wide `pmset disablesleep` setting on Zephyr's behalf. The setting survives restarts, so a
/// marker file records that Zephyr made it: whatever happens, the next run can find and undo it. It runs on its
/// own queue so a slow `pmset` can never stall the fan failsafe.
final class SleepHold {
    private let queue = DispatchQueue(label: "app.zephyr.helper.sleep")
    private let marker = "/var/db/app.zephyr.Zephyr.keepawake"
    private var held = false
    private var owner: Int32?
    private var externalDisplay = false
    /// Monotonic, so changing the clock can't stretch the lease.
    private var deadline = ContinuousClock.now
    private var stopped = false
    private var timer: DispatchSourceTimer?

    init() {
        queue.sync {
            guard let note = try? String(contentsOfFile: marker, encoding: .utf8) else { return }
            held = true
            externalDisplay = note == "external"
            release(sleepIfLidClosed: true, reason: "left over from an earlier run")
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5.0)
        t.setEventHandler { [weak self] in
            guard let self, self.held, ContinuousClock.now >= self.deadline else { return }
            self.release(sleepIfLidClosed: true, reason: "the app stopped renewing it")
        }
        t.resume()
        timer = t
    }

    func set(_ on: Bool, externalDisplay: Bool, sleepIfLidClosed: Bool, client: Int32, reply: @escaping (String?) -> Void) {
        queue.async {
            guard !self.stopped else { return reply(on ? "The helper is stopping" : nil) }
            if self.held, let owner = self.owner, owner != client {
                return reply(on ? "Another copy of Zephyr is keeping the Mac awake" : nil)
            }
            self.externalDisplay = externalDisplay
            guard on else {
                self.release(sleepIfLidClosed: sleepIfLidClosed, reason: "requested")
                return reply(self.held ? "Couldn't turn sleep back on" : nil)
            }
            let error = self.hold()
            if self.held { self.owner = client }
            reply(error)
        }
    }

    /// The owner's connection dropped. It may only be reconnecting, so give it a moment before letting the Mac sleep.
    func clientGone(_ client: Int32) {
        queue.async {
            guard self.owner == client else { return }
            self.owner = nil
            self.deadline = min(self.deadline, ContinuousClock.now + .seconds(20))
        }
    }

    func shutdown() {
        queue.sync {
            stopped = true
            release(sleepIfLidClosed: true, reason: "helper stopping")
        }
    }

    private func hold() -> String? {
        deadline = ContinuousClock.now + .seconds(HelperConstants.keepAwakeTimeout)
        // Without a known starting point Zephyr couldn't tell its own change from the user's.
        guard let disabled = PowerRoot.bool("SleepDisabled") else { return "Couldn't read the current sleep setting" }
        // Sleep was already off before Zephyr asked: that is the user's own setting, so never claim or undo it.
        if !held, disabled { return nil }
        // Written before the setting changes, and only rewritten when the kind of display changes.
        let note = externalDisplay ? "external" : "builtin"
        if (try? String(contentsOfFile: marker, encoding: .utf8)) != note {
            do {
                try note.write(toFile: marker, atomically: true, encoding: .utf8)
            } catch {
                return "Couldn't record the sleep setting, so it was left unchanged"
            }
        }
        if held, disabled { return nil }
        held = true
        // Also re-applies it if something else switched it back off.
        guard pmset(["-a", "disablesleep", "1"]) else {
            release(sleepIfLidClosed: false, reason: "pmset failed")
            return "macOS refused to disable sleep"
        }
        print("system sleep disabled for the app")
        return nil
    }

    private func release(sleepIfLidClosed: Bool, reason: String) {
        guard held else { return }
        guard pmset(["-a", "disablesleep", "0"]) else {
            deadline = ContinuousClock.now // the timer retries
            owner = nil
            print("could not re-enable sleep (\(reason)); will retry")
            return
        }
        held = false
        owner = nil
        try? FileManager.default.removeItem(atPath: marker)
        print("system sleep re-enabled: \(reason)")
        // Turning the setting off does not put an already-closed Mac to sleep, so ask for it.
        if sleepIfLidClosed, !externalDisplay, PowerRoot.bool("AppleClamshellState") == true {
            _ = pmset(["sleepnow"])
        }
    }

    private func pmset(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return false }
        guard done.wait(timeout: .now() + 8) == .success else {
            kill(process.processIdentifier, SIGKILL)
            return false
        }
        return process.terminationStatus == 0
    }
}

// MARK: - Service

final class HelperService: NSObject, NSXPCListenerDelegate, ZephyrHelperProtocol {
    private let queue = DispatchQueue(label: "app.zephyr.helper.state")
    private let fans: FanSupervisor?
    private var timer: DispatchSourceTimer?
    /// `nil` when this helper can't work out whom to trust, in which case it trusts no one.
    private let requirement: String?
    /// Open connections and the process behind each.
    private var clients: [ObjectIdentifier: Int32] = [:]
    private let sleepHold = SleepHold()

    override init() {
        fans = SMC().map { FanSupervisor(registers: $0) }
        requirement = HelperService.makeRequirement()
        super.init()
        if requirement == nil { print("can't establish which app to trust; refusing all connections") }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1.0)
        t.setEventHandler { [weak self] in self?.fans?.tick() }
        t.resume()
        timer = t
    }

    /// Pins clients to this app. A team-signed helper requires the same Team ID. An ad-hoc one has no identity
    /// to check, so it accepts only the exact builds whose code hashes the installer recorded (`--cdhash`).
    private static func makeRequirement() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        let id = "identifier \"\(HelperConstants.appBundleID)\""
        if let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty {
            return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and \(id)"
        }
        let arguments = CommandLine.arguments
        let hashes = arguments.indices.dropLast()
            .filter { arguments[$0] == "--cdhash" }
            .map { arguments[$0 + 1] }
            .filter { $0.count == 40 && $0.allSatisfy(\.isHexDigit) }
        guard !hashes.isEmpty else { return nil }
        return id + " and (" + hashes.map { "cdhash H\"\($0)\"" }.joined(separator: " or ") + ")"
    }

    // MARK: NSXPCListenerDelegate

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: ZephyrHelperProtocol.self)
        connection.exportedObject = self
        let id = ObjectIdentifier(connection)
        let pid = connection.processIdentifier
        queue.async { self.clients[id] = pid }
        connection.invalidationHandler = { [weak self] in self?.clientDisconnected(id) }
        connection.interruptionHandler = { [weak self] in self?.clientDisconnected(id) }
        connection.resume()
        return true
    }

    private func clientDisconnected(_ id: ObjectIdentifier) {
        queue.async {
            // Interruption and invalidation can both fire for one connection; only the first counts.
            guard let pid = self.clients.removeValue(forKey: id), !self.clients.values.contains(pid) else { return }
            self.fans?.clientGone(pid)
            self.sleepHold.clientGone(pid)
        }
    }

    /// The process making the current XPC call. Only meaningful before hopping to another queue.
    private var caller: Int32 { NSXPCConnection.current()?.processIdentifier ?? 0 }

    // MARK: ZephyrHelperProtocol

    func version(reply: @escaping (String) -> Void) { reply(HelperConstants.helperVersion) }

    func setFanTargets(_ rpms: [NSNumber], reply: @escaping (String?) -> Void) {
        let client = caller
        queue.async {
            guard let fans = self.fans else { return reply("SMC unavailable") }
            reply(fans.apply(rpms.map(\.doubleValue), client: client))
        }
    }

    func restoreAutomatic(reply: @escaping (String?) -> Void) {
        let client = caller
        queue.async { reply(self.fans?.release(client: client)) }
    }

    func status(reply: @escaping ([String: NSNumber]) -> Void) {
        queue.async {
            reply(["override": NSNumber(value: self.fans?.desired != nil),
                   "failsafe": NSNumber(value: self.fans?.failsafe ?? false),
                   "maxTemp": NSNumber(value: self.fans?.lastMaxTemp ?? 0),
                   "releasePending": NSNumber(value: self.fans?.hasUnconfirmedRelease ?? false)])
        }
    }

    func setKeepAwake(_ on: Bool, externalDisplay: Bool, sleepIfLidClosed: Bool, reply: @escaping (String?) -> Void) {
        sleepHold.set(on, externalDisplay: externalDisplay, sleepIfLidClosed: sleepIfLidClosed, client: caller, reply: reply)
    }

    /// Order matters: nothing may write after the final fan release.
    func shutdown() {
        timer?.cancel()
        sleepHold.shutdown()
        queue.sync { fans?.shutdown() }
    }
}

// MARK: - Entry point

let service = HelperService()
let listener = NSXPCListener(machServiceName: HelperConstants.machService)
listener.delegate = service
listener.resume()

// Hand fans back to macOS if launchd stops us.
let signalSources = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        service.shutdown()
        exit(0)
    }
    source.resume()
    return source
}
_ = signalSources

print("ZephyrHelper \(HelperConstants.helperVersion) ready")
RunLoop.main.run()
