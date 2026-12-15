import SwiftUI

struct SettingsView: View {
    @Environment(TelemetryStore.self) private var store
    @AppStorage("pillCPU") private var showCPU = true
    @AppStorage("pillFan") private var showFan = true
    @AppStorage("pillPower") private var showPower = true
    @AppStorage("pillRAM") private var showRAM = false
    @AppStorage("pillNet") private var showNet = false
    @State private var loginState = LoginItem.state
    @State private var loginError: String?

    var body: some View {
        @Bindable var store = store
        TabView {
            Form {
                Section {
                    Toggle("Open Zephyr when you log in", isOn: Binding(get: { loginState != .off }, set: { setLogin($0) }))
                    Text("After a restart or shutdown, Zephyr starts in the menu bar with the fans on Automatic.")
                        .font(.caption).foregroundStyle(.secondary)
                    if loginState == .needsApproval {
                        Label("macOS is blocking this. Switch Zephyr on under Login Items.", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                        Button("Open Login Items…") { LoginItem.openSystemSettings() }
                    }
                    if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
                }
                Section("Menu bar") {
                    Toggle("CPU temperature", isOn: $showCPU)
                    Toggle("Fan speed", isOn: $showFan)
                    Toggle("System power", isOn: $showPower)
                    Toggle("Memory in use", isOn: $showRAM)
                    Toggle("Network speed", isOn: $showNet)
                }
                Section("Refresh rate") {
                    Picker("Dashboard or popover open", selection: $store.foregroundInterval) {
                        Text("0.5 s").tag(0.5); Text("1 s").tag(1.0); Text("2 s").tag(2.0)
                    }
                    Picker("Menu bar only", selection: $store.backgroundInterval) {
                        Text("2 s").tag(2.0); Text("3 s").tag(3.0); Text("5 s").tag(5.0); Text("10 s").tag(10.0)
                    }
                }
                Section("Keyboard shortcuts") {
                    LabeledContent("Cycle fan mode", value: "⌃⌥⌘F")
                    LabeledContent("Back to Automatic", value: "⌃⌥⌘A")
                    LabeledContent("Full Blast", value: "⌃⌥⌘B")
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                Section("When the lid is closed") {
                    Toggle("Let macOS take the fans when the Mac is cool", isOn: Binding(
                        get: { store.controller.lidCoolDownEnabled }, set: { store.controller.lidCoolDownEnabled = $0 }))
                    if store.controller.lidCoolDownEnabled {
                        Stepper(value: Binding(get: { store.controller.lidCoolThreshold }, set: { store.controller.lidCoolThreshold = $0 }),
                                in: 30...60, step: 1) {
                            Text("Hand over at or below \(Int(store.controller.lidCoolThreshold)) °C")
                        }
                    }
                    Text("Applies in every mode, including Full Blast. It uses the hottest of CPU, GPU and SSD, only while the lid is closed (a Mac awake with an external display). Your own setting returns \(Int(FanController.lidResumeMargin)) °C higher, or when you open the lid.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if LidMonitor.hasLid {
                    Section("Stay awake for Claude and ChatGPT") {
                        @Bindable var awake = store.lidAwake
                        Toggle("Stay awake with the lid closed for remote access", isOn: $awake.enabled)
                        if awake.enabled {
                            Toggle("While Claude is open", isOn: $awake.forClaude)
                            Toggle("While ChatGPT is open", isOn: $awake.forChatGPT)
                            Toggle("Only while charging", isOn: $awake.onlyWhileCharging)
                            Stepper(value: $awake.batteryFloor, in: 10...50, step: 5) {
                                Text("On battery, let it sleep at \(Int(awake.batteryFloor))%")
                            }
                            if let line = awake.statusLine { LabeledContent("Now", value: line) }
                            if let error = awake.lastError { Text(error).font(.caption).foregroundStyle(.red) }
                        }
                        Text("Lets Claude or ChatGPT on your phone reach your Mac with the lid shut. Zephyr checks only whether the app is open, not whether its remote access is switched on. While this is active the Mac does not go to sleep at all, lid open or closed. Closing the lid locks the screen and turns it off, and if the closed Mac stays above \(Int(AwakePolicy.heatLimit)) °C for two minutes, it sleeps. Neither applies while an external monitor is connected. Never put it in a bag while awake.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Fan helper") {
                    LabeledContent("Status", value: statusText(store.controller.helperState))
                    HStack {
                        Button("Enable Fan Control…") { store.controller.installHelper() }
                            .disabled(store.controller.helperState.isReady)
                        Button("Remove Helper") { store.lidAwake.enabled = false; store.controller.uninstallHelper() }
                            .disabled(store.controller.helperState == .notInstalled)
                    }
                    if let error = store.controller.lastError { Text(error).font(.caption).foregroundStyle(.red) }
                    Text("Changing fan speed writes to the System Management Controller, which needs administrator rights. Zephyr uses a small background helper that only controls the fans and, if you switch on the option above, system sleep. It accepts connections only from this app, and hands the fans back to macOS if the app quits, crashes, or goes quiet. It also enforces a \(Int(HelperConstants.criticalTemperature)) °C safety limit on its own.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Fan Control", systemImage: "fan") }
        }
        .frame(width: 520, height: 560)
        .onAppear { store.controller.refreshHelperState(); AppPresence.showInDock() }
        .onDisappear { AppPresence.hideIfNoWindows() }
        .onAppear { loginState = LoginItem.state }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginState = LoginItem.state
        }
    }

    private func statusText(_ s: HelperState) -> String {
        switch s {
        case .ready: "Enabled"
        case .notInstalled: "Not installed"
        case .requiresApproval: "Waiting for approval in System Settings"
        case .notFound: "Not registered (see README)"
        case .unreachable(let m): m
        }
    }

    private func setLogin(_ on: Bool) {
        do {
            try LoginItem.set(on)
            loginError = nil
        } catch {
            // Registering a login item the user has blocked throws; the approval message below explains that case.
            loginError = LoginItem.state == .needsApproval ? nil
                : "Couldn't change the login item. Use the signed copy of Zephyr in your Applications folder."
        }
        loginState = LoginItem.state
    }
}
