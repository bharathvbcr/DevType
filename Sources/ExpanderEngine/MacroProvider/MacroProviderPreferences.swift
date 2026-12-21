import Foundation

/// Opt-in preferences and fail-closed guardrails for the external local macro provider.
///
/// The local macro provider is **off by default**. DevType never spawns child processes
/// or falls back to in-process shell execution when the provider is disabled or unavailable.
public enum MacroProviderPreferences {
    public static let enabledKey = "devtype.macroProvider.enabled"
    public static let socketPathKey = "devtype.macroProvider.socketPath"
    public static let timeoutMsKey = "devtype.macroProvider.timeoutMs"

    public static let defaultTimeoutMs = 500
    public static let minTimeoutMs = 50
    public static let maxTimeoutMs = 5_000

    /// Opt-in switch (default `false`).
    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }

    /// Optional user-configured socket path override. Empty or whitespace clears the override.
    public static func customSocketPath(defaults: UserDefaults = .standard) -> String? {
        guard let raw = defaults.string(forKey: socketPathKey) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func setCustomSocketPath(_ path: String?, defaults: UserDefaults = .standard) {
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            defaults.removeObject(forKey: socketPathKey)
        } else {
            defaults.set(trimmed, forKey: socketPathKey)
        }
    }

    /// Effective socket path: custom preference -> `DEVTYPE_MACRO_SOCKET` -> `$HOME/Library/Caches/devtype/macro.sock`.
    public static func effectiveSocketPath(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let custom = customSocketPath(defaults: defaults) {
            return (custom as NSString).expandingTildeInPath
        }
        return MacroProviderClient.defaultSocketPath(environment: environment)
    }

    /// Bounded wall-clock deadline in milliseconds (default 500 ms, clamped to 50...5000 ms).
    public static func timeoutMs(defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: timeoutMsKey) != nil else {
            return defaultTimeoutMs
        }
        let raw = defaults.integer(forKey: timeoutMsKey)
        return min(max(raw, minTimeoutMs), maxTimeoutMs)
    }

    public static func setTimeoutMs(_ ms: Int, defaults: UserDefaults = .standard) {
        defaults.set(min(max(ms, minTimeoutMs), maxTimeoutMs), forKey: timeoutMsKey)
    }

    public static func timeoutInterval(defaults: UserDefaults = .standard) -> TimeInterval {
        TimeInterval(timeoutMs(defaults: defaults)) / 1_000.0
    }

    /// Fail-closed pre-flight gate evaluated before touching the Unix socket.
    /// Returns `nil` only when execution is permitted.
    public static func executionRefusal(
        isEnabled: Bool,
        isSecureInput: Bool,
        isSecretSnippet: Bool
    ) -> MacroProviderUnavailableReason? {
        if isSecretSnippet { return .secretSnippet }
        if isSecureInput { return .secureInput }
        if !isEnabled { return .disabled }
        return nil
    }
}
