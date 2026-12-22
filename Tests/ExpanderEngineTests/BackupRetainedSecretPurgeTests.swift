import Foundation
import XCTest
@testable import ExpanderEngine

/// Verifies backup-retained secret purge deferral, post-prune cleanup, explicit permanent erasure,
/// missing-secret omission fallback on backup restore, and `LibraryBackupStore` secret indexing.
final class BackupRetainedSecretPurgeTests: XCTestCase {

    private struct Fixture {
        let root: URL
        let support: URL
        let file: URL
        let holdDirectory: URL
        let defaultsSuite: String
        let defaults: UserDefaults
        let backing: InMemorySecretBackingStore
        let secrets: SecretStore
        let store: SnippetStore
    }

    private func makeFixture(
        initialGroups: [SnippetGroup] = [],
        initialSecrets: [(SecretModel, String)] = []
    ) throws -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-backup-secret-purge-\(UUID().uuidString)", isDirectory: true)
        let support = root.appendingPathComponent("support", isDirectory: true)
        let holdDirectory = root.appendingPathComponent("holds", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: holdDirectory, withIntermediateDirectories: true)
        let file = support.appendingPathComponent("snippets.json")

        var seed: [String: String] = [:]
        for (secret, value) in initialSecrets {
            seed[SecretStore.account(for: secret.id)] = value
        }
        let document = SnippetDocument(groups: initialGroups, secrets: initialSecrets.map(\.0))
        try JSONEncoder().encode(document).write(to: file, options: .atomic)

        let defaultsSuite = "devtype.backup-secret-purge.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        let backing = InMemorySecretBackingStore(seed: seed)
        let secrets = SecretStore(backing: backing)
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil },
            secretStore: secrets,
            secretPurgeEnabled: true,
            secretCleanupHoldDirectory: holdDirectory
        )
        addTeardownBlock {
            defaults.removePersistentDomain(forName: defaultsSuite)
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(
            root: root,
            support: support,
            file: file,
            holdDirectory: holdDirectory,
            defaultsSuite: defaultsSuite,
            defaults: defaults,
            backing: backing,
            secrets: secrets,
            store: store
        )
    }

    func testDeletingASecretRetainsValueWhileBackupReferencesItAndRestoresIntact() throws {
        let plain = SnippetModel(title: "Address", triggerKeyword: ":addr", replacementText: "1 Main St")
        let secret = SecretModel(title: "API Key")
        let canaryValue = "sk-live-super-secret-value-12345"
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [(secret, canaryValue)]
        )

        // Delete the secret snippet; the save writes a rolling backup containing the secret metadata.
        XCTAssertTrue(
            fixture.store.saveGroups([SnippetGroup(name: "General", snippets: [plain])]).didSave
        )
        let cleanup = fixture.store.retryOrphanSecretCleanup()
        XCTAssertEqual(cleanup.removed, 0)
        XCTAssertEqual(cleanup.pending, 0)
        XCTAssertEqual(fixture.secrets.secret(for: secret.id), canaryValue)
        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 1)

        // Retained deleted secret must never appear in live snippets, secrets, search, or exports,
        // and backup files must never contain the secret value.
        XCTAssertTrue(fixture.store.loadSecrets().isEmpty)
        XCTAssertEqual(fixture.store.loadSnippets().map(\.id), [plain.id])
        XCTAssertTrue(fixture.store.search("API Key").isEmpty)
        let exported = try XCTUnwrap(String(bytes: fixture.store.exportLibraryData(), encoding: .utf8))
        XCTAssertFalse(exported.contains(canaryValue))
        XCTAssertFalse(exported.contains(secret.id.uuidString))

        let backup = try XCTUnwrap(fixture.store.libraryBackups().first { $0.kind == .save })
        let backupText = try String(contentsOf: backup.url, encoding: .utf8)
        XCTAssertFalse(backupText.contains(canaryValue))
        XCTAssertTrue(backupText.contains(secret.id.uuidString))

        // Restoring the rolling backup recovers both plain snippets and the deleted secret's value.
        let restore = fixture.store.restoreLibrary(fromBackup: backup.url)
        XCTAssertTrue(restore.didRestore, "\(restore.outcome)")
        XCTAssertEqual(restore.omittedMissingSecretCount, 0)
        XCTAssertEqual(fixture.store.loadSecrets().map(\.id), [secret.id])
        XCTAssertEqual(fixture.store.loadSnippetGroups().flatMap(\.snippets).map(\.id), [plain.id])
        XCTAssertEqual(fixture.secrets.secret(for: secret.id), canaryValue)
        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 0)
    }

    func testPruningLastBackupReferencingDeletedSecretTriggersOrphanCleanup() throws {
        let plain = SnippetModel(title: "Note", triggerKeyword: ":note", replacementText: "hello")
        let secret = SecretModel(title: "Token")
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [(secret, "tok-value")]
        )

        XCTAssertTrue(
            fixture.store.saveGroups([SnippetGroup(name: "General", snippets: [plain])]).didSave
        )
        XCTAssertEqual(fixture.store.retryOrphanSecretCleanup().removed, 0)
        XCTAssertEqual(fixture.secrets.secret(for: secret.id), "tok-value")
        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 1)

        // Remove all backups referencing the deleted secret and run prune — onDidPrune must
        // schedule orphan cleanup and remove the expired secret value from SecretStore.
        for entry in fixture.store.backups.entries() {
            try FileManager.default.removeItem(at: entry.url)
        }
        fixture.store.backups.prune()

        let cleanupDone = expectation(description: "post-prune secret cleanup finished")
        fixture.store.requestOrphanSecretCleanupRetry { _ in
            cleanupDone.fulfill()
        }
        wait(for: [cleanupDone], timeout: 5)

        XCTAssertNil(fixture.secrets.secret(for: secret.id))
        XCTAssertFalse(fixture.secrets.hasSecret(for: secret.id))
        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 0)
    }

    func testExplicitPermanentErasurePurgesImmediatelyAndRestoreOmitsMissingSecrets() throws {
        let plain = SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")
        let keptSecret = SecretModel(title: "Kept Secret")
        let erasedSecret = SecretModel(title: "Leaked Key")
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [
                (keptSecret, "still-live"),
                (erasedSecret, "leaked-api-key")
            ]
        )

        // Delete only `erasedSecret`, creating a rolling backup that references both secrets.
        let withoutLeaked = SnippetDocument(
            groups: [SnippetGroup(name: "General", snippets: [plain])],
            secrets: [keptSecret]
        ).transactionGroups
        XCTAssertTrue(fixture.store.saveGroups(withoutLeaked).didSave)
        let backup = try XCTUnwrap(fixture.store.libraryBackups().first { $0.kind == .save })

        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 1)
        XCTAssertEqual(fixture.secrets.secret(for: erasedSecret.id), "leaked-api-key")

        // User explicitly triggers permanent erasure.
        let summary = fixture.store.eraseBackupRetainedDeletedSecrets()
        XCTAssertEqual(summary.removed, 1)
        XCTAssertEqual(summary.pending, 0)
        XCTAssertNil(fixture.secrets.secret(for: erasedSecret.id))
        XCTAssertEqual(fixture.secrets.secret(for: keptSecret.id), "still-live")
        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 0)

        // Restoring the older backup falls back to omitting the erased secret while restoring
        // plain snippets and secrets whose values are still present.
        let restore = fixture.store.restoreLibrary(fromBackup: backup.url)
        XCTAssertTrue(restore.didRestore, "\(restore.outcome)")
        XCTAssertEqual(restore.omittedMissingSecretCount, 1)
        XCTAssertEqual(fixture.store.loadSecrets().map(\.id), [keptSecret.id])
        XCTAssertEqual(fixture.store.loadSnippetGroups().flatMap(\.snippets).map(\.id), [plain.id])
        XCTAssertEqual(fixture.secrets.secret(for: keptSecret.id), "still-live")
    }

    func testBackupReferenceScanFailsClosedOnUnreadableOrNewerSchemaBackup() throws {
        let plain = SnippetModel(title: "Note", triggerKeyword: ":n", replacementText: "note")
        let secret = SecretModel(title: "Protected")
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [(secret, "keep-safe")]
        )

        XCTAssertTrue(
            fixture.store.saveGroups([SnippetGroup(name: "General", snippets: [plain])]).didSave
        )
        let referencingBackups = fixture.store.backups.entries()

        // Write a newer-schema rolling backup directly into the backups directory. It goes in before
        // the backups that name the secret go away: the cleanup each save starts runs in the
        // background, and with no backup left at all it may rightly erase the deleted secret.
        let newerSchema = Data(#"{"schemaVersion":99,"groups":[],"secrets":[]}"#.utf8)
        let newerURL = try fixture.store.backups.backUp(newerSchema, kind: .save).url
        for entry in referencingBackups {
            try FileManager.default.removeItem(at: entry.url)
        }
        XCTAssertEqual(
            fixture.store.backups.referencedSecretIDs(),
            .failedUnsupportedBackup(newerURL)
        )
        XCTAssertEqual(fixture.store.retryOrphanSecretCleanup().removed, 0)
        XCTAssertEqual(fixture.secrets.secret(for: secret.id), "keep-safe")

        // Replace with an unreadable rolling backup — must also fail closed.
        let unreadableURL = try fixture.store.backups.backUp(Data("{not-json".utf8), kind: .save).url
        fixture.store.backups.discard(newerURL)
        XCTAssertEqual(
            fixture.store.backups.referencedSecretIDs(),
            .failedUnreadableBackup(unreadableURL)
        )
        XCTAssertEqual(fixture.store.retryOrphanSecretCleanup().removed, 0)
        XCTAssertEqual(fixture.secrets.secret(for: secret.id), "keep-safe")
    }

    func testExplicitErasureStillHonorsSecretCleanupHold() throws {
        let plain = SnippetModel(title: "Note", triggerKeyword: ":n", replacementText: "note")
        let preHoldSecret = SecretModel(title: "Pre-Hold")
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [(preHoldSecret, "pre-hold-value")]
        )

        // Blank reload activates SecretCleanupHold.
        try Data().write(to: fixture.file)
        fixture.store.reloadFromDisk()
        XCTAssertTrue(fixture.store.isSecretCleanupHeld)
        XCTAssertTrue(fixture.store.forceOverwriteLibrary(with: []).didSave)

        // Introduce and drop a new secret during the hold.
        let sessionSecret = SecretModel(title: "Session")
        XCTAssertTrue(fixture.secrets.store("session-value", for: sessionSecret.id).isSuccess)
        XCTAssertTrue(
            fixture.store.saveGroups(
                SnippetDocument(groups: [], secrets: [sessionSecret]).transactionGroups
            ).didSave
        )
        XCTAssertTrue(fixture.store.saveGroups([]).didSave)

        // Only the session-introduced secret counts as erasable; the hold-protected secret does not.
        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 1)

        let summary = fixture.store.eraseBackupRetainedDeletedSecrets()
        XCTAssertEqual(summary.removed, 1)
        XCTAssertNil(fixture.secrets.secret(for: sessionSecret.id))
        XCTAssertEqual(fixture.secrets.secret(for: preHoldSecret.id), "pre-hold-value")
        XCTAssertEqual(fixture.store.backupRetainedDeletedSecretCount(), 0)
    }

    func testRestoreOmitsSecretsWhoseValuesAreGoneAndKeepsTheRest() throws {
        let plain = SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")
        let keptSecret = SecretModel(title: "Kept Secret")
        let erasedSecret = SecretModel(title: "Leaked Key")
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [(keptSecret, "still-live"), (erasedSecret, "leaked-api-key")]
        )

        // Delete only `erasedSecret`; the save keeps a rolling backup that still lists both.
        let withoutLeaked = SnippetDocument(
            groups: [SnippetGroup(name: "General", snippets: [plain])],
            secrets: [keptSecret]
        ).transactionGroups
        XCTAssertTrue(fixture.store.saveGroups(withoutLeaked).didSave)
        let backup = try XCTUnwrap(fixture.store.libraryBackups().first { $0.kind == .save })
        _ = fixture.store.retryOrphanSecretCleanup()
        _ = fixture.secrets.remove(for: erasedSecret.id)
        XCTAssertFalse(fixture.secrets.hasSecret(for: erasedSecret.id))

        let restore = fixture.store.restoreLibrary(fromBackup: backup.url)
        XCTAssertTrue(restore.didRestore, "\(restore.outcome)")
        XCTAssertEqual(restore.omittedMissingSecretCount, 1)
        XCTAssertEqual(fixture.store.loadSecrets().map(\.id), [keptSecret.id])
        XCTAssertEqual(fixture.store.loadSnippetGroups().flatMap(\.snippets).map(\.id), [plain.id])
        XCTAssertEqual(fixture.secrets.secret(for: keptSecret.id), "still-live")
    }

    func testRestoreBringsBackASecretWhoseValueIsStillStored() throws {
        let plain = SnippetModel(title: "Address", triggerKeyword: ":addr", replacementText: "1 Main St")
        let secret = SecretModel(title: "API Key")
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [(secret, "sk-live-value")]
        )
        // An unrelated edit keeps the secret live and leaves a backup listing it.
        let renamed = SnippetModel(id: plain.id, title: "Home Address", triggerKeyword: ":addr", replacementText: "1 Main St")
        XCTAssertTrue(fixture.store.saveGroups(SnippetDocument(
            groups: [SnippetGroup(name: "General", snippets: [renamed])],
            secrets: [secret]
        ).transactionGroups).didSave)
        let backup = try XCTUnwrap(fixture.store.libraryBackups().first { $0.kind == .save })

        let restore = fixture.store.restoreLibrary(fromBackup: backup.url)
        XCTAssertTrue(restore.didRestore, "\(restore.outcome)")
        XCTAssertEqual(restore.omittedMissingSecretCount, 0)
        XCTAssertEqual(fixture.store.loadSecrets().map(\.id), [secret.id])
        XCTAssertEqual(fixture.secrets.secret(for: secret.id), "sk-live-value")
    }

    func testPurgedSecretValueIsNotResurrectedByRestore() throws {
        let plain = SnippetModel(title: "Note", triggerKeyword: ":note", replacementText: "hello")
        let secret = SecretModel(title: "Token")
        let canary = "tok-purged-canary"
        let fixture = try makeFixture(
            initialGroups: [SnippetGroup(name: "General", snippets: [plain])],
            initialSecrets: [(secret, canary)]
        )

        XCTAssertTrue(fixture.store.saveGroups([SnippetGroup(name: "General", snippets: [plain])]).didSave)
        let backup = try XCTUnwrap(fixture.store.libraryBackups().first { $0.kind == .save })
        let backupText = try String(contentsOf: backup.url, encoding: .utf8)
        XCTAssertTrue(backupText.contains(secret.id.uuidString), "the backup still lists the deleted secret")
        XCTAssertFalse(backupText.contains(canary), "a backup never carries a secret value")

        // The orphan purge removes the value (or, if it deferred, remove it explicitly).
        _ = fixture.store.retryOrphanSecretCleanup()
        if fixture.secrets.hasSecret(for: secret.id) {
            _ = fixture.secrets.remove(for: secret.id)
        }
        XCTAssertFalse(fixture.secrets.hasSecret(for: secret.id))

        let restore = fixture.store.restoreLibrary(fromBackup: backup.url)
        XCTAssertTrue(restore.didRestore, "a missing value must not fail the whole restore: \(restore.outcome)")
        XCTAssertEqual(restore.omittedMissingSecretCount, 1)
        XCTAssertTrue(fixture.store.loadSecrets().isEmpty, "the purged secret's metadata must not come back")
        XCTAssertNil(fixture.secrets.secret(for: secret.id), "the purged value must not be resurrected")
        XCTAssertFalse(fixture.secrets.hasSecret(for: secret.id))
        XCTAssertEqual(fixture.store.loadSnippetGroups().flatMap(\.snippets).map(\.id), [plain.id])
    }
}

private extension Result where Success == Void, Failure == SecretStore.Failure {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
