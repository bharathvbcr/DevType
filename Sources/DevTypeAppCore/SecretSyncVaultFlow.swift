import AppKit
import ExpanderEngine

/// UI coordinator for opt-in passphrase-encrypted `secrets.syncvault` sync inside a `.devtype`
/// package.
///
/// Every enable and unlock/reconcile operation is gated behind `BiometricGate` before reading
/// or applying any secret values, and the sync passphrase is never persisted outside process
/// memory. Disabling secret sync removes `secrets.syncvault` from the package without deleting
/// any local secrets from `ConsolidatedSecretBackingStore`.
enum SecretSyncVaultFlow {
    static let minimumPassphraseLength = SecretVaultFlow.minimumPassphraseLength

    /// Enables encrypted secret sync in `packageURL` (or unlocks & reconciles if a vault already
    /// exists in the package).
    static func beginEnableOrUnlock(
        in packageURL: URL,
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        gate: BiometricGate = .shared,
        iterations: Int = SecretSyncVault.defaultIterations,
        loc: LocalizationManager = .shared,
        onStateChange: ((SecretVaultOperationCoordinator.State) -> Void)? = nil,
        onCompleted: @escaping () -> Void
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let hasExistingVault = SecretSyncVault.hasSyncVault(in: packageURL)

        authorize(gate: gate, loc: loc) { authResult in
            switch authResult {
            case .cancelled:
                onCompleted()
            case .failed(let reason):
                onCompleted()
                DevTypeAlert.warn(
                    title: loc.s("secrets.syncVault.title"),
                    message: reason,
                    window: window
                )
            case .authorized:
                let mode: VaultPassphraseSheetController.Mode = hasExistingVault
                    ? .unlockExisting
                    : .createNew(minimumLength: minimumPassphraseLength)
                let controller = VaultPassphraseSheet.present(
                    from: window,
                    mode: mode,
                    copy: .syncVault,
                    loc: loc,
                    onSubmit: { passphrase, sheet in
                        runSyncOperation(
                            packageURL: packageURL,
                            passphrase: passphrase,
                            isExistingVault: hasExistingVault,
                            sheet: sheet,
                            window: window,
                            store: store,
                            secretStore: resolvedSecretStore,
                            iterations: iterations,
                            loc: loc,
                            onStateChange: onStateChange,
                            onCompleted: onCompleted
                        )
                    },
                    onCancel: {
                        onCompleted()
                    }
                )
                if controller == nil {
                    onCompleted()
                }
            }
        }
    }

    /// Reconciles and pushes local secret changes for an already-unlocked `secrets.syncvault`
    /// off the main thread. When the vault is no longer unlocked or present, completes without
    /// prompting.
    static func beginSyncNow(
        in packageURL: URL,
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        iterations: Int = SecretSyncVault.defaultIterations,
        loc: LocalizationManager = .shared,
        presentToast: @escaping (String, String) -> Void = { ToastPanel.show($0, symbol: $1) },
        presentWarning: @escaping (String, String, NSWindow?) -> Void = { title, message, window in
            DevTypeAlert.warn(title: title, message: message, window: window)
        },
        onCompleted: @escaping () -> Void
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result<Bool, Error> {
                try SecretSyncVault.pushLocalChangesIfUnlocked(
                    in: packageURL,
                    snippetStore: store,
                    secretStore: resolvedSecretStore,
                    iterations: iterations
                )
            }
            DispatchQueue.main.async {
                switch outcome {
                case .success(let didSync):
                    if didSync {
                        presentToast(
                            loc.s("secrets.syncVault.syncNow.toast"),
                            "arrow.triangle.2.circlepath"
                        )
                    }
                case .failure(let error):
                    presentWarning(
                        loc.s("secrets.syncVault.title"),
                        errorMessage(for: error, loc: loc),
                        window
                    )
                }
                onCompleted()
            }
        }
    }

    /// Disables encrypted secret sync by removing `secrets.syncvault` from `packageURL` after
    /// user confirmation. Local secrets remain untouched.
    static func beginDisable(
        in packageURL: URL,
        from window: NSWindow?,
        loc: LocalizationManager = .shared,
        onCompleted: @escaping () -> Void
    ) {
        DevTypeAlert.confirm(
            title: loc.s("secrets.syncVault.disable.title"),
            message: loc.s("secrets.syncVault.disable.message"),
            confirmTitle: loc.s("secrets.syncVault.disable.confirm"),
            destructive: true,
            style: .warning,
            window: window,
            onCancel: {
                onCompleted()
            },
            onConfirm: {
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = Result<Void, Error> {
                        try SecretSyncVault.disableSync(in: packageURL)
                    }
                    DispatchQueue.main.async {
                        switch outcome {
                        case .success:
                            ToastPanel.show(
                                loc.s("secrets.syncVault.disable.success"),
                                symbol: "lock.slash"
                            )
                        case .failure(let error):
                            DevTypeAlert.warn(
                                title: loc.s("secrets.syncVault.title"),
                                message: errorMessage(for: error, loc: loc),
                                window: window
                            )
                        }
                        onCompleted()
                    }
                }
            }
        )
    }

    // MARK: - Private Helpers

    private static func authorize(
        gate: BiometricGate,
        loc: LocalizationManager,
        completion: @escaping (SecretVaultFlow.AuthorizationResult) -> Void
    ) {
        let availability = gate.availability()
        guard availability.canGate else {
            completion(.failed(loc.s("secrets.syncVault.authUnavailable")))
            return
        }
        gate.invalidate()
        gate.authorize(reason: loc.s("secrets.syncVault.authReason")) { outcome in
            switch outcome {
            case .authorized:
                completion(.authorized)
            case .cancelled:
                completion(.cancelled)
            case .failed(let reason):
                completion(.failed(reason))
            }
        }
    }

    /// Runs PBKDF2 key derivation and `SecretSyncVault` sealing/reconciliation off the main
    /// thread while keeping `sheet` open with an inline spinner. On `authenticationFailed`, shows
    /// an inline error on `sheet` so the user can retry without repeating biometric authorization.
    static func runSyncOperation(
        packageURL: URL,
        passphrase: String,
        isExistingVault: Bool,
        sheet: VaultPassphraseSheetController,
        window: NSWindow?,
        store: SnippetStore,
        secretStore: SecretStore,
        iterations: Int = SecretSyncVault.defaultIterations,
        loc: LocalizationManager = .shared,
        onStateChange: ((SecretVaultOperationCoordinator.State) -> Void)? = nil,
        onCompleted: @escaping () -> Void,
        perform: @escaping (URL, String, Bool, SnippetStore, SecretStore, Int) throws -> SecretSyncVault.ReconciliationResult = { packageURL, passphrase, isExistingVault, store, secretStore, iterations in
            if isExistingVault {
                return try SecretSyncVault.reconcileFromPackage(
                    at: packageURL,
                    passphrase: passphrase,
                    snippetStore: store,
                    secretStore: secretStore,
                    iterations: iterations
                )
            }
            return try SecretSyncVault.enableSync(
                in: packageURL,
                passphrase: passphrase,
                snippetStore: store,
                secretStore: secretStore,
                iterations: iterations
            )
        }
    ) {
        let operation: SecretVaultOperationCoordinator.Operation = isExistingVault
            ? .unlockSyncVault
            : .enableSyncVault
        onStateChange?(.running(operation))
        let busyStatusKey = isExistingVault
            ? "secrets.vault.busy.unlockingSync"
            : "secrets.vault.busy.enablingSync"
        sheet.setBusy(true, statusMessage: loc.s(busyStatusKey))

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result<SecretSyncVault.ReconciliationResult, Error> {
                try perform(packageURL, passphrase, isExistingVault, store, secretStore, iterations)
            }
            DispatchQueue.main.async {
                // If the user closed this sheet while KDF work was in flight, its close already
                // invoked `onCompleted`. Guarding here avoids dismissing a newer sheet or firing
                // completion twice.
                guard VaultPassphraseSheet.isPresenting(sheet) else { return }
                switch outcome {
                case .failure(SecretSyncVault.SyncError.authenticationFailed):
                    sheet.showInlineError(
                        errorMessage(for: SecretSyncVault.SyncError.authenticationFailed, loc: loc)
                    )
                case .failure(let error):
                    sheet.setBusy(false)
                    VaultPassphraseSheet.dismiss {
                        onCompleted()
                        DevTypeAlert.warn(
                            title: loc.s("secrets.syncVault.title"),
                            message: errorMessage(for: error, loc: loc),
                            window: window
                        )
                    }
                case .success(let result):
                    sheet.setBusy(false)
                    VaultPassphraseSheet.dismiss {
                        onCompleted()
                        let message = isExistingVault
                            ? loc.s("secrets.syncVault.unlocked.toast", "\(result.totalRecords)")
                            : loc.s("secrets.syncVault.enabled.toast", "\(result.totalRecords)")
                        ToastPanel.show(message, symbol: "lock.shield.fill")
                    }
                }
            }
        }
    }

    private static func errorMessage(for error: Error, loc: LocalizationManager) -> String {
        guard let syncError = error as? SecretSyncVault.SyncError else {
            return loc.s("secrets.vault.error.generic")
        }
        switch syncError {
        case .emptyPassphrase:
            return loc.s("secrets.vault.passphrase.tooShort", "\(minimumPassphraseLength)")
        case .authenticationFailed:
            return loc.s("secrets.vault.error.authFailed")
        case .invalidFormat, .invalidPayload, .unsupportedKDF:
            return loc.s("secrets.vault.error.invalidFormat")
        case .unsupportedVersion:
            return loc.s("secrets.vault.error.unsupportedVersion")
        case .vaultTooLarge:
            return loc.s("secrets.vault.error.tooLarge")
        case .vaultRecoveryRequired:
            return loc.s("secrets.vault.restore.needsReset")
        case .missingPackage, .secretStoreWriteFailed, .libraryCommitFailed,
             .keyDerivationFailed, .encryptionFailed, .ioFailed:
            return loc.s("secrets.vault.error.generic")
        }
    }
}
