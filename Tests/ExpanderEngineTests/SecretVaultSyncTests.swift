import CryptoKit
import Foundation
import Security
import XCTest
@testable import ExpanderEngine

/// Mock Data Protection Keychain provider for hermetic Vault Sync tests.
private final class MockMasterKeySyncBacking: MasterKeySyncBacking {
    var isAvailable: Bool
    var stored: [String: String] = [:]
    var writeStatus: OSStatus = errSecSuccess
    var readBackStatus: OSStatus?
    var readBackValueOverride: String?
    var deleteStatus: OSStatus = errSecSuccess
    var deleteCallCount = 0

    init(isAvailable: Bool = true) {
        self.isAvailable = isAvailable
    }

    func readSynchronizableMasterKey(account: String) -> (status: OSStatus, value: String?) {
        guard isAvailable else { return (errSecMissingEntitlement, nil) }
        if let readBackStatus {
            return (readBackStatus, readBackValueOverride)
        }
        guard let value = stored[account] else {
            return (errSecItemNotFound, nil)
        }
        return (errSecSuccess, readBackValueOverride ?? value)
    }

    func writeSynchronizableMasterKey(_ value: String, account: String) -> OSStatus {
        guard isAvailable else { return errSecMissingEntitlement }
        guard writeStatus == errSecSuccess else { return writeStatus }
        stored[account] = value
        return errSecSuccess
    }

    func deleteSynchronizableMasterKey(account: String) -> OSStatus {
        deleteCallCount += 1
        guard isAvailable else { return errSecMissingEntitlement }
        stored.removeValue(forKey: account)
        return deleteStatus
    }
}

final class SecretVaultSyncTests: XCTestCase {
    private var directory: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let suffix = UUID().uuidString
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("secret-vault-sync-\(suffix)", isDirectory: true)
        defaultsSuiteName = "com.devtype.tests.vaultsync.\(suffix)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeStore(
        tier: SecretBackingStore = InMemorySecretBackingStore(),
        syncBacking: MasterKeySyncBacking = MockMasterKeySyncBacking(isAvailable: false),
        diagnostics: SecretAccessDiagnostics = SecretAccessDiagnostics(),
        entryRevisionClock: @escaping () -> TimeInterval = { 1_700_000_000 }
    ) -> (ConsolidatedSecretBackingStore, URL) {
        let url = directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let store = ConsolidatedSecretBackingStore(
            fileURL: url,
            tier: tier,
            syncBacking: syncBacking,
            defaults: defaults,
            diagnostics: diagnostics,
            entryRevisionClock: entryRevisionClock
        )
        return (store, url)
    }

    // MARK: - Acceptance Criterion 1: Key-Epoch Guard refuses to mint a key

    func testMasterKeyRefusesToMintWhenArchiveHasSealedEntriesAndKeyIsMissing() throws {
        let tierA = InMemorySecretBackingStore()
        let (storeA, archiveURL) = makeStore(tier: tierA)
        let secretID = UUID().uuidString
        XCTAssertEqual(storeA.set("top-secret-value", account: secretID), errSecSuccess)
        let originalArchiveBytes = try Data(contentsOf: archiveURL)

        // Second store sees the sealed archive on disk, but has no master key in its keychain.
        let tierB = InMemorySecretBackingStore()
        let (storeB, _) = makeStore(tier: tierB)

        XCTAssertNil(
            storeB.masterKey(createIfNeeded: true),
            "masterKey(createIfNeeded: true) must refuse to mint a key when secrets.enc has sealed entries"
        )
        XCTAssertFalse(
            tierB.contains(account: ConsolidatedSecretBackingStore.masterKeyAccount),
            "No replacement master key may be written to the keychain"
        )
        XCTAssertEqual(
            storeB.vaultSyncStatus().keyEpochStatus,
            .missingKeyWithSealedEntries
        )

        // Attempting to write another secret must not overwrite the protected archive: the value
        // falls back to the keychain tier (#248's fail-closed contract, kept over #249's
        // errSecAuthFailed) and secrets.enc stays byte-for-byte as it was.
        let otherID = UUID().uuidString
        XCTAssertEqual(storeB.set("other-secret", account: otherID), errSecSuccess)
        XCTAssertEqual(tierB.value(account: otherID), "other-secret")
        XCTAssertEqual(
            try Data(contentsOf: archiveURL),
            originalArchiveBytes,
            "Protected archive bytes must remain untouched when master key is missing"
        )
    }

    func testWriteRefusesToOverwriteArchiveWhenKeyFingerprintMismatches() throws {
        let tierA = InMemorySecretBackingStore()
        let (storeA, archiveURL) = makeStore(tier: tierA)
        let secretID = UUID().uuidString
        XCTAssertEqual(storeA.set("original-value", account: secretID), errSecSuccess)
        let originalArchiveBytes = try Data(contentsOf: archiveURL)

        // Second store has a DIFFERENT valid 256-bit master key in its keychain.
        let tierB = InMemorySecretBackingStore()
        let foreignKey = SymmetricKey(size: .bits256)
        let foreignKeyBase64 = foreignKey.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(
            tierB.set(foreignKeyBase64, account: ConsolidatedSecretBackingStore.masterKeyAccount),
            errSecSuccess
        )
        let (storeB, _) = makeStore(tier: tierB)

        XCTAssertEqual(storeB.vaultSyncStatus().keyEpochStatus, .keyFingerprintMismatch)
        // Fail-closed for the archive (#248's contract, kept over #249's errSecAuthFailed): the
        // value lands on the keychain tier, and secrets.enc is never rewritten under a foreign key.
        let newID = UUID().uuidString
        XCTAssertEqual(storeB.set("new-value", account: newID), errSecSuccess)
        XCTAssertEqual(tierB.value(account: newID), "new-value")
        XCTAssertEqual(try Data(contentsOf: archiveURL), originalArchiveBytes)
    }

    // MARK: - Acceptance Criterion 2: Value-free diagnostics & storageDescription

    func testStorageDescriptionAndDiagnosticsReportKeyMismatchAndTierWithoutLeakingSecrets() throws {
        let tierA = InMemorySecretBackingStore()
        let (storeA, _) = makeStore(tier: tierA)
        let secretUUID = UUID()
        let secretValue = "ghp_superSecretTokenValue987654321"
        XCTAssertEqual(storeA.set(secretValue, account: secretUUID.uuidString), errSecSuccess)

        let tierB = InMemorySecretBackingStore()
        let foreignKey = SymmetricKey(size: .bits256)
        let foreignKeyBase64 = foreignKey.withUnsafeBytes { Data($0).base64EncodedString() }
        let foreignFingerprint = EncryptedSecretArchive.keyFingerprint(for: foreignKey)
        XCTAssertEqual(
            tierB.set(foreignKeyBase64, account: ConsolidatedSecretBackingStore.masterKeyAccount),
            errSecSuccess
        )
        let (storeB, _) = makeStore(tier: tierB)

        let description = storeB.storageDescription()
        XCTAssertTrue(description.contains("tier: local-login-keychain"), "Expected active tier in: \(description)")
        XCTAssertTrue(description.contains("key guard: MISMATCH"), "Expected key mismatch in: \(description)")
        XCTAssertFalse(description.contains(secretValue))
        XCTAssertFalse(description.contains(secretUUID.uuidString))
        XCTAssertFalse(description.contains(foreignKeyBase64))
        XCTAssertFalse(description.contains(foreignFingerprint))

        // One report line carries tier, sync and key guard: the "Storage:" line.
        let lines = DiagnosticReport.captureSecretLines(
            snippets: [],
            availability: .biometry("Touch ID"),
            defaults: defaults,
            accessDiagnostics: SecretAccessDiagnostics(),
            pendingMigrationCount: { 0 },
            pendingAuthorizationCount: { 0 },
            pendingCleanupCount: { 0 },
            keychainLocked: { false },
            storageDescription: { storeB.storageDescription() },
            vaultHealth: { storeB.vaultHealth() }
        )
        let joined = lines.joined(separator: "\n")
        XCTAssertTrue(joined.contains("tier: local-login-keychain"), joined)
        XCTAssertEqual(lines.filter { $0.contains("key guard:") }.count, 1, joined)
        XCTAssertTrue(joined.contains("key guard: MISMATCH"))
        XCTAssertFalse(joined.contains(secretValue))
        XCTAssertFalse(joined.contains(secretUUID.uuidString))
        XCTAssertFalse(joined.contains(foreignKeyBase64))
        XCTAssertFalse(joined.contains(foreignFingerprint))
    }

    // MARK: - Acceptance Criterion 3: Opt-in iCloud Keychain migration & rollback

    func testOptInMigrationToICloudKeychainSucceedsAndSwitchesTier() {
        let tier = InMemorySecretBackingStore()
        let mockSync = MockMasterKeySyncBacking(isAvailable: true)
        let (store, _) = makeStore(tier: tier, syncBacking: mockSync)
        let secretID = UUID().uuidString

        XCTAssertEqual(store.set("migrated-secret", account: secretID), errSecSuccess)
        let localKey = tier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount)
        XCTAssertNotNil(localKey)

        let before = store.vaultSyncStatus()
        XCTAssertEqual(before.tier, .localLoginKeychain)
        XCTAssertEqual(before.readiness, .availableNotEnabled)
        XCTAssertFalse(before.isSyncEnabled)

        XCTAssertEqual(store.enableVaultSync(), .migratedToICloud)
        XCTAssertEqual(mockSync.stored[ConsolidatedSecretBackingStore.masterKeyAccount], localKey)
        XCTAssertTrue(SecretPreferences.isICloudVaultSyncEnabled(defaults: defaults))

        let after = store.vaultSyncStatus()
        XCTAssertEqual(after.tier, .iCloudDataProtectionKeychain)
        XCTAssertEqual(after.readiness, .enabled)
        XCTAssertTrue(after.isSyncEnabled)
        XCTAssertEqual(after.keyEpochStatus, .matched)
        XCTAssertEqual(store.value(account: secretID), "migrated-secret")

        // Second opt-in is idempotent.
        XCTAssertEqual(store.enableVaultSync(), .alreadySynced)

        // Opting back out keeps the local key and archive readable.
        XCTAssertTrue(store.disableVaultSync())
        XCTAssertFalse(SecretPreferences.isICloudVaultSyncEnabled(defaults: defaults))
        XCTAssertEqual(store.vaultSyncStatus().tier, .localLoginKeychain)
        XCTAssertEqual(store.value(account: secretID), "migrated-secret")
    }

    func testOptInMigrationRollsBackSafelyWhenSyncWriteFails() {
        let tier = InMemorySecretBackingStore()
        let mockSync = MockMasterKeySyncBacking(isAvailable: true)
        let (store, _) = makeStore(tier: tier, syncBacking: mockSync)
        let secretID = UUID().uuidString

        XCTAssertEqual(store.set("keep-local-secret", account: secretID), errSecSuccess)
        let localKey = tier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount)

        mockSync.writeStatus = errSecInternalComponent
        XCTAssertEqual(store.enableVaultSync(), .failed(errSecInternalComponent))
        XCTAssertFalse(SecretPreferences.isICloudVaultSyncEnabled(defaults: defaults))
        XCTAssertEqual(tier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount), localKey)
        XCTAssertEqual(store.vaultSyncStatus().tier, .localLoginKeychain)
        XCTAssertEqual(store.value(account: secretID), "keep-local-secret")
    }

    func testOptInMigrationRollsBackSafelyWhenSyncReadBackFails() {
        let tier = InMemorySecretBackingStore()
        let mockSync = MockMasterKeySyncBacking(isAvailable: true)
        let (store, _) = makeStore(tier: tier, syncBacking: mockSync)
        let secretID = UUID().uuidString

        XCTAssertEqual(store.set("rollback-on-readback", account: secretID), errSecSuccess)
        let localKey = tier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount)

        mockSync.readBackStatus = errSecAuthFailed
        XCTAssertEqual(store.enableVaultSync(), .failed(errSecAuthFailed))
        XCTAssertGreaterThanOrEqual(mockSync.deleteCallCount, 1)
        XCTAssertTrue(mockSync.stored.isEmpty)
        XCTAssertFalse(SecretPreferences.isICloudVaultSyncEnabled(defaults: defaults))
        XCTAssertEqual(tier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount), localKey)
        XCTAssertEqual(store.vaultSyncStatus().tier, .localLoginKeychain)
        XCTAssertEqual(store.value(account: secretID), "rollback-on-readback")
    }

    func testUnprovisionedBuildRefusesOptInAndStaysOnLocalTier() {
        let tier = InMemorySecretBackingStore()
        let mockSync = MockMasterKeySyncBacking(isAvailable: false)
        let (store, _) = makeStore(tier: tier, syncBacking: mockSync)

        XCTAssertEqual(store.enableVaultSync(), .unavailable(.unavailableUnprovisioned))
        let status = store.vaultSyncStatus()
        XCTAssertEqual(status.tier, .localLoginKeychain)
        XCTAssertEqual(status.readiness, .unavailableUnprovisioned)
        XCTAssertFalse(status.isSyncEnabled)
    }

    // MARK: - Acceptance Criterion 4: Conflict merge

    func testArchiveV2ConflictMergeSameFingerprintPreservesAllEntriesAndLatestRevision() throws {
        let key = SymmetricKey(size: .bits256)
        let fingerprint = EncryptedSecretArchive.keyFingerprint(for: key)

        let idA = UUID().uuidString
        let idB = UUID().uuidString
        let idC = UUID().uuidString

        let blobA = try XCTUnwrap(EncryptedSecretArchive.seal("value-A", key: key))
        let blobBOld = try XCTUnwrap(EncryptedSecretArchive.seal("value-B-old", key: key))
        let blobBNew = try XCTUnwrap(EncryptedSecretArchive.seal("value-B-new", key: key))
        let blobC = try XCTUnwrap(EncryptedSecretArchive.seal("value-C", key: key))

        let localDoc = EncryptedSecretArchive.Document(
            version: EncryptedSecretArchive.version,
            keyFingerprint: fingerprint,
            entries: [
                idA: .init(blob: blobA, updatedAt: 100),
                idB: .init(blob: blobBOld, updatedAt: 200)
            ]
        )
        let remoteDoc = EncryptedSecretArchive.Document(
            version: EncryptedSecretArchive.version,
            keyFingerprint: fingerprint,
            entries: [
                idB: .init(blob: blobBNew, updatedAt: 300),
                idC: .init(blob: blobC, updatedAt: 150)
            ]
        )

        guard case .merged(let merged) = EncryptedSecretArchive.merge(local: localDoc, remote: remoteDoc) else {
            return XCTFail("Expected clean merge for matching keyFingerprints")
        }
        XCTAssertEqual(merged.keyFingerprint, fingerprint)
        XCTAssertEqual(merged.entries.count, 3)
        XCTAssertEqual(EncryptedSecretArchive.open(merged.entries[idA]!.blob, key: key), "value-A")
        XCTAssertEqual(EncryptedSecretArchive.open(merged.entries[idB]!.blob, key: key), "value-B-new")
        XCTAssertEqual(EncryptedSecretArchive.open(merged.entries[idC]!.blob, key: key), "value-C")

        // Also exercise ConsolidatedSecretBackingStore.mergeArchiveData(_:) end-to-end.
        let tier = InMemorySecretBackingStore()
        let keyBase64 = key.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(tier.set(keyBase64, account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let (store, archiveURL) = makeStore(tier: tier)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(EncryptedSecretArchive.encodeDocument(localDoc)).write(to: archiveURL)

        let remoteData = try XCTUnwrap(EncryptedSecretArchive.encodeDocument(remoteDoc))
        XCTAssertTrue(store.mergeArchiveData(remoteData))
        XCTAssertEqual(store.value(account: idA), "value-A")
        XCTAssertEqual(store.value(account: idB), "value-B-new")
        XCTAssertEqual(store.value(account: idC), "value-C")
    }

    func testArchiveV2ConflictMergeDifferentFingerprintsFailsClosed() throws {
        let keyA = SymmetricKey(size: .bits256)
        let keyB = SymmetricKey(size: .bits256)
        let fpA = EncryptedSecretArchive.keyFingerprint(for: keyA)
        let fpB = EncryptedSecretArchive.keyFingerprint(for: keyB)

        let localDoc = EncryptedSecretArchive.Document(
            version: EncryptedSecretArchive.version,
            keyFingerprint: fpA,
            entries: [UUID().uuidString: .init(blob: try XCTUnwrap(EncryptedSecretArchive.seal("a", key: keyA)), updatedAt: 100)]
        )
        let remoteDoc = EncryptedSecretArchive.Document(
            version: EncryptedSecretArchive.version,
            keyFingerprint: fpB,
            entries: [UUID().uuidString: .init(blob: try XCTUnwrap(EncryptedSecretArchive.seal("b", key: keyB)), updatedAt: 200)]
        )

        XCTAssertEqual(
            EncryptedSecretArchive.merge(local: localDoc, remote: remoteDoc),
            .keyFingerprintMismatch
        )

        let tier = InMemorySecretBackingStore()
        let keyABase64 = keyA.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(tier.set(keyABase64, account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let (store, archiveURL) = makeStore(tier: tier)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let localData = try XCTUnwrap(EncryptedSecretArchive.encodeDocument(localDoc))
        try localData.write(to: archiveURL)

        let remoteData = try XCTUnwrap(EncryptedSecretArchive.encodeDocument(remoteDoc))
        XCTAssertFalse(store.mergeArchiveData(remoteData))
        XCTAssertEqual(try Data(contentsOf: archiveURL), localData)
    }

    // MARK: - Explicit Reset Vault

    /// A reset is scoped to this Mac: it turns Vault Sync off and replaces only the local key.
    /// Deleting the iCloud-synchronizable key would orphan every other Mac still sealing with it.
    func testResetVaultNeverDeletesTheSyncedMasterKey() throws {
        let tier = InMemorySecretBackingStore()
        let mockSync = MockMasterKeySyncBacking(isAvailable: true)
        let (store, _) = makeStore(tier: tier, syncBacking: mockSync)
        XCTAssertEqual(store.set("synced-secret", account: UUID().uuidString), errSecSuccess)
        XCTAssertEqual(store.enableVaultSync(), .migratedToICloud)
        let syncedKey = try XCTUnwrap(mockSync.stored[ConsolidatedSecretBackingStore.masterKeyAccount])

        XCTAssertTrue(store.resetVault())

        XCTAssertEqual(mockSync.deleteCallCount, 0)
        XCTAssertEqual(mockSync.stored[ConsolidatedSecretBackingStore.masterKeyAccount], syncedKey)
        XCTAssertFalse(SecretPreferences.isICloudVaultSyncEnabled(defaults: defaults))
        XCTAssertEqual(store.vaultSyncStatus().tier, .localLoginKeychain)
        let localKey = try XCTUnwrap(tier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount))
        XCTAssertNotEqual(localKey, syncedKey, "the reset mints a fresh local key")
        let freshID = UUID().uuidString
        XCTAssertEqual(store.set("fresh-secret", account: freshID), errSecSuccess)
        XCTAssertEqual(store.value(account: freshID), "fresh-secret")
    }

    /// An untagged v1 archive carries no fingerprint, so the key check must sample-decrypt
    /// (#248) rather than trust any key (#249 reported such an archive as "legacy-v1", healthy).
    func testUntaggedV1ArchiveUnderAForeignKeyReportsAMismatch() throws {
        let ownerKey = SymmetricKey(size: .bits256)
        let secretID = UUID().uuidString
        let blob = try XCTUnwrap(EncryptedSecretArchive.seal("v1-secret", key: ownerKey))
        let legacy = Data(#"{"version":1,"entries":{"\#(secretID)":"\#(blob)"}}"#.utf8)

        let tier = InMemorySecretBackingStore()
        let foreign = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(tier.set(foreign, account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let (store, archiveURL) = makeStore(tier: tier)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try legacy.write(to: archiveURL)

        XCTAssertEqual(store.vaultSyncStatus().keyEpochStatus, .keyFingerprintMismatch)
        XCTAssertEqual(store.set("new", account: UUID().uuidString), errSecSuccess)
        XCTAssertEqual(try Data(contentsOf: archiveURL), legacy)
    }

    func testResetVaultQuarantinesMismatchedArchiveAndAllowsFreshSecrets() throws {
        let tierA = InMemorySecretBackingStore()
        let (storeA, archiveURL) = makeStore(tier: tierA)
        XCTAssertEqual(storeA.set("old-secret", account: UUID().uuidString), errSecSuccess)

        let tierB = InMemorySecretBackingStore()
        let foreignKey = SymmetricKey(size: .bits256)
        let foreignBase64 = foreignKey.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(tierB.set(foreignBase64, account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let (storeB, _) = makeStore(tier: tierB)
        XCTAssertEqual(storeB.vaultSyncStatus().keyEpochStatus, .keyFingerprintMismatch)

        XCTAssertTrue(storeB.resetVault())
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("secrets.enc.orphaned") }
        XCTAssertEqual(quarantined.count, 1)
        // #248's reset writes a fresh, empty v2 header sealed to the new key epoch.
        let fresh = try XCTUnwrap(EncryptedSecretArchive.decodeDocument(try Data(contentsOf: archiveURL)))
        XCTAssertTrue(fresh.entries.isEmpty)
        XCTAssertNotNil(fresh.keyFingerprint)

        let freshID = UUID().uuidString
        XCTAssertEqual(storeB.set("fresh-secret", account: freshID), errSecSuccess)
        XCTAssertEqual(storeB.value(account: freshID), "fresh-secret")
        XCTAssertEqual(storeB.vaultSyncStatus().keyEpochStatus, .matched)
    }
}
