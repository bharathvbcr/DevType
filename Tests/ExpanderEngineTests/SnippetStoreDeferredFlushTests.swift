import XCTest
#if canImport(AppKit)
import AppKit
#endif
@testable import ExpanderEngine

final class SnippetStoreDeferredFlushTests: XCTestCase {

    private func makeTemporaryDirectory(_ prefix: String = "DevTypeDeferredFlush") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(
        in directory: URL,
        flushInterval: TimeInterval = 0.25,
        secretStore: SecretStore = SecretStore(backing: InMemorySecretBackingStore()),
        secretPurgeEnabled: Bool = false
    ) -> (SnippetStore, URL) {
        let url = directory.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: url, expectsExistingLibrary: false),
            watcherFactory: { _ in nil },
            secretStore: secretStore,
            secretPurgeEnabled: secretPurgeEnabled,
            flushInterval: flushInterval
        )
        return (store, url)
    }

    /// Ten rapid toggles on a 2,000-snippet library commit in memory without blocking on disk I/O
    /// and coalesce into a single full-library disk write after the debounce window.
    func testRapidTogglesOnLargeLibraryCoalesceIntoSingleDiskWrite() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (store, url) = makeStore(in: dir, flushInterval: 0.15)
        let snippets = (0..<2_000).map { i in
            SnippetModel(
                title: "Snippet \(i)",
                triggerKeyword: ":s\(i)",
                replacementText: "Body payload for snippet \(i)"
            )
        }
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "General", snippets: snippets)]), .saved)
        let writesBefore = store.observedDiskWriteCountForTesting

        var dispatchLatencies: [TimeInterval] = []
        dispatchLatencies.reserveCapacity(10)
        for index in 0..<10 {
            let start = CFAbsoluteTimeGetCurrent()
            let result = store.mutateGroups { groups in
                groups[0].snippets[index].enabled.toggle()
                return true
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            dispatchLatencies.append(elapsed)
            guard case .saved = result else {
                return XCTFail("Expected toggle \(index) to commit in memory, got \(result)")
            }
        }

        // Before the debounce window elapses, no disk write has happened yet.
        XCTAssertEqual(store.observedDiskWriteCountForTesting, writesBefore)
        XCTAssertTrue(store.hasPendingUnflushedWrites)

        // Wait for the coalesced background flush to land.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline, store.hasPendingUnflushedWrites {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(store.hasPendingUnflushedWrites, "Coalesced background flush should have landed")
        XCTAssertEqual(
            store.observedDiskWriteCountForTesting - writesBefore,
            1,
            "10 rapid toggles within the debounce window must coalesce into a single disk write"
        )

        let persisted = try SnippetStore.decodeDocument(from: Data(contentsOf: url)).transactionGroups
        for index in 0..<10 {
            XCTAssertFalse(persisted[0].snippets[index].enabled)
        }
        XCTAssertTrue(persisted[0].snippets[10].enabled)
    }

    func testFlushPendingWritesBlocksUntilLatestGenerationLandsOnDisk() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Long debounce so only explicit flushPendingWrites() can write to disk.
        let (store, url) = makeStore(in: dir, flushInterval: 600)
        let initial = SnippetModel(title: "Initial", triggerKeyword: ":init", replacementText: "v1")
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "General", snippets: [initial])]), .saved)

        let mutation = store.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "v2"
            return true
        }
        guard case .saved = mutation else {
            return XCTFail("Expected in-memory commit, got \(mutation)")
        }
        XCTAssertTrue(store.hasPendingUnflushedWrites)

        let outcome = store.flushPendingWrites()
        XCTAssertEqual(outcome, .saved)
        XCTAssertFalse(store.hasPendingUnflushedWrites)

        let persisted = try SnippetStore.decodeDocument(from: Data(contentsOf: url)).transactionGroups
        XCTAssertEqual(persisted[0].snippets[0].replacementText, "v2")
    }

    #if canImport(AppKit)
    func testTerminateNotificationFlushesPendingWritesWithinDebounceWindow() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Long debounce so only the terminate notification can flush to disk.
        let (store, url) = makeStore(in: dir, flushInterval: 600)
        let initial = SnippetModel(title: "Before Quit", triggerKeyword: ":quit", replacementText: "old")
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "General", snippets: [initial])]), .saved)

        let mutation = store.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "saved-on-quit"
            return true
        }
        guard case .saved = mutation else {
            return XCTFail("Expected in-memory commit, got \(mutation)")
        }
        XCTAssertTrue(store.hasPendingUnflushedWrites)

        NotificationCenter.default.post(
            name: NSApplication.willTerminateNotification,
            object: nil
        )

        XCTAssertFalse(store.hasPendingUnflushedWrites)
        let persisted = try SnippetStore.decodeDocument(from: Data(contentsOf: url)).transactionGroups
        XCTAssertEqual(persisted[0].snippets[0].replacementText, "saved-on-quit")
    }
    #endif

    func testBackgroundFlushDetectsExternalModificationAndPreservesExternalFile() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (store, url) = makeStore(in: dir, flushInterval: 600)
        let baseline = [SnippetGroup(name: "General", snippets: [
            SnippetModel(title: "Local", triggerKeyword: ":local", replacementText: "v1")
        ])]
        XCTAssertEqual(store.saveGroups(baseline), .saved)

        let failureObserved = expectation(description: "Save failure listener notified")
        let token = store.addSaveFailureListener { outcome in
            if outcome == .blockedByRemoteChange {
                failureObserved.fulfill()
            }
        }
        defer { store.removeListener(token: token) }

        // Queue a dirty in-memory edit without flushing yet.
        let edit = store.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "local-dirty-edit"
            return true
        }
        guard case .saved = edit else {
            return XCTFail("Expected in-memory commit, got \(edit)")
        }

        // External process modifies snippets.json while the dirty flush is pending.
        let external = [SnippetGroup(name: "External", snippets: [
            SnippetModel(title: "Remote", triggerKeyword: ":remote", replacementText: "from-other-mac")
        ])]
        try SnippetStore.encodeLibrary(external).write(to: url, options: .atomic)

        // Flush detects digest mismatch, preserves external file, latches _saveBlocked, and publishes failure.
        let flushOutcome = store.flushPendingWrites()
        XCTAssertEqual(flushOutcome, .blockedByRemoteChange)
        XCTAssertEqual(store.lastSaveFailure, .blockedByRemoteChange)
        wait(for: [failureObserved], timeout: 2.0)

        let onDisk = try SnippetStore.decodeDocument(from: Data(contentsOf: url)).transactionGroups
        XCTAssertEqual(onDisk, external, "External file must be preserved untouched")

        // Subsequent mutations are refused immediately in memory while _saveBlocked is latched.
        let blockedFollowUp = store.mutateGroups { groups in
            groups[0].snippets[0].title = "Should be refused"
            return true
        }
        XCTAssertEqual(blockedFollowUp, .refused(.blockedByRemoteChange))
    }

    func testExternalReloadRefusesToOverwriteDirtyInMemoryMutations() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let (store, url) = makeStore(in: dir, flushInterval: 600)
        let baseline = [SnippetGroup(name: "General", snippets: [
            SnippetModel(title: "Base", triggerKeyword: ":base", replacementText: "v1")
        ])]
        XCTAssertEqual(store.saveGroups(baseline), .saved)

        let edit = store.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "unflushed-local"
            return true
        }
        guard case .saved = edit else {
            return XCTFail("Expected in-memory commit, got \(edit)")
        }

        let external = [SnippetGroup(name: "External", snippets: [
            SnippetModel(title: "External", triggerKeyword: ":ext", replacementText: "remote")
        ])]
        try SnippetStore.encodeLibrary(external).write(to: url, options: .atomic)

        store.reloadFromDisk()

        // Dirty in-memory state must not be silently overwritten.
        XCTAssertEqual(store.loadGroups()[0].snippets[0].replacementText, "unflushed-local")

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline, store.lastSaveFailure != .blockedByRemoteChange {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(store.lastSaveFailure, .blockedByRemoteChange)

        // Subsequent mutation is refused immediately in memory.
        let refused = store.mutateGroups { groups in
            groups[0].snippets[0].title = "Blocked"
            return true
        }
        XCTAssertEqual(refused, .refused(.blockedByRemoteChange))
    }

    func testDirtyStateProtectsSecretsAndImagesFromPrematureCleanup() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let backing = InMemorySecretBackingStore()
        let secrets = SecretStore(backing: backing)
        let secretID = UUID()
        guard case .success = secrets.store("top-secret", for: secretID) else {
            return XCTFail("Failed to seed secret")
        }

        let (store, _) = makeStore(
            in: dir,
            flushInterval: 600,
            secretStore: secrets,
            secretPurgeEnabled: true
        )
        let imagePath = "dirty-referenced.png"
        let baseline = [SnippetGroup(name: "General", snippets: [
            SnippetModel(title: "Plain", triggerKeyword: ":plain", replacementText: "ok")
        ])]
        XCTAssertEqual(store.saveGroups(baseline), .saved)

        // Commit a dirty in-memory edit referencing both an image and a secret.
        let edit = store.mutateGroups { groups in
            groups[0].snippets.append(SnippetModel(
                title: "Image",
                triggerKeyword: ":img",
                replacementText: "",
                imagePath: imagePath
            ))
            groups[0].snippets.append(SnippetModel(
                id: secretID,
                title: "API Key",
                triggerKeyword: "",
                replacementText: "",
                isSecret: true
            ))
            return true
        }
        guard case .saved = edit else {
            return XCTFail("Expected in-memory commit, got \(edit)")
        }
        XCTAssertTrue(store.hasPendingUnflushedWrites)

        // While dirty, loadCurrentSecrets() refuses to authorize cleanup against stale disk state.
        XCTAssertNil(store.loadCurrentSecrets())

        // deleteImageIfUnreferenced respects the dirty in-memory reference and retains the file.
        var deletedPaths: [String] = []
        let imageResult = store.deleteImageIfUnreferenced(imagePath) { path in
            deletedPaths.append(path)
            return true
        }
        XCTAssertEqual(imageResult, .retainedReferenced)
        XCTAssertTrue(deletedPaths.isEmpty)

        // After flushing, loadCurrentSecrets() succeeds and reflects the committed secret.
        XCTAssertEqual(store.flushPendingWrites(), .saved)
        XCTAssertEqual(store.loadCurrentSecrets()?.map(\.id), [secretID])
    }

    func testHardFailureLatchRefusesInMemoryMutationsImmediately() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("snippets.json")
        try Data("{corrupt".utf8).write(to: url)

        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: url, expectsExistingLibrary: false),
            watcherFactory: { _ in nil },
            flushInterval: 600
        )
        XCTAssertTrue(store.isLibraryReadFailed)

        let result = store.mutateGroups { groups in
            groups.append(SnippetGroup(name: "New", snippets: [
                SnippetModel(title: "A", triggerKeyword: ":a", replacementText: "1")
            ]))
            return true
        }
        guard case .refused(.failed) = result else {
            return XCTFail("Expected immediate refusal under hard-failure latch, got \(result)")
        }
        XCTAssertFalse(store.hasPendingUnflushedWrites)
    }
}
