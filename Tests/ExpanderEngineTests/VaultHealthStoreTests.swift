import Foundation
import Security
import XCTest
@testable import ExpanderEngine

private final class VaultHealthFakeTier: SecretBackingStore {
    var values: [String: String] = [:]
    var unreadableAccounts: Set<String> = []
    var legacyAccounts: [String] = []
    var authNeededAccounts: [String] = []
    var locked = false
    var migrationSummary = SecretMigrationSummary()
    var onMigrate: () -> Void = {}

    func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary {
        onMigrate()
        return migrationSummary
    }

    func performExclusiveTransaction(_ body: () -> Void) -> Bool {
        body()
        return true
    }

    func set(_ value: String, account: String) -> OSStatus {
        values[account] = value
        return errSecSuccess
    }

    func value(account: String) -> String? {
        if unreadableAccounts.contains(account) {
            if !locked && !authNeededAccounts.contains(account) {
                authNeededAccounts.append(account)
            }
            return nil
        }
        return values[account]
    }

    func contains(account: String) -> Bool {
        values[account] != nil || unreadableAccounts.contains(account)
    }

    func delete(account: String) -> OSStatus {
        values.removeValue(forKey: account)
        unreadableAccounts.remove(account)
        return errSecSuccess
    }

    func accounts() -> Set<String> {
        Set(values.keys).union(unreadableAccounts)
    }

    func legacyAccountsPendingMigration() -> [String] {
        legacyAccounts
    }

    func accountsNeedingAuthorization() -> [String] {
        authNeededAccounts
    }

    func keychainLocked() -> Bool {
        locked
    }
}

final class VaultHealthStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-health-store-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testProbeDetectsVaultKeyACLMismatchAndPopulatesAuthorizationNeed() {
        let tier = VaultHealthFakeTier()
        tier.unreadableAccounts.insert(ConsolidatedSecretBackingStore.masterKeyAccount)
        let archiveURL = directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let backing = ConsolidatedSecretBackingStore(fileURL: archiveURL, tier: tier)
        let store = SecretStore(backing: backing)

        let snapshot = store.probeVaultHealth()
        XCTAssertTrue(snapshot.vaultKeyACLMismatch)
        XCTAssertTrue(snapshot.hasIssues)
        XCTAssertTrue(snapshot.isBlocking)
        XCTAssertEqual(snapshot.totalAccountsNeedingAuthorization, 1)
        XCTAssertEqual(store.accountsNeedingAuthorizationCount(), 1)
    }

    func testQuarantineUnreadableArchiveNotifiesListenersAndDeleteEnforcesPrefix() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archiveURL = directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        try Data("corrupted-bytes".utf8).write(to: archiveURL)

        let backing = ConsolidatedSecretBackingStore(
            fileURL: archiveURL,
            tier: InMemorySecretBackingStore()
        )
        let store = SecretStore(backing: backing)

        let preSnapshot = store.probeVaultHealth()
        XCTAssertTrue(preSnapshot.unreadableLiveArchive)
        XCTAssertTrue(preSnapshot.quarantinedArchives.isEmpty)

        var events: [QuarantinedVaultArchive] = []
        let token = store.addQuarantineListener { archive in
            events.append(archive)
        }
        defer { store.removeQuarantineListener(token) }

        let id = UUID()
        let writeResult = store.store("synthetic-secret-value", for: id)
        XCTAssertNoThrow(try writeResult.get())
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].fileName.hasPrefix("secrets.enc.unreadable"))
        XCTAssertEqual(events[0].byteSize, Int64("corrupted-bytes".utf8.count))

        let postSnapshot = store.probeVaultHealth()
        XCTAssertFalse(postSnapshot.unreadableLiveArchive)
        XCTAssertEqual(postSnapshot.quarantinedArchives.count, 1)
        XCTAssertEqual(postSnapshot.quarantinedArchives[0].fileName, events[0].fileName)

        // Reject traversal and non-quarantine names
        XCTAssertFalse(store.deleteQuarantinedArchive(named: "../secrets.enc.unreadable"))
        XCTAssertFalse(store.deleteQuarantinedArchive(named: "secrets.enc"))

        // Allow deleting the confirmed quarantined copy
        XCTAssertTrue(store.deleteQuarantinedArchive(named: events[0].fileName))
        XCTAssertTrue(store.quarantinedArchives().isEmpty)
    }

    func testProbeDetectsPendingLegacyAccountsSeparatelyFromVaultKey() {
        let tier = VaultHealthFakeTier()
        let legacyID = UUID().uuidString
        tier.legacyAccounts = [legacyID]
        tier.authNeededAccounts = [legacyID]
        let archiveURL = directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let backing = ConsolidatedSecretBackingStore(fileURL: archiveURL, tier: tier)
        let store = SecretStore(backing: backing)

        let snapshot = store.probeVaultHealth()
        XCTAssertFalse(snapshot.vaultKeyACLMismatch)
        XCTAssertEqual(snapshot.pendingLegacyAccountCount, 1)
        XCTAssertEqual(snapshot.totalAccountsNeedingAuthorization, 1)
        XCTAssertTrue(snapshot.hasIssues)
        XCTAssertFalse(snapshot.isBlocking)
    }

    private let vaultKey = ConsolidatedSecretBackingStore.masterKeyAccount

    private func makeStore(tier: VaultHealthFakeTier) -> SecretStore {
        SecretStore(backing: ConsolidatedSecretBackingStore(
            fileURL: directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName),
            tier: tier,
            diagnostics: SecretAccessDiagnostics()
        ))
    }

    /// A damaged key reads fine, so asking for Keychain authorization can never repair it.
    func testMalformedVaultKeyIsAKeyProblemNotAnAuthorizationProblem() {
        let tier = VaultHealthFakeTier()
        tier.values[vaultKey] = "not-a-key"

        let snapshot = makeStore(tier: tier).probeVaultHealth()

        XCTAssertFalse(snapshot.vaultKeyACLMismatch)
        XCTAssertFalse(snapshot.needsInteractiveRepair)
        XCTAssertEqual(snapshot.keyEpoch, .vaultKeyMalformed(sealedCount: 0))
        XCTAssertTrue(snapshot.isBlocking)
    }

    func testMissingAndMismatchedVaultKeysAreBlocking() throws {
        let tier = VaultHealthFakeTier()
        XCTAssertNoThrow(try makeStore(tier: tier).store("sealed", for: UUID()).get())

        tier.values[vaultKey] = nil
        let missing = makeStore(tier: tier).probeVaultHealth()
        XCTAssertEqual(missing.keyEpoch, .vaultKeyMissing(sealedCount: 1))
        XCTAssertTrue(missing.isBlocking)
        XCTAssertFalse(missing.vaultKeyACLMismatch)

        tier.values[vaultKey] = Data(repeating: 7, count: 32).base64EncodedString()
        let mismatched = makeStore(tier: tier).probeVaultHealth()
        XCTAssertEqual(mismatched.keyEpoch, .vaultKeyMismatch(sealedCount: 1))
        XCTAssertTrue(mismatched.isBlocking)
        XCTAssertFalse(mismatched.vaultKeyACLMismatch)
    }

    /// The local copy may still need authorization while the key in use is fine (Vault Sync).
    func testUsableVaultKeyIsHealthyEvenWhenAnotherCopyNeedsAuthorization() {
        let tier = VaultHealthFakeTier()
        tier.values[vaultKey] = Data(repeating: 7, count: 32).base64EncodedString()
        tier.authNeededAccounts = [vaultKey]
        XCTAssertFalse(makeStore(tier: tier).probeVaultHealth().vaultKeyACLMismatch)
    }

    /// A read through the dialog does not prove the next silent read works. The pass used to count
    /// it as repaired while the menu bar still said the vault was locked out.
    func testRepairIsNotReportedWhileTheVaultKeyStaysUnreadable() {
        let tier = VaultHealthFakeTier()
        tier.unreadableAccounts = [vaultKey]
        tier.migrationSummary = SecretMigrationSummary(migrated: 1)

        XCTAssertEqual(
            makeStore(tier: tier).migrateLegacy(allowInteraction: true),
            SecretMigrationSummary(migrated: 0, needsUser: 1, failed: 0)
        )
    }

    func testRepairIsReportedOnceTheVaultKeyReads() {
        let tier = VaultHealthFakeTier()
        tier.unreadableAccounts = [vaultKey]
        tier.migrationSummary = SecretMigrationSummary(migrated: 1)
        tier.onMigrate = { [vaultKey] in
            tier.unreadableAccounts = []
            tier.authNeededAccounts = []
            tier.values[vaultKey] = Data(repeating: 7, count: 32).base64EncodedString()
        }
        let store = makeStore(tier: tier)
        XCTAssertTrue(store.probeVaultHealth().vaultKeyACLMismatch)

        XCTAssertEqual(
            store.migrateLegacy(allowInteraction: true),
            SecretMigrationSummary(migrated: 1, needsUser: 0, failed: 0)
        )
        XCTAssertFalse(store.probeVaultHealth().vaultKeyACLMismatch)
    }

    /// "Missing" tells the user to reset the vault. A key macOS is only withholding needs a repair.
    func testUnreadableVaultKeyIsNotReportedAsMissing() {
        let tier = VaultHealthFakeTier()
        XCTAssertNoThrow(try makeStore(tier: tier).store("sealed", for: UUID()).get())
        tier.unreadableAccounts = [vaultKey]

        let withheld = makeStore(tier: tier)
        XCTAssertEqual(withheld.vaultSyncStatus().keyEpochStatus.diagnosticLabel, "key-unreadable")
        XCTAssertTrue(withheld.vaultSyncStatus().keyEpochStatus.isWarning)
        XCTAssertTrue(withheld.storageDescription().contains("key guard: key-unreadable"))

        tier.unreadableAccounts = []
        tier.values[vaultKey] = nil
        XCTAssertEqual(makeStore(tier: tier).vaultSyncStatus().keyEpochStatus, .missingKeyWithSealedEntries)
    }

    /// Updating a secret never needs a reset, whether or not macOS lets DevType read the key.
    func testSecretsCanBeUpdatedWithoutResettingTheVault() {
        let tier = VaultHealthFakeTier()
        let edited = UUID()
        let untouched = UUID()
        let original = makeStore(tier: tier)
        XCTAssertNoThrow(try original.store("before", for: edited).get())
        XCTAssertNoThrow(try original.store("kept", for: untouched).get())
        let key = tier.values[vaultKey]

        tier.unreadableAccounts = [vaultKey]
        let withheld = makeStore(tier: tier)
        XCTAssertNoThrow(try withheld.store("after", for: edited).get())
        XCTAssertEqual(withheld.secret(for: edited), "after")
        XCTAssertEqual(tier.values[vaultKey], key, "the key that opens the other secrets must survive")

        tier.unreadableAccounts = []
        let repaired = makeStore(tier: tier)
        XCTAssertEqual(repaired.secret(for: edited), "after")
        XCTAssertEqual(repaired.secret(for: untouched), "kept")
        XCTAssertNoThrow(try repaired.store("after repair", for: edited).get())
        XCTAssertEqual(repaired.secret(for: edited), "after repair")
    }

    /// Archives from before key fingerprints carry no key tag. A save made while the key is withheld
    /// must keep such an archive readable: one written without its tag would be quarantined.
    func testLegacyArchiveSurvivesAnUpdateWhileTheKeyIsUnreadable() throws {
        let tier = VaultHealthFakeTier()
        let edited = UUID()
        let untouched = UUID()
        let original = makeStore(tier: tier)
        XCTAssertNoThrow(try original.store("before", for: edited).get())
        XCTAssertNoThrow(try original.store("kept", for: untouched).get())
        let archive = directory.appendingPathComponent("secrets.enc")
        let sealed = try XCTUnwrap(EncryptedSecretArchive.decode(Data(contentsOf: archive)))
        try XCTUnwrap(EncryptedSecretArchive.encode(sealed)).write(to: archive)
        XCTAssertEqual(makeStore(tier: tier).vaultSyncStatus().keyEpochStatus, .legacyUntagged)

        tier.unreadableAccounts = [vaultKey]
        let withheld = makeStore(tier: tier)
        XCTAssertNoThrow(try withheld.store("after", for: edited).get())
        XCTAssertEqual(withheld.secret(for: edited), "after")

        tier.unreadableAccounts = []
        let repaired = makeStore(tier: tier)
        XCTAssertEqual(repaired.secret(for: untouched), "kept")
        XCTAssertEqual(repaired.secret(for: edited), "after")
        XCTAssertNoThrow(try repaired.store("after repair", for: edited).get())
        XCTAssertEqual(makeStore(tier: tier).secret(for: edited), "after repair")
        XCTAssertEqual(makeStore(tier: tier).secret(for: untouched), "kept")
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains(".unreadable") || $0.contains(".orphaned") }
        XCTAssertEqual(quarantined, [])
    }
}
