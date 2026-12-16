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
        loc: LocalizationManager = .shared,
        onCompleted: @escaping () -> Void
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        let hasExistingVault = SecretSyncVault.hasSyncVault(in: packageURL)

        authorize(gate: gate, loc: loc) { authResult in
            switch authResult {
            case .cancelled:
                onCompleted()
            case .failed(let reason):
                DevTypeAlert.warn(
                    title: loc.s("secrets.syncVault.title"),
                    message: reason,
                    window: window
                )
                onCompleted()
            case .authorized:
                if hasExistingVault {
                    promptExistingPassphrase(window: window, loc: loc) { passphrase in
                        guard let passphrase else {
                            onCompleted()
                            return
                        }
                        runSyncOperation(
                            packageURL: packageURL,
                            passphrase: passphrase,
                            isExistingVault: true,
                            window: window,
                            store: store,
                            secretStore: resolvedSecretStore,
                            loc: loc,
                            onCompleted: onCompleted
                        )
                    }
                } else {
                    promptNewPassphrase(window: window, loc: loc) { passphrase in
                        guard let passphrase else {
                            onCompleted()
                            return
                        }
                        runSyncOperation(
                            packageURL: packageURL,
                            passphrase: passphrase,
                            isExistingVault: false,
                            window: window,
                            store: store,
                            secretStore: resolvedSecretStore,
                            loc: loc,
                            onCompleted: onCompleted
                        )
                    }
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
            window: window
        ) {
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

    private static func runSyncOperation(
        packageURL: URL,
        passphrase: String,
        isExistingVault: Bool,
        window: NSWindow?,
        store: SnippetStore,
        secretStore: SecretStore,
        loc: LocalizationManager,
        onCompleted: @escaping () -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result<SecretSyncVault.ReconciliationResult, Error> {
                if isExistingVault {
                    return try SecretSyncVault.reconcileFromPackage(
                        at: packageURL,
                        passphrase: passphrase,
                        snippetStore: store,
                        secretStore: secretStore
                    )
                }
                return try SecretSyncVault.enableSync(
                    in: packageURL,
                    passphrase: passphrase,
                    snippetStore: store,
                    secretStore: secretStore
                )
            }
            DispatchQueue.main.async {
                switch outcome {
                case .success(let result):
                    let message = isExistingVault
                        ? loc.s("secrets.syncVault.unlocked.toast", "\(result.totalRecords)")
                        : loc.s("secrets.syncVault.enabled.toast", "\(result.totalRecords)")
                    ToastPanel.show(message, symbol: "lock.shield.fill")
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

    private static func promptNewPassphrase(
        window: NSWindow?,
        loc: LocalizationManager,
        completion: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = loc.s("secrets.syncVault.passphrase.new.title")
        alert.informativeText = loc.s("secrets.syncVault.passphrase.new.message", "\(minimumPassphraseLength)")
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
                    title: loc.s("secrets.syncVault.title"),
                    message: loc.s("secrets.vault.passphrase.tooShort", "\(minimumPassphraseLength)"),
                    window: window
                )
                completion(nil)
                return
            }
            guard first == second else {
                DevTypeAlert.warn(
                    title: loc.s("secrets.syncVault.title"),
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
        alert.messageText = loc.s("secrets.syncVault.passphrase.unlock.title")
        alert.informativeText = loc.s("secrets.syncVault.passphrase.unlock.message")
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
