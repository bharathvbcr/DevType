import Foundation

/// Global opt-in preferences for shell and script macro execution.
///
/// Off by default: DevType never executes commands unless the user explicitly enables
/// shell and script macros in Preferences and approves each snippet's command hash.
public enum ScriptMacroPreferences {
    public static let enabledKey = "devtype.scriptMacros.enabled"
    public static let timeoutKey = "devtype.scriptMacros.timeoutSeconds"
    public static let requireBiometryKey = "devtype.scriptMacros.requireBiometry"

    public static let defaultTimeout: TimeInterval = 2.0
    public static let minimumTimeout: TimeInterval = 0.25
    public static let maximumTimeout: TimeInterval = 30.0
    public static let timeoutOptions: [TimeInterval] = [1.0, 2.0, 5.0, 10.0]

    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }

    public static func timeout(defaults: UserDefaults = .standard) -> TimeInterval {
        guard defaults.object(forKey: timeoutKey) != nil else {
            return defaultTimeout
        }
        return clampTimeout(defaults.double(forKey: timeoutKey))
    }

    public static func setTimeout(_ seconds: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(clampTimeout(seconds), forKey: timeoutKey)
    }

    public static func clampTimeout(_ seconds: TimeInterval) -> TimeInterval {
        guard seconds.isFinite else { return defaultTimeout }
        return min(max(seconds, minimumTimeout), maximumTimeout)
    }

    /// Whether approving a shell or script command requires Touch ID or the login password.
    /// Defaults to enabled whenever the machine can evaluate a LocalAuthentication policy.
    public static func requireBiometry(
        defaults: UserDefaults = .standard,
        availability: BiometricGate.Availability? = nil
    ) -> Bool {
        let resolvedAvailability = availability ?? BiometricGate.shared.availability()
        guard resolvedAvailability.canGate else { return false }
        if defaults.object(forKey: requireBiometryKey) == nil {
            return true
        }
        return defaults.bool(forKey: requireBiometryKey)
    }

    public static func setRequireBiometry(_ required: Bool, defaults: UserDefaults = .standard) {
        defaults.set(required, forKey: requireBiometryKey)
    }
}
