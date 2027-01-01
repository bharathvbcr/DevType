import CryptoKit
import Foundation
import Security
import XCTest
@testable import ExpanderEngine

final class SecretVaultExportTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("secret-vault-export-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeConsolidatedStore(
        subpath: String = "vault",
        tier: SecretBackingStore = InMemorySecretBackingStore(),
        diagnostics: SecretAccessDiagnostics = SecretAccessDiagnostics()
    ) -> (ConsolidatedSecretBackingStore, SecretBackingStore, URL) {
        let dir = directory.appendingPathComponent(subpath, isDirectory: true)
        let url = dir.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let store = ConsolidatedSecretBackingStore(fileURL: url, tier: tier, diagnostics: diagnostics)
        return (store, tier, url)
    }

    private func makeSnippetStore(
        subpath: String,
        secrets: [SecretModel] = [],
        snippets: [SnippetModel] = [],
        backing: SecretBackingStore
    ) throws -> SnippetStore {
        let dir = directory.appendingPathComponent(subpath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("library.json")
        let document = SnippetDocument(
            groups: [SnippetGroup(name: "General", snippets: snippets)],
            secrets: secrets
        )
        try JSONEncoder().encode(document).write(to: file)
        let suite = "SecretVaultExportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            secretStore: SecretStore(backing: backing)
        )
    }

    // MARK: - Acceptance Criterion 1: Key-epoch guard refuses silent minting

    func testVaultKeyRefusesMintingWhenArchiveHasSealedEntriesAndKeyIsAbsent() throws {
        let tier = InMemorySecretBackingStore()
        let (initialStore, _, archiveURL) = makeConsolidatedStore(tier: tier)
        let secretID = UUID().uuidString
        XCTAssertEqual(initialStore.set("original-secret-value", account: secretID), errSecSuccess)
        let archiveBytesBefore = try Data(contentsOf: archiveURL)

        // Simulate key loss: remove the master key from the keychain tier, keep secrets.enc on disk.
        XCTAssertEqual(tier.delete(account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        XCTAssertFalse(tier.contains(account: ConsolidatedSecretBackingStore.masterKeyAccount))

        let reopened = ConsolidatedSecretBackingStore(
            fileURL: archiveURL,
            tier: tier,
            diagnostics: SecretAccessDiagnostics()
        )
        XCTAssertNil(
            reopened.vaultKey(createIfNeeded: true),
            "vaultKey(createIfNeeded: true) must refuse to mint when secrets.enc has sealed entries"
        )
        XCTAssertFalse(
            tier.contains(account: ConsolidatedSecretBackingStore.masterKeyAccount),
            "Refusal must not write a replacement com.devtype.masterkey into the keychain tier"
        )
        XCTAssertEqual(
            try Data(contentsOf: archiveURL),
            archiveBytesBefore,
            "Refusal must leave secrets.enc completely untouched on disk"
        )
        XCTAssertEqual(reopened.vaultHealth(), .vaultKeyMissing(sealedCount: 1))
        XCTAssertTrue(reopened.storageDescription().contains("MISSING"))
        XCTAssertFalse(reopened.storageDescription().contains("master key: present"))

        // Attempting to write another secret must also leave secrets.enc untouched.
        _ = reopened.set("new-entry-value", account: UUID().uuidString)
        XCTAssertEqual(
            try Data(contentsOf: archiveURL),
            archiveBytesBefore,
            "Writing while key is missing must not overwrite or wipe secrets.enc"
        )
        XCTAssertFalse(tier.contains(account: ConsolidatedSecretBackingStore.masterKeyAccount))
    }

    // MARK: - Acceptance Criterion 2: Mismatch detection in storageDescription & diagnostics

    func testVaultKeyMismatchRefusesArchiveMutationAndReportsInStorageDescriptionAndDiagnostics() throws {
        let tier = InMemorySecretBackingStore()
        let (initialStore, _, archiveURL) = makeConsolidatedStore(tier: tier)
        let secretID = UUID()
        XCTAssertEqual(initialStore.set("top-secret-alpha", account: secretID.uuidString), errSecSuccess)
        let archiveBytesBefore = try Data(contentsOf: archiveURL)

        // Replace com.devtype.masterkey with a different 256-bit key (simulating wrong key epoch).
        let wrongKey = SymmetricKey(size: .bits256)
        let wrongKeyEncoded = wrongKey.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(
            tier.set(wrongKeyEncoded, account: ConsolidatedSecretBackingStore.masterKeyAccount),
            errSecSuccess
        )

        let reopened = ConsolidatedSecretBackingStore(
            fileURL: archiveURL,
            tier: tier,
            diagnostics: SecretAccessDiagnostics()
        )
        XCTAssertEqual(reopened.vaultHealth(), .vaultKeyMismatch(sealedCount: 1))
        XCTAssertNil(reopened.value(account: secretID.uuidString))

        // storageDescription must explicitly report MISMATCH instead of "master key: present".
        let description = reopened.storageDescription()
        XCTAssertTrue(
            description.contains("MISMATCH"),
            "storageDescription must report key-epoch mismatch, got: \(description)"
        )
        XCTAssertFalse(
            description.contains("master key: present"),
            "storageDescription must never mask a key mismatch as 'master key: present'"
        )

        // Writes and consolidation must not mutate secrets.enc under a mismatched key.
        let newID = UUID().uuidString
        _ = reopened.set("unrelated-new-value", account: newID)
        XCTAssertEqual(try Data(contentsOf: archiveURL), archiveBytesBefore)
        let summary = reopened.consolidateIntoFile()
        XCTAssertEqual(summary.moved, 0)
        XCTAssertEqual(try Data(contentsOf: archiveURL), archiveBytesBefore)

        // Diagnostic report surfaces the mismatch without leaking titles, IDs, or values.
        let secretModel = SecretModel(id: secretID, title: "Production Root Token")
        let lines = DiagnosticReport.captureSecretLines(
            snippets: [secretModel.snippetAdapter],
            availability: .biometry("Touch ID"),
            storageDescription: { reopened.storageDescription() },
            vaultHealth: { reopened.vaultHealth() }
        )
        let joined = lines.joined(separator: "\n")
        XCTAssertTrue(joined.contains("Vault recovery: master key mismatch for 1 sealed secret(s)"))
        XCTAssertFalse(joined.contains("Production Root Token"))
        XCTAssertFalse(joined.contains("top-secret-alpha"))
        XCTAssertFalse(joined.contains(secretID.uuidString))
    }

    // MARK: - Acceptance Criterion 3: Round-trip export & restore across different master keys

    func testVaultExportAndRestoreRoundTripAcrossDifferentVaultKeys() throws {
        let (sourceBacking, sourceTier, _) = makeConsolidatedStore(subpath: "source-mac")
        let firstSecret = SecretModel(
            title: "Production API Key",
            label: "prod",
            tags: ["aws", "prod"],
            includeApps: ["com.apple.Terminal"],
            excludeApps: ["com.apple.Safari"]
        )
        let secondSecret = SecretModel(
            title: "Database Password",
            label: "db",
            enabled: false,
            tags: ["postgres"]
        )
        let sourceStore = try makeSnippetStore(
            subpath: "source-mac",
            secrets: [firstSecret, secondSecret],
            backing: sourceBacking
        )
        XCTAssertNoThrow(try sourceStore.secretStore.store("sk-prod-99887766", for: firstSecret.id).get())
        XCTAssertNoThrow(try sourceStore.secretStore.store("pg-s3cr3t-!@#", for: secondSecret.id).get())
        let sourceVaultKey = try XCTUnwrap(
            sourceTier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount)
        )

        let passphrase = "correct-horse-battery-staple"
        let vaultBytes = try SecretVaultBackup.exportVault(
            snippetStore: sourceStore,
            passphrase: passphrase,
            iterations: SecretVaultBackup.minimumIterations
        )

        // Plaintext secret values and titles must not appear anywhere in the encrypted vault file.
        let rawVaultText = try XCTUnwrap(String(bytes: vaultBytes, encoding: .utf8))
        XCTAssertFalse(rawVaultText.contains("sk-prod-99887766"))
        XCTAssertFalse(rawVaultText.contains("pg-s3cr3t-!@#"))
        XCTAssertFalse(rawVaultText.contains("Production API Key"))
        XCTAssertFalse(rawVaultText.contains("Database Password"))

        // Write and read back via file helpers with 0600 permissions.
        let backupURL = directory.appendingPathComponent("backup.\(SecretVaultBackup.fileExtension)")
        try SecretVaultBackup.writeEncryptedVault(vaultBytes, to: backupURL)
        let loadedBytes = try SecretVaultBackup.readEncryptedVault(from: backupURL)
        let payload = try SecretVaultBackup.decrypt(loadedBytes, passphrase: passphrase)
        XCTAssertEqual(payload.entries.count, 2)

        // Restore into a completely fresh target Mac store with its own independent master key.
        let (targetBacking, targetTier, _) = makeConsolidatedStore(subpath: "target-mac")
        let targetStore = try makeSnippetStore(
            subpath: "target-mac",
            secrets: [],
            backing: targetBacking
        )

        let plan = SecretVaultBackup.planRestore(
            payload: payload,
            existingSecrets: targetStore.loadSecrets()
        )
        XCTAssertEqual(plan, SecretVaultBackup.RestorePlan(totalEntries: 2, newCount: 2, conflictCount: 0))

        let result = try SecretVaultBackup.restore(
            payload: payload,
            conflictPolicy: .skipExisting,
            snippetStore: targetStore
        )
        XCTAssertEqual(result, SecretVaultBackup.RestoreResult(imported: 2))

        let targetVaultKey = try XCTUnwrap(
            targetTier.value(account: ConsolidatedSecretBackingStore.masterKeyAccount)
        )
        XCTAssertNotEqual(
            sourceVaultKey,
            targetVaultKey,
            "Target Mac must re-seal restored secrets under its own distinct master key"
        )
        XCTAssertEqual(targetBacking.vaultHealth(), .healthy)

        let restoredSecrets = targetStore.loadSecrets()
        XCTAssertEqual(Set(restoredSecrets.map(\.id)), Set([firstSecret.id, secondSecret.id]))
        let restoredFirst = try XCTUnwrap(restoredSecrets.first { $0.id == firstSecret.id })
        XCTAssertEqual(restoredFirst.title, firstSecret.title)
        XCTAssertEqual(restoredFirst.label, firstSecret.label)
        XCTAssertEqual(restoredFirst.tags, firstSecret.tags)
        XCTAssertEqual(restoredFirst.includeApps, firstSecret.includeApps)
        XCTAssertEqual(restoredFirst.excludeApps, firstSecret.excludeApps)

        let restoredSecond = try XCTUnwrap(restoredSecrets.first { $0.id == secondSecret.id })
        XCTAssertEqual(restoredSecond.enabled, false)

        XCTAssertEqual(targetBacking.value(account: firstSecret.id.uuidString), "sk-prod-99887766")
        XCTAssertEqual(targetBacking.value(account: secondSecret.id.uuidString), "pg-s3cr3t-!@#")
    }

    func testVaultRestoreConflictPoliciesSkipOverwriteAndKeepBoth() throws {
        let sharedID = UUID()
        let backupSecret = SecretModel(id: sharedID, title: "From Backup", tags: ["backup"])
        let payload = SecretVaultBackup.VaultPayload(entries: [
            SecretVaultBackup.VaultEntry(secret: backupSecret, value: "backup-value")
        ])

        // 1. skipExisting
        do {
            let (backing, _, _) = makeConsolidatedStore(subpath: "conflict-skip")
            let existing = SecretModel(id: sharedID, title: "Existing Local", tags: ["local"])
            let store = try makeSnippetStore(subpath: "conflict-skip", secrets: [existing], backing: backing)
            XCTAssertNoThrow(try store.secretStore.store("local-value", for: sharedID).get())

            let result = try SecretVaultBackup.restore(
                payload: payload,
                conflictPolicy: .skipExisting,
                snippetStore: store
            )
            XCTAssertEqual(result, SecretVaultBackup.RestoreResult(skipped: 1))
            XCTAssertEqual(store.loadSecrets().first?.title, "Existing Local")
            XCTAssertEqual(backing.value(account: sharedID.uuidString), "local-value")
        }

        // 2. overwriteExisting
        do {
            let (backing, _, _) = makeConsolidatedStore(subpath: "conflict-overwrite")
            let existing = SecretModel(id: sharedID, title: "Existing Local", tags: ["local"])
            let store = try makeSnippetStore(subpath: "conflict-overwrite", secrets: [existing], backing: backing)
            XCTAssertNoThrow(try store.secretStore.store("local-value", for: sharedID).get())

            let result = try SecretVaultBackup.restore(
                payload: payload,
                conflictPolicy: .overwriteExisting,
                snippetStore: store
            )
            XCTAssertEqual(result, SecretVaultBackup.RestoreResult(overwritten: 1))
            XCTAssertEqual(store.loadSecrets().first?.title, "From Backup")
            XCTAssertEqual(backing.value(account: sharedID.uuidString), "backup-value")
        }

        // 3. keepBoth
        do {
            let (backing, _, _) = makeConsolidatedStore(subpath: "conflict-both")
            let existing = SecretModel(id: sharedID, title: "Existing Local", tags: ["local"])
            let store = try makeSnippetStore(subpath: "conflict-both", secrets: [existing], backing: backing)
            XCTAssertNoThrow(try store.secretStore.store("local-value", for: sharedID).get())

            let result = try SecretVaultBackup.restore(
                payload: payload,
                conflictPolicy: .keepBoth,
                snippetStore: store
            )
            XCTAssertEqual(result, SecretVaultBackup.RestoreResult(duplicated: 1))
            let secrets = store.loadSecrets()
            XCTAssertEqual(secrets.count, 2)
            XCTAssertEqual(backing.value(account: sharedID.uuidString), "local-value")
            let duplicate = try XCTUnwrap(secrets.first { $0.id != sharedID })
            XCTAssertEqual(duplicate.title, "From Backup")
            XCTAssertEqual(backing.value(account: duplicate.id.uuidString), "backup-value")
        }
    }

    // MARK: - Acceptance Criterion 4: Wrong passphrase & tamper detection

    func testVaultDecryptFailsOnWrongPassphraseAndTamperedBytesLeavingLiveVaultUnchanged() throws {
        let (liveBacking, _, archiveURL) = makeConsolidatedStore(subpath: "live-vault")
        let liveSecret = SecretModel(title: "Live Credential")
        let liveStore = try makeSnippetStore(subpath: "live-vault", secrets: [liveSecret], backing: liveBacking)
        XCTAssertNoThrow(try liveStore.secretStore.store("live-value-untouched", for: liveSecret.id).get())
        let archiveBefore = try Data(contentsOf: archiveURL)
        let libraryBefore = try Data(contentsOf: liveStore.activeLocationURL)

        let vaultBytes = try SecretVaultBackup.exportVault(
            snippetStore: liveStore,
            passphrase: "correct-passphrase-123",
            iterations: SecretVaultBackup.minimumIterations
        )

        // 1. Wrong passphrase must fail GCM authentication.
        XCTAssertThrowsError(try SecretVaultBackup.decrypt(vaultBytes, passphrase: "wrong-passphrase-123")) { error in
            XCTAssertEqual(error as? SecretVaultBackup.VaultError, .authenticationFailed)
        }

        // 2. Flipping a single byte in the GCM ciphertext must fail authentication.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let doc = try decoder.decode(SecretVaultBackup.EncryptedVaultDocument.self, from: vaultBytes)
        var combinedBytes = [UInt8](try XCTUnwrap(Data(base64Encoded: doc.ciphertext)))
        combinedBytes[combinedBytes.count / 2] ^= 0x01
        let tamperedDoc = SecretVaultBackup.EncryptedVaultDocument(
            format: doc.format,
            version: doc.version,
            kdf: doc.kdf,
            salt: doc.salt,
            ciphertext: Data(combinedBytes).base64EncodedString(),
            createdAt: doc.createdAt
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let tamperedBytes = try encoder.encode(tamperedDoc)
        XCTAssertThrowsError(try SecretVaultBackup.decrypt(tamperedBytes, passphrase: "correct-passphrase-123")) { error in
            XCTAssertEqual(error as? SecretVaultBackup.VaultError, .authenticationFailed)
        }

        // 3. Tampering with authenticated header parameters (iterations AAD) must also fail.
        let tamperedHeaderDoc = SecretVaultBackup.EncryptedVaultDocument(
            format: doc.format,
            version: doc.version,
            kdf: SecretVaultBackup.KDFParameters(
                algorithm: doc.kdf.algorithm,
                iterations: doc.kdf.iterations + 1
            ),
            salt: doc.salt,
            ciphertext: doc.ciphertext,
            createdAt: doc.createdAt
        )
        let tamperedHeaderBytes = try encoder.encode(tamperedHeaderDoc)
        XCTAssertThrowsError(try SecretVaultBackup.decrypt(tamperedHeaderBytes, passphrase: "correct-passphrase-123")) { error in
            XCTAssertEqual(error as? SecretVaultBackup.VaultError, .authenticationFailed)
        }

        // Live vault files and values must be completely unchanged.
        XCTAssertEqual(try Data(contentsOf: archiveURL), archiveBefore)
        XCTAssertEqual(try Data(contentsOf: liveStore.activeLocationURL), libraryBefore)
        XCTAssertEqual(liveBacking.value(account: liveSecret.id.uuidString), "live-value-untouched")
    }

    // MARK: - Explicit Reset Vault & Legacy v1 Compatibility

    /// #243's quarantine listing and delete must cover the `.orphaned` copy #248's explicit reset
    /// writes, not only `.unreadable` ones; otherwise the reset's forensic copy is invisible to
    /// the recovery sheet and can never be cleaned up.
    func testQuarantineListingAndDeleteCoverArchivesOrphanedByAnExplicitReset() throws {
        let tier = InMemorySecretBackingStore()
        let (store, _, archiveURL) = makeConsolidatedStore(subpath: "orphaned-listing", tier: tier)
        XCTAssertEqual(store.set("orphaned-secret", account: UUID().uuidString), errSecSuccess)
        XCTAssertEqual(tier.delete(account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let broken = ConsolidatedSecretBackingStore(
            fileURL: archiveURL, tier: tier, diagnostics: SecretAccessDiagnostics()
        )
        XCTAssertTrue(broken.resetVault())

        let listed = broken.quarantinedArchives()
        let orphaned = try XCTUnwrap(
            listed.first { $0.fileName.hasPrefix("\(ConsolidatedSecretBackingStore.archiveFileName).orphaned") },
            "The archive a reset moved aside must appear in the quarantine listing"
        )
        XCTAssertTrue(broken.probeVaultHealth().quarantinedArchives.contains(orphaned))
        XCTAssertTrue(broken.deleteQuarantinedArchive(named: orphaned.fileName))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphaned.url.path))
        XCTAssertFalse(broken.deleteQuarantinedArchive(named: ConsolidatedSecretBackingStore.archiveFileName))
    }

    /// One health model: #243's `VaultHealthSnapshot` carries #248's key-epoch state.
    func testVaultHealthSnapshotCarriesTheKeyEpochState() {
        let tier = InMemorySecretBackingStore()
        let (store, _, archiveURL) = makeConsolidatedStore(subpath: "epoch-snapshot", tier: tier)
        XCTAssertEqual(store.set("sealed-value", account: UUID().uuidString), errSecSuccess)
        XCTAssertEqual(store.probeVaultHealth().keyEpoch, .healthy)

        XCTAssertEqual(tier.delete(account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let broken = ConsolidatedSecretBackingStore(
            fileURL: archiveURL, tier: tier, diagnostics: SecretAccessDiagnostics()
        )
        let snapshot = broken.probeVaultHealth()
        XCTAssertEqual(snapshot.keyEpoch, .vaultKeyMissing(sealedCount: 1))
        XCTAssertEqual(snapshot.keyEpoch, broken.vaultHealth())
        XCTAssertTrue(snapshot.hasIssues)
    }

    /// A restore never resets the vault by itself. With a lost or mismatched master key it
    /// refuses with `.vaultRecoveryRequired` and leaves the archive, the key slot and the library
    /// exactly as they were; the reset is a separate, confirmed action.
    func testRestoreRefusesALostVaultKeyInsteadOfResettingTheVault() throws {
        let tier = InMemorySecretBackingStore()
        let (seed, _, archiveURL) = makeConsolidatedStore(subpath: "restore-no-reset", tier: tier)
        XCTAssertEqual(seed.set("sealed-before-loss", account: UUID().uuidString), errSecSuccess)
        XCTAssertEqual(tier.delete(account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let broken = ConsolidatedSecretBackingStore(
            fileURL: archiveURL, tier: tier, diagnostics: SecretAccessDiagnostics()
        )
        XCTAssertTrue(broken.vaultHealth().isKeyLossOrMismatch)
        let store = try makeSnippetStore(subpath: "restore-no-reset", secrets: [], backing: broken)
        let archiveBefore = try Data(contentsOf: archiveURL)
        let libraryBefore = try Data(contentsOf: store.activeLocationURL)

        let payload = SecretVaultBackup.VaultPayload(entries: [
            SecretVaultBackup.VaultEntry(secret: SecretModel(title: "From Backup"), value: "backup-value")
        ])
        XCTAssertThrowsError(
            try SecretVaultBackup.restore(payload: payload, conflictPolicy: .skipExisting, snippetStore: store)
        ) { error in
            XCTAssertEqual(error as? SecretVaultBackup.VaultError, .vaultRecoveryRequired)
        }

        XCTAssertEqual(try Data(contentsOf: archiveURL), archiveBefore, "The archive must not be quarantined")
        XCTAssertFalse(
            tier.contains(account: ConsolidatedSecretBackingStore.masterKeyAccount),
            "No replacement master key may be minted"
        )
        XCTAssertTrue(broken.quarantinedArchives().isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.activeLocationURL), libraryBefore)
    }

    func testResetVaultQuarantinesOrphanedArchiveAndMintsFreshVaultKey() throws {
        let tier = InMemorySecretBackingStore()
        let (initialStore, _, archiveURL) = makeConsolidatedStore(subpath: "reset-vault", tier: tier)
        let oldID = UUID().uuidString
        XCTAssertEqual(initialStore.set("orphaned-secret", account: oldID), errSecSuccess)
        let orphanedBytes = try Data(contentsOf: archiveURL)

        // Simulate missing master key.
        XCTAssertEqual(tier.delete(account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let broken = ConsolidatedSecretBackingStore(
            fileURL: archiveURL,
            tier: tier,
            diagnostics: SecretAccessDiagnostics()
        )
        XCTAssertEqual(broken.vaultHealth(), .vaultKeyMissing(sealedCount: 1))

        // Explicit reset quarantines secrets.enc and creates a fresh healthy vault.
        XCTAssertTrue(broken.resetVault())
        XCTAssertEqual(broken.vaultHealth(), .healthy)
        XCTAssertTrue(tier.contains(account: ConsolidatedSecretBackingStore.masterKeyAccount))

        // Verify quarantine copy exists with the original bytes preserved.
        let parentDir = archiveURL.deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(
            at: parentDir,
            includingPropertiesForKeys: nil
        )
        let quarantine = try XCTUnwrap(
            files.first { $0.lastPathComponent.hasPrefix("\(ConsolidatedSecretBackingStore.archiveFileName).orphaned") }
        )
        XCTAssertEqual(try Data(contentsOf: quarantine), orphanedBytes)

        // New secrets can now be stored and read cleanly.
        let freshID = UUID().uuidString
        XCTAssertEqual(broken.set("fresh-secret-value", account: freshID), errSecSuccess)
        XCTAssertEqual(broken.value(account: freshID), "fresh-secret-value")
    }

    func testLegacyV1ArchiveDecodesAndUpgradesToV2WithKeyFingerprint() throws {
        let key = SymmetricKey(size: .bits256)
        let secretID = UUID().uuidString
        let blob = try XCTUnwrap(EncryptedSecretArchive.seal("legacy-value", key: key))

        // Hand-craft a legacy v1 archive (no keyFingerprint field).
        let legacyJSON = #"{"version":1,"entries":{"\#(secretID)":"\#(blob)"}}"#
        let legacyData = Data(legacyJSON.utf8)

        let decoded = try XCTUnwrap(EncryptedSecretArchive.decodeDocument(legacyData))
        XCTAssertEqual(decoded.version, EncryptedSecretArchive.legacyVersion)
        XCTAssertNil(decoded.keyFingerprint)
        XCTAssertEqual(decoded.entries[secretID]?.blob, blob)

        // Mount a store over the v1 archive with the matching master key.
        let tier = InMemorySecretBackingStore()
        let encodedKey = key.withUnsafeBytes { Data($0).base64EncodedString() }
        XCTAssertEqual(tier.set(encodedKey, account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let (store, _, archiveURL) = makeConsolidatedStore(subpath: "legacy-v1", tier: tier)
        try FileManager.default.createDirectory(
            at: archiveURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try legacyData.write(to: archiveURL)

        XCTAssertEqual(store.vaultHealth(), .healthy)
        XCTAssertEqual(store.value(account: secretID), "legacy-value")

        // Writing a new entry upgrades the on-disk archive to v2 with keyFingerprint.
        let secondID = UUID().uuidString
        XCTAssertEqual(store.set("new-v2-value", account: secondID), errSecSuccess)
        let upgraded = try XCTUnwrap(EncryptedSecretArchive.decodeDocument(try Data(contentsOf: archiveURL)))
        XCTAssertEqual(upgraded.version, EncryptedSecretArchive.version)
        XCTAssertEqual(upgraded.keyFingerprint, EncryptedSecretArchive.keyFingerprint(for: key))
        XCTAssertEqual(store.value(account: secretID), "legacy-value")
        XCTAssertEqual(store.value(account: secondID), "new-v2-value")
    }

    // MARK: - Transactional Preflight & Non-Destructive Rollback

    private final class UnreadableAndFailingBackingStore: SecretBackingStore {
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

    func testSnapshotVaultValuesDistinguishesPresentAbsentAndUnreadable() {
        let presentID = UUID()
        let absentID = UUID()
        let unreadableID = UUID()
        let backing = UnreadableAndFailingBackingStore(
            seed: [presentID.uuidString: "present-secret", unreadableID.uuidString: "locked-secret"],
            unreadableAccounts: [unreadableID.uuidString]
        )
        let store = SecretStore(backing: backing)

        let snapshot = store.snapshotVaultValues(for: [presentID, absentID, unreadableID, presentID])
        XCTAssertEqual(snapshot.values, [presentID: "present-secret"])
        XCTAssertEqual(snapshot.absentIDs, [absentID])
        XCTAssertEqual(snapshot.unreadableIDs, [unreadableID])
    }

    func testOverwriteRestoreReplacesUnreadableSecretWithBackupValue() throws {
        let existingID = UUID()
        let backing = UnreadableAndFailingBackingStore(
            seed: [existingID.uuidString: "damaged"],
            unreadableAccounts: [existingID.uuidString]
        )
        let snippetStore = try makeSnippetStore(
            subpath: "restore-unreadable-overwrite",
            secrets: [SecretModel(id: existingID, title: "Existing Secret")],
            backing: backing
        )

        let result = try SecretVaultBackup.restore(
            payload: SecretVaultBackup.VaultPayload(entries: [
                .init(secret: SecretModel(id: existingID, title: "From Backup"), value: "backup-value")
            ]),
            conflictPolicy: .overwriteExisting,
            snippetStore: snippetStore
        )

        XCTAssertEqual(result.overwritten, 1)
        XCTAssertEqual(backing.value(account: existingID.uuidString), "backup-value")
        XCTAssertEqual(snippetStore.loadSecrets().map(\.title), ["From Backup"])
    }

    func testOverwriteRestoreSucceedsWhenSecretArchiveIsCorrupt() throws {
        let firstID = UUID()
        let secondID = UUID()
        let (backing, _, archiveURL) = makeConsolidatedStore(subpath: "restore-corrupt-archive-vault")
        XCTAssertEqual(backing.set("old-a", account: firstID.uuidString), errSecSuccess)
        XCTAssertEqual(backing.set("old-b", account: secondID.uuidString), errSecSuccess)
        try Data("not an archive".utf8).write(to: archiveURL)
        XCTAssertEqual(backing.lookupValue(account: firstID.uuidString), .unreadable)

        let models = [
            SecretModel(id: firstID, title: "First"),
            SecretModel(id: secondID, title: "Second")
        ]
        let snippetStore = try makeSnippetStore(
            subpath: "restore-corrupt-archive",
            secrets: models,
            backing: backing
        )

        let result = try SecretVaultBackup.restore(
            payload: SecretVaultBackup.VaultPayload(entries: [
                .init(secret: models[0], value: "backup-a"),
                .init(secret: models[1], value: "backup-b")
            ]),
            conflictPolicy: .overwriteExisting,
            snippetStore: snippetStore
        )

        XCTAssertEqual(result.overwritten, 2)
        XCTAssertEqual(backing.value(account: firstID.uuidString), "backup-a")
        XCTAssertEqual(backing.value(account: secondID.uuidString), "backup-b")
        XCTAssertEqual(backing.quarantinedArchives().count, 1, "The damaged archive must be kept aside")
    }

    func testFailedOverwriteRestoreNeverDeletesSecretThatWasUnreadable() throws {
        let existingID = UUID()
        let failingID = UUID()
        let backing = UnreadableAndFailingBackingStore(
            seed: [existingID.uuidString: "sealed-prior-value"],
            unreadableAccounts: [existingID.uuidString],
            failSetForAccounts: [failingID.uuidString]
        )
        let snippetStore = try makeSnippetStore(
            subpath: "restore-unreadable-rollback",
            secrets: [SecretModel(id: existingID, title: "Existing Secret")],
            backing: backing
        )

        let payload = SecretVaultBackup.VaultPayload(entries: [
            .init(secret: SecretModel(id: existingID, title: "Replacement"), value: "replacement-value"),
            .init(secret: SecretModel(id: failingID, title: "Failing Insert"), value: "new-value")
        ])

        XCTAssertThrowsError(
            try SecretVaultBackup.restore(
                payload: payload,
                conflictPolicy: .overwriteExisting,
                snippetStore: snippetStore
            )
        ) { error in
            XCTAssertEqual(error as? SecretVaultBackup.VaultError, .secretStoreWriteFailed)
        }

        XCTAssertFalse(backing.deletedAccounts.contains(existingID.uuidString))
        XCTAssertTrue(backing.contains(account: existingID.uuidString))
        XCTAssertEqual(snippetStore.loadSecrets().map(\.title), ["Existing Secret"])
    }

    func testRevertStagedValueLeavesNewerValueAlone() {
        let id = UUID()
        let store = SecretStore(backing: InMemorySecretBackingStore(seed: [id.uuidString: "edited-later"]))

        store.revertStagedValue("staged", to: "previous", for: id)
        XCTAssertEqual(store.secret(for: id), "edited-later")
        store.revertStagedValue("staged", to: nil, for: id)
        XCTAssertEqual(store.secret(for: id), "edited-later")
        store.revertStagedValue("edited-later", to: "previous", for: id)
        XCTAssertEqual(store.secret(for: id), "previous")
    }

    func testRestoreRollbackRestoresOverwrittenSecretAndNeverDeletesPreExistingSecret() throws {
        let existingWithValueID = UUID()
        let existingWithoutValueID = UUID()
        let failingInsertID = UUID()
        let backing = UnreadableAndFailingBackingStore(
            seed: [existingWithValueID.uuidString: "original-value"],
            failSetForAccounts: [failingInsertID.uuidString]
        )
        let snippetStore = try makeSnippetStore(
            subpath: "restore-non-destructive-rollback",
            secrets: [
                SecretModel(id: existingWithValueID, title: "With Value"),
                SecretModel(id: existingWithoutValueID, title: "Without Value")
            ],
            backing: backing
        )

        let payload = SecretVaultBackup.VaultPayload(entries: [
            .init(secret: SecretModel(id: existingWithValueID, title: "Overwritten A"), value: "new-a"),
            .init(secret: SecretModel(id: existingWithoutValueID, title: "Overwritten B"), value: "new-b"),
            .init(secret: SecretModel(id: failingInsertID, title: "Failing Insert"), value: "new-c")
        ])

        XCTAssertThrowsError(
            try SecretVaultBackup.restore(
                payload: payload,
                conflictPolicy: .overwriteExisting,
                snippetStore: snippetStore
            )
        ) { error in
            XCTAssertEqual(error as? SecretVaultBackup.VaultError, .secretStoreWriteFailed)
        }

        XCTAssertEqual(backing.value(account: existingWithValueID.uuidString), "original-value")
        XCTAssertFalse(
            backing.deletedAccounts.contains(existingWithValueID.uuidString),
            "Rollback must never delete a pre-existing secret"
        )
        XCTAssertFalse(
            backing.deletedAccounts.contains(existingWithoutValueID.uuidString),
            "Rollback must never delete a pre-existing overwritten secret"
        )
        XCTAssertEqual(
            Set(snippetStore.loadSecrets().map(\.title)),
            Set(["With Value", "Without Value"])
        )
    }
}
