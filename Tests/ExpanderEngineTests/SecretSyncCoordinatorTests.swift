import Foundation
import XCTest
@testable import ExpanderEngine

final class SecretSyncCoordinatorTests: XCTestCase {
    private var root: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-secret-sync-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaultsSuite = "devtype.secret-sync-coord.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        SecretSyncVault.resetSessionForTesting()
    }

    override func tearDownWithError() throws {
        SecretSyncVault.resetSessionForTesting()
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeSubdir(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makePackageStore(
        name: String,
        backing: InMemorySecretBackingStore = InMemorySecretBackingStore()
    ) throws -> (packageURL: URL, store: SnippetStore, secretStore: SecretStore) {
        let parent = try makeSubdir(name)
        let pkg = LibraryPackage.packageURL(in: parent)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let supportDir = try makeSubdir("\(name)-support")
        let secretStore = SecretStore(backing: backing)
        let store = SnippetStore(
            location: .init(
                fileURL: LibraryPackage.snippetsFileURL(in: pkg),
                expectsExistingLibrary: false
            ),
            deviceDefaults: defaults,
            localSupportDirectory: supportDir,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        return (pkg, store, secretStore)
    }

    // MARK: - 1. Snapshot Diffing & Debounced Automatic Push

    func testLocalSecretMutationsTriggerDebouncedPushAndNonSecretEditsDoNot() throws {
        let (pkg, store, secretStore) = try makePackageStore(name: "auto-push")
        let tombstoneFile = root.appendingPathComponent("tombstones.json")
        let passphrase = "coordinator-sync-passphrase"
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        var currentTime = t1

        let coordinator = SecretSyncCoordinator(
            store: store,
            tombstoneFileURL: tombstoneFile,
            debounceInterval: 1,
            iterations: SecretSyncVault.minimumIterations,
            now: { currentTime }
        )
        coordinator.start()
        defer { coordinator.flushAndShutdownForTermination() }

        let enableDone = expectation(description: "enableSync")
        coordinator.enableSync(in: pkg, passphrase: passphrase, secretStore: secretStore) { result in
            if case .failure(let error) = result {
                XCTFail("Unexpected enableSync failure: \(error)")
            }
            enableDone.fulfill()
        }
        wait(for: [enableDone], timeout: 5)
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkg))

        var pushCount = 0
        let pushDone = expectation(description: "debouncedPush")
        // A second push fails the count below; over-fulfilling would crash the whole test process.
        pushDone.assertForOverFulfill = false
        coordinator.onBackgroundPushCompleted = { pushed in
            if pushed {
                pushCount += 1
                pushDone.fulfill()
            }
        }

        // Rapid burst: add a secret and immediately edit it within the debounce window.
        let secretID = UUID()
        let initial = SecretModel(id: secretID, title: "Token", label: "v1", createdAt: t1, updatedAt: t1)
        _ = secretStore.store("secret-v1", for: secretID)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets.append(initial)
            groups = doc.transactionGroups
            return true
        }

        currentTime = t1.addingTimeInterval(10)
        var updated = initial
        updated.label = "v2"
        updated.updatedAt = currentTime
        _ = secretStore.store("secret-v2", for: secretID)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [updated]
            groups = doc.transactionGroups
            return true
        }

        wait(for: [pushDone], timeout: 5)
        XCTAssertEqual(pushCount, 1, "Rapid secret edits within the debounce window should coalesce into one push")

        let encrypted = try SecretSyncVault.readEncryptedVault(in: pkg)
        let payload = try SecretSyncVault.decrypt(encrypted, passphrase: passphrase)
        XCTAssertEqual(payload.records.count, 1)
        XCTAssertEqual(payload.records.first?.value, "secret-v2")
        XCTAssertEqual(payload.records.first?.secret?.label, "v2")

        // Editing a non-secret snippet must not trigger a secret sync push.
        let unexpectedPush = expectation(description: "noPushForSnippetEdit")
        unexpectedPush.isInverted = true
        coordinator.onBackgroundPushCompleted = { _ in
            unexpectedPush.fulfill()
        }
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.groups = [SnippetGroup(name: "General", snippets: [
                SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")
            ])]
            groups = doc.transactionGroups
            return true
        }
        wait(for: [unexpectedPush], timeout: 1.5)
    }

    // MARK: - 2. Durable Package-Scoped Tombstones Across Restart

    func testDeletingSecretWhileLockedPersists0600TombstoneAndDeletesRemoteOnNextUnlock() throws {
        let (pkgA, storeA, secretStoreA) = try makePackageStore(name: "pkgA")
        let (pkgB, _, _) = try makePackageStore(name: "pkgB")
        let tombstoneFile = root.appendingPathComponent("Support/secret-sync-tombstones.json")
        let passphrase = "durable-tombstone-passphrase"
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)

        let secretID = UUID()
        let secret = SecretModel(id: secretID, title: "API Key", createdAt: t1, updatedAt: t1)
        _ = secretStoreA.store("top-secret", for: secretID)
        _ = storeA.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secret]
            groups = doc.transactionGroups
            return true
        }

        // Enable sync so secrets.syncvault contains the secret, then lock (simulating a locked session).
        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: storeA,
            secretStore: secretStoreA,
            iterations: SecretSyncVault.minimumIterations,
            now: t1
        )
        SecretSyncVault.lock(packageURL: pkgA)

        // Start coordinator while locked and delete the secret locally.
        let coordinator1 = SecretSyncCoordinator(
            store: storeA,
            tombstoneFileURL: tombstoneFile,
            debounceInterval: 0.05,
            iterations: SecretSyncVault.minimumIterations,
            now: { t2 }
        )
        coordinator1.start()

        _ = storeA.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets.removeAll { $0.id == secretID }
            groups = doc.transactionGroups
            return true
        }
        _ = secretStoreA.remove(for: secretID)

        // State should reflect pending changes while locked, and durable tombstone must exist with 0600 perms.
        XCTAssertEqual(coordinator1.state, .pendingWhileLocked)
        XCTAssertEqual(coordinator1.durableTombstones(for: pkgA)[secretID], t2)
        XCTAssertTrue(coordinator1.durableTombstones(for: pkgB).isEmpty, "Tombstones must be scoped per package path")

        let attrs = try FileManager.default.attributesOfItem(atPath: tombstoneFile.path)
        let posixPermissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posixPermissions, 0o600, "Durable tombstone store must have 0600 permissions")

        // Simulate app restart: tear down coordinator1 and reset process-memory session state.
        coordinator1.flushAndShutdownForTermination()
        SecretSyncVault.resetSessionForTesting()

        let coordinator2 = SecretSyncCoordinator(
            store: storeA,
            tombstoneFileURL: tombstoneFile,
            debounceInterval: 0.05,
            iterations: SecretSyncVault.minimumIterations,
            now: { t2.addingTimeInterval(10) }
        )
        coordinator2.start()
        defer { coordinator2.flushAndShutdownForTermination() }

        // On restart before unlock, coordinator2 recognizes the pending durable tombstone.
        XCTAssertEqual(coordinator2.state, .pendingWhileLocked)

        // Unlock & reconcile: durable tombstone must prevent resurrection and delete the remote record.
        let unlockDone = expectation(description: "unlockAfterRestart")
        coordinator2.unlockAndReconcile(in: pkgA, passphrase: passphrase, secretStore: secretStoreA) { result in
            if case .failure(let error) = result {
                XCTFail("Unexpected unlock failure: \(error)")
            }
            unlockDone.fulfill()
        }
        wait(for: [unlockDone], timeout: 5)

        XCTAssertTrue(storeA.loadSecrets().isEmpty, "Deleted secret must not be resurrected after restart")
        XCTAssertEqual(coordinator2.state, .idle)

        let vaultData = try SecretSyncVault.readEncryptedVault(in: pkgA)
        let remotePayload = try SecretSyncVault.decrypt(vaultData, passphrase: passphrase)
        let remoteRecord = try XCTUnwrap(remotePayload.records.first { $0.id == secretID })
        XCTAssertTrue(remoteRecord.isDeleted, "Remote sync vault must record the deletion tombstone")
    }

    // MARK: - 3. Feedback-Loop Suppression on Remote Apply

    func testRemoteDeletionApplyDoesNotEmitLocalTombstoneOrTriggerSecondPush() throws {
        let (pkg, storeA, secretStoreA) = try makePackageStore(name: "feedback-loop")
        let tombstoneFile = root.appendingPathComponent("feedback-tombstones.json")
        let passphrase = "feedback-loop-passphrase"
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)

        let secretID = UUID()
        let secret = SecretModel(id: secretID, title: "Remote Deleted", createdAt: t1, updatedAt: t1)
        _ = secretStoreA.store("value-1", for: secretID)
        _ = storeA.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secret]
            groups = doc.transactionGroups
            return true
        }

        // Write a remote vault containing a newer deletion tombstone for `secretID`.
        let remoteTombstoneData = try SecretSyncVault.encrypt(
            records: [.tombstone(id: secretID, deletedAt: t2)],
            passphrase: passphrase,
            iterations: SecretSyncVault.minimumIterations,
            now: t2
        )
        try SecretSyncVault.writeEncryptedVault(remoteTombstoneData, in: pkg)

        let coordinator = SecretSyncCoordinator(
            store: storeA,
            tombstoneFileURL: tombstoneFile,
            debounceInterval: 0.05,
            iterations: SecretSyncVault.minimumIterations,
            now: { t2 }
        )
        coordinator.start()
        defer { coordinator.flushAndShutdownForTermination() }

        let unexpectedPush = expectation(description: "noFeedbackPush")
        unexpectedPush.isInverted = true
        coordinator.onBackgroundPushCompleted = { _ in
            unexpectedPush.fulfill()
        }

        let unlockDone = expectation(description: "reconcileRemoteDelete")
        coordinator.unlockAndReconcile(in: pkg, passphrase: passphrase, secretStore: secretStoreA) { result in
            switch result {
            case .success(let summary):
                XCTAssertEqual(summary.deleted, 1)
            case .failure(let error):
                XCTFail("Unexpected reconcile error: \(error)")
            }
            unlockDone.fulfill()
        }
        wait(for: [unlockDone], timeout: 5)

        // Drain main queue so async groupListeners from applyLocalChanges execute.
        let mainDrained = expectation(description: "mainDrained")
        DispatchQueue.main.async { mainDrained.fulfill() }
        wait(for: [mainDrained], timeout: 10)

        wait(for: [unexpectedPush], timeout: 0.2)
        XCTAssertTrue(storeA.loadSecrets().isEmpty)
        XCTAssertTrue(
            coordinator.durableTombstones(for: pkg).isEmpty,
            "Applying a remote deletion must not emit a local tombstone"
        )
    }

    // MARK: - 4. Relocation Locks Old Package & Resets Baseline Without False Tombstones

    func testRelocationLocksOldVaultAndProducesZeroFalseTombstones() throws {
        let (pkgA, store, secretStore) = try makePackageStore(name: "relocA")
        let pkgBParent = try makeSubdir("relocB")
        let pkgB = LibraryPackage.packageURL(in: pkgBParent)
        try LibraryPackage.ensurePackageStructure(at: pkgB)
        let tombstoneFile = root.appendingPathComponent("reloc-tombstones.json")
        let passphrase = "relocation-passphrase"
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)

        let secretA = SecretModel(id: UUID(), title: "Pkg A Secret", createdAt: t1, updatedAt: t1)
        _ = secretStore.store("val-a", for: secretA.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secretA]
            groups = doc.transactionGroups
            return true
        }

        // Seed Package B with an empty library (no secrets).
        let emptyDoc = try SnippetStore.encodeLibrary([])
        try emptyDoc.write(to: LibraryPackage.snippetsFileURL(in: pkgB), options: .atomic)

        let coordinator = SecretSyncCoordinator(
            store: store,
            tombstoneFileURL: tombstoneFile,
            debounceInterval: 0.05,
            iterations: SecretSyncVault.minimumIterations,
            now: { t1 }
        )
        coordinator.start()
        defer { coordinator.flushAndShutdownForTermination() }

        let enableDone = expectation(description: "enablePkgA")
        coordinator.enableSync(in: pkgA, passphrase: passphrase, secretStore: secretStore) { _ in
            enableDone.fulfill()
        }
        wait(for: [enableDone], timeout: 5)
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA))

        // Relocate store from pkgA to pkgB (which has 0 secrets).
        let relocation = store.linkToSnippets(at: pkgB)
        XCTAssertTrue(relocation.success)

        // Drain main queue so relocation listener runs.
        let mainDrained = expectation(description: "relocationListenerDrained")
        DispatchQueue.main.async { mainDrained.fulfill() }
        wait(for: [mainDrained], timeout: 10)

        XCTAssertFalse(
            SecretSyncVault.isUnlocked(for: pkgA),
            "Relocating away from Package A must lock Package A's sync vault"
        )
        XCTAssertTrue(
            coordinator.durableTombstones(for: pkgA).isEmpty,
            "Relocation must not emit false tombstones for Package A"
        )
        XCTAssertTrue(
            coordinator.durableTombstones(for: pkgB).isEmpty,
            "Relocation must not emit false tombstones for Package B"
        )
    }

    // MARK: - 5. Synchronous Flush on Termination

    func testFlushAndShutdownForTerminationPushesPendingEditsSynchronously() throws {
        let (pkg, store, secretStore) = try makePackageStore(name: "flush-term")
        let tombstoneFile = root.appendingPathComponent("flush-tombstones.json")
        let passphrase = "termination-flush-passphrase"
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)

        // Use a long debounce window so only flushAndShutdownForTermination can flush it immediately.
        let coordinator = SecretSyncCoordinator(
            store: store,
            tombstoneFileURL: tombstoneFile,
            debounceInterval: 30.0,
            iterations: SecretSyncVault.minimumIterations,
            now: { t1 }
        )
        coordinator.start()

        let enableDone = expectation(description: "enableForFlush")
        coordinator.enableSync(in: pkg, passphrase: passphrase, secretStore: secretStore) { _ in
            enableDone.fulfill()
        }
        wait(for: [enableDone], timeout: 5)

        let secret = SecretModel(id: UUID(), title: "Last Second Secret", createdAt: t1, updatedAt: t1)
        _ = secretStore.store("flushed-value", for: secret.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secret]
            groups = doc.transactionGroups
            return true
        }

        // Synchronously flush and shut down before the 30-second debounce fires.
        coordinator.flushAndShutdownForTermination()

        let encrypted = try SecretSyncVault.readEncryptedVault(in: pkg)
        let payload = try SecretSyncVault.decrypt(encrypted, passphrase: passphrase)
        XCTAssertEqual(payload.records.count, 1)
        XCTAssertEqual(payload.records.first?.value, "flushed-value")
    }
}
