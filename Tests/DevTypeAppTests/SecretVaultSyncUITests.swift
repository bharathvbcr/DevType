import AppKit
import CryptoKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

private final class UIMockMasterKeySyncBacking: MasterKeySyncBacking {
    var isAvailable: Bool
    var stored: [String: String] = [:]

    init(isAvailable: Bool) {
        self.isAvailable = isAvailable
    }

    func readSynchronizableMasterKey(account: String) -> (status: OSStatus, value: String?) {
        guard isAvailable else { return (errSecMissingEntitlement, nil) }
        guard let value = stored[account] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, value)
    }

    func writeSynchronizableMasterKey(_ value: String, account: String) -> OSStatus {
        guard isAvailable else { return errSecMissingEntitlement }
        stored[account] = value
        return errSecSuccess
    }

    func deleteSynchronizableMasterKey(account: String) -> OSStatus {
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
        SecretSyncVault.resetSessionForTesting()
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeStores(
        tier: SecretBackingStore = InMemorySecretBackingStore(),
        syncBacking: MasterKeySyncBacking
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
            syncBacking: UIMockMasterKeySyncBacking(isAvailable: true)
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
            syncBacking: UIMockMasterKeySyncBacking(isAvailable: false)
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
            syncBacking: UIMockMasterKeySyncBacking(isAvailable: false)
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
            syncBacking: UIMockMasterKeySyncBacking(isAvailable: false)
        )
        let unprovisionedVC = AdvancedPreferencesViewController(secretStore: unprovisionedStore)
        unprovisionedVC.loadView()
        unprovisionedVC.reload()
        XCTAssertFalse(unprovisionedVC.isVaultSyncToggleEnabledForTesting)
        XCTAssertFalse(unprovisionedVC.isVaultSyncToggleOnForTesting)

        let (_, provisionedStore, _) = try makeStores(
            syncBacking: UIMockMasterKeySyncBacking(isAvailable: true)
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
        XCTAssertNotNil(SecretSyncVault.localTombstones()[lockedSecret.id])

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
        XCTAssertNotNil(SecretSyncVault.localTombstones()[unlockedSecret.id])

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
        XCTAssertEqual(recordsByID[survivor.id]?.isDeleted, false)
        XCTAssertEqual(recordsByID[survivor.id]?.value, "val-3")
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
    }
}
