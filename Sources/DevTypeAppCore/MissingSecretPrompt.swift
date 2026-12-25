import AppKit
import ExpanderEngine

/// What a secret with no value on this Mac says and offers. A value can be missing because the
/// library's encrypted sync vault was never unlocked here, and then re-entering it would be the
/// wrong advice.
enum MissingSecretPrompt {
    enum Choice: Equatable {
        case unlockSyncVault
        case openRecovery
        case manageSecrets
        case dismiss
    }

    /// A sealed vault cannot be asked which secrets it holds, so the text says "may be in".
    static func message(title: String, libraryURL: URL?, loc: LocalizationManager = .shared) -> String {
        SecretSyncVault.isLocked(in: libraryURL)
            ? loc.s("secret.missing.syncLocked", title)
            : loc.s("secret.missing.message", title)
    }

    static func present(
        title: String,
        libraryURL: URL?,
        window: NSWindow? = nil,
        loc: LocalizationManager = .shared,
        onChoice: @escaping (Choice) -> Void
    ) {
        let choices: [(label: String, choice: Choice)] = SecretSyncVault.isLocked(in: libraryURL)
            ? [
                (loc.s("secrets.syncVault.unlockButton"), .unlockSyncVault),
                (loc.s("secrets.manage"), .manageSecrets),
                (loc.s("common.cancel"), .dismiss)
            ]
            : [
                (loc.s("vault.recovery.open"), .openRecovery),
                (loc.s("secrets.manage"), .manageSecrets),
                (loc.s("common.ok"), .dismiss)
            ]
        DevTypeAlert.present(
            title: loc.s("secret.missing.title"),
            message: message(title: title, libraryURL: libraryURL, loc: loc),
            style: .warning,
            buttons: choices.map(\.label),
            window: window
        ) { index in
            onChoice(choices.indices.contains(index) ? choices[index].choice : .dismiss)
        }
    }

    /// Unlocks the library's sync vault, then runs `retry` once if that worked. A cancelled or
    /// failed unlock leaves the vault locked and must not bring the same alert back.
    static func unlockSyncVault(
        in libraryURL: URL,
        from window: NSWindow?,
        coordinator: SecretVaultOperationCoordinator,
        loc: LocalizationManager = .shared,
        settingsOpener: SystemSettingsPaneOpener = .shared,
        retry: @escaping () -> Void
    ) {
        // The passphrase sheet is gated, and this Mac has nothing to gate with.
        guard coordinator.biometricGate.availability().canGate else {
            SecretSetupRefusal.present(
                title: loc.s("secrets.syncVault.unlockButton"),
                reason: loc.s("secrets.syncVault.authUnavailable"),
                gate: coordinator.biometricGate,
                window: window,
                loc: loc,
                settingsOpener: settingsOpener
            )
            return
        }
        let started = coordinator.beginSyncEnableOrUnlock(in: libraryURL, from: window) {
            guard SecretSyncVault.isUnlocked(for: libraryURL) else { return }
            retry()
        }
        if !started {
            ToastPanel.show(
                coordinator.state.accessibilityStatus.spinnerLabel(loc: loc),
                symbol: "hourglass"
            )
        }
    }
}
