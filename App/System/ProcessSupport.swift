import Foundation

extension Process {
    /// Asks the process to stop and, if it ignores SIGTERM, kills it a second later. Used for the command-line
    /// tools Zephyr launches to read usage, so a wedged child can't outlive its timeout.
    func stopForcefully() {
        guard isRunning else { return }
        terminate()
        let pid = processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
            // Re-check right before killing so a recycled process id can never be hit.
            if let self, self.isRunning, self.processIdentifier == pid { kill(pid, SIGKILL) }
        }
    }
}
