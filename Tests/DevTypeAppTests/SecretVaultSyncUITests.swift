import AppKit
import CryptoKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

private final class UIMockVaultKeySyncBacking: VaultKeySyncBacking {
    var isAvailable: Bool
    var stored: [String: String] = [:]

    init(isAvailable: Bool) {
        self.isAvailable = isAvailable
    }

    func readSynchronizableVaultKey(account: String) -> (status: OSStatus, value: String?) {
        guard isAvailable else { return (errSecMissingEntitlement, nil) }
        guard let value = stored[account] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, value)
    }

    func writeSynchronizableVaultKey(_ value: String, account: String) -> OSStatus {
        guard isAvailable else { return errSecMissingEntitlement }
        stored[account] = value
        return errSecSuccess
    }

    func deleteSynchronizableVaultKey(account: String) -> OSStatus {
        guard isAvailable else { return errSecMissingEntitlement }
        stored.removeValue(forKey: account)
        return errSecSuccess
    }
}

final class SecretVaultSyncUITests: XCTestCase {
    private var directory: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let suffix = UUID().uuidString
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("secret-vault-sync-ui-\(suffix)", isDirectory: true)
        defaultsSuiteName = "com.devtype.tests.vaultsync.ui.\(suffix)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        SecretSyncVault.resetSessionForTesting()
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        ToastPanel.showObserverForTesting = nil
        ToastPanel.dismiss()
        VaultPassphraseSheet.dismiss()
        SecretSyncVault.resetSessionForTesting()
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeStores(
        tier: SecretBackingStore = InMemorySecretBackingStore(),
        syncBacking: VaultKeySyncBacking
    ) throws -> (SnippetStore, SecretStore, ConsolidatedSecretBackingStore) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archiveURL = directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let backing = ConsolidatedSecretBackingStore(
            fileURL: archiveURL,
            tier: tier,
            syncBacking: syncBacking,
            defaults: defaults
        )
        let secretStore = SecretStore(backing: backing)
        let snippetStore = SnippetStore(
            location: .init(
                fileURL: directory.appendingPathComponent("snippets.json"),
                expectsExistingLibrary: true
            ),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            secretStore: secretStore
        )
        return (snippetStore, secretStore, backing)
    }

    func testSecretManagerShowsVaultSyncBarAndKeyGuardActive() throws {
        let (snippetStore, secretStore, _) = try makeStores(
            syncBacking: UIMockVaultKeySyncBacking(isAvailable: true)
        )
        let controller = SecretManagerViewController(
            store: snippetStore,
            secretStore: secretStore,
            onCopy: { _ in },
            onRepair: {}
        )
        controller.loadView()
        controller.viewDidLoad()
        controller.view.frame = NSRect(origin: .zero, size: NSSize(width: 620, height: 470))
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertFalse(controller.isVaultSyncToggleOnForTesting)
        XCTAssertTrue(controller.isVaultSyncToggleEnabledForTesting)
        XCTAssertEqual(
            controller.keyGuardTextForTesting,
            LocalizationManager.shared.s("secrets.keyGuard.active")
        )
    }

    func testSecretManagerHighlightsKeyMismatchWarning() throws {
        let tierA = InMemorySecretBackingStore()
        let (_, secretStoreA, _) = try makeStores(
            tier: tierA,
            syncBacking: UIMockVaultKeySyncBacking(isAvailable: false)
        )
        let id = UUID()
        _ = secretStoreA.store("sealed-value", for: id)

        let tierB = InMemorySecretBackingStore()
        let foreignKey = SymmetricKey(size: .bits256)
        let foreignBase64 = foreignKey.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(
            tierB.set(foreignBase64, account: ConsolidatedSecretBackingStore.masterKeyAccount),
            errSecSuccess
        )
        let (snippetStoreB, secretStoreB, _) = try makeStores(
            tier: tierB,
            syncBacking: UIMockVaultKeySyncBacking(isAvailable: false)
        )
        let controller = SecretManagerViewController(
            store: snippetStoreB,
            secretStore: secretStoreB,
            onCopy: { _ in },
            onRepair: {}
        )
        controller.loadView()
        controller.viewDidLoad()

        XCTAssertEqual(
            controller.keyGuardTextForTesting,
            LocalizationManager.shared.s("secrets.keyGuard.mismatch")
        )
        XCTAssertEqual(
            controller.vaultSyncStatusTextForTesting,
            LocalizationManager.shared.s("secrets.vaultSync.status.mismatch")
        )
    }

    func testAdvancedPreferencesReflectsProvisionedAndUnprovisionedVaultSync() throws {
        let (_, unprovisionedStore, _) = try makeStores(
            syncBacking: UIMockVaultKeySyncBacking(isAvailable: false)
        )
        let unprovisionedVC = AdvancedPreferencesViewController(secretStore: unprovisionedStore)
        unprovisionedVC.loadView()
        unprovisionedVC.reload()
        XCTAssertFalse(unprovisionedVC.isVaultSyncToggleEnabledForTesting)
        XCTAssertFalse(unprovisionedVC.isVaultSyncToggleOnForTesting)

        let (_, provisionedStore, _) = try makeStores(
            syncBacking: UIMockVaultKeySyncBacking(isAvailable: true)
        )
        let provisionedVC = AdvancedPreferencesViewController(secretStore: provisionedStore)
        provisionedVC.loadView()
        provisionedVC.reload()
        XCTAssertTrue(provisionedVC.isVaultSyncToggleEnabledForTesting)
        XCTAssertFalse(provisionedVC.isVaultSyncToggleOnForTesting)
    }

    func testSecretManagerPerformDeleteRecordsTombstoneWhenLockedAndPushesWhenUnlocked() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let lockedSecret = SecretModel(id: UUID(), title: "Locked Delete", label: "a", createdAt: t1, updatedAt: t1)
        let unlockedSecret = SecretModel(id: UUID(), title: "Unlocked Delete", label: "b", createdAt: t1, updatedAt: t1)
        let survivor = SecretModel(id: UUID(), title: "Survivor", label: "c", createdAt: t1, updatedAt: t1)
        _ = secretStore.store("val-1", for: lockedSecret.id)
        _ = secretStore.store("val-2", for: unlockedSecret.id)
        _ = secretStore.store("val-3", for: survivor.id)
        _ = snippetStore.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [lockedSecret, unlockedSecret, survivor]
            groups = doc.transactionGroups
            return true
        }

        let controller = SecretManagerViewController(
            store: snippetStore,
            secretStore: secretStore,
            onCopy: { _ in },
            onRepair: {}
        )
        controller.loadView()
        controller.viewDidLoad()

        // 1. Delete while vault is locked: tombstone is preserved in process memory.
        let lockedDeleteExpectation = expectation(description: "locked secret deleted")
        controller.performDelete(of: lockedSecret) { result in
            if case .saved = result {
                lockedDeleteExpectation.fulfill()
            }
        }
        wait(for: [lockedDeleteExpectation], timeout: 5.0)
        XCTAssertNotNil(SecretSyncVault.localTombstones(for: pkg, secretStore: secretStore)[lockedSecret.id])

        // 2. Enable/unlock sync vault, then delete unlockedSecret: tombstone must be pushed to disk.
        let passphrase = "secret-manager-delete-passphrase"
        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: passphrase,
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations,
            now: t1
        )
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkg))

        let unlockedDeleteExpectation = expectation(description: "unlocked secret deleted")
        controller.performDelete(of: unlockedSecret) { result in
            if case .saved = result {
                unlockedDeleteExpectation.fulfill()
            }
        }
        wait(for: [unlockedDeleteExpectation], timeout: 5.0)

        // Drain mutationQueue so the async pushLocalChangesIfUnlocked finishes.
        let queueDrained = expectation(description: "mutationQueue drained")
        snippetStore.mutationQueue.async {
            queueDrained.fulfill()
        }
        wait(for: [queueDrained], timeout: 10.0)

        let vaultData = try SecretSyncVault.readEncryptedVault(in: pkg)
        let payload = try SecretSyncVault.decrypt(vaultData, passphrase: passphrase)
        let recordsByID = Dictionary(uniqueKeysWithValues: payload.records.map { ($0.id, $0) })
        XCTAssertEqual(recordsByID[unlockedSecret.id]?.isDeleted, true)
        XCTAssertEqual(recordsByID[lockedSecret.id]?.isDeleted, true)
        XCTAssertEqual(recordsByID[survivor.id]?.isDeleted, false)
        XCTAssertEqual(recordsByID[survivor.id]?.value, "val-3")
        // Both tombstones are now carried by secrets.syncvault, so they are pruned locally.
        XCTAssertTrue(SecretSyncVault.localTombstones(for: pkg, secretStore: secretStore).isEmpty)
    }

    func testPreferencesSyncButtonShowsSyncNowWhenUnlockedAndManualSyncPushesChanges() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let passphrase = "preferences-manual-sync-passphrase"
        let fastIterations = SecretSyncVault.minimumIterations
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let initialSecret = SecretModel(id: UUID(), title: "Initial", label: "a", createdAt: t1, updatedAt: t1)
        _ = secretStore.store("init-val", for: initialSecret.id)
        _ = snippetStore.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [initialSecret]
            groups = doc.transactionGroups
            return true
        }

        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: passphrase,
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: fastIterations,
            now: t1
        )

        let loc = LocalizationManager.shared
        let prefsVC = SnippetsPreferencesViewController(store: snippetStore)
        prefsVC.loadView()

        // While unlocked, the action button stays visible as "Sync Now".
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.isHidden, false)
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.title, loc.s("secrets.syncVault.syncNowButton"))
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.symbol, "arrow.triangle.2.circlepath")

        // When locked, the same button switches back to "Unlock & Sync Secrets…".
        SecretSyncVault.lock(packageURL: pkg)
        prefsVC.refreshSecretsCard()
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.isHidden, false)
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.title, loc.s("secrets.syncVault.unlockButton"))
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.symbol, "lock.open")

        // Re-unlock, add a new local secret, and trigger manual Sync Now via SecretSyncVaultFlow.
        _ = try SecretSyncVault.reconcileFromPackage(
            at: pkg,
            passphrase: passphrase,
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: fastIterations,
            now: t1
        )
        prefsVC.refreshSecretsCard()
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.title, loc.s("secrets.syncVault.syncNowButton"))

        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let addedSecret = SecretModel(id: UUID(), title: "Added", label: "b", createdAt: t2, updatedAt: t2)
        _ = secretStore.store("added-val", for: addedSecret.id)
        _ = snippetStore.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [initialSecret, addedSecret]
            groups = doc.transactionGroups
            return true
        }

        let syncCompleted = expectation(description: "manual sync completed")
        var toastMessage: String?
        var warningMessage: String?
        SecretSyncVaultFlow.beginSyncNow(
            in: pkg,
            from: nil,
            store: snippetStore,
            secretStore: secretStore,
            iterations: fastIterations,
            loc: loc,
            presentToast: { message, _ in
                XCTAssertTrue(Thread.isMainThread)
                toastMessage = message
            },
            presentWarning: { _, message, _ in
                warningMessage = message
            },
            onCompleted: {
                XCTAssertTrue(Thread.isMainThread)
                syncCompleted.fulfill()
            }
        )
        wait(for: [syncCompleted], timeout: 5.0)

        XCTAssertNil(warningMessage)
        XCTAssertEqual(toastMessage, loc.s("secrets.syncVault.syncNow.toast"))

        let vaultData = try SecretSyncVault.readEncryptedVault(in: pkg)
        let payload = try SecretSyncVault.decrypt(vaultData, passphrase: passphrase)
        let recordsByID = Dictionary(uniqueKeysWithValues: payload.records.map { ($0.id, $0) })
        XCTAssertEqual(recordsByID[addedSecret.id]?.value, "added-val")
    }

    func testVaultPassphraseSheetSyncVaultCopyUsesSyncLocalizedStrings() throws {
        VaultPassphraseSheet.dismiss()
        defer { VaultPassphraseSheet.dismiss() }
        let loc = LocalizationManager.shared

        let createSheet = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .createNew(minimumLength: SecretSyncVaultFlow.minimumPassphraseLength),
            copy: .syncVault,
            loc: loc,
            onSubmit: { _, _ in },
            onCancel: {}
        ))
        let createPanel = try XCTUnwrap(createSheet.view.window as? VaultPassphraseKeyablePanel)
        XCTAssertEqual(createPanel.title, loc.s("secrets.syncVault.passphrase.new.title"))
        XCTAssertEqual(createSheet.titleTextForTesting, loc.s("secrets.syncVault.passphrase.new.title"))
        XCTAssertEqual(
            createSheet.subtitleTextForTesting,
            loc.s("secrets.syncVault.passphrase.new.message", "\(SecretSyncVaultFlow.minimumPassphraseLength)")
        )

        // Live validation rejects short or mismatched passphrases inline.
        createSheet.passphraseFieldForTesting.stringValue = "short"
        createSheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(createSheet.submitButtonForTesting?.isEnabled, false)
        XCTAssertEqual(
            createSheet.validationTextForTesting,
            loc.s("secrets.vault.passphrase.tooShort", "\(SecretSyncVaultFlow.minimumPassphraseLength)")
        )

        createSheet.passphraseFieldForTesting.stringValue = "valid-passphrase"
        createSheet.confirmPassphraseFieldForTesting.stringValue = "different-pass"
        createSheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(createSheet.submitButtonForTesting?.isEnabled, false)
        XCTAssertEqual(createSheet.validationTextForTesting, loc.s("secrets.vault.passphrase.mismatch"))

        createSheet.confirmPassphraseFieldForTesting.stringValue = "valid-passphrase"
        createSheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(createSheet.submitButtonForTesting?.isEnabled, true)
        XCTAssertEqual(createSheet.validationTextForTesting, "")
        VaultPassphraseSheet.dismiss()

        let unlockSheet = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .unlockExisting,
            copy: .syncVault,
            loc: loc,
            onSubmit: { _, _ in },
            onCancel: {}
        ))
        let unlockPanel = try XCTUnwrap(unlockSheet.view.window as? VaultPassphraseKeyablePanel)
        XCTAssertEqual(unlockPanel.title, loc.s("secrets.syncVault.passphrase.unlock.title"))
        XCTAssertEqual(unlockSheet.titleTextForTesting, loc.s("secrets.syncVault.passphrase.unlock.title"))
        XCTAssertEqual(unlockSheet.subtitleTextForTesting, loc.s("secrets.syncVault.passphrase.unlock.message"))
    }

    func testSecretSyncEnablePresentsVaultPassphraseSheetAndCompletesWithToast() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let stubAuth = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized]
        )
        let gate = BiometricGate(authenticator: stubAuth, defaults: defaults)

        var toastMessages: [String] = []
        ToastPanel.showObserverForTesting = { message, _, _, _ in
            toastMessages.append(message)
        }

        let completed = expectation(description: "enable sync completed")
        var observedStates: [SecretVaultOperationCoordinator.State] = []
        SecretSyncVaultFlow.beginEnableOrUnlock(
            in: pkg,
            from: nil,
            store: snippetStore,
            secretStore: secretStore,
            gate: gate,
            iterations: SecretSyncVault.minimumIterations,
            onStateChange: { observedStates.append($0) },
            onCompleted: { completed.fulfill() }
        )

        XCTAssertEqual(stubAuth.invalidateCount, 1)
        XCTAssertEqual(stubAuth.evaluateCount, 1)
        let sheet = try XCTUnwrap(VaultPassphraseSheet.activeControllerForTesting)
        XCTAssertEqual(sheet.titleTextForTesting, LocalizationManager.shared.s("secrets.syncVault.passphrase.new.title"))

        sheet.passphraseFieldForTesting.stringValue = "sync-enable-passphrase"
        sheet.confirmPassphraseFieldForTesting.stringValue = "sync-enable-passphrase"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        sheet.submitTapped()

        wait(for: [completed], timeout: 5.0)
        XCTAssertFalse(VaultPassphraseSheet.isOpen)
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkg))
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkg))
        XCTAssertEqual(observedStates, [.running(.enableSyncVault)])
        XCTAssertEqual(
            toastMessages,
            [LocalizationManager.shared.s("secrets.syncVault.enabled.toast", "0")]
        )
    }

    func testSecretSyncUnlockRetriesInlineOnAuthenticationFailedWithoutRepeatingBiometry() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let correctPassphrase = "correct-sync-passphrase"
        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: correctPassphrase,
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations
        )
        SecretSyncVault.lock(packageURL: pkg)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkg))

        let stubAuth = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized]
        )
        let gate = BiometricGate(authenticator: stubAuth, defaults: defaults)
        let loc = LocalizationManager.shared

        let completed = expectation(description: "unlock sync completed after inline retry")
        SecretSyncVaultFlow.beginEnableOrUnlock(
            in: pkg,
            from: nil,
            store: snippetStore,
            secretStore: secretStore,
            gate: gate,
            iterations: SecretSyncVault.minimumIterations,
            loc: loc,
            onCompleted: { completed.fulfill() }
        )

        XCTAssertEqual(stubAuth.evaluateCount, 1)
        let sheet = try XCTUnwrap(VaultPassphraseSheet.activeControllerForTesting)
        XCTAssertEqual(sheet.titleTextForTesting, loc.s("secrets.syncVault.passphrase.unlock.title"))

        // Submit wrong passphrase first -> inline error, sheet stays open, field cleared.
        sheet.passphraseFieldForTesting.stringValue = "wrong-passphrase"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        sheet.submitTapped()

        let inlineErrorShown = expectation(description: "inline auth error shown")
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                var text = ""
                DispatchQueue.main.sync {
                    text = sheet.validationTextForTesting
                }
                if text == SecretSyncVaultFlow.unlockFailureMessage(loc: loc) {
                    inlineErrorShown.fulfill()
                    return
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        wait(for: [inlineErrorShown], timeout: 5.0)

        XCTAssertTrue(VaultPassphraseSheet.isOpen)
        XCTAssertTrue(VaultPassphraseSheet.isPresenting(sheet))
        XCTAssertEqual(sheet.passphraseFieldForTesting.stringValue, "")
        XCTAssertTrue(sheet.validationTextForTesting.contains(loc.s("secrets.vault.error.authFailed")))
        XCTAssertTrue(
            sheet.validationTextForTesting.contains(loc.s("secrets.syncVault.forgotPassphrase")),
            "A wrong passphrase must name the way out when it is forgotten"
        )
        XCTAssertEqual(stubAuth.evaluateCount, 1, "Inline retry must not repeat Touch ID")

        // Retry with the correct passphrase inside the same sheet.
        sheet.passphraseFieldForTesting.stringValue = correctPassphrase
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        sheet.submitTapped()

        wait(for: [completed], timeout: 5.0)
        XCTAssertFalse(VaultPassphraseSheet.isOpen)
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkg))
        XCTAssertEqual(stubAuth.evaluateCount, 1, "Successful inline retry must not repeat Touch ID")
    }

    func testStaleSyncOperationCompletionLeavesNewerPassphraseSheetAlone() throws {
        var alertTitles: [String] = []
        DevTypeAlert.presenterOverride = { title, _, _, _, _, handler in
            alertTitles.append(title)
            handler?(0)
        }
        VaultPassphraseSheet.dismiss()

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        var completedCount = 0
        let firstSheet = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .unlockExisting,
            copy: .syncVault,
            onSubmit: { _, _ in },
            onCancel: { completedCount += 1 }
        ))
        let firstWindow = try XCTUnwrap(firstSheet.view.window)

        let release = DispatchSemaphore(value: 0)
        let performReturned = expectation(description: "sync perform returned")
        SecretSyncVaultFlow.runSyncOperation(
            packageURL: pkg,
            passphrase: "any-passphrase",
            isExistingVault: true,
            sheet: firstSheet,
            window: nil,
            store: snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations,
            onCompleted: { completedCount += 1 },
            perform: { _, _, _, _, _, _ in
                release.wait()
                defer { performReturned.fulfill() }
                throw SecretSyncVault.SyncError.invalidFormat
            }
        )

        // Close the first sheet while KDF is in flight, then open a newer sheet.
        firstWindow.close()
        XCTAssertFalse(VaultPassphraseSheet.isOpen)
        XCTAssertEqual(completedCount, 1)

        let secondSheet = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .unlockExisting,
            copy: .syncVault,
            onSubmit: { _, _ in },
            onCancel: {}
        ))

        release.signal()
        wait(for: [performReturned], timeout: 5.0)
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5.0)

        XCTAssertTrue(VaultPassphraseSheet.isOpen)
        XCTAssertTrue(VaultPassphraseSheet.isPresenting(secondSheet))
        XCTAssertEqual(completedCount, 1)
        XCTAssertTrue(alertTitles.isEmpty)
    }

    func testCancelDisableSecretSyncRestoresToggleAndKeepsVaultActive() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: "disable-cancel-passphrase",
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations
        )
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkg))

        let gate = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID")),
            defaults: defaults
        )
        let coordinator = SecretVaultOperationCoordinator(
            store: snippetStore,
            secretStore: secretStore,
            biometricGate: gate,
            defaults: defaults
        )
        let prefsVC = SnippetsPreferencesViewController(
            store: snippetStore,
            vaultCoordinator: coordinator,
            biometricGate: gate,
            defaults: defaults
        )
        prefsVC.loadView()
        XCTAssertEqual(prefsVC.secretSyncVaultSwitchForTesting.state, .on)

        var presentedButtons: [String] = []
        DevTypeAlert.presenterOverride = { _, _, _, buttons, _, handler in
            presentedButtons = buttons
            // Index 1 is Cancel in DevTypeAlert.confirm.
            handler?(1)
        }

        prefsVC.secretSyncVaultSwitchForTesting.state = .off
        prefsVC.secretSyncVaultSwitchForTesting.sendAction(
            prefsVC.secretSyncVaultSwitchForTesting.action,
            to: prefsVC.secretSyncVaultSwitchForTesting.target
        )

        XCTAssertEqual(presentedButtons.count, 2)
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkg))
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(prefsVC.secretSyncVaultSwitchForTesting.state, .on)
        XCTAssertTrue(prefsVC.secretSyncVaultSwitchForTesting.isEnabled)
        XCTAssertFalse(prefsVC.isVaultOperationSpinnerActiveForTesting)
    }

    func testPreferencesDisablesVaultControlsAndAnimatesSpinnerDuringActiveOperations() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: "busy-locking-passphrase",
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations
        )

        let gate = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID")),
            defaults: defaults
        )

        var exportStateChange: ((SecretVaultOperationCoordinator.State) -> Void)?
        var exportFinished: (() -> Void)?
        var syncFinished: (() -> Void)?
        let coordinator = SecretVaultOperationCoordinator(
            store: snippetStore,
            secretStore: secretStore,
            biometricGate: gate,
            defaults: defaults,
            exportHandler: { _, _, _, _, _, onStateChange, onFinished in
                exportStateChange = onStateChange
                exportFinished = onFinished
            },
            syncNowHandler: { _, _, _, _, _, onFinished in
                syncFinished = onFinished
            }
        )

        let prefsVC = SnippetsPreferencesViewController(
            store: snippetStore,
            vaultCoordinator: coordinator,
            biometricGate: gate,
            defaults: defaults
        )
        prefsVC.loadView()

        // Idle: all vault controls enabled and spinner hidden.
        XCTAssertTrue(prefsVC.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertTrue(prefsVC.secretSyncVaultSwitchForTesting.isEnabled)
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.isEnabled, true)
        XCTAssertFalse(prefsVC.isVaultOperationSpinnerActiveForTesting)

        // While a .devtypevault export is in flight from another window, Preferences locks controls.
        XCTAssertTrue(coordinator.beginExport(from: nil))
        XCTAssertFalse(prefsVC.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertFalse(prefsVC.secretSyncVaultSwitchForTesting.isEnabled)
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.isEnabled, false)
        XCTAssertTrue(prefsVC.isVaultOperationSpinnerActiveForTesting)
        XCTAssertEqual(
            prefsVC.vaultOperationSpinnerForTesting.accessibilityLabel(),
            SecretVaultOperationCoordinator.State.authorizing(.exportVault).accessibilityStatus.spinnerLabel()
        )

        exportStateChange?(.running(.exportVault))
        XCTAssertEqual(
            prefsVC.vaultOperationSpinnerForTesting.accessibilityLabel(),
            SecretVaultOperationCoordinator.State.running(.exportVault).accessibilityStatus.spinnerLabel()
        )

        exportFinished?()
        XCTAssertTrue(prefsVC.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertTrue(prefsVC.secretSyncVaultSwitchForTesting.isEnabled)
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.isEnabled, true)
        XCTAssertFalse(prefsVC.isVaultOperationSpinnerActiveForTesting)

        // Triggering Sync Now from Preferences disables controls and animates the spinner.
        prefsVC.secretSyncVaultUnlockButton?.performClick(nil)
        XCTAssertEqual(coordinator.state, .running(.syncVaultNow))
        XCTAssertFalse(prefsVC.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertFalse(prefsVC.secretSyncVaultSwitchForTesting.isEnabled)
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.isEnabled, false)
        XCTAssertTrue(prefsVC.isVaultOperationSpinnerActiveForTesting)
        XCTAssertEqual(
            prefsVC.vaultOperationSpinnerForTesting.accessibilityLabel(),
            SecretVaultOperationCoordinator.State.running(.syncVaultNow).accessibilityStatus.spinnerLabel()
        )

        syncFinished?()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertTrue(prefsVC.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertTrue(prefsVC.secretSyncVaultSwitchForTesting.isEnabled)
        XCTAssertEqual(prefsVC.secretSyncVaultUnlockButton?.isEnabled, true)
        XCTAssertFalse(prefsVC.isVaultOperationSpinnerActiveForTesting)
    }

    func testSecretVaultOperationCoordinatorEnforcesSingleFlightAndAnnouncesSyncTransitions() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        var announced: [String] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.0,
            post: { message, _, _ in
                announced.append(message)
            }
        )
        let axCoordinator = SecretVaultAccessibilityCoordinator(
            gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
            announcementCoordinator: voCoordinator
        )

        var syncEnableStateChange: ((SecretVaultOperationCoordinator.State) -> Void)?
        var syncEnableFinish: (() -> Void)?
        var syncNowFinish: (() -> Void)?
        var syncDisableFinish: (() -> Void)?
        let coordinator = SecretVaultOperationCoordinator(
            store: snippetStore,
            secretStore: secretStore,
            accessibilityCoordinator: axCoordinator,
            syncEnableOrUnlockHandler: { _, _, _, _, _, _, onStateChange, onFinished in
                syncEnableStateChange = onStateChange
                syncEnableFinish = onFinished
            },
            syncNowHandler: { _, _, _, _, _, onFinished in
                syncNowFinish = onFinished
            },
            syncDisableHandler: { _, _, _, _, onFinished in
                syncDisableFinish = onFinished
            }
        )

        let loc = LocalizationManager.shared
        XCTAssertTrue(coordinator.beginSyncEnableOrUnlock(in: pkg, from: nil))
        XCTAssertEqual(coordinator.state, .authorizing(.enableSyncVault))
        XCTAssertEqual(announced.last, loc.s("secrets.vault.busy.authorizingSyncEnable"))

        // Concurrent vault operations across surfaces are rejected while sync is in flight.
        XCTAssertFalse(coordinator.beginExport(from: nil))
        XCTAssertFalse(coordinator.requestRequireBiometry(true))
        XCTAssertFalse(coordinator.beginSyncNow(in: pkg, from: nil))
        XCTAssertFalse(coordinator.beginSyncDisable(in: pkg, from: nil))

        syncEnableStateChange?(.running(.enableSyncVault))
        XCTAssertEqual(announced.last, loc.s("secrets.vault.busy.enablingSync"))
        syncEnableFinish?()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(announced.count, 2, "Returning to .idle must not announce")

        XCTAssertTrue(coordinator.beginSyncNow(in: pkg, from: nil))
        XCTAssertEqual(announced.last, loc.s("secrets.vault.busy.syncingNow"))
        syncNowFinish?()
        XCTAssertEqual(coordinator.state, .idle)

        XCTAssertTrue(coordinator.beginSyncDisable(in: pkg, from: nil))
        XCTAssertEqual(announced.last, loc.s("secrets.vault.busy.disablingSync"))
        syncDisableFinish?()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(announced.count, 4)
    }

    func testPreferencesReportRelocationOffersGuidedUnlockAndDecliningPreservesLocalSecrets() throws {
        defer { DevTypeAlert.presenterOverride = nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let localSecret = SecretModel(id: UUID(), title: "Local Secret", label: "l")
        _ = secretStore.store("local-secret-value", for: localSecret.id)
        _ = snippetStore.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [localSecret]
            groups = doc.transactionGroups
            return true
        }

        let vaultBytes = try SecretSyncVault.encrypt(
            records: [],
            passphrase: "relocation-ui-passphrase",
            iterations: SecretSyncVault.minimumIterations
        )
        try SecretSyncVault.writeEncryptedVault(vaultBytes, in: pkg)

        let loc = LocalizationManager.shared
        let prefsVC = SnippetsPreferencesViewController(store: snippetStore)
        prefsVC.loadView()

        var launchedUnlockPackages: [URL] = []
        prefsVC.relocationSecretSyncUnlockHandlerForTesting = { packageURL in
            launchedUnlockPackages.append(packageURL)
        }

        var capturedButtons: [String] = []
        var capturedMessage = ""
        let lockedResult = SnippetStore.RelocationResult(
            success: true,
            backupURL: nil,
            message: nil,
            activeLocation: LibraryPackage.snippetsFileURL(in: pkg),
            hasLockedSecretSyncVault: true
        )

        // 1. Declining ("Not Now", index 1) leaves package locked without error and preserves local secrets.
        DevTypeAlert.presenterOverride = { _, message, _, buttons, _, handler in
            capturedMessage = message
            capturedButtons = buttons
            handler?(1)
        }
        prefsVC.reportRelocation(lockedResult)
        XCTAssertEqual(capturedButtons, [loc.s("secrets.syncVault.unlockButton"), loc.s("common.notNow")])
        XCTAssertTrue(capturedMessage.contains(loc.s("prefs.snippets.library.done.secretSyncVaultLocked")))
        XCTAssertTrue(launchedUnlockPackages.isEmpty)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkg))
        XCTAssertEqual(secretStore.secret(for: localSecret.id), "local-secret-value")

        // 2. Accepting ("Unlock & Sync Secrets…", index 0) launches the guided unlock flow for the active package.
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            handler?(0)
        }
        prefsVC.reportRelocation(lockedResult)
        XCTAssertEqual(launchedUnlockPackages, [pkg])

        // 3. A migrated locked vault from Move Library uses the moved-vault message and still offers Unlock.
        let migratedResult = SnippetStore.RelocationResult(
            success: true,
            backupURL: nil,
            message: nil,
            activeLocation: LibraryPackage.snippetsFileURL(in: pkg),
            hasLockedSecretSyncVault: true,
            secretSyncVaultMigrated: true
        )
        capturedMessage = ""
        capturedButtons = []
        DevTypeAlert.presenterOverride = { _, message, _, buttons, _, handler in
            capturedMessage = message
            capturedButtons = buttons
            handler?(0)
        }
        prefsVC.reportRelocation(migratedResult)
        XCTAssertEqual(capturedButtons, [loc.s("secrets.syncVault.unlockButton"), loc.s("common.notNow")])
        XCTAssertTrue(capturedMessage.contains(loc.s("prefs.snippets.library.done.secretSyncVaultMigrated")))
        XCTAssertFalse(capturedMessage.contains(loc.s("prefs.snippets.library.done.secretSyncVaultLocked")))
        XCTAssertEqual(launchedUnlockPackages, [pkg, pkg])
    }

    /// #482: when undoing a failed move could not restore the destination's vault, the failure
    /// alert says so and names the kept backup, whatever the failure kind, a cancel included.
    func testPreferencesReportRelocationNamesTheKeptVaultBackupWhenTheRollbackCouldNotRestoreIt() throws {
        defer { DevTypeAlert.presenterOverride = nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let loc = LocalizationManager.shared
        let prefsVC = SnippetsPreferencesViewController(store: snippetStore)
        prefsVC.loadView()

        var shown: [(title: String, message: String)] = []
        DevTypeAlert.presenterOverride = { title, message, _, _, _, handler in
            shown.append((title: title, message: message))
            handler?(0)
        }
        let destinationVault = directory.appendingPathComponent("Elsewhere.devtype/secrets.syncvault")
        let keptBackup = directory.appendingPathComponent("Backups/secrets-syncvault-preSaveAs-kept.bak")
        func failedMove(
            _ kind: SnippetStore.RelocationFailureKind,
            restoreFailure: SnippetStore.SecretSyncVaultRestoreFailure?
        ) -> SnippetStore.RelocationResult {
            SnippetStore.RelocationResult(
                success: false,
                backupURL: nil,
                message: "store detail",
                activeLocation: LibraryPackage.snippetsFileURL(in: pkg),
                failureKind: kind,
                secretSyncVaultRestoreFailure: restoreFailure
            )
        }

        // A cancelled move is informational only while undoing it worked.
        prefsVC.reportRelocation(failedMove(.cancelled, restoreFailure: nil))
        XCTAssertEqual(shown.last?.title, loc.s("prefs.snippets.library.cancelled.title"))

        prefsVC.reportRelocation(failedMove(
            .cancelled,
            restoreFailure: .init(vaultURL: destinationVault, backupURL: keptBackup)
        ))
        XCTAssertEqual(shown.last?.title, loc.s("prefs.snippets.library.failed.title"))
        XCTAssertEqual(
            shown.last?.message,
            loc.s("prefs.snippets.library.cancelled.body") + "\n\n"
                + loc.s("library.relocation.secretSyncVaultRestoreFailed.backup", keptBackup.path)
        )
        XCTAssertTrue(shown.last?.message.contains(keptBackup.path) == true, "the alert must name the kept backup")

        // A kind whose wording ignores the store's message still carries the restore line; with no
        // previous vault there is no backup, so it names the copy left at the destination.
        prefsVC.reportRelocation(failedMove(
            .concurrentModification,
            restoreFailure: .init(vaultURL: destinationVault, backupURL: nil)
        ))
        XCTAssertEqual(
            shown.last?.message,
            loc.s("prefs.snippets.library.failed.concurrent") + "\n\n"
                + loc.s("library.relocation.secretSyncVaultRestoreFailed.staged", destinationVault.path)
        )
        XCTAssertTrue(shown.last?.message.contains(destinationVault.path) == true)
        XCTAssertEqual(shown.count, 3)
    }

    func testRelocationGuidedUnlockRunsThroughTheSharedVaultCoordinatorSingleFlight() throws {
        defer { DevTypeAlert.presenterOverride = nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let vaultBytes = try SecretSyncVault.encrypt(
            records: [],
            passphrase: "relocation-coordinator-passphrase",
            iterations: SecretSyncVault.minimumIterations
        )
        try SecretSyncVault.writeEncryptedVault(vaultBytes, in: pkg)

        var launchedPackages: [URL] = []
        var finishUnlock: (() -> Void)?
        let coordinator = SecretVaultOperationCoordinator(
            store: snippetStore,
            defaults: defaults,
            syncEnableOrUnlockHandler: { packageURL, _, _, _, _, _, onStateChange, onFinished in
                launchedPackages.append(packageURL)
                onStateChange(.running(.unlockSyncVault))
                finishUnlock = onFinished
            }
        )
        let prefsVC = SnippetsPreferencesViewController(store: snippetStore, vaultCoordinator: coordinator, defaults: defaults)
        prefsVC.loadView()
        let lockedResult = SnippetStore.RelocationResult(
            success: true,
            backupURL: nil,
            message: nil,
            activeLocation: LibraryPackage.snippetsFileURL(in: pkg),
            hasLockedSecretSyncVault: true
        )
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in handler?(0) }

        // Accepting the relocation prompt starts the unlock through the coordinator.
        prefsVC.reportRelocation(lockedResult)
        XCTAssertEqual(launchedPackages, [pkg])
        XCTAssertEqual(coordinator.state, .running(.unlockSyncVault))

        // A second accept while the first is in flight is refused by the single-flight.
        prefsVC.reportRelocation(lockedResult)
        XCTAssertEqual(launchedPackages, [pkg])

        finishUnlock?()
        XCTAssertEqual(coordinator.state, .idle)
        prefsVC.reportRelocation(lockedResult)
        XCTAssertEqual(launchedPackages, [pkg, pkg])
        finishUnlock?()
    }

    func testClosingSyncPassphraseSheetMidKDFKeepsCoordinatorBusyUntilTheWorkerReturns() throws {
        var alertTitles: [String] = []
        DevTypeAlert.presenterOverride = { title, _, _, _, _, handler in
            alertTitles.append(title)
            handler?(0)
        }
        defer { DevTypeAlert.presenterOverride = nil }
        VaultPassphraseSheet.dismiss()

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        let gate = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized]),
            defaults: defaults
        )

        let release = DispatchSemaphore(value: 0)
        let performReturned = expectation(description: "enable perform returned")
        var finishedCount = 0
        let coordinator = SecretVaultOperationCoordinator(
            store: snippetStore,
            secretStore: secretStore,
            biometricGate: gate,
            defaults: defaults,
            syncEnableOrUnlockHandler: { packageURL, window, store, secretStore, gate, loc, onStateChange, onFinished in
                SecretSyncVaultFlow.beginEnableOrUnlock(
                    in: packageURL,
                    from: window,
                    store: store,
                    secretStore: secretStore,
                    gate: gate,
                    iterations: SecretSyncVault.minimumIterations,
                    loc: loc,
                    onStateChange: onStateChange,
                    perform: { _, _, _, _, _, _ in
                        release.wait()
                        defer { performReturned.fulfill() }
                        throw SecretSyncVault.SyncError.invalidFormat
                    },
                    onCompleted: onFinished
                )
            }
        )
        XCTAssertTrue(coordinator.beginSyncEnableOrUnlock(in: pkg, from: nil) { finishedCount += 1 })

        let sheet = try XCTUnwrap(VaultPassphraseSheet.activeControllerForTesting)
        let sheetWindow = try XCTUnwrap(sheet.view.window)
        sheet.passphraseFieldForTesting.stringValue = "close-mid-kdf-passphrase"
        sheet.confirmPassphraseFieldForTesting.stringValue = "close-mid-kdf-passphrase"
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        sheet.submitTapped()
        XCTAssertEqual(coordinator.state, .running(.enableSyncVault))

        // The user closes the sheet while the enable is still deriving the key.
        sheetWindow.close()
        XCTAssertFalse(VaultPassphraseSheet.isOpen)
        XCTAssertEqual(coordinator.state, .running(.enableSyncVault), "worker still running")
        XCTAssertEqual(finishedCount, 0)
        XCTAssertFalse(coordinator.beginSyncNow(in: pkg, from: nil), "single-flight must hold")

        release.signal()
        wait(for: [performReturned], timeout: 5.0)
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5.0)

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(finishedCount, 1)
        XCTAssertTrue(alertTitles.isEmpty, "an abandoned sheet's result must not raise an alert")
    }

    func testReportRelocationReportsUnlockedSecretSyncVaultWithoutUnlockPrompt() throws {
        defer { DevTypeAlert.presenterOverride = nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )

        let loc = LocalizationManager.shared
        let prefsVC = SnippetsPreferencesViewController(store: snippetStore)
        prefsVC.loadView()

        var capturedButtons: [String] = []
        var capturedMessage = ""
        DevTypeAlert.presenterOverride = { _, message, _, buttons, _, handler in
            capturedMessage = message
            capturedButtons = buttons
            handler?(0)
        }

        let unlockedResult = SnippetStore.RelocationResult(
            success: true,
            backupURL: nil,
            message: nil,
            activeLocation: LibraryPackage.snippetsFileURL(in: pkg),
            hasLockedSecretSyncVault: false,
            secretSyncVaultRemainedUnlocked: true
        )
        prefsVC.reportRelocation(unlockedResult)

        XCTAssertEqual(capturedButtons, [loc.s("common.ok")])
        XCTAssertTrue(capturedMessage.contains(loc.s("prefs.snippets.library.done.secretSyncVaultUnlocked")))
        XCTAssertFalse(capturedMessage.contains(loc.s("prefs.snippets.library.done.secretSyncVaultLocked")))
    }

    func testBeginMoveLibraryPromptsBeforeReplacingOrRemovingDestinationSecretSyncVault() throws {
        defer {
            DevTypeAlert.presenterOverride = nil
            SecretSyncVault.resetSessionForTesting()
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let srcDir = directory.appendingPathComponent("src", isDirectory: true)
        let dstDir = directory.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

        let srcPkg = LibraryPackage.packageURL(in: srcDir)
        let dstPkg = LibraryPackage.packageURL(in: dstDir)
        try LibraryPackage.ensurePackageStructure(at: srcPkg)
        try LibraryPackage.ensurePackageStructure(at: dstPkg)

        let dstVaultBytes = try SecretSyncVault.encrypt(
            records: [],
            passphrase: "dest-vault-passphrase",
            iterations: SecretSyncVault.minimumIterations
        )
        try SecretSyncVault.writeEncryptedVault(dstVaultBytes, in: dstPkg)

        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: srcPkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let loc = LocalizationManager.shared
        let prefsVC = SnippetsPreferencesViewController(store: snippetStore)
        prefsVC.loadView()

        // 1. Source has NO vault, destination HAS vault -> prompts to remove; cancelling leaves both unchanged.
        var capturedTitle = ""
        var capturedMessage = ""
        var capturedButtons: [String] = []
        DevTypeAlert.presenterOverride = { title, message, _, buttons, _, handler in
            capturedTitle = title
            capturedMessage = message
            capturedButtons = buttons
            handler?(1) // Cancel
        }
        prefsVC.beginMoveLibrary(to: dstDir, layout: .monolithicFile)
        XCTAssertEqual(capturedTitle, loc.s("prefs.snippets.library.move.overwriteVault.title"))
        XCTAssertEqual(capturedMessage, loc.s("prefs.snippets.library.move.overwriteVault.removeMessage"))
        XCTAssertEqual(
            capturedButtons,
            [loc.s("prefs.snippets.library.move.overwriteVault.removeConfirm"), loc.s("common.cancel")]
        )
        XCTAssertEqual(snippetStore.activePackageURL?.standardizedFileURL, srcPkg.standardizedFileURL)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: dstPkg), dstVaultBytes)

        // 2. Source HAS vault, destination HAS vault -> prompts to replace; cancelling leaves both unchanged.
        let srcVaultBytes = try SecretSyncVault.encrypt(
            records: [],
            passphrase: "src-vault-passphrase",
            iterations: SecretSyncVault.minimumIterations
        )
        try SecretSyncVault.writeEncryptedVault(srcVaultBytes, in: srcPkg)

        prefsVC.beginMoveLibrary(to: dstDir, layout: .monolithicFile)
        XCTAssertEqual(capturedMessage, loc.s("prefs.snippets.library.move.overwriteVault.replaceMessage"))
        XCTAssertEqual(
            capturedButtons,
            [loc.s("prefs.snippets.library.move.overwriteVault.replaceConfirm"), loc.s("common.cancel")]
        )
        XCTAssertEqual(snippetStore.activePackageURL?.standardizedFileURL, srcPkg.standardizedFileURL)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: dstPkg), dstVaultBytes)
    }

    func testSyncToastReportsUnreadableSecrets() {
        let loc = LocalizationManager.shared
        let complete = SecretSyncVault.ReconciliationResult(totalRecords: 3)
        XCTAssertEqual(SecretSyncVaultFlow.syncToast("Synced", result: complete, loc: loc), "Synced")

        let partial = SecretSyncVault.ReconciliationResult(totalRecords: 3, unreadable: 2)
        XCTAssertEqual(
            SecretSyncVaultFlow.syncToast("Synced", result: partial, loc: loc),
            "Synced · " + loc.s("secrets.syncVault.unreadable.note", "2")
        )
    }
}
