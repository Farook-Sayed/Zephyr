import Foundation

// ZephyrUsage: launched by Claude Code's status line. Does one thing — store the usage windows — and exits.
// It links only Foundation, so it starts in a few milliseconds (the full app takes ~0.4 s).
// Consent is checked first: with tracking off the input is drained without being kept.
let enabled = UserDefaults(suiteName: "app.zephyr.Zephyr")?.bool(forKey: "claudeUsageEnabled") == true
if let input = ClaudeUsageRecorder.boundedRead(FileHandle.standardInput, limit: enabled ? ClaudeUsageRecorder.inputLimit : 0), enabled {
    try? ClaudeUsageRecorder.record(input)
}
exit(EXIT_SUCCESS)
