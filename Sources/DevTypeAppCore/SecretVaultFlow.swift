import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

/// UI coordinator for passphrase-encrypted `.devtypevault` export, restore, and explicit vault reset.
///
/// Export is strictly gated behind `BiometricGate` before any secret value is read.
/// All alerts and toasts are value-free and title-free.
enum SecretVaultFlow {
    static let minimumPassphraseLength = 8

    enum AuthorizationResult: Equatable {
        case authorized
        case cancelled
        case failed(String)
    }

    /// Gates encrypted vault export behind `BiometricGate` before any secret value is read.
    /// Invalidates any standing reuse window so a full-vault export always asks for a fresh
    /// Touch ID or login password confirmation. A Mac that can evaluate neither (no login
    /// password, or the policy cannot run) cannot export: every plaintext secret leaving the
    /// vault needs the device owner's confirmation, so this fails closed.
    static func authorizeExport(
        gate: BiometricGate = .shared,
        loc: LocalizationManager = .shared,
        completion: @escaping (AuthorizationResult) -> Void
    ) {
        let availability = gate.availability()
        guard availability.canGate else {
            completion(.failed(loc.s("secrets.vault.export.authUnavailable")))
            return
        }
        gate.invalidate()
        gate.authorize(reason: loc.s("secrets.vault.export.authReason")) { outcome in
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

    // MARK: - Export

    static func beginExport(
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        gate: BiometricGate = .shared,
        loc: LocalizationManager = .shared,
        backupPreferences: SecretBackupPreferences = SecretBackupPreferences(),
        settingsOpener: SystemSettingsPaneOpener = .shared,
        onStateChange: ((SecretVaultOperationCoordinator.State) -> Void)? = nil,
        onFinished: (() -> Void)? = nil
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let secrets = store.loadSecrets()
        guard !secrets.isEmpty else {
            onFinished?()
            DevTypeAlert.info(
                title: loc.s("secrets.vault.export.title"),
                message: loc.s("secrets.vault.export.empty"),
                window: window
            )
            return
        }

        authorizeExport(gate: gate, loc: loc) { authResult in
            switch authResult {
            case .cancelled:
                onFinished?()
            case .failed(let reason):
                onFinished?()
                SecretSetupRefusal.present(
                    title: loc.s("secrets.vault.export.title"),
                    reason: reason,
                    gate: gate,
                    window: window,
                    loc: loc,
                    settingsOpener: settingsOpener
                )
            case .authorized:
                promptNewPassphrase(
                    window: window,
                    loc: loc,
                    onSubmit: { passphrase, _ in
                        VaultPassphraseSheet.dismiss {
                            presentExportSavePanel(
                                from: window,
                                store: store,
                                secretStore: resolvedSecretStore,
                                passphrase: passphrase,
                                loc: loc,
                                backupPreferences: backupPreferences,
                                onStateChange: onStateChange,
                                onFinished: onFinished
                            )
                        }
                    },
                    onCancel: {
                        onFinished?()
                    }
                )
            }
        }
    }

    private static func presentExportSavePanel(
        from window: NSWindow?,
        store: SnippetStore,
        secretStore: SecretStore,
        passphrase: String,
        loc: LocalizationManager,
        backupPreferences: SecretBackupPreferences,
        onStateChange: ((SecretVaultOperationCoordinator.State) -> Void)?,
        onFinished: (() -> Void)?
    ) {
        let panel = NSSavePanel()
        panel.title = loc.s("secrets.vault.export.title")
        panel.prompt = loc.s("secrets.vault.export.savePrompt")
        panel.message = loc.s("secrets.vault.export.saveMessage")
        panel.nameFieldStringValue = "DevType-Secrets.\(SecretVaultBackup.fileExtension)"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if let vaultType = UTType(filenameExtension: SecretVaultBackup.fileExtension) {
            panel.allowedContentTypes = [vaultType]
        }

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else {
                onFinished?()
                return
            }
            onStateChange?(.running(.exportVault))
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result<Int, Error> {
                    try writeExport(
                        to: url,
                        store: store,
                        secretStore: secretStore,
                        passphrase: passphrase,
                        backupPreferences: backupPreferences
                    )
                    return store.loadSecrets().count
                }
                DispatchQueue.main.async {
                    onFinished?()
                    switch outcome {
                    case .success(let count):
                        ToastPanel.show(
                            loc.s("secrets.vault.export.success", "\(count)"),
                            symbol: "lock.shield.fill"
                        )
                    case .failure(let error):
                        DevTypeAlert.warn(
                            title: loc.s("secrets.vault.export.title"),
                            message: errorMessage(for: error, loc: loc),
                            window: window
                        )
                    }
                }
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: finish)
        }
    }

    /// Exports and writes the vault, recording the backup only once the file is written. The
    /// recorded date and versions are from before the first read, so an edit made meanwhile counts
    /// as changed.
    static func writeExport(
        to url: URL,
        store: SnippetStore,
        secretStore: SecretStore,
        passphrase: String,
        backupPreferences: SecretBackupPreferences,
        iterations: Int = SecretVaultBackup.defaultIterations,
        now: () -> Date = Date.init
    ) throws {
        let startedAt = now()
        let secrets = store.loadSecrets()
        let data = try SecretVaultBackup.exportVault(
            snippetStore: store,
            secretStore: secretStore,
            passphrase: passphrase,
            iterations: iterations
        )
        try SecretVaultBackup.writeEncryptedVault(data, to: url)
        backupPreferences.recordExport(startedAt: startedAt, secrets: secrets)
    }

    // MARK: - Restore

    static func beginRestore(
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        loc: LocalizationManager = .shared,
        onRestored: @escaping () -> Void,
        onFinished: (() -> Void)? = nil
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let panel = NSOpenPanel()
        panel.title = loc.s("secrets.vault.restore.title")
        panel.prompt = loc.s("secrets.vault.restore.openPrompt")
        panel.message = loc.s("secrets.vault.restore.openMessage")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let vaultType = UTType(filenameExtension: SecretVaultBackup.fileExtension) {
            panel.allowedContentTypes = [vaultType]
        }

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else {
                onFinished?()
                return
            }
            promptExistingPassphrase(
                window: window,
                loc: loc,
                onSubmit: { passphrase, sheet in
                    decryptAndConfirmRestore(
                        from: url,
                        passphrase: passphrase,
                        sheet: sheet,
                        window: window,
                        store: store,
                        secretStore: resolvedSecretStore,
                        loc: loc,
                        onRestored: onRestored,
                        onFinished: onFinished
                    )
                },
                onCancel: {
                    onFinished?()
                }
            )
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: finish)
        }
    }

    /// `decrypt` runs off the main thread (the KDF is slow); tests substitute it to hold the
    /// completion back while the sheet is closed and another one opens.
    static func decryptAndConfirmRestore(
        from url: URL,
        passphrase: String,
        sheet: VaultPassphraseSheetController,
        window: NSWindow?,
        store: SnippetStore,
        secretStore: SecretStore,
        loc: LocalizationManager,
        onRestored: @escaping () -> Void,
        onFinished: (() -> Void)?,
        decrypt: @escaping (URL, String) throws -> SecretVaultBackup.VaultPayload = { url, passphrase in
            let data = try SecretVaultBackup.readEncryptedVault(from: url)
            return try SecretVaultBackup.decrypt(data, passphrase: passphrase)
        }
    ) {
        sheet.setBusy(true, statusMessage: loc.s("secrets.vault.passphrase.unlock"))
        DispatchQueue.global(qos: .userInitiated).async {
            let decoded = Result<SecretVaultBackup.VaultPayload, Error> {
                try decrypt(url, passphrase)
            }
            DispatchQueue.main.async {
                // The user closed this sheet while the KDF ran: its close already reported
                // `onFinished`. Dismissing now would close whatever sheet the shared presenter
                // holds since (a newer restore) and carry on with this stale payload.
                guard VaultPassphraseSheet.isPresenting(sheet) else { return }
                switch decoded {
                case .failure(SecretVaultBackup.VaultError.authenticationFailed):
                    sheet.showInlineError(
                        errorMessage(for: SecretVaultBackup.VaultError.authenticationFailed, loc: loc)
                    )
                case .failure(let error):
                    sheet.setBusy(false)
                    VaultPassphraseSheet.dismiss {
                        onFinished?()
                        DevTypeAlert.warn(
                            title: loc.s("secrets.vault.restore.title"),
                            message: errorMessage(for: error, loc: loc),
                            window: window
                        )
                    }
                case .success(let payload):
                    sheet.setBusy(false)
                    VaultPassphraseSheet.dismiss {
                        let plan = SecretVaultBackup.planRestore(
                            payload: payload,
                            existingSecrets: store.loadSecrets()
                        )
                        presentRestoreConfirmation(
                            payload: payload,
                            plan: plan,
                            window: window,
                            store: store,
                            secretStore: secretStore,
                            loc: loc,
                            onRestored: onRestored,
                            onFinished: onFinished
                        )
                    }
                }
            }
        }
    }

    private static func presentRestoreConfirmation(
        payload: SecretVaultBackup.VaultPayload,
        plan: SecretVaultBackup.RestorePlan,
        window: NSWindow?,
        store: SnippetStore,
        secretStore: SecretStore,
        loc: LocalizationManager,
        onRestored: @escaping () -> Void,
        onFinished: (() -> Void)?
    ) {
        let performRestore: (SecretVaultBackup.ConflictPolicy) -> Void = { policy in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result<SecretVaultBackup.RestoreResult, Error> {
                    try SecretVaultBackup.restore(
                        payload: payload,
                        conflictPolicy: policy,
                        snippetStore: store,
                        secretStore: secretStore
                    )
                }
                DispatchQueue.main.async {
                    switch outcome {
                    case .success(let result):
                        onRestored()
                        onFinished?()
                        ToastPanel.show(
                            loc.s("secrets.vault.restore.success", "\(result.totalRestored)"),
                            symbol: "checkmark.shield.fill"
                        )
                    case .failure(SecretVaultBackup.VaultError.vaultRecoveryRequired):
                        offerResetBeforeRestore(
                            window: window,
                            secretStore: secretStore,
                            loc: loc,
                            onRestored: onRestored,
                            onFinished: onFinished
                        )
                    case .failure(let error):
                        onFinished?()
                        DevTypeAlert.warn(
                            title: loc.s("secrets.vault.restore.title"),
                            message: errorMessage(for: error, loc: loc),
                            window: window
                        )
                    }
                }
            }
        }

        if plan.conflictCount == 0 {
            DevTypeAlert.confirm(
                title: loc.s("secrets.vault.restore.summary.title"),
                message: loc.s("secrets.vault.restore.summary.noConflicts", "\(plan.totalEntries)"),
                confirmTitle: loc.s("secrets.vault.restore.confirm"),
                style: .informational,
                window: window,
                onCancel: { onFinished?() },
                onConfirm: { performRestore(.skipExisting) }
            )
            return
        }

        DevTypeAlert.present(
            title: loc.s("secrets.vault.restore.summary.title"),
            message: loc.s(
                "secrets.vault.restore.summary.conflicts",
                "\(plan.totalEntries)",
                "\(plan.newCount)",
                "\(plan.conflictCount)"
            ),
            style: .informational,
            buttons: [
                loc.s("secrets.vault.restore.policy.skip"),
                loc.s("secrets.vault.restore.policy.overwrite"),
                loc.s("secrets.vault.restore.policy.keepBoth"),
                loc.s("common.cancel")
            ],
            window: window
        ) { index in
            switch index {
            case 0: performRestore(.skipExisting)
            case 1: performRestore(.overwriteExisting)
            case 2: performRestore(.keepBoth)
            default: onFinished?()
            }
        }
    }

    /// The live vault's key is lost or mismatched, so the restore refused. Explain, and hand over
    /// to the separately confirmed reset; the restore is never what resets the vault.
    private static func offerResetBeforeRestore(
        window: NSWindow?,
        secretStore: SecretStore,
        loc: LocalizationManager,
        onRestored: @escaping () -> Void,
        onFinished: (() -> Void)?
    ) {
        DevTypeAlert.present(
            title: loc.s("secrets.vault.restore.title"),
            message: loc.s("secrets.vault.restore.needsReset"),
            style: .warning,
            buttons: [loc.s("secrets.vault.reset"), loc.s("common.cancel")],
            window: window
        ) { index in
            guard index == 0 else {
                onFinished?()
                return
            }
            beginReset(
                from: window,
                secretStore: secretStore,
                loc: loc,
                onReset: onRestored,
                onFinished: onFinished
            )
        }
    }

    // MARK: - Explicit Reset

    /// A reset deletes the vault key, so the confirmation says what that costs in this state.
    private static func resetMessage(for health: SecretVaultHealth, loc: LocalizationManager) -> String {
        switch health {
        case .healthy:
            return loc.s("secrets.vault.reset.message.healthy")
        case .vaultKeyUnreadable:
            return loc.s("secrets.vault.reset.message.recoverable")
        case .vaultKeyMissing, .vaultKeyMismatch, .vaultKeyMalformed, .archiveUnreadable, .archiveUnavailable:
            return loc.s("secrets.vault.reset.message")
        }
    }

    static func beginReset(
        from window: NSWindow?,
        secretStore: SecretStore,
        loc: LocalizationManager = .shared,
        onReset: @escaping () -> Void,
        onFinished: (() -> Void)? = nil
    ) {
        DevTypeAlert.confirm(
            title: loc.s("secrets.vault.reset.title"),
            message: resetMessage(for: secretStore.vaultHealth(), loc: loc),
            confirmTitle: loc.s("secrets.vault.reset.confirm"),
            destructive: true,
            style: .warning,
            window: window,
            onCancel: { onFinished?() },
            onConfirm: {
                DispatchQueue.global(qos: .userInitiated).async {
                    let succeeded = secretStore.resetVault()
                    DispatchQueue.main.async {
                        if succeeded {
                            onReset()
                            onFinished?()
                            ToastPanel.show(
                                loc.s("secrets.vault.reset.success"),
                                symbol: "checkmark.shield.fill"
                            )
                        } else {
                            onFinished?()
                            DevTypeAlert.warn(
                                title: loc.s("secrets.vault.reset.title"),
                                message: loc.s("secrets.vault.reset.failed"),
                                window: window
                            )
                        }
                    }
                }
            }
        )
    }

    // MARK: - Passphrase Sheets

    private static func promptNewPassphrase(
        window: NSWindow?,
        loc: LocalizationManager,
        onSubmit: @escaping (String, VaultPassphraseSheetController) -> Void,
        onCancel: @escaping () -> Void
    ) {
        let controller = VaultPassphraseSheet.present(
            from: window,
            mode: .createNew(minimumLength: minimumPassphraseLength),
            loc: loc,
            onSubmit: onSubmit,
            onCancel: onCancel
        )
        if controller == nil {
            onCancel()
        }
    }

    private static func promptExistingPassphrase(
        window: NSWindow?,
        loc: LocalizationManager,
        onSubmit: @escaping (String, VaultPassphraseSheetController) -> Void,
        onCancel: @escaping () -> Void
    ) {
        let controller = VaultPassphraseSheet.present(
            from: window,
            mode: .unlockExisting,
            loc: loc,
            onSubmit: onSubmit,
            onCancel: onCancel
        )
        if controller == nil {
            onCancel()
        }
    }

    // MARK: - Value-Free Error Copy

    private static func errorMessage(for error: Error, loc: LocalizationManager) -> String {
        guard let vaultError = error as? SecretVaultBackup.VaultError else {
            return loc.s("secrets.vault.error.generic")
        }
        switch vaultError {
        case .emptyPassphrase:
            return loc.s("secrets.vault.passphrase.tooShort", "\(minimumPassphraseLength)")
        case .noSecretsToExport:
            return loc.s("secrets.vault.export.empty")
        case .missingSecretValues(let count):
            return loc.s("secrets.vault.export.missingValues", "\(count)")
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
        case .secretStoreWriteFailed, .libraryCommitFailed,
             .keyDerivationFailed, .encryptionFailed:
            return loc.s("secrets.vault.error.generic")
        }
    }
}
