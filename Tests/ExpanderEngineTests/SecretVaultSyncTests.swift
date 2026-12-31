import CryptoKit
import Foundation
import Security
import XCTest
@testable import ExpanderEngine

/// Mock Data Protection Keychain provider for hermetic Vault Sync tests.
private final class MockVaultKeySyncBacking: VaultKeySyncBacking {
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

    func readSynchronizableVaultKey(account: String) -> (status: OSStatus, value: String?) {
        guard isAvailable else { return (errSecMissingEntitlement, nil) }
        if let readBackStatus {
            return (readBackStatus, readBackValueOverride)
        }
        guard let value = stored[account] else {
            return (errSecItemNotFound, nil)
        }
        return (errSecSuccess, readBackValueOverride ?? value)
    }

    func writeSynchronizableVaultKey(_ value: String, account: String) -> OSStatus {
        guard isAvailable else { return errSecMissingEntitlement }
        guard writeStatus == errSecSuccess else { return writeStatus }
        stored[account] = value
        return errSecSuccess
    }

    func deleteSynchronizableVaultKey(account: String) -> OSStatus {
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
        syncBacking: VaultKeySyncBacking = MockVaultKeySyncBacking(isAvailable: false),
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

    func testVaultKeyRefusesToMintWhenArchiveHasSealedEntriesAndKeyIsMissing() throws {
        let tierA = InMemorySecretBackingStore()
        let (storeA, archiveURL) = makeStore(tier: tierA)
        let secretID = UUID().uuidString
        XCTAssertEqual(storeA.set("top-secret-value", account: secretID), errSecSuccess)
        let originalArchiveBytes = try Data(contentsOf: archiveURL)

        // Second store sees the sealed archive on disk, but has no master key in its keychain.
        let tierB = InMemorySecretBackingStore()
        let (storeB, _) = makeStore(tier: tierB)

        XCTAssertNil(
            storeB.vaultKey(createIfNeeded: true),
            "vaultKey(createIfNeeded: true) must refuse to mint a key when secrets.enc has sealed entries"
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

    func testStorageDescriptionAndDiagnosticsReportKeyMismatchAndTierWithoutLeakingSecrets() {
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
        let mockSync = MockVaultKeySyncBacking(isAvailable: true)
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
        let mockSync = MockVaultKeySyncBacking(isAvailable: true)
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
        let mockSync = MockVaultKeySyncBacking(isAvailable: true)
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
        let mockSync = MockVaultKeySyncBacking(isAvailable: false)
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
    func testResetVaultNeverDeletesTheSyncedVaultKey() throws {
        let tier = InMemorySecretBackingStore()
        let mockSync = MockVaultKeySyncBacking(isAvailable: true)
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

    // MARK: - Encrypted Sync Tombstones

    func testLegacyV1AndV2ArchivesWithoutSyncTombstonesDecodeCleanly() throws {
        let key = SymmetricKey(size: .bits256)
        let secretID = UUID().uuidString
        let blob = try XCTUnwrap(EncryptedSecretArchive.seal("legacy-secret", key: key))
        let fingerprint = EncryptedSecretArchive.keyFingerprint(for: key)

        let v1Data = Data(#"{"version":1,"entries":{"\#(secretID)":"\#(blob)"}}"#.utf8)
        let v1Doc = try XCTUnwrap(EncryptedSecretArchive.decodeDocument(v1Data))
        XCTAssertEqual(v1Doc.version, EncryptedSecretArchive.legacyVersion)
        XCTAssertNil(v1Doc.syncTombstones)
        XCTAssertEqual(EncryptedSecretArchive.open(try XCTUnwrap(v1Doc.entries[secretID]?.blob), key: key), "legacy-secret")

        let v2Data = Data(#"{"version":2,"keyFingerprint":"\#(fingerprint)","entries":{"\#(secretID)":"\#(blob)"}}"#.utf8)
        let v2Doc = try XCTUnwrap(EncryptedSecretArchive.decodeDocument(v2Data))
        XCTAssertEqual(v2Doc.version, EncryptedSecretArchive.version)
        XCTAssertEqual(v2Doc.keyFingerprint, fingerprint)
        XCTAssertNil(v2Doc.syncTombstones)
    }

    func testRecordSyncTombstoneRefusesOverwriteWhenKeyMissingOrMismatched() throws {
        let tierA = InMemorySecretBackingStore()
        let (storeA, archiveURL) = makeStore(tier: tierA)
        XCTAssertEqual(storeA.set("protected-secret", account: UUID().uuidString), errSecSuccess)
        let originalBytes = try Data(contentsOf: archiveURL)

        // Missing master key beside existing archive: must fail safely and leave secrets.enc untouched.
        let (missingKeyStore, _) = makeStore(tier: InMemorySecretBackingStore())
        let missingSecretStore = SecretStore(backing: missingKeyStore)
        XCTAssertTrue(missingSecretStore.vaultHealth().isKeyLossOrMismatch)
        XCTAssertFalse(missingSecretStore.updateSyncTombstones { $0["/tmp/A.devtype"] = [UUID(): Date(timeIntervalSince1970: 1_700_000_050)] })
        XCTAssertEqual(try Data(contentsOf: archiveURL), originalBytes)

        // Mismatched master key: must also fail safely and leave secrets.enc untouched.
        let tierB = InMemorySecretBackingStore()
        let foreignKey = SymmetricKey(size: .bits256)
        let foreignBase64 = foreignKey.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(tierB.set(foreignBase64, account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let (mismatchedStore, _) = makeStore(tier: tierB)
        let mismatchedSecretStore = SecretStore(backing: mismatchedStore)
        XCTAssertTrue(mismatchedSecretStore.vaultHealth().isKeyLossOrMismatch)
        XCTAssertFalse(mismatchedSecretStore.updateSyncTombstones { $0["/tmp/A.devtype"] = [UUID(): Date(timeIntervalSince1970: 1_700_000_060)] })
        XCTAssertEqual(try Data(contentsOf: archiveURL), originalBytes)
    }

    func testEncryptedSyncTombstonesPreventResurrectionAfterSimulatedRestartAndPruneOnFlush() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let tier = InMemorySecretBackingStore()
        let (backingBeforeRestart, archiveURL) = makeStore(tier: tier)
        let secretStoreBeforeRestart = SecretStore(backing: backingBeforeRestart)

        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let snippetStoreBeforeRestart = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStoreBeforeRestart
        )

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let deletedSecret = SecretModel(id: UUID(), title: "Delete Me", label: "a", createdAt: t1, updatedAt: t1)
        let keptSecret = SecretModel(id: UUID(), title: "Keep Me", label: "b", createdAt: t1, updatedAt: t1)
        _ = secretStoreBeforeRestart.store("secret-to-delete", for: deletedSecret.id)
        _ = secretStoreBeforeRestart.store("secret-to-keep", for: keptSecret.id)
        _ = snippetStoreBeforeRestart.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [deletedSecret, keptSecret]
            groups = doc.transactionGroups
            return true
        }

        let passphrase = "encrypted-tombstone-restart-passphrase"
        let fastIterations = SecretSyncVault.minimumIterations
        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: passphrase,
            snippetStore: snippetStoreBeforeRestart,
            secretStore: secretStoreBeforeRestart,
            iterations: fastIterations,
            now: t1
        )
        // Lock the sync vault before deleting the secret locally.
        SecretSyncVault.lock(packageURL: pkg)

        // Delete the secret locally while secrets.syncvault is locked.
        _ = snippetStoreBeforeRestart.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets.removeAll { $0.id == deletedSecret.id }
            groups = doc.transactionGroups
            return true
        }
        _ = secretStoreBeforeRestart.remove(for: deletedSecret.id)
        SecretSyncVault.recordLocalDeletion(id: deletedSecret.id, packageURL: pkg, at: t2, secretStore: secretStoreBeforeRestart)

        // Verify the tombstone is sealed inside secrets.enc with no plaintext UUID or separate tombstone file.
        let rawArchiveText = try XCTUnwrap(String(data: try Data(contentsOf: archiveURL), encoding: .utf8))
        XCTAssertFalse(
            rawArchiveText.contains(deletedSecret.id.uuidString),
            "Deleted secret UUID must never appear in plaintext in secrets.enc"
        )
        XCTAssertFalse(
            rawArchiveText.contains("1700000100"),
            "Deletion timestamp must never appear in plaintext in secrets.enc"
        )
        let supportEntries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(
            supportEntries.contains { $0.lowercased().contains("tombstone") },
            "No separate plaintext tombstone file may be created on disk"
        )

        // Simulate an app restart: clear all process-memory state and create fresh stores.
        SecretSyncVault.resetSessionForTesting()
        let (backingAfterRestart, _) = makeStore(tier: tier)
        let secretStoreAfterRestart = SecretStore(backing: backingAfterRestart)
        let snippetStoreAfterRestart = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStoreAfterRestart
        )

        XCTAssertEqual(secretStoreAfterRestart.loadSyncTombstones()[pkg.standardizedFileURL.path]?[deletedSecret.id], t2)

        // Unlock and reconcile: deletedSecret must NOT resurrect, tombstone must land in secrets.syncvault,
        // and the flushed tombstone must be pruned from secrets.enc.
        let result = try SecretSyncVault.reconcileFromPackage(
            at: pkg,
            passphrase: passphrase,
            snippetStore: snippetStoreAfterRestart,
            secretStore: secretStoreAfterRestart,
            iterations: fastIterations,
            now: t2
        )
        XCTAssertEqual(result.inserted, 0)
        XCTAssertEqual(snippetStoreAfterRestart.loadSecrets().map(\.id), [keptSecret.id])
        XCTAssertNil(secretStoreAfterRestart.secret(for: deletedSecret.id))
        XCTAssertEqual(secretStoreAfterRestart.secret(for: keptSecret.id), "secret-to-keep")
        XCTAssertTrue(
            secretStoreAfterRestart.loadSyncTombstones().isEmpty,
            "Flushed tombstones must be pruned from secrets.enc after writeEncryptedVault succeeds"
        )

        let decodedVault = try SecretSyncVault.decrypt(
            try SecretSyncVault.readEncryptedVault(in: pkg),
            passphrase: passphrase
        )
        let recordsByID = Dictionary(uniqueKeysWithValues: decodedVault.records.map { ($0.id, $0) })
        XCTAssertEqual(recordsByID[deletedSecret.id]?.isDeleted, true)
        XCTAssertEqual(recordsByID[keptSecret.id]?.isDeleted, false)
        XCTAssertEqual(recordsByID[keptSecret.id]?.value, "secret-to-keep")
    }

    // MARK: - Durable package-scoped tombstones (salvaged from PR #297)

    private struct PackageFixture {
        let packageURL: URL
        let snippetStore: SnippetStore
    }

    private func makePackage(
        named name: String,
        secretStore: SecretStore,
        secrets: [(SecretModel, String)]
    ) throws -> PackageFixture {
        let parent = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: parent)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: parent,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        for (secret, value) in secrets {
            _ = secretStore.store(value, for: secret.id)
        }
        _ = snippetStore.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = secrets.map(\.0)
            groups = doc.transactionGroups
            return true
        }
        return PackageFixture(packageURL: pkg, snippetStore: snippetStore)
    }

    private func deleteLocally(_ secret: SecretModel, from fixture: PackageFixture, secretStore: SecretStore) {
        _ = fixture.snippetStore.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets.removeAll { $0.id == secret.id }
            groups = doc.transactionGroups
            return true
        }
        _ = secretStore.remove(for: secret.id)
    }

    func testTombstoneRecordedForOnePackageSurvivesReconcilingAnotherPackage() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let doomed = SecretModel(id: UUID(), title: "Doomed", label: "a", createdAt: t1, updatedAt: t1)
        let other = SecretModel(id: UUID(), title: "Other", label: "b", createdAt: t1, updatedAt: t1)
        let a = try makePackage(named: "A", secretStore: secretStore, secrets: [(doomed, "doomed-value")])
        let b = try makePackage(named: "B", secretStore: secretStore, secrets: [(other, "other-value")])
        let passphrase = "package-scoped-tombstones"
        for fixture in [a, b] {
            _ = try SecretSyncVault.enableSync(
                in: fixture.packageURL,
                passphrase: passphrase,
                snippetStore: fixture.snippetStore,
                secretStore: secretStore,
                iterations: SecretSyncVault.minimumIterations,
                now: t1
            )
        }
        SecretSyncVault.lock()

        // Delete in A while A is locked, then reconcile B first.
        deleteLocally(doomed, from: a, secretStore: secretStore)
        SecretSyncVault.recordLocalDeletion(id: doomed.id, packageURL: a.packageURL, at: t2, secretStore: secretStore)
        _ = try SecretSyncVault.reconcileFromPackage(
            at: b.packageURL,
            passphrase: passphrase,
            snippetStore: b.snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations,
            now: t2
        )
        XCTAssertEqual(
            SecretSyncVault.localTombstones(for: a.packageURL, secretStore: secretStore)[doomed.id],
            t2,
            "reconciling package B must not prune package A's pending deletion"
        )
        let vaultB = try SecretSyncVault.decrypt(try SecretSyncVault.readEncryptedVault(in: b.packageURL), passphrase: passphrase)
        XCTAssertFalse(vaultB.records.contains { $0.id == doomed.id }, "A's deletion must not leak into B's vault")

        // Reconciling A then publishes the deletion and prunes it.
        _ = try SecretSyncVault.reconcileFromPackage(
            at: a.packageURL,
            passphrase: passphrase,
            snippetStore: a.snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations,
            now: t2
        )
        let vaultA = try SecretSyncVault.decrypt(try SecretSyncVault.readEncryptedVault(in: a.packageURL), passphrase: passphrase)
        XCTAssertEqual(vaultA.records.first { $0.id == doomed.id }?.isDeleted, true)
        XCTAssertNil(secretStore.secret(for: doomed.id))
        XCTAssertTrue(SecretSyncVault.localTombstones(for: a.packageURL, secretStore: secretStore).isEmpty)
    }

    func testDeleteWhileLockedSurvivesDroppedSessionAndIsPushedOnUnlock() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let doomed = SecretModel(id: UUID(), title: "Doomed", label: "a", createdAt: t1, updatedAt: t1)
        let kept = SecretModel(id: UUID(), title: "Kept", label: "b", createdAt: t1, updatedAt: t1)
        let a = try makePackage(named: "A", secretStore: secretStore, secrets: [(doomed, "d"), (kept, "k")])
        let passphrase = "locked-delete-regression"
        _ = try SecretSyncVault.enableSync(
            in: a.packageURL, passphrase: passphrase, snippetStore: a.snippetStore,
            secretStore: secretStore, iterations: SecretSyncVault.minimumIterations, now: t1
        )
        SecretSyncVault.lock(packageURL: a.packageURL)

        deleteLocally(doomed, from: a, secretStore: secretStore)
        SecretSyncVault.recordLocalDeletion(id: doomed.id, packageURL: a.packageURL, at: t2, secretStore: secretStore)

        // Drop every bit of in-memory sync state, as a relaunch would.
        SecretSyncVault.resetSessionForTesting()
        XCTAssertEqual(secretStore.loadSyncTombstones()[a.packageURL.standardizedFileURL.path]?[doomed.id], t2)

        // Unlock (which caches the passphrase), then push through the unlocked path too.
        _ = try SecretSyncVault.reconcileFromPackage(
            at: a.packageURL, passphrase: passphrase, snippetStore: a.snippetStore,
            secretStore: secretStore, iterations: SecretSyncVault.minimumIterations, now: t2
        )
        XCTAssertTrue(try SecretSyncVault.pushLocalChangesIfUnlocked(
            in: a.packageURL, snippetStore: a.snippetStore, secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations, now: t2
        ))
        XCTAssertEqual(a.snippetStore.loadSecrets().map(\.id), [kept.id], "the deleted secret must stay deleted")
        XCTAssertNil(secretStore.secret(for: doomed.id))
        let vault = try SecretSyncVault.decrypt(try SecretSyncVault.readEncryptedVault(in: a.packageURL), passphrase: passphrase)
        XCTAssertEqual(vault.records.first { $0.id == doomed.id }?.isDeleted, true, "the tombstone must be pushed")
        XCTAssertTrue(secretStore.loadSyncTombstones().isEmpty)
    }

    func testTombstoneIsPrunedWhenANewerLiveRecordSupersedesIt() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)
        let secret = SecretModel(id: UUID(), title: "Revived", label: "a", createdAt: t1, updatedAt: t1)
        let storeA = SecretStore(backing: InMemorySecretBackingStore())
        let a = try makePackage(named: "A", secretStore: storeA, secrets: [(secret, "v1")])
        let passphrase = "supersede-tombstone"
        _ = try SecretSyncVault.enableSync(
            in: a.packageURL, passphrase: passphrase, snippetStore: a.snippetStore,
            secretStore: storeA, iterations: SecretSyncVault.minimumIterations, now: t1
        )
        SecretSyncVault.lock()

        // This Mac deletes at t2 while locked; another Mac rewrites the same secret at t3.
        deleteLocally(secret, from: a, secretStore: storeA)
        SecretSyncVault.recordLocalDeletion(id: secret.id, packageURL: a.packageURL, at: t2, secretStore: storeA)
        var newer = secret
        newer.updatedAt = t3
        let remoteBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: newer, value: "v2")],
            passphrase: passphrase,
            iterations: SecretSyncVault.minimumIterations,
            now: t3
        )
        try SecretSyncVault.writeEncryptedVault(remoteBytes, in: a.packageURL)

        _ = try SecretSyncVault.reconcileFromPackage(
            at: a.packageURL, passphrase: passphrase, snippetStore: a.snippetStore,
            secretStore: storeA, iterations: SecretSyncVault.minimumIterations, now: t3
        )
        XCTAssertEqual(storeA.secret(for: secret.id), "v2", "the newer live record wins over the older deletion")
        XCTAssertTrue(
            SecretSyncVault.localTombstones(for: a.packageURL, secretStore: storeA).isEmpty,
            "a tombstone superseded by a newer live record is pruned"
        )
    }

    func testRecordingATombstoneKeepsSecretsEncOwnerOnly() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tier = InMemorySecretBackingStore()
        let (backing, archiveURL) = makeStore(tier: tier)
        let secretStore = SecretStore(backing: backing)
        XCTAssertEqual(backing.set("seed", account: UUID().uuidString), errSecSuccess)
        let pkg = LibraryPackage.packageURL(in: directory)
        let deletedAt = Date(timeIntervalSince1970: 1_700_000_300)
        let id = UUID()

        SecretSyncVault.recordLocalDeletion(id: id, packageURL: pkg, at: deletedAt, secretStore: secretStore)

        let attributes = try FileManager.default.attributesOfItem(atPath: archiveURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let raw = try XCTUnwrap(String(data: try Data(contentsOf: archiveURL), encoding: .utf8))
        XCTAssertFalse(raw.contains(id.uuidString))
        XCTAssertFalse(raw.contains(pkg.lastPathComponent), "the package path is sealed too")
        // Survives a "restart": a fresh backing over the same archive and key tier reads it back.
        SecretSyncVault.resetSessionForTesting()
        let (restarted, _) = makeStore(tier: tier)
        XCTAssertEqual(SecretStore(backing: restarted).loadSyncTombstones()[pkg.standardizedFileURL.path]?[id], deletedAt)
    }

    func testTombstoneCapDropsExpiredAndOldestEntries() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredID = UUID()
        var entries: [UUID: Date] = [expiredID: now.addingTimeInterval(-SecretSyncVault.maximumTombstoneAge - 1)]
        let overflow = SecretSyncVault.maximumTombstonesPerPackage + 3
        var ordered: [(UUID, Date)] = []
        for index in 0..<overflow {
            let item = (UUID(), now.addingTimeInterval(-Double(index)))
            ordered.append(item)
            entries[item.0] = item.1
        }
        let bounded = SecretSyncVault.boundedTombstones(entries, now: now)
        XCTAssertNil(bounded[expiredID])
        XCTAssertEqual(bounded.count, SecretSyncVault.maximumTombstonesPerPackage)
        XCTAssertNotNil(bounded[ordered[0].0], "the newest tombstone is kept")
        XCTAssertNil(bounded[ordered[overflow - 1].0], "the oldest past the cap is dropped")
    }

    func testDisablingSyncClearsOnlyThatPackagesTombstones() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let a = try makePackage(named: "A", secretStore: secretStore, secrets: [])
        let b = try makePackage(named: "B", secretStore: secretStore, secrets: [])
        _ = try SecretSyncVault.enableSync(
            in: a.packageURL, passphrase: "disable-clears", snippetStore: a.snippetStore,
            secretStore: secretStore, iterations: SecretSyncVault.minimumIterations
        )
        let idA = UUID(), idB = UUID()
        SecretSyncVault.lock()
        SecretSyncVault.recordLocalDeletion(id: idA, packageURL: a.packageURL, secretStore: secretStore)
        SecretSyncVault.recordLocalDeletion(id: idB, packageURL: b.packageURL, secretStore: secretStore)

        try SecretSyncVault.disableSync(in: a.packageURL, secretStore: secretStore)

        XCTAssertTrue(SecretSyncVault.localTombstones(for: a.packageURL, secretStore: secretStore).isEmpty)
        XCTAssertNotNil(SecretSyncVault.localTombstones(for: b.packageURL, secretStore: secretStore)[idB])
    }

    func testVaultResetRestoreAndBlankLibraryLoadWriteNoTombstones() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        SecretSyncVault.resetSessionForTesting()
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let existing = SecretModel(id: UUID(), title: "Existing", label: "a", createdAt: t1, updatedAt: t1)
        let a = try makePackage(named: "A", secretStore: secretStore, secrets: [(existing, "e")])

        // Restore from a .devtypevault payload (overwrite + insert).
        let restored = SecretModel(id: UUID(), title: "Restored", label: "r", createdAt: t1, updatedAt: t1)
        _ = try SecretVaultBackup.restore(
            payload: SecretVaultBackup.VaultPayload(entries: [
                .init(secret: existing, value: "e2"),
                .init(secret: restored, value: "r")
            ]),
            conflictPolicy: .overwriteExisting,
            snippetStore: a.snippetStore,
            secretStore: secretStore
        )
        // Vault reset.
        XCTAssertTrue(secretStore.resetVault())
        // A blank library load: a fresh store over an empty package document.
        let blank = try makePackage(named: "Blank", secretStore: secretStore, secrets: [])
        _ = blank.snippetStore.loadSecrets()

        XCTAssertTrue(secretStore.loadSyncTombstones().isEmpty)
        for pkg in [a.packageURL, blank.packageURL] {
            XCTAssertTrue(SecretSyncVault.localTombstones(for: pkg, secretStore: secretStore).isEmpty)
        }
    }

    // MARK: - Two-Phase Staging & Compensating Rollback

    private final class SyncRollbackProbeBackingStore: SecretBackingStore {
        private let lock = NSRecursiveLock()
        private var storage: [String: String]
        var unreadableAccounts: Set<String>
        var failSetForAccounts: Set<String>
        private(set) var setAccounts: [String] = []
        private(set) var deletedAccounts: [String] = []

        init(
            seed: [String: String] = [:],
            unreadableAccounts: Set<String> = [],
            failSetForAccounts: Set<String> = []
        ) {
            storage = seed
            self.unreadableAccounts = unreadableAccounts
            self.failSetForAccounts = failSetForAccounts
        }

        func set(_ value: String, account: String) -> OSStatus {
            lock.lock(); defer { lock.unlock() }
            setAccounts.append(account)
            if failSetForAccounts.contains(account) { return errSecAuthFailed }
            unreadableAccounts.remove(account)
            storage[account] = value
            return errSecSuccess
        }

        func value(account: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            if unreadableAccounts.contains(account) { return nil }
            return storage[account]
        }

        func contains(account: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return unreadableAccounts.contains(account) || storage[account] != nil
        }

        func delete(account: String) -> OSStatus {
            lock.lock(); defer { lock.unlock() }
            deletedAccounts.append(account)
            unreadableAccounts.remove(account)
            return storage.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
        }

        func accounts() -> Set<String> {
            lock.lock(); defer { lock.unlock() }
            return Set(storage.keys).union(unreadableAccounts)
        }
    }

    func testFailedApplyNeverDeletesUpdatedSecretThatWasUnreadable() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let existingID = UUID()
        let failingInsertID = UUID()
        let existingSecret = SecretModel(id: existingID, title: "Existing Local", label: "v1", createdAt: t1, updatedAt: t1)
        let updatedSecret = SecretModel(id: existingID, title: "Updated Remote", label: "v2", createdAt: t1, updatedAt: t2)
        let failingInsert = SecretModel(id: failingInsertID, title: "Failing Insert", label: "new", createdAt: t2, updatedAt: t2)

        let backing = SyncRollbackProbeBackingStore(failSetForAccounts: [failingInsertID.uuidString])
        let secretStore = SecretStore(backing: backing)
        let fixture = try makePackage(
            named: "UnreadableUpdate",
            secretStore: secretStore,
            secrets: [(existingSecret, "local-prior-value")]
        )
        backing.unreadableAccounts.insert(existingID.uuidString)

        let plan = SecretSyncVault.ReconciliationPlan(
            inserts: [],
            updates: [
                .live(secret: updatedSecret, value: "remote-v2-value"),
                .live(secret: failingInsert, value: "insert-value")
            ],
            deletes: [],
            mergedRecords: [
                .live(secret: updatedSecret, value: "remote-v2-value"),
                .live(secret: failingInsert, value: "insert-value")
            ],
            needsRemoteWrite: false
        )

        XCTAssertThrowsError(
            try SecretSyncVault.applyLocalChanges(
                plan: plan,
                snippetStore: fixture.snippetStore,
                secretStore: secretStore
            )
        ) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .secretStoreWriteFailed)
        }

        XCTAssertFalse(backing.deletedAccounts.contains(existingID.uuidString))
        XCTAssertTrue(backing.contains(account: existingID.uuidString))
        XCTAssertEqual(fixture.snippetStore.loadSecrets().first?.title, "Existing Local")
    }

    func testUnreadableLocalSecretsAreRepairedOrReportedWithoutStoppingSync() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)
        let passphrase = "unreadable-repair-passphrase"
        let repairable = SecretModel(id: UUID(), title: "Repairable", label: "a", createdAt: t1, updatedAt: t1)
        let localOnly = SecretModel(id: UUID(), title: "Local Only", label: "b", createdAt: t1, updatedAt: t1)
        let locallyNewer = SecretModel(id: UUID(), title: "Locally Newer", label: "c", createdAt: t1, updatedAt: t2)
        let healthy = SecretModel(id: UUID(), title: "Healthy", label: "d", createdAt: t1, updatedAt: t2)
        var remoteOlder = locallyNewer
        remoteOlder.updatedAt = t1

        let backing = SyncRollbackProbeBackingStore()
        let secretStore = SecretStore(backing: backing)
        let fixture = try makePackage(
            named: "UnreadableRepair",
            secretStore: secretStore,
            secrets: [(repairable, "x"), (localOnly, "x"), (locallyNewer, "x"), (healthy, "healthy-value")]
        )
        try SecretSyncVault.writeEncryptedVault(
            SecretSyncVault.encrypt(
                records: [
                    .live(secret: repairable, value: "synced-value"),
                    .live(secret: remoteOlder, value: "older-value")
                ],
                passphrase: passphrase,
                iterations: SecretSyncVault.minimumIterations,
                now: t1
            ),
            in: fixture.packageURL
        )
        let damaged = [repairable, localOnly, locallyNewer].map(\.id.uuidString)
        backing.unreadableAccounts = Set(damaged)

        let result = try SecretSyncVault.reconcileFromPackage(
            at: fixture.packageURL,
            passphrase: passphrase,
            snippetStore: fixture.snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations,
            now: t3
        )

        XCTAssertEqual(result.updated, 1)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.unreadable, 2)
        XCTAssertEqual(secretStore.secret(for: repairable.id), "synced-value")
        XCTAssertEqual(
            backing.unreadableAccounts,
            [localOnly.id.uuidString, locallyNewer.id.uuidString],
            "A newer local record must not be replaced by an older synced copy"
        )
        XCTAssertTrue(backing.deletedAccounts.isEmpty)
        XCTAssertEqual(fixture.snippetStore.loadSecrets().count, 4)

        let published = try SecretSyncVault.decrypt(
            SecretSyncVault.readEncryptedVault(in: fixture.packageURL),
            passphrase: passphrase
        )
        XCTAssertEqual(
            Set(published.records.map(\.id)),
            Set([repairable.id, locallyNewer.id, healthy.id]),
            "The healthy secret must still sync, and unreadable ones must not become deletions"
        )
        XCTAssertFalse(published.records.contains(where: \.isDeleted))
    }

    func testCompensatingRollbackKeepsEditsMadeWhilePublishing() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)
        let passphrase = "concurrent-edit-passphrase"
        let edited = SecretModel(id: UUID(), title: "Edited", label: "v1", createdAt: t1, updatedAt: t1)
        let untouched = SecretModel(id: UUID(), title: "Untouched", label: "v1", createdAt: t1, updatedAt: t1)
        let localNewer = SecretModel(id: UUID(), title: "Local Newer", label: "v1", createdAt: t1, updatedAt: t1)
        let added = SecretModel(id: UUID(), title: "Added Meanwhile", label: "new", createdAt: t3, updatedAt: t3)

        let backing = SyncRollbackProbeBackingStore()
        let secretStore = SecretStore(backing: backing)
        let fixture = try makePackage(
            named: "ConcurrentEdit",
            secretStore: secretStore,
            secrets: [(edited, "edited-v1"), (untouched, "untouched-v1"), (localNewer, "local-only")]
        )
        var remoteEdited = edited
        remoteEdited.title = "Edited Remote"
        remoteEdited.updatedAt = t2
        var remoteUntouched = untouched
        remoteUntouched.title = "Untouched Remote"
        remoteUntouched.updatedAt = t2
        try SecretSyncVault.writeEncryptedVault(
            SecretSyncVault.encrypt(
                records: [
                    .live(secret: remoteEdited, value: "edited-v2"),
                    .live(secret: remoteUntouched, value: "untouched-v2")
                ],
                passphrase: passphrase,
                iterations: SecretSyncVault.minimumIterations,
                now: t2
            ),
            in: fixture.packageURL
        )

        SecretSyncVault.writeEncryptedVaultOverride = { _, _ in
            _ = secretStore.store("added-value", for: added.id)
            _ = secretStore.store("edited-v3", for: edited.id)
            _ = fixture.snippetStore.mutateGroups { groups in
                var document = SnippetDocument(groups: groups)
                guard let index = document.secrets.firstIndex(where: { $0.id == edited.id }) else { return false }
                document.secrets[index].title = "Edited By User"
                document.secrets[index].updatedAt = t3
                document.secrets.append(added)
                groups = document.transactionGroups
                return true
            }
            throw SecretSyncVault.SyncError.ioFailed
        }

        XCTAssertThrowsError(
            try SecretSyncVault.reconcileFromPackage(
                at: fixture.packageURL,
                passphrase: passphrase,
                snippetStore: fixture.snippetStore,
                secretStore: secretStore,
                iterations: SecretSyncVault.minimumIterations,
                now: t3
            )
        ) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .ioFailed)
        }

        let titles = Dictionary(uniqueKeysWithValues: fixture.snippetStore.loadSecrets().map { ($0.id, $0.title) })
        XCTAssertEqual(titles, [
            edited.id: "Edited By User",
            untouched.id: "Untouched",
            localNewer.id: "Local Newer",
            added.id: "Added Meanwhile"
        ])
        XCTAssertEqual(secretStore.secret(for: edited.id), "edited-v3")
        XCTAssertEqual(secretStore.secret(for: untouched.id), "untouched-v1")
        XCTAssertEqual(secretStore.secret(for: added.id), "added-value")
    }

    func testApplyAndPublishCompensatesLocalChangesAndDefersDeletesWhenRemoteVaultWriteFails() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)
        let passphrase = "compensating-rollback-passphrase"

        let updateID = UUID()
        let deleteID = UUID()
        let localNewerID = UUID()
        let remoteInsertID = UUID()

        let localToUpdate = SecretModel(id: updateID, title: "Update Me", label: "v1", createdAt: t1, updatedAt: t1)
        let localToDelete = SecretModel(id: deleteID, title: "Delete Me", label: "v1", createdAt: t1, updatedAt: t1)
        let localNewer = SecretModel(id: localNewerID, title: "Local Newer", label: "v3", createdAt: t1, updatedAt: t3)

        let backing = SyncRollbackProbeBackingStore()
        let secretStore = SecretStore(backing: backing)
        let fixture = try makePackage(
            named: "CompensateRemoteFail",
            secretStore: secretStore,
            secrets: [
                (localToUpdate, "local-update-v1"),
                (localToDelete, "local-delete-v1"),
                (localNewer, "local-newer-v3")
            ]
        )

        // Seed remote secrets.syncvault with:
        // - newer update for updateID
        // - tombstone for deleteID
        // - new insert for remoteInsertID
        // - older version of localNewerID so plan.needsRemoteWrite == true
        let remoteUpdated = SecretModel(id: updateID, title: "Update Me Remote", label: "v2", createdAt: t1, updatedAt: t2)
        let remoteInsert = SecretModel(id: remoteInsertID, title: "Remote Insert", label: "new", createdAt: t2, updatedAt: t2)
        let remoteOlder = SecretModel(id: localNewerID, title: "Local Newer", label: "v1", createdAt: t1, updatedAt: t1)
        let remoteBytes = try SecretSyncVault.encrypt(
            records: [
                .live(secret: remoteUpdated, value: "remote-update-v2"),
                .tombstone(id: deleteID, deletedAt: t2),
                .live(secret: remoteInsert, value: "remote-insert-v1"),
                .live(secret: remoteOlder, value: "remote-older-v1")
            ],
            passphrase: passphrase,
            iterations: SecretSyncVault.minimumIterations,
            now: t2
        )
        try SecretSyncVault.writeEncryptedVault(remoteBytes, in: fixture.packageURL)
        let vaultBytesBefore = try Data(contentsOf: SecretSyncVault.vaultURL(in: fixture.packageURL))

        var writeAttempted = false
        var deferredDeleteSurvivedPurgeDuringPublish = false
        SecretSyncVault.writeEncryptedVaultOverride = { _, _ in
            writeAttempted = true
            // Orphan purge running mid-publish must not remove deferred deletions while the lease is held.
            let liveIDs = Set(fixture.snippetStore.loadSecrets().map(\.id))
            _ = secretStore.purgeOrphans(keeping: liveIDs)
            deferredDeleteSurvivedPurgeDuringPublish = secretStore.hasSecret(for: deleteID)
            throw SecretSyncVault.SyncError.ioFailed
        }

        XCTAssertThrowsError(
            try SecretSyncVault.reconcileFromPackage(
                at: fixture.packageURL,
                passphrase: passphrase,
                snippetStore: fixture.snippetStore,
                secretStore: secretStore,
                iterations: SecretSyncVault.minimumIterations,
                now: t3
            )
        ) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .ioFailed)
        }

        XCTAssertTrue(writeAttempted, "Remote write must be attempted after local staging")
        XCTAssertTrue(
            deferredDeleteSurvivedPurgeDuringPublish,
            "Orphan purge lease must protect deferred deletions across remote publish"
        )
        XCTAssertFalse(
            backing.deletedAccounts.contains(deleteID.uuidString),
            "Deferred deletion must not execute when remote vault write fails"
        )
        XCTAssertEqual(secretStore.secret(for: deleteID), "local-delete-v1")
        XCTAssertEqual(secretStore.secret(for: updateID), "local-update-v1")
        XCTAssertEqual(secretStore.secret(for: localNewerID), "local-newer-v3")
        XCTAssertNil(secretStore.secret(for: remoteInsertID))

        let restoredSecrets = fixture.snippetStore.loadSecrets()
        XCTAssertEqual(
            Set(restoredSecrets.map(\.id)),
            Set([updateID, deleteID, localNewerID])
        )
        XCTAssertEqual(restoredSecrets.first { $0.id == updateID }?.title, "Update Me")
        XCTAssertEqual(restoredSecrets.first { $0.id == updateID }?.label, "v1")
        XCTAssertEqual(
            try Data(contentsOf: SecretSyncVault.vaultURL(in: fixture.packageURL)),
            vaultBytesBefore,
            "secrets.syncvault must remain unchanged when remote write fails"
        )
    }

    func testRemoteSyncVaultIsUntouchedWhenApplyLocalChangesFailsBeforePublish() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let passphrase = "local-failure-untouched-remote"

        let localOnlyID = UUID()
        let failingRemoteID = UUID()
        let localOnly = SecretModel(id: localOnlyID, title: "Local Only", label: "v1", createdAt: t2, updatedAt: t2)
        let remoteInsert = SecretModel(id: failingRemoteID, title: "Remote Failing", label: "r1", createdAt: t1, updatedAt: t1)

        let backing = SyncRollbackProbeBackingStore()
        let secretStore = SecretStore(backing: backing)
        let fixture = try makePackage(
            named: "LocalFailUntouchedRemote",
            secretStore: secretStore,
            secrets: [(localOnly, "local-only-value")]
        )

        let remoteBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: remoteInsert, value: "remote-value")],
            passphrase: passphrase,
            iterations: SecretSyncVault.minimumIterations,
            now: t1
        )
        try SecretSyncVault.writeEncryptedVault(remoteBytes, in: fixture.packageURL)
        let vaultBytesBefore = try Data(contentsOf: SecretSyncVault.vaultURL(in: fixture.packageURL))

        backing.failSetForAccounts.insert(failingRemoteID.uuidString)

        XCTAssertThrowsError(
            try SecretSyncVault.reconcileFromPackage(
                at: fixture.packageURL,
                passphrase: passphrase,
                snippetStore: fixture.snippetStore,
                secretStore: secretStore,
                iterations: SecretSyncVault.minimumIterations,
                now: t2
            )
        ) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .secretStoreWriteFailed)
        }

        XCTAssertEqual(
            try Data(contentsOf: SecretSyncVault.vaultURL(in: fixture.packageURL)),
            vaultBytesBefore,
            "secrets.syncvault must be byte-for-byte untouched when applyLocalChanges fails"
        )
        XCTAssertEqual(fixture.snippetStore.loadSecrets().map(\.id), [localOnlyID])
        XCTAssertEqual(secretStore.secret(for: localOnlyID), "local-only-value")
        XCTAssertNil(secretStore.secret(for: failingRemoteID))
    }
}
