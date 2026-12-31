import XCTest
@testable import ExpanderEngine

final class ThreeWayMergeConflictTests: XCTestCase {

    // MARK: - SyncBaseSnapshotStore

    func testBaseSnapshotStoreRoundTripsAndKeysByCanonicalPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshotDir = root.appendingPathComponent("SyncBaseSnapshots", isDirectory: true)
        let store = SyncBaseSnapshotStore(directory: snapshotDir)
        let libraryURL = root.appendingPathComponent("LibraryA/snippets.json")
        let otherLibraryURL = root.appendingPathComponent("LibraryB/snippets.json")

        let snippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello there"
        )
        let secret = SecretModel(
            title: "API Key",
            label: "prod"
        )
        let document = SnippetDocument(
            groups: [SnippetGroup(name: "General", snippets: [snippet])],
            secrets: [secret]
        )

        XCTAssertTrue(store.save(document, for: libraryURL))
        XCTAssertNil(store.load(for: otherLibraryURL))

        let loaded = try XCTUnwrap(store.load(for: libraryURL))
        XCTAssertEqual(loaded.groups.count, 1)
        XCTAssertEqual(loaded.groups[0].snippets.first(where: { $0.id == snippet.id })?.replacementText, "Hello there")
        XCTAssertEqual(loaded.secrets.map(\.id), [secret.id])
        XCTAssertEqual(loaded.secrets.first?.title, "API Key")

        // Key is deterministic for equivalent canonical paths.
        let unnormalized = root.appendingPathComponent("LibraryA/../LibraryA/snippets.json")
        XCTAssertEqual(
            SyncBaseSnapshotStore.pathKey(for: libraryURL),
            SyncBaseSnapshotStore.pathKey(for: unnormalized)
        )
        XCTAssertNotEqual(
            SyncBaseSnapshotStore.pathKey(for: libraryURL),
            SyncBaseSnapshotStore.pathKey(for: otherLibraryURL)
        )

        store.invalidate(for: libraryURL)
        XCTAssertNil(store.load(for: libraryURL))
    }

    func testBaseSnapshotStoreRejectsCorruptAndFutureSchemaSnapshots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshotDir = root.appendingPathComponent("SyncBaseSnapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        let store = SyncBaseSnapshotStore(directory: snapshotDir)
        let libraryURL = root.appendingPathComponent("snippets.json")
        let snapshotFile = store.snapshotURL(for: libraryURL)

        try Data("not json".utf8).write(to: snapshotFile, options: .atomic)
        XCTAssertNil(store.load(for: libraryURL))

        try Data("{\"schemaVersion\":999,\"groups\":[]}".utf8).write(to: snapshotFile, options: .atomic)
        XCTAssertNil(store.load(for: libraryURL))
    }

    /// A snapshot that cannot be recorded (here: over the read bound) must not leave the previous
    /// one behind: that older ancestor no longer describes the library.
    func testBaseSnapshotThatCannotBeSavedDropsTheStaleAncestor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = SyncBaseSnapshotStore(directory: root.appendingPathComponent("SyncBaseSnapshots", isDirectory: true))
        let libraryURL = root.appendingPathComponent("snippets.json")
        let older = [SnippetGroup(name: "Older", snippets: [
            SnippetModel(title: "Older", triggerKeyword: ":old", replacementText: "older")
        ])]
        XCTAssertTrue(store.save(groups: older, for: libraryURL))
        XCTAssertEqual(store.load(for: libraryURL)?.groups.map(\.name), ["Older"])

        let oversized = [SnippetGroup(name: "Newer", snippets: [
            SnippetModel(
                title: "Newer",
                triggerKeyword: ":new",
                replacementText: String(repeating: "x", count: LibraryConflictRecovery.maximumCandidateBytes + 1)
            )
        ])]
        XCTAssertFalse(store.save(groups: oversized, for: libraryURL))

        XCTAssertNil(
            store.load(for: libraryURL)?.groups.map(\.name),
            "the older ancestor survived a snapshot that could not be saved"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.snapshotURL(for: libraryURL).path))
    }

    // MARK: - Three-way merge algorithm

    func testThreeWayMergePreservesOneSidedDeletionWithoutResurrection() {
        let groupID = UUID()
        let kept = SnippetModel(title: "Kept", triggerKeyword: ";k", replacementText: "stay")
        let deletedLocally = SnippetModel(title: "DelLocal", triggerKeyword: ";dl", replacementText: "gone locally")
        let deletedRemotely = SnippetModel(title: "DelRemote", triggerKeyword: ";dr", replacementText: "gone remotely")
        let addedLocally = SnippetModel(title: "AddLocal", triggerKeyword: ";al", replacementText: "new local")
        let addedRemotely = SnippetModel(title: "AddRemote", triggerKeyword: ";ar", replacementText: "new remote")

        let base = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Work", snippets: [kept, deletedLocally, deletedRemotely])
        ])
        let local = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Work", snippets: [kept, deletedRemotely, addedLocally])
        ])
        let remote = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Work", snippets: [kept, deletedLocally, addedRemotely])
        ])

        let result = LibraryDiff.mergeThreeWay(base: base, local: local, remote: remote)

        XCTAssertTrue(result.hasBaseSnapshot)
        XCTAssertFalse(result.hasConflicts)
        XCTAssertEqual(result.conflictCount, 0)
        XCTAssertEqual(result.autoMergedCount, 4)

        let mergedIDs = Set(result.mergedDocument.groups.flatMap(\.snippets).map(\.id))
        XCTAssertTrue(mergedIDs.contains(kept.id))
        XCTAssertTrue(mergedIDs.contains(addedLocally.id))
        XCTAssertTrue(mergedIDs.contains(addedRemotely.id))
        XCTAssertFalse(mergedIDs.contains(deletedLocally.id), "Local deletion must not be resurrected by remote")
        XCTAssertFalse(mergedIDs.contains(deletedRemotely.id), "Remote deletion must not be resurrected by local")
    }

    func testThreeWayMergeAutoMergesOneSidedEditRegardlessOfOlderUpdatedAt() {
        let groupID = UUID()
        let baseSnippet = SnippetModel(
            title: "Sig",
            triggerKeyword: ";sig",
            replacementText: "Old signature",
            updatedAt: Date(timeIntervalSince1970: 500)
        )
        var remoteEditedWithOlderClock = baseSnippet
        remoteEditedWithOlderClock.replacementText = "New signature from Mac with skewed clock"
        remoteEditedWithOlderClock.updatedAt = Date(timeIntervalSince1970: 100)

        let base = SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [baseSnippet])])
        let local = SnippetDocument(groups: [SnippetGroup(id: groupID, name: "General", snippets: [baseSnippet])])
        let remote = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "General", snippets: [remoteEditedWithOlderClock])
        ])

        let result = LibraryDiff.mergeThreeWay(base: base, local: local, remote: remote)

        XCTAssertFalse(result.hasConflicts)
        XCTAssertEqual(result.autoMergedCount, 1)
        let merged = result.mergedDocument.groups.flatMap(\.snippets).first(where: { $0.id == baseSnippet.id })
        XCTAssertEqual(merged?.replacementText, "New signature from Mac with skewed clock")
        XCTAssertEqual(result.autoMergedItems.first?.status, .autoMerged(side: .remote))
        XCTAssertEqual(result.autoMergedItems.first?.kind, .modified)
    }

    func testThreeWayMergeFlagsBothModifiedAndEditVsDeleteConflicts() throws {
        let groupID = UUID()
        let bothModBase = SnippetModel(title: "Both", triggerKeyword: ";b", replacementText: "base")
        var bothModLocal = bothModBase
        bothModLocal.replacementText = "local edit"
        var bothModRemote = bothModBase
        bothModRemote.replacementText = "remote edit"

        let localEditBase = SnippetModel(title: "LocalEdit", triggerKeyword: ";le", replacementText: "base")
        var localEditLocal = localEditBase
        localEditLocal.replacementText = "local updated"

        let remoteEditBase = SnippetModel(title: "RemoteEdit", triggerKeyword: ";re", replacementText: "base")
        var remoteEditRemote = remoteEditBase
        remoteEditRemote.replacementText = "remote updated"

        let base = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "General", snippets: [bothModBase, localEditBase, remoteEditBase])
        ])
        let local = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "General", snippets: [bothModLocal, localEditLocal])
        ])
        let remote = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "General", snippets: [bothModRemote, remoteEditRemote])
        ])

        let result = LibraryDiff.mergeThreeWay(base: base, local: local, remote: remote)

        XCTAssertTrue(result.hasConflicts)
        XCTAssertEqual(result.conflictCount, 3)

        let byID = Dictionary(uniqueKeysWithValues: result.conflicts.map { ($0.snippetID, $0) })
        XCTAssertEqual(byID[bothModBase.id]?.status, .conflict(.bothModified))
        XCTAssertEqual(byID[localEditBase.id]?.status, .conflict(.localModifiedRemoteDeleted))
        XCTAssertEqual(byID[remoteEditBase.id]?.status, .conflict(.localDeletedRemoteModified))

        // Apply per-snippet choices: keepBoth for bothMod, remote (delete) for localEdit, remote (keep) for remoteEdit.
        let resolved = result.applying(choices: [
            bothModBase.id: .keepBoth,
            localEditBase.id: .remote,
            remoteEditBase.id: .remote
        ])
        let resolvedSnippets = resolved.groups.flatMap(\.snippets)

        // bothMod kept both with distinct UUIDs and disambiguated title.
        let keptLocal = try XCTUnwrap(resolvedSnippets.first(where: { $0.id == bothModBase.id }))
        XCTAssertEqual(keptLocal.replacementText, "local edit")
        let keptRemoteCopy = try XCTUnwrap(resolvedSnippets.first(where: { $0.replacementText == "remote edit" }))
        XCTAssertNotEqual(keptRemoteCopy.id, bothModBase.id)
        XCTAssertTrue(keptRemoteCopy.title.contains(bothModRemote.title))

        // localEdit chose remote (deleted).
        XCTAssertNil(resolvedSnippets.first(where: { $0.id == localEditBase.id }))

        // remoteEdit chose remote (kept remote edit).
        let keptRemoteEdit = try XCTUnwrap(resolvedSnippets.first(where: { $0.id == remoteEditBase.id }))
        XCTAssertEqual(keptRemoteEdit.replacementText, "remote updated")
    }

    func testTwoWayFallbackMarksDivergentItemsAsConflictsWithoutBaseSnapshot() {
        let groupID = UUID()
        let unchanged = SnippetModel(title: "Same", triggerKeyword: ";s", replacementText: "same")
        let modifiedLocal = SnippetModel(title: "Diff", triggerKeyword: ";d", replacementText: "local")
        var modifiedRemote = modifiedLocal
        modifiedRemote.replacementText = "remote"
        let onlyRemote = SnippetModel(title: "RemoteOnly", triggerKeyword: ";ro", replacementText: "remote only")

        let local = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "General", snippets: [unchanged, modifiedLocal])
        ])
        let remote = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "General", snippets: [unchanged, modifiedRemote, onlyRemote])
        ])

        let result = LibraryDiff.twoWayConflictReview(local: local, remote: remote)

        XCTAssertFalse(result.hasBaseSnapshot)
        XCTAssertTrue(result.hasConflicts)
        XCTAssertEqual(result.conflictCount, 2)
        XCTAssertEqual(result.autoMergedCount, 0)

        // Choosing local for modifiedLocal and remote for onlyRemote produces both expected outcomes.
        let resolved = result.applying(choices: [
            modifiedLocal.id: .local,
            onlyRemote.id: .remote
        ])
        let snippets = resolved.groups.flatMap(\.snippets)
        XCTAssertEqual(snippets.first(where: { $0.id == modifiedLocal.id })?.replacementText, "local")
        XCTAssertEqual(snippets.first(where: { $0.id == onlyRemote.id })?.replacementText, "remote only")
    }

    // MARK: - SnippetStore lifecycle & selective conflict resolution

    func testSnippetStorePersistsBaseSnapshotAndResolvesSelectiveConflicts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "devtype.threeway.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let libraryDir = root.appendingPathComponent("SyncFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        let file = libraryDir.appendingPathComponent("snippets.json")
        let supportDir = root.appendingPathComponent("AppSupport", isDirectory: true)

        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: supportDir,
            watcherFactory: { _ in nil }
        )

        let groupID = UUID()
        let baseShared = SnippetModel(title: "Shared", triggerKeyword: ";sh", replacementText: "v0")
        let baseToDeleteRemotely = SnippetModel(title: "Old", triggerKeyword: ";old", replacementText: "remove me")
        let baseGroups = [SnippetGroup(id: groupID, name: "General", snippets: [baseShared, baseToDeleteRemotely])]
        XCTAssertTrue(store.saveGroups(baseGroups).didSave)

        // Base snapshot is saved locally in AppSupport, never inside SyncFolder.
        XCTAssertNotNil(store.currentBaseSnapshot())
        let syncContents = try FileManager.default.contentsOfDirectory(atPath: libraryDir.path)
        XCTAssertFalse(syncContents.contains("SyncBaseSnapshots"))

        // Simulate local edit + remote conflicted copy (Dropbox style) that edits baseShared AND deletes baseToDeleteRemotely.
        var localShared = baseShared
        localShared.replacementText = "local v1"
        let localAdded = SnippetModel(title: "LocalNew", triggerKeyword: ";ln", replacementText: "from local")
        let localGroups = [SnippetGroup(id: groupID, name: "General", snippets: [localShared, baseToDeleteRemotely, localAdded])]

        // Save localGroups to disk first, then restore base snapshot to baseGroups to simulate the diverged state
        // before the remote conflict arrived.
        XCTAssertTrue(store.saveGroups(localGroups).didSave)
        XCTAssertTrue(store.baseSnapshots.save(groups: baseGroups, for: file))

        var remoteShared = baseShared
        remoteShared.replacementText = "remote v1"
        let remoteAdded = SnippetModel(title: "RemoteNew", triggerKeyword: ";rn", replacementText: "from remote")
        let remoteGroups = [SnippetGroup(id: groupID, name: "General", snippets: [remoteShared, remoteAdded])]
        let conflictFile = libraryDir.appendingPathComponent("snippets (MacBook's conflicted copy 2026-04-01).json")
        try JSONEncoder().encode(SnippetDocument(groups: remoteGroups)).write(to: conflictFile, options: .atomic)

        XCTAssertFalse(store.unresolvedConflicts().isEmpty)
        let preview = try XCTUnwrap(store.previewThreeWayConflictMerge())
        XCTAssertTrue(preview.hasBaseSnapshot)
        XCTAssertEqual(preview.conflictCount, 1)
        XCTAssertEqual(preview.conflicts.first?.snippetID, baseShared.id)

        // Resolve selectively: pick .remote for baseShared.
        let adoption = store.resolveConflicts(keeping: .selective([baseShared.id: .remote]))
        XCTAssertTrue(adoption.didAdopt)

        let adopted = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(adopted.first(where: { $0.id == baseShared.id })?.replacementText, "remote v1")
        XCTAssertNotNil(adopted.first(where: { $0.id == localAdded.id }))
        XCTAssertNotNil(adopted.first(where: { $0.id == remoteAdded.id }))
        XCTAssertNil(adopted.first(where: { $0.id == baseToDeleteRemotely.id }))

        // Updated base snapshot matches the adopted library.
        let updatedBase = try XCTUnwrap(store.currentBaseSnapshot())
        XCTAssertEqual(
            Set(updatedBase.groups.flatMap(\.snippets).map(\.id)),
            Set(adopted.map(\.id))
        )
    }

    /// Saving a local edit refreshes the base snapshot to that edit. A conflict copy that arrives
    /// afterwards must still be reviewed, not taken as a one-sided remote change.
    func testConflictCopyAfterALocalSaveIsReviewedInsteadOfReplacingLocalEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "devtype.savedbase.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let groupID = UUID()
        let shared = SnippetModel(
            title: "Shared", triggerKeyword: ";sh", replacementText: "v0",
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        var localShared = shared
        localShared.replacementText = "local v1"
        localShared.updatedAt = Date(timeIntervalSince1970: 300)
        var remoteShared = shared
        remoteShared.replacementText = "remote v1"
        remoteShared.updatedAt = Date(timeIntervalSince1970: 200)
        let localAdded = SnippetModel(title: "LocalNew", triggerKeyword: ";ln", replacementText: "from local")

        func makeConflictedStore(_ name: String) throws -> SnippetStore {
            let libraryDir = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
            let store = SnippetStore(
                location: .init(
                    fileURL: libraryDir.appendingPathComponent("snippets.json"),
                    expectsExistingLibrary: false
                ),
                deviceDefaults: defaults,
                localSupportDirectory: root.appendingPathComponent("\(name)-Support", isDirectory: true),
                watcherFactory: { _ in nil }
            )
            XCTAssertTrue(store.saveGroups([
                SnippetGroup(id: groupID, name: "General", snippets: [shared])
            ]).didSave)
            XCTAssertTrue(store.saveGroups([
                SnippetGroup(id: groupID, name: "General", snippets: [localShared, localAdded])
            ]).didSave)
            let remote = SnippetDocument(groups: [
                SnippetGroup(id: groupID, name: "General", snippets: [remoteShared])
            ])
            try JSONEncoder().encode(remote).write(
                to: libraryDir.appendingPathComponent("snippets (MacBook's conflicted copy 2026-04-01).json"),
                options: .atomic
            )
            return store
        }

        let selective = try makeConflictedStore("Selective")
        let preview = try XCTUnwrap(selective.previewThreeWayConflictMerge())
        XCTAssertEqual(Set(preview.conflicts.map(\.snippetID)), [shared.id, localAdded.id])
        XCTAssertTrue(selective.resolveConflicts(keeping: .selective([
            shared.id: .remote,
            localAdded.id: .local
        ])).didAdopt)
        let chosen = selective.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(chosen.first(where: { $0.id == shared.id })?.replacementText, "remote v1")
        XCTAssertNotNil(chosen.first(where: { $0.id == localAdded.id }))

        // Merge keeps the newer edit and the snippet only this Mac has.
        let merging = try makeConflictedStore("Merging")
        XCTAssertTrue(merging.resolveConflicts(keeping: .merge).didAdopt)
        let merged = merging.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(merged.first(where: { $0.id == shared.id })?.replacementText, "local v1")
        XCTAssertNotNil(merged.first(where: { $0.id == localAdded.id }))
    }

    func testBaseSnapshotInvalidatedOnBackupRestoreAndRelocation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "devtype.invalidate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let dirA = root.appendingPathComponent("DirA", isDirectory: true)
        let dirB = root.appendingPathComponent("DirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let fileA = dirA.appendingPathComponent("snippets.json")
        let supportDir = root.appendingPathComponent("AppSupport", isDirectory: true)
        let store = SnippetStore(
            location: .init(fileURL: fileA, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: supportDir,
            watcherFactory: { _ in nil }
        )

        let v1 = [SnippetGroup(name: "General", snippets: [SnippetModel(title: "V1", triggerKeyword: ";1", replacementText: "one")])]
        let v2 = [SnippetGroup(name: "General", snippets: [SnippetModel(title: "V2", triggerKeyword: ";2", replacementText: "two")])]
        XCTAssertTrue(store.saveGroups(v1).didSave)
        XCTAssertTrue(store.saveGroups(v2).didSave)
        XCTAssertNotNil(store.currentBaseSnapshot())

        // Restore from backup must invalidate the stale base snapshot.
        let backups = store.libraryBackups()
        let firstBackup = try XCTUnwrap(backups.first)
        let restoreResult = store.restoreLibrary(fromBackup: firstBackup.url)
        if restoreResult.outcome.didSave {
            XCTAssertNil(store.currentBaseSnapshot(), "Backup restore must invalidate the base snapshot")
        } else {
            XCTFail("Expected backup restore to succeed")
        }

        // Re-save to establish a base snapshot at fileA, then relocate to dirB.
        XCTAssertTrue(store.saveGroups(v2).didSave)
        XCTAssertNotNil(store.baseSnapshots.load(for: fileA))

        let relocation = store.saveSnippetsAs(toDirectory: dirB)
        XCTAssertTrue(relocation.success)
        XCTAssertNil(store.baseSnapshots.load(for: fileA), "Relocation must invalidate the previous location's base snapshot")
    }
}
