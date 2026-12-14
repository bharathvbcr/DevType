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

    func testProbeDetectsMasterKeyACLMismatchAndPopulatesAuthorizationNeed() {
        let tier = VaultHealthFakeTier()
        tier.unreadableAccounts.insert(ConsolidatedSecretBackingStore.masterKeyAccount)
        let archiveURL = directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let backing = ConsolidatedSecretBackingStore(fileURL: archiveURL, tier: tier)
        let store = SecretStore(backing: backing)

        let snapshot = store.probeVaultHealth()
        XCTAssertTrue(snapshot.masterKeyACLMismatch)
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
        XCTAssertEqual(writeResult, .success(()))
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

    func testProbeDetectsPendingLegacyAccountsSeparatelyFromMasterKey() {
        let tier = VaultHealthFakeTier()
        let legacyID = UUID().uuidString
        tier.legacyAccounts = [legacyID]
        tier.authNeededAccounts = [legacyID]
        let archiveURL = directory.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let backing = ConsolidatedSecretBackingStore(fileURL: archiveURL, tier: tier)
        let store = SecretStore(backing: backing)

        let snapshot = store.probeVaultHealth()
        XCTAssertFalse(snapshot.masterKeyACLMismatch)
        XCTAssertEqual(snapshot.pendingLegacyAccountCount, 1)
        XCTAssertEqual(snapshot.totalAccountsNeedingAuthorization, 1)
        XCTAssertTrue(snapshot.hasIssues)
        XCTAssertFalse(snapshot.isBlocking)
    }
}
