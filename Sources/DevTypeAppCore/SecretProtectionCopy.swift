import ExpanderEngine
import Foundation

/// Wording shared by the two places that explain and switch secret protection: the Secrets window's
/// popover and the Preferences card. Each sentence names what this Mac will really ask for, and the
/// real durations rather than "a few seconds".
enum SecretProtectionCopy {
    static func requirementTitle(
        for availability: BiometricGate.Availability,
        loc: LocalizationManager = .shared
    ) -> String {
        switch availability {
        case .biometry(let name): return loc.s("prefs.secrets.requireBiometry", name)
        case .passwordOnly: return loc.s("prefs.secrets.requireBiometry.password")
        case .unavailable: return loc.s("prefs.secrets.requireBiometry.generic")
        }
    }

    static func detail(
        for availability: BiometricGate.Availability,
        defaults: UserDefaults,
        loc: LocalizationManager = .shared
    ) -> String {
        let clipboard = loc.s(
            "prefs.secrets.note.clipboard",
            "\(SecretPreferences.clipboardClearSeconds(defaults: defaults))"
        )
        let check: String
        switch availability {
        case .biometry(let name): check = loc.s("prefs.secrets.note.biometry", name)
        case .passwordOnly: check = loc.s("prefs.secrets.note.password")
        case .unavailable: return [loc.s("prefs.secrets.note.unavailable"), clipboard].joined(separator: " ")
        }
        let reuse = SecretPreferences.asksEveryTime(defaults: defaults)
            ? loc.s("prefs.secrets.note.everyTime")
            : loc.s("prefs.secrets.note.reuse", "\(Int(BiometricGate.reuseWindow))")
        return [check, reuse, clipboard].joined(separator: " ")
    }

    /// The next step for this Mac, or `nil` when there is none worth showing.
    static func setupHint(
        _ hint: BiometricGate.SetupHint,
        loc: LocalizationManager = .shared
    ) -> String? {
        switch hint {
        case .none: return nil
        case .enrollBiometry(let name): return loc.s("secret.setupHint.enroll", name)
        case .biometryLockedOut: return loc.s("secret.setupHint.lockedOut")
        case .reconnectSensor: return loc.s("secret.setupHint.reconnect")
        case .setLoginPassword: return loc.s("secret.setupHint.setLoginPassword")
        }
    }
}
