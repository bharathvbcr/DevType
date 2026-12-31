import AppKit
import ExpanderEngine

/// Single security-boundary coordinator for all secret session lockdown and cleanup actions.
///
/// Consolidates biometric authorization invalidation, `secrets.syncvault` passphrase locking,
/// `RecentSecretFingerprintLedger` rotation, `SecretClipboard` cleanup, and pending
/// `PasteboardBroker` restoration behind one explicit policy table so sleep, display sleep,
/// screen lock, Fast User Switch, manual lock, wake, app switch, and termination cannot drift.
///
/// Safe to invoke from background notification threads (such as `BiometricSystemLifecycleObserver`
/// callbacks registered on `queue: nil`): every underlying dependency synchronizes its own state
/// and dispatches UI observer notifications to the main queue.
final class SecretSessionLockdownCoordinator: @unchecked Sendable {
    static let shared = SecretSessionLockdownCoordinator()

    enum LockdownReason: Equatable, Sendable, CaseIterable {
        case appSwitch
        case systemSecurityBoundary
        case manualLock
        case systemWake
        case termination
    }

    struct Policy: Equatable, Sendable {
        let invalidateBiometricGate: Bool
        let lockSyncVault: Bool
        let clearFingerprintLedger: Bool
        let clearSecretClipboard: Bool
        let clearExpiredSecretClipboard: Bool
        let restorePendingPasteboard: Bool
    }

    private let biometricGate: BiometricGate
    private let secretClipboard: SecretClipboard
    private let pasteboardBroker: PasteboardBroker
    private let fingerprintLedger: RecentSecretFingerprintLedger
    private let pasteboard: NSPasteboard
    private let lockSyncVault: @Sendable () -> Void

    init(
        biometricGate: BiometricGate = .shared,
        secretClipboard: SecretClipboard = .shared,
        pasteboardBroker: PasteboardBroker = .shared,
        fingerprintLedger: RecentSecretFingerprintLedger = .shared,
        pasteboard: NSPasteboard = .general,
        lockSyncVault: @escaping @Sendable () -> Void = { SecretSyncVault.lock() }
    ) {
        self.biometricGate = biometricGate
        self.secretClipboard = secretClipboard
        self.pasteboardBroker = pasteboardBroker
        self.fingerprintLedger = fingerprintLedger
        self.pasteboard = pasteboard
        self.lockSyncVault = lockSyncVault
    }

    static func policy(for reason: LockdownReason) -> Policy {
        switch reason {
        case .appSwitch:
            return Policy(
                invalidateBiometricGate: true,
                lockSyncVault: false,
                clearFingerprintLedger: false,
                clearSecretClipboard: false,
                clearExpiredSecretClipboard: false,
                restorePendingPasteboard: false
            )
        case .systemSecurityBoundary, .manualLock:
            return Policy(
                invalidateBiometricGate: true,
                lockSyncVault: true,
                clearFingerprintLedger: true,
                clearSecretClipboard: true,
                clearExpiredSecretClipboard: false,
                restorePendingPasteboard: true
            )
        case .systemWake:
            return Policy(
                invalidateBiometricGate: false,
                lockSyncVault: false,
                clearFingerprintLedger: false,
                clearSecretClipboard: false,
                clearExpiredSecretClipboard: true,
                restorePendingPasteboard: false
            )
        case .termination:
            return Policy(
                invalidateBiometricGate: false,
                lockSyncVault: false,
                clearFingerprintLedger: true,
                clearSecretClipboard: true,
                clearExpiredSecretClipboard: false,
                restorePendingPasteboard: true
            )
        }
    }

    func handle(_ reason: LockdownReason) {
        let policy = Self.policy(for: reason)
        if policy.invalidateBiometricGate {
            biometricGate.invalidate()
        }
        if policy.lockSyncVault {
            lockSyncVault()
        }
        if policy.clearFingerprintLedger {
            fingerprintLedger.clear()
        }
        if policy.clearSecretClipboard {
            secretClipboard.clearIfStillOurs(pasteboard: pasteboard)
        } else if policy.clearExpiredSecretClipboard {
            secretClipboard.clearIfExpired(pasteboard: pasteboard)
        }
        if policy.restorePendingPasteboard {
            pasteboardBroker.restorePendingClipboardForTermination()
        }
    }

    func lock(_ reason: LockdownReason) {
        handle(reason)
    }
}
