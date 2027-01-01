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
        settingsOpener: SystemSettingsPaneOpener = .shared,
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
                SecretSetupRefusal.present(
                    title: loc.s("secrets.syncVault.title"),
                    reason: reason,
                    gate: gate,
                    window: window,
                    loc: loc,
                    settingsOpener: settingsOpener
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
                case .success(let result):
                    presentToast(
                        syncToast(loc.s("secrets.syncVault.syncNow.toast"), result: result, loc: loc),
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

    /// What turning sync off could destroy. `secrets.syncvault` is shared by every Mac on the
    /// library, so deleting it while it may hold the only copy of a value loses that value.
    enum DisableRisk: Equatable {
        /// Unlocked here, and every listed secret has a readable value on this Mac.
        case none
        /// The vault is locked, so nothing can say whether it holds more than this Mac has.
        case lockedVault
        /// This many listed secrets have no value on this Mac.
        case missingValues(count: Int)
        /// This Mac's own vault cannot be read, so the sync vault may be the only usable copy.
        case unreadableLocalVault
        /// Another Mac changed the vault since this one last read it. A listed secret then has a
        /// value here, but maybe not the newest one.
        case unseenChanges

        static func evaluate(
            isUnlocked: Bool,
            missingValueCount: Int,
            localVaultNeedsRecovery: Bool,
            hasUnseenChanges: Bool = false
        ) -> DisableRisk {
            if missingValueCount > 0 { return .missingValues(count: missingValueCount) }
            if localVaultNeedsRecovery { return .unreadableLocalVault }
            if !isUnlocked { return .lockedVault }
            return hasUnseenChanges ? .unseenChanges : .none
        }

        func message(loc: LocalizationManager) -> String {
            switch self {
            case .none: return loc.s("secrets.syncVault.disable.message")
            case .lockedVault: return loc.s("secrets.syncVault.disable.message.locked")
            case .missingValues(let count): return loc.s("secrets.syncVault.disable.message.missing", "\(count)")
            case .unreadableLocalVault: return loc.s("secrets.syncVault.disable.message.unreadable")
            case .unseenChanges: return loc.s("secrets.syncVault.disable.message.changed")
            }
        }
    }

    /// Reads key names and vault health only, never a value. Run it off the main thread: it can
    /// wait on the Keychain.
    static func disableRisk(
        in packageURL: URL,
        secretIDs: [UUID],
        secretStore: SecretStore
    ) -> DisableRisk {
        let isUnlocked = SecretSyncVault.isUnlocked(for: packageURL)
        let hasUnseenChanges = SecretSyncVault.mayHoldUnseenChanges(in: packageURL)
        guard !secretIDs.isEmpty else {
            return .evaluate(
                isUnlocked: isUnlocked,
                missingValueCount: 0,
                localVaultNeedsRecovery: false,
                hasUnseenChanges: hasUnseenChanges
            )
        }
        return .evaluate(
            isUnlocked: isUnlocked,
            missingValueCount: secretIDs.filter { !secretStore.hasSecret(for: $0) }.count,
            localVaultNeedsRecovery: secretStore.isKeychainLocked() || secretStore.vaultHealth().needsRecovery,
            hasUnseenChanges: hasUnseenChanges
        )
    }

    /// Disables encrypted secret sync by removing `secrets.syncvault` from `packageURL` after
    /// user confirmation. Local secrets remain untouched.
    ///
    /// When that file may hold values this Mac does not have, the confirmation says so and
    /// `onSyncFirst` (unlock and sync) is the default button instead.
    static func beginDisable(
        in packageURL: URL,
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore,
        coordinator: SecretSyncCoordinator = .shared,
        loc: LocalizationManager = .shared,
        onSyncFirst: (() -> Void)? = nil,
        onCompleted: @escaping () -> Void
    ) {
        /// Unless the user already accepted a loss, the vault is checked again as it is deleted:
        /// another Mac's change can arrive while the confirmation is open.
        func performDisable(acceptingLoss: Bool) {
            coordinator.disableSync(
                in: packageURL,
                secretStore: secretStore,
                refusingUnseenChanges: !acceptingLoss
            ) { outcome in
                switch outcome {
                case .failure(SecretSyncVault.SyncError.unseenVaultChanges):
                    present(.unseenChanges)
                    return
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
        func present(_ risk: DisableRisk) {
            guard risk != .none else {
                DevTypeAlert.confirm(
                    title: loc.s("secrets.syncVault.disable.title"),
                    message: risk.message(loc: loc),
                    confirmTitle: loc.s("secrets.syncVault.disable.confirm"),
                    destructive: true,
                    style: .warning,
                    window: window,
                    onCancel: onCompleted,
                    onConfirm: { performDisable(acceptingLoss: false) }
                )
                return
            }
            var choices: [(title: String, action: () -> Void)] = []
            if let onSyncFirst {
                let title = SecretSyncVault.isUnlocked(for: packageURL)
                    ? "secrets.syncVault.syncNowButton"
                    : "secrets.syncVault.unlockButton"
                choices.append((loc.s(title), onSyncFirst))
            }
            choices.append((loc.s("common.cancel"), onCompleted))
            choices.append((loc.s("secrets.syncVault.disable.anyway"), { performDisable(acceptingLoss: true) }))
            DevTypeAlert.present(
                title: loc.s("secrets.syncVault.disable.title"),
                message: risk.message(loc: loc),
                style: .critical,
                buttons: choices.map(\.title),
                window: window
            ) { index in
                guard choices.indices.contains(index) else {
                    onCompleted()
                    return
                }
                choices[index].action()
            }
        }

        let secretIDs = store.loadSecrets().map(\.id)
        guard !secretIDs.isEmpty else {
            present(disableRisk(in: packageURL, secretIDs: [], secretStore: secretStore))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let risk = disableRisk(in: packageURL, secretIDs: secretIDs, secretStore: secretStore)
            DispatchQueue.main.async { present(risk) }
        }
    }

    /// Re-encrypts the unlocked sync vault under a new passphrase, after a fresh Touch ID or
    /// login password check. Any failure leaves the vault as it was, under the old passphrase.
    static func beginChangePassphrase(
        in packageURL: URL,
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        coordinator: SecretSyncCoordinator? = nil,
        gate: BiometricGate = .shared,
        iterations: Int = SecretSyncVault.defaultIterations,
        loc: LocalizationManager = .shared,
        settingsOpener: SystemSettingsPaneOpener = .shared,
        onStateChange: ((SecretVaultOperationCoordinator.State) -> Void)? = nil,
        onCompleted: @escaping () -> Void
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let coordinator = coordinator
            ?? (store === SnippetStore.shared
                ? .shared
                : SecretSyncCoordinator(store: store, iterations: iterations))
        let completion = SheetOperationCompletion(onCompleted)

        let submit: (String, VaultPassphraseSheetController) -> Void = { passphrase, sheet in
            completion.workerStarted()
            onStateChange?(.running(.changeSyncPassphrase))
            sheet.setBusy(true, statusMessage: loc.s("secrets.vault.busy.changingSyncPassphrase"))
            coordinator.changePassphrase(
                in: packageURL,
                newPassphrase: passphrase,
                secretStore: resolvedSecretStore,
                iterations: iterations
            ) { outcome in
                withExtendedLifetime(coordinator) {
                    completion.workerFinished()
                    let sheetIsOpen = VaultPassphraseSheet.isPresenting(sheet)
                    let report = {
                        completion.complete()
                        switch outcome {
                        case .success:
                            ToastPanel.show(
                                loc.s("secrets.syncVault.changePassphrase.success"),
                                symbol: "lock.shield.fill"
                            )
                        case .failure(let error):
                            DevTypeAlert.warn(
                                title: loc.s("secrets.syncVault.changePassphrase.title"),
                                message: changePassphraseErrorMessage(for: error, loc: loc),
                                window: window
                            )
                        }
                    }
                    // Reported even after the user closed the sheet: which passphrase now opens
                    // the vault is something they have to know.
                    guard sheetIsOpen else {
                        report()
                        return
                    }
                    sheet.setBusy(false)
                    VaultPassphraseSheet.dismiss(afterDismiss: report)
                }
            }
        }

        authorize(gate: gate, loc: loc) { authResult in
            switch authResult {
            case .cancelled:
                onCompleted()
            case .failed(let reason):
                onCompleted()
                SecretSetupRefusal.present(
                    title: loc.s("secrets.syncVault.changePassphrase.title"),
                    reason: reason,
                    gate: gate,
                    window: window,
                    loc: loc,
                    settingsOpener: settingsOpener
                )
            case .authorized:
                let controller = VaultPassphraseSheet.present(
                    from: window,
                    mode: .createNew(minimumLength: minimumPassphraseLength),
                    copy: .changeSyncPassphrase,
                    loc: loc,
                    onSubmit: submit,
                    onCancel: { completion.sheetClosed() }
                )
                if controller == nil {
                    completion.complete()
                }
            }
        }
    }

    /// `.authenticationFailed` here is about the current passphrase, not the one just typed.
    static func changePassphraseErrorMessage(for error: Error, loc: LocalizationManager) -> String {
        switch error as? SecretSyncVault.SyncError {
        case .authenticationFailed:
            return loc.s("secrets.syncVault.changePassphrase.locked")
        case .vaultRecoveryRequired:
            return loc.s("secrets.vault.restore.needsReset")
        default:
            return loc.s("secrets.syncVault.changePassphrase.failed")
        }
    }

    /// Shown in the unlock sheet after a wrong passphrase. Nobody can recover a forgotten one, so
    /// it names the way out.
    static func unlockFailureMessage(loc: LocalizationManager) -> String {
        errorMessage(for: SecretSyncVault.SyncError.authenticationFailed, loc: loc)
            + " " + loc.s("secrets.syncVault.forgotPassphrase")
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
                sheet.showInlineError(unlockFailureMessage(loc: loc))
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
                    ToastPanel.show(
                        syncToast(message, result: result, loc: loc),
                        symbol: "lock.shield.fill"
                    )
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

    /// Adds the number of unreadable local secrets, so a partial sync is not shown as complete.
    static func syncToast(
        _ message: String,
        result: SecretSyncVault.ReconciliationResult,
        loc: LocalizationManager
    ) -> String {
        guard result.unreadable > 0 else { return message }
        return message + " · " + loc.s("secrets.syncVault.unreadable.note", "\(result.unreadable)")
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
             .keyDerivationFailed, .encryptionFailed, .ioFailed, .unseenVaultChanges:
            return loc.s("secrets.vault.error.generic")
        }
    }
}

extension VaultPassphraseSheetController.Copy {
    static let changeSyncPassphrase = VaultPassphraseSheetController.Copy(
        createTitleKey: "secrets.syncVault.changePassphrase.title",
        createMessageKey: "secrets.syncVault.changePassphrase.message",
        createSubmitKey: "secrets.syncVault.changePassphrase.confirm",
        unlockTitleKey: "secrets.syncVault.passphrase.unlock.title",
        unlockMessageKey: "secrets.syncVault.passphrase.unlock.message",
        unlockSubmitKey: "secrets.vault.passphrase.unlock"
    )
}
