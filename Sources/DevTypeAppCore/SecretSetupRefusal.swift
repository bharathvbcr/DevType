import AppKit
import ExpanderEngine

/// The alert for a secrets action that could not confirm who is at the Mac.
enum SecretSetupRefusal {
    /// A Mac with no login password and no fingerprint fails every such action the same way until
    /// one is set, so the alert offers the place to do that. Any other failure only explains.
    static func present(
        title: String,
        reason: String,
        gate: BiometricGate,
        window: NSWindow?,
        loc: LocalizationManager = .shared,
        settingsOpener: SystemSettingsPaneOpener = .shared
    ) {
        guard !gate.availability().canGate else {
            DevTypeAlert.warn(title: title, message: reason, window: window)
            return
        }
        DevTypeAlert.present(
            title: title,
            message: reason,
            style: .warning,
            buttons: [loc.s("secret.setupHint.openSettings"), loc.s("common.cancel")],
            window: window
        ) { index in
            guard index == 0 else { return }
            settingsOpener.open(.touchID)
        }
    }
}
