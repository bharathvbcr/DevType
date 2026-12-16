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
        coordinator: SecretSyncCoordinator? = nil,
        gate: BiometricGate = .shared,
        iterations: Int = SecretSyncVault.defaultIterations,
        loc: LocalizationManager = .shared,
        onStateChange: ((SecretVaultOperationCoordinator.State) -> Void)? = nil,
        perform: SyncPerform? = nil,
        onCompleted: @escaping () -> Void
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let hasExistingVault = SecretSyncVault.hasSyncVault(in: packageURL)
        // Closing the sheet mid-KDF must not report completion while the background enable or
        // reconcile still runs: the coordinator would go idle and admit a second vault operation
        // beside it. Completion fires once, when both the sheet is gone and the worker returned.
        let completion = SheetOperationCompletion(onCompleted)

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
                        completion.workerStarted()
                        runSyncOperation(
                            packageURL: packageURL,
                            passphrase: passphrase,
                            isExistingVault: hasExistingVault,
                            sheet: sheet,
                            window: window,
                            store: store,
                            secretStore: resolvedSecretStore,
                            coordinator: coordinator,
                            iterations: iterations,
                            loc: loc,
                            onStateChange: onStateChange,
                            onCompleted: completion.complete,
                            onWorkerFinished: completion.workerFinished,
                            perform: perform
                        )
                    },
                    onCancel: {
                        completion.sheetClosed()
                    }
                )
                if controller == nil {
                    completion.complete()
                }
            }
        }
    }

    /// Reconciles and pushes local secret changes for an already-unlocked `secrets.syncvault`
    /// through `SecretSyncCoordinator` off the main thread.
    static func beginSyncNow(
        in packageURL: URL,
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        coordinator: SecretSyncCoordinator? = nil,
        iterations: Int? = nil,
        loc: LocalizationManager = .shared,
        presentToast: @escaping (String, String) -> Void = { ToastPanel.show($0, symbol: $1) },
        presentWarning: @escaping (String, String, NSWindow?) -> Void = { title, message, window in
            DevTypeAlert.warn(title: title, message: message, window: window)
        },
        onCompleted: @escaping () -> Void
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let coordinator = coordinator
            ?? (store === SnippetStore.shared
                ? .shared
                : SecretSyncCoordinator(
                    store: store,
                    iterations: iterations ?? SecretSyncVault.defaultIterations
                ))
        coordinator.syncNow(
            in: packageURL,
            secretStore: resolvedSecretStore,
            iterations: iterations
        ) { outcome in
            withExtendedLifetime(coordinator) {
                switch outcome {
                case .success:
                    presentToast(
                        loc.s("secrets.syncVault.syncNow.toast"),
                        "arrow.triangle.2.circlepath"
                    )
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
        secretStore: SecretStore,
        coordinator: SecretSyncCoordinator = .shared,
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
                coordinator.disableSync(in: packageURL, secretStore: secretStore) { outcome in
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

    typealias SyncPerform = (URL, String, Bool, SnippetStore, SecretStore, Int) throws -> SecretSyncVault.ReconciliationResult

    static let defaultSyncPerform: SyncPerform = { packageURL, passphrase, isExistingVault, store, secretStore, iterations in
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

    /// Main-thread latch for one passphrase-sheet operation: completes exactly once, and only
    /// after the sheet is closed (by success, failure or the user) and no worker is in flight.
    private final class SheetOperationCompletion {
        private let onCompleted: () -> Void
        private var workerInFlight = false
        private var sheetIsClosed = false
        private var didComplete = false

        init(_ onCompleted: @escaping () -> Void) {
            self.onCompleted = onCompleted
        }

        func workerStarted() {
            workerInFlight = true
        }

        func workerFinished() {
            workerInFlight = false
            if sheetIsClosed { complete() }
        }

        func sheetClosed() {
            sheetIsClosed = true
            if !workerInFlight { complete() }
        }

        func complete() {
            guard !didComplete else { return }
            didComplete = true
            onCompleted()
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
        store: SnippetStore = .shared,
        secretStore: SecretStore,
        coordinator: SecretSyncCoordinator? = nil,
        iterations: Int = SecretSyncVault.defaultIterations,
        loc: LocalizationManager = .shared,
        onStateChange: ((SecretVaultOperationCoordinator.State) -> Void)? = nil,
        onCompleted: @escaping () -> Void,
        onWorkerFinished: (() -> Void)? = nil,
        perform: SyncPerform? = nil
    ) {
        let operation: SecretVaultOperationCoordinator.Operation = isExistingVault
            ? .unlockSyncVault
            : .enableSyncVault
        onStateChange?(.running(operation))
        let busyStatusKey = isExistingVault
            ? "secrets.vault.busy.unlockingSync"
            : "secrets.vault.busy.enablingSync"
        sheet.setBusy(true, statusMessage: loc.s(busyStatusKey))

        let handleOutcome: (Result<SecretSyncVault.ReconciliationResult, Error>) -> Void = { outcome in
            // Reported before the guard so a caller that held completion back while the
            // sheet was closed mid-KDF can now finish (`beginEnableOrUnlock`).
            onWorkerFinished?()
            // If the user closed this sheet while KDF work was in flight, its close path owns
            // completion. Guarding here avoids dismissing a newer sheet or firing completion
            // twice.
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

        if let perform {
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result<SecretSyncVault.ReconciliationResult, Error> {
                    try perform(packageURL, passphrase, isExistingVault, store, secretStore, iterations)
                }
                DispatchQueue.main.async {
                    handleOutcome(outcome)
                }
            }
            return
        }

        let coordinator = coordinator
            ?? (store === SnippetStore.shared
                ? .shared
                : SecretSyncCoordinator(store: store, iterations: iterations))
        if isExistingVault {
            coordinator.unlockAndReconcile(
                in: packageURL,
                passphrase: passphrase,
                secretStore: secretStore,
                iterations: iterations
            ) { outcome in
                withExtendedLifetime(coordinator) {
                    handleOutcome(outcome)
                }
            }
        } else {
            coordinator.enableSync(
                in: packageURL,
                passphrase: passphrase,
                secretStore: secretStore,
                iterations: iterations
            ) { outcome in
                withExtendedLifetime(coordinator) {
                    handleOutcome(outcome)
                }
            }
        }
    }

    static func errorMessage(for error: Error, loc: LocalizationManager) -> String {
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
