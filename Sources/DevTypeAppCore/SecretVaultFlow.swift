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
        loc: LocalizationManager = .shared
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let secrets = store.loadSecrets()
        guard !secrets.isEmpty else {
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
                return
            case .failed(let reason):
                DevTypeAlert.warn(
                    title: loc.s("secrets.vault.export.title"),
                    message: reason,
                    window: window
                )
            case .authorized:
                promptNewPassphrase(window: window, loc: loc) { passphrase in
                    guard let passphrase else { return }
                    presentExportSavePanel(
                        from: window,
                        store: store,
                        secretStore: resolvedSecretStore,
                        passphrase: passphrase,
                        loc: loc
                    )
                }
            }
        }
    }

    private static func presentExportSavePanel(
        from window: NSWindow?,
        store: SnippetStore,
        secretStore: SecretStore,
        passphrase: String,
        loc: LocalizationManager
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
            guard response == .OK, let url = panel.url else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result<Int, Error> {
                    let data = try SecretVaultBackup.exportVault(
                        snippetStore: store,
                        secretStore: secretStore,
                        passphrase: passphrase
                    )
                    try SecretVaultBackup.writeEncryptedVault(data, to: url)
                    return store.loadSecrets().count
                }
                DispatchQueue.main.async {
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

    // MARK: - Restore

    static func beginRestore(
        from window: NSWindow?,
        store: SnippetStore = .shared,
        secretStore: SecretStore? = nil,
        loc: LocalizationManager = .shared,
        onRestored: @escaping () -> Void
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
            guard response == .OK, let url = panel.url else { return }
            promptExistingPassphrase(window: window, loc: loc) { passphrase in
                guard let passphrase else { return }
                decryptAndConfirmRestore(
                    from: url,
                    passphrase: passphrase,
                    window: window,
                    store: store,
                    secretStore: resolvedSecretStore,
                    loc: loc,
                    onRestored: onRestored
                )
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: finish)
        }
    }

    private static func decryptAndConfirmRestore(
        from url: URL,
        passphrase: String,
        window: NSWindow?,
        store: SnippetStore,
        secretStore: SecretStore,
        loc: LocalizationManager,
        onRestored: @escaping () -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let decoded = Result<SecretVaultBackup.VaultPayload, Error> {
                let data = try SecretVaultBackup.readEncryptedVault(from: url)
                return try SecretVaultBackup.decrypt(data, passphrase: passphrase)
            }
            DispatchQueue.main.async {
                switch decoded {
                case .failure(let error):
                    DevTypeAlert.warn(
                        title: loc.s("secrets.vault.restore.title"),
                        message: errorMessage(for: error, loc: loc),
                        window: window
                    )
                case .success(let payload):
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
                        onRestored: onRestored
                    )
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
        onRestored: @escaping () -> Void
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
                        ToastPanel.show(
                            loc.s("secrets.vault.restore.success", "\(result.totalRestored)"),
                            symbol: "checkmark.shield.fill"
                        )
                    case .failure(SecretVaultBackup.VaultError.vaultRecoveryRequired):
                        offerResetBeforeRestore(
                            window: window,
                            secretStore: secretStore,
                            loc: loc,
                            onRestored: onRestored
                        )
                    case .failure(let error):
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
            default: break
            }
        }
    }

    /// The live vault's key is lost or mismatched, so the restore refused. Explain, and hand over
    /// to the separately confirmed reset; the restore is never what resets the vault.
    private static func offerResetBeforeRestore(
        window: NSWindow?,
        secretStore: SecretStore,
        loc: LocalizationManager,
        onRestored: @escaping () -> Void
    ) {
        DevTypeAlert.present(
            title: loc.s("secrets.vault.restore.title"),
            message: loc.s("secrets.vault.restore.needsReset"),
            style: .warning,
            buttons: [loc.s("secrets.vault.reset"), loc.s("common.cancel")],
            window: window
        ) { index in
            guard index == 0 else { return }
            beginReset(from: window, secretStore: secretStore, loc: loc, onReset: onRestored)
        }
    }

    // MARK: - Explicit Reset

    static func beginReset(
        from window: NSWindow?,
        secretStore: SecretStore,
        loc: LocalizationManager = .shared,
        onReset: @escaping () -> Void
    ) {
        DevTypeAlert.confirm(
            title: loc.s("secrets.vault.reset.title"),
            message: loc.s("secrets.vault.reset.message"),
            confirmTitle: loc.s("secrets.vault.reset.confirm"),
            destructive: true,
            style: .warning,
            window: window
        ) {
            DispatchQueue.global(qos: .userInitiated).async {
                let succeeded = secretStore.resetVault()
                DispatchQueue.main.async {
                    if succeeded {
                        onReset()
                        ToastPanel.show(
                            loc.s("secrets.vault.reset.success"),
                            symbol: "checkmark.shield.fill"
                        )
                    } else {
                        DevTypeAlert.warn(
                            title: loc.s("secrets.vault.reset.title"),
                            message: loc.s("secrets.vault.reset.failed"),
                            window: window
                        )
                    }
                }
            }
        }
    }

    // MARK: - Passphrase Prompts

    private static func promptNewPassphrase(
        window: NSWindow?,
        loc: LocalizationManager,
        completion: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = loc.s("secrets.vault.passphrase.new.title")
        alert.informativeText = loc.s("secrets.vault.passphrase.new.message", "\(minimumPassphraseLength)")
        alert.addButton(withTitle: loc.s("secrets.vault.passphrase.continue"))
        alert.addButton(withTitle: loc.s("common.cancel"))

        let firstField = NSSecureTextField(frame: NSRect(x: 0, y: 34, width: 280, height: 24))
        firstField.placeholderString = loc.s("secrets.vault.passphrase.placeholder")
        firstField.setAccessibilityLabel(loc.s("secrets.vault.passphrase.placeholder"))

        let confirmField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        confirmField.placeholderString = loc.s("secrets.vault.passphrase.confirmPlaceholder")
        confirmField.setAccessibilityLabel(loc.s("secrets.vault.passphrase.confirmPlaceholder"))

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 64))
        accessory.addSubview(firstField)
        accessory.addSubview(confirmField)
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = firstField

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            let first = firstField.stringValue
            let second = confirmField.stringValue
            firstField.stringValue = ""
            confirmField.stringValue = ""
            guard response == .alertFirstButtonReturn else {
                completion(nil)
                return
            }
            guard first.count >= minimumPassphraseLength else {
                DevTypeAlert.warn(
                    title: loc.s("secrets.vault.passphrase.new.title"),
                    message: loc.s("secrets.vault.passphrase.tooShort", "\(minimumPassphraseLength)"),
                    window: window
                )
                completion(nil)
                return
            }
            guard first == second else {
                DevTypeAlert.warn(
                    title: loc.s("secrets.vault.passphrase.new.title"),
                    message: loc.s("secrets.vault.passphrase.mismatch"),
                    window: window
                )
                completion(nil)
                return
            }
            completion(first)
        }

        if let window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            handleResponse(alert.runModal())
        }
    }

    private static func promptExistingPassphrase(
        window: NSWindow?,
        loc: LocalizationManager,
        completion: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = loc.s("secrets.vault.passphrase.enter.title")
        alert.informativeText = loc.s("secrets.vault.passphrase.enter.message")
        alert.addButton(withTitle: loc.s("secrets.vault.passphrase.unlock"))
        alert.addButton(withTitle: loc.s("common.cancel"))

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = loc.s("secrets.vault.passphrase.placeholder")
        field.setAccessibilityLabel(loc.s("secrets.vault.passphrase.placeholder"))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            let passphrase = field.stringValue
            field.stringValue = ""
            guard response == .alertFirstButtonReturn, !passphrase.isEmpty else {
                completion(nil)
                return
            }
            completion(passphrase)
        }

        if let window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            handleResponse(alert.runModal())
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
