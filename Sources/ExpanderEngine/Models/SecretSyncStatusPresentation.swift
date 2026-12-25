import Foundation

/// What the encrypted library sync controls show, decided in one place for Preferences and the
/// Secrets window.
public struct SecretSyncStatusPresentation: Equatable {
    public enum Summary: Equatable {
        case off
        case locked
        case on
    }

    public enum Note: Equatable {
        case requiresPackage
        case off
        case locked
        case unlocked
        case syncing
        case pendingWhileLocked
        case error(SecretSyncVault.SyncError?)
    }

    public enum PrimaryAction: Equatable {
        case unlock
        case syncNow
    }

    public let summary: Summary
    public let note: Note
    public let isSwitchOn: Bool
    public let isSwitchEnabled: Bool
    /// `nil` hides the button.
    public let primaryAction: PrimaryAction?
    public let isPrimaryActionEnabled: Bool
    /// A passphrase can only be changed while unlocked: re-encrypting needs the old one.
    public let showsChangePassphrase: Bool
    public let isChangePassphraseEnabled: Bool
    /// Sync needs a `.devtype` package, so the way to get one is offered where that is said.
    public let showsMoveLibrary: Bool

    public init(
        hasPackage: Bool,
        hasVault: Bool,
        isUnlocked: Bool,
        state: SecretSyncCoordinator.State,
        availability: BiometricGate.Availability,
        isBusy: Bool = false
    ) {
        let vaultPresent = hasPackage && hasVault
        let unlocked = vaultPresent && isUnlocked
        let idle = !isBusy && state != .syncing

        isSwitchOn = vaultPresent
        isSwitchEnabled = hasPackage && availability.canGate && idle
        showsMoveLibrary = !hasPackage
        showsChangePassphrase = unlocked
        isChangePassphraseEnabled = unlocked && availability.canGate && idle

        guard vaultPresent else {
            summary = .off
            note = hasPackage ? .off : .requiresPackage
            primaryAction = nil
            isPrimaryActionEnabled = false
            return
        }

        summary = unlocked ? .on : .locked
        primaryAction = unlocked ? .syncNow : .unlock
        isPrimaryActionEnabled = idle && (unlocked || availability.canGate)
        switch state {
        case .syncing: note = .syncing
        case .pendingWhileLocked: note = .pendingWhileLocked
        case .error(let error): note = .error(error)
        case .idle: note = unlocked ? .unlocked : .locked
        }
    }

    public var noteNeedsAttention: Bool {
        switch note {
        case .pendingWhileLocked, .error: return true
        case .requiresPackage, .off, .locked, .unlocked, .syncing: return false
        }
    }

    /// One line for the Secrets window ("Library sync: Locked").
    public var summaryKey: String {
        switch summary {
        case .off: return "secrets.vaultSync.library.off"
        case .locked: return "secrets.vaultSync.library.locked"
        case .on: return "secrets.vaultSync.library.on"
        }
    }
}
