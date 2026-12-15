import Foundation

/// A desktop app whose phone remote access is worth staying awake for.
enum RemoteApp: CaseIterable {
    case claude, chatGPT

    var name: String {
        switch self {
        case .claude: "Claude"
        case .chatGPT: "ChatGPT"
        }
    }

    var bundleID: String {
        switch self {
        case .claude: "com.anthropic.claudefordesktop"
        case .chatGPT: "com.openai.codex" // the ChatGPT desktop app, which hosts Codex
        }
    }
}

/// When Zephyr keeps the Mac awake with the lid closed. Pure rules, so `--selftest` can check every one.
enum AwakePolicy {
    /// With the lid closed, a Mac still hotter than this after `heatHold` is put to sleep.
    static let heatLimit = 90.0
    static let heatHold: TimeInterval = 120
    /// Closed-lid fan assist in Automatic starts above this and ends at the lid cool-down threshold.
    static let coolingStart = 50.0
    /// Extra charge needed to start again, so a level sitting on the floor can't flip the hold on and off.
    static let resumeMargin = 3.0
    /// An app may vanish briefly while it restarts for an update, so a running hold waits this long.
    static let restartGrace: TimeInterval = 60
    /// To start a hold, the app has to have been seen this recently.
    static let startWindow: TimeInterval = 5
    /// How long sensor or battery data may be missing before the hold is dropped.
    static let dataGap: TimeInterval = 30

    enum Block: Equatable {
        case noData, appNotRunning, onBattery, batteryLow, tooHot, lidAlreadyClosed

        /// `chosen` is the apps the user ticked.
        func message(chosen: [RemoteApp]) -> String {
            switch self {
            case .noData: "Paused: no recent sensor or battery reading"
            case .appNotRunning:
                chosen.isEmpty ? "Tick Claude or ChatGPT to use this"
                    : "Waiting for \(chosen.map(\.name).joined(separator: " or ")) to open"
            case .onBattery: "Paused: not charging"
            case .batteryLow: "Paused: battery is low"
            case .tooHot: "Stopped: the Mac was too hot with the lid closed"
            case .lidAlreadyClosed: "Starts the next time the lid is open"
            }
        }
    }

    struct Input {
        var holding: Bool
        /// The sensor loop or, on a laptop, the battery reading has gone quiet for too long.
        var stale: Bool
        /// One of the chosen apps is open, or was a moment ago.
        var appRunning: Bool
        var lidClosed: Bool
        var externalDisplay: Bool
        var hasBattery: Bool
        var batteryPercent: Double
        var onAC: Bool
        /// Plugged in, but the adapter can't keep up and the battery is still draining.
        var draining: Bool
        var floor: Double
        var onlyWhileCharging: Bool
        var overheated: Bool
    }

    /// `nil` means hold the Mac awake.
    static func block(_ i: Input) -> Block? {
        // Without current readings none of the limits below can be trusted.
        if i.stale { return .noData }
        if !i.appRunning { return .appNotRunning }
        if i.hasBattery {
            if i.onlyWhileCharging, !i.onAC { return .onBattery }
            if !i.onAC || i.draining, i.batteryPercent <= i.floor + (i.holding ? 0 : resumeMargin) { return .batteryLow }
        }
        let closedOnItsOwn = i.lidClosed && !i.externalDisplay
        if closedOnItsOwn, i.overheated { return .tooHot }
        // Only ever start with the lid open. Otherwise a brief wake inside a bag could keep the Mac up for good.
        if closedOnItsOwn, !i.holding { return .lidAlreadyClosed }
        return nil
    }

    /// The chosen apps seen recently enough to count. An app the user unticked counts for nothing at once.
    static func openApps(chosen: [RemoteApp], lastSeen: [RemoteApp: ContinuousClock.Instant],
                         now: ContinuousClock.Instant, holding: Bool) -> [RemoteApp] {
        let window = Duration.seconds(holding ? restartGrace : startWindow)
        return chosen.filter { app in lastSeen[app].map { now - $0 <= window } ?? false }
    }

    /// Too hot right now: an unreadable temperature counts, because a closed Mac can't be judged safe without one.
    static func isHot(_ hottest: Double?) -> Bool {
        guard let hottest else { return true }
        return hottest > heatLimit
    }

    static func overheated(hotSince: ContinuousClock.Instant?, now: ContinuousClock.Instant, critical: Bool) -> Bool {
        if critical { return true }
        guard let hotSince else { return false }
        return now - hotSince >= .seconds(heatHold)
    }

    /// Fan assist for a closed, awake Mac left on Automatic, with hysteresis between `low` and `coolingStart`.
    static func lidCooling(active: Bool, hottest: Double?, low: Double) -> Bool {
        guard let hottest else { return false } // blind: macOS keeps the fans
        return active ? hottest > low : hottest > max(coolingStart, low)
    }
}
