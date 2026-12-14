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
    }

    override func tearDown() {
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
}
