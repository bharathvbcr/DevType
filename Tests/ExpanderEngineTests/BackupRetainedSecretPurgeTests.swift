import Foundation
import XCTest
@testable import ExpanderEngine

/// Restore-from-backup fallback for secrets whose stored values are gone (salvaged from PR #323):
/// a backup carries secret metadata only, so restoring it after the value was
/// purged or deleted must leave that secret out, never fail the whole restore, and never bring
/// the value back.
final class BackupRetainedSecretPurgeTests: XCTestCase {

    private struct Fixture {
        let file: URL
        let secrets: SecretStore
        let store: SnippetStore
    }

    private func makeFixture(
        initialGroups: [SnippetGroup] = [],
        initialSecrets: [(SecretModel, String)] = []
    ) throws -> Fixture {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-backup-secret-restore-\(UUID().uuidString)", isDirectory: true)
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

        let defaultsSuite = "devtype.backup-secret-restore.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        let secrets = SecretStore(backing: InMemorySecretBackingStore(seed: seed))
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
        return Fixture(file: file, secrets: secrets, store: store)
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
