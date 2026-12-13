import Foundation
import ServiceManagement

enum HelperState: Equatable {
    case notInstalled
    case requiresApproval
    case ready
    case unreachable(String)
    case notFound

    var isReady: Bool { self == .ready }
}

/// App-side end of the privileged helper: registration (SMAppService) and XPC.
@MainActor
final class HelperClient {
    private let daemon = SMAppService.daemon(plistName: HelperConstants.daemonPlist)
    private var connection: NSXPCConnection?

    var registrationState: HelperState {
        switch daemon.status {
        case .notRegistered: .notInstalled
        case .requiresApproval: .requiresApproval
        case .enabled: .ready
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }

    /// Registers the daemon. macOS then asks the user to approve it once in System Settings → Login Items.
    func register() throws {
        try daemon.register()
    }

    func unregister() async throws {
        try await daemon.unregister()
        connection?.invalidate()
        connection = nil
    }

    func openApprovalSettings() { SMAppService.openSystemSettingsLoginItems() }

    // MARK: XPC

    private func makeConnection() -> NSXPCConnection {
        if let connection { return connection }
        let c = NSXPCConnection(machServiceName: HelperConstants.machService, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: ZephyrHelperProtocol.self)
        // Only clear the stored connection if it is still this one; a newer connection must survive a late callback.
        c.invalidationHandler = { [weak self, weak c] in Task { @MainActor in if self?.connection === c { self?.connection = nil } } }
        c.interruptionHandler = { [weak self, weak c] in
            Task { @MainActor in
                if self?.connection === c { self?.connection = nil }
                c?.invalidate()
            }
        }
        c.resume()
        connection = c
        return c
    }

    /// Every call has a deadline: a stalled helper must never hang the app, least of all while it is quitting.
    private func perform<T>(timeout: TimeInterval = 5,
                            _ body: @escaping (ZephyrHelperProtocol, @escaping (T) -> Void) -> Void,
                            onFailure: @escaping (Error) -> T) async -> T {
        let c = makeConnection()
        return await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
            let gate = OnceGate()
            let watchdog = DispatchWorkItem { [weak self, weak c] in
                guard gate.claim() else { return }
                cont.resume(returning: onFailure(HelperTimeout()))
                // A connection to a helper that stopped answering is useless: start a fresh one next time.
                Task { @MainActor in
                    if let c, self?.connection === c { self?.connection = nil; c.invalidate() }
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: watchdog)
            let proxy = c.remoteObjectProxyWithErrorHandler { error in
                watchdog.cancel()
                if gate.claim() { cont.resume(returning: onFailure(error)) }
            } as? ZephyrHelperProtocol
            guard let proxy else {
                watchdog.cancel()
                if gate.claim() { cont.resume(returning: onFailure(CocoaError(.xpcConnectionInvalid))) }
                return
            }
            body(proxy) { value in
                watchdog.cancel()
                if gate.claim() { cont.resume(returning: value) }
            }
        }
    }

    /// Returns an error description, or nil on success.
    func setFanTargets(_ rpms: [Double]) async -> String? {
        let numbers = rpms.map { NSNumber(value: $0) }
        return await perform({ proxy, reply in proxy.setFanTargets(numbers, reply: reply) },
                             onFailure: { "\($0.localizedDescription)" })
    }

    func restoreAutomatic() async -> String? {
        await perform(timeout: 2, { proxy, reply in proxy.restoreAutomatic(reply: reply) },
                      onFailure: { "\($0.localizedDescription)" })
    }

    /// Returns an error description, or nil on success. Allows for the helper running `pmset`.
    func setKeepAwake(_ on: Bool, externalDisplay: Bool, sleepIfLidClosed: Bool) async -> String? {
        await perform(timeout: 20, { proxy, reply in
            proxy.setKeepAwake(on, externalDisplay: externalDisplay, sleepIfLidClosed: sleepIfLidClosed, reply: reply)
        }, onFailure: { "\($0.localizedDescription)" })
    }

    /// True while a fan that was told to return to macOS still hasn't confirmed it.
    func releasePending() async -> Bool {
        await perform(timeout: 3, { proxy, reply in proxy.status { reply($0["releasePending"]?.boolValue ?? false) } },
                      onFailure: { _ in false })
    }

    func ping() async -> String? {
        await perform(timeout: 3, { proxy, reply in proxy.version { reply($0) } }, onFailure: { _ in nil })
    }
}

private struct HelperTimeout: LocalizedError {
    var errorDescription: String? { "The fan helper didn't answer in time." }
}

private final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
