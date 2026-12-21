import Foundation
import XCTest
@testable import ExpanderEngine

/// Tests for per-group directory library layout, verified migration, differential writes,
/// direct disk reload, retryable backup warnings, multi-provider conflict detection &
/// resolution, LibraryDiff computation (with secret masking), and SecretCleanupHold.
final class PerGroupLibraryDirectoryTests: XCTestCase {

    private var root: URL!
    private var support: URL!
    private var file: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var previousActiveLibraryDirectory: URL?

    override func setUpWithError() throws {
        previousActiveLibraryDirectory = SnippetStore.activeLibraryDirectory
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-dir-lib-\(UUID().uuidString)", isDirectory: true)
        support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        file = support.appendingPathComponent("snippets.json")
        defaultsSuite = "devtype.dirlib.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        SnippetStore.setActiveLibraryDirectory(previousActiveLibraryDirectory)
        ImageAttachmentStore.shared.forgetAdoptedLibraryLocationForTesting()
        defaults.removePersistentDomain(forName: defaultsSuite)
        if let walker = FileManager.default.enumerator(atPath: root.path) {
            for case let relative as String in walker {
                try? FilePermissions.setPOSIX(root.appendingPathComponent(relative), 0o700)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore(at url: URL? = nil, expectsExisting: Bool = false) -> SnippetStore {
        SnippetStore(
            location: .init(fileURL: url ?? file, expectsExistingLibrary: expectsExisting),
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )
    }

    private func sampleGroups() -> [SnippetGroup] {
        [
            SnippetGroup(name: "Engineering", snippets: [
                SnippetModel(title: "PR Template", triggerKeyword: ":pr", replacementText: "## Summary\n"),
                SnippetModel(title: "LGTM", triggerKeyword: ":lgtm", replacementText: "Looks good to me!")
            ]),
            SnippetGroup(name: "Personal", snippets: [
                SnippetModel(title: "Email", triggerKeyword: ":eml", replacementText: "dev@example.com")
            ])
        ]
    }

    // MARK: - Migration & Directory Layout

    func testMigrateMonolithicLibraryToPerGroupDirectoryCreatesBackupAndPreservesOriginal() throws {
        let store = makeStore()
        let initial = sampleGroups()
        XCTAssertTrue(store.saveGroups(initial).didSave)
        let originalData = try Data(contentsOf: file)

        let destination = root.appendingPathComponent("Library", isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: destination)

        XCTAssertTrue(migration.success, migration.message ?? "Migration failed")
        XCTAssertEqual(migration.directoryURL?.standardizedFileURL, destination.standardizedFileURL)
        XCTAssertNotNil(migration.preMigrationBackupURL)
        if let backupURL = migration.preMigrationBackupURL {
            XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
            XCTAssertTrue(backupURL.lastPathComponent.contains("pre-migration"))
        }

        // Original monolithic file remains untouched on disk.
        XCTAssertEqual(try Data(contentsOf: file), originalData)

        // Manifest and one file per group exist under destination.
        let manifestURL = destination.appendingPathComponent(LibraryDirectoryFormat.manifestFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
        let groupsDir = destination.appendingPathComponent(
            LibraryDirectoryFormat.groupsDirectoryName,
            isDirectory: true
        )
        let groupFiles = try FileManager.default.contentsOfDirectory(
            at: groupsDir,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
        XCTAssertEqual(groupFiles.count, 2)

        // Fresh store pointing at the directory loads identical groups.
        let dirStore = makeStore(at: destination, expectsExisting: true)
        let loaded = dirStore.loadGroups()
        XCTAssertEqual(loaded.map(\.name), initial.map(\.name))
        XCTAssertEqual(
            loaded.flatMap(\.snippets).map(\.triggerKeyword),
            initial.flatMap(\.snippets).map(\.triggerKeyword)
        )
    }

    // MARK: - Differential Writes

    func testEditingSingleGroupLeavesUntouchedGroupFilesUnmodified() throws {
        let store = makeStore()
        var groups = sampleGroups()
        XCTAssertTrue(store.saveGroups(groups).didSave)

        let destination = root.appendingPathComponent("LibraryDiffWrite", isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: destination)
        XCTAssertTrue(migration.success, migration.message ?? "Migration failed")

        let dirStore = makeStore(at: destination, expectsExisting: true)
        let loaded = dirStore.loadGroups()
        XCTAssertEqual(loaded.count, 2)

        let groupsDir = destination.appendingPathComponent(
            LibraryDirectoryFormat.groupsDirectoryName,
            isDirectory: true
        )
        let untouchedFile = groupsDir.appendingPathComponent(
            LibraryDirectoryFormat.fileName(for: loaded[1])
        )
        let modifiedFile = groupsDir.appendingPathComponent(
            LibraryDirectoryFormat.fileName(for: loaded[0])
        )

        let beforeUntouchedAttr = try FileManager.default.attributesOfItem(atPath: untouchedFile.path)
        let beforeUntouchedMtime = beforeUntouchedAttr[.modificationDate] as? Date
        let beforeModifiedData = try Data(contentsOf: modifiedFile)

        // Advance clock slightly so a rewrite would produce a distinct mtime.
        Thread.sleep(forTimeInterval: 0.05)

        groups = loaded
        groups[0].snippets[0].replacementText = "## Updated Summary\n"
        XCTAssertTrue(dirStore.saveGroups(groups).didSave)

        let afterUntouchedAttr = try FileManager.default.attributesOfItem(atPath: untouchedFile.path)
        let afterUntouchedMtime = afterUntouchedAttr[.modificationDate] as? Date
        let afterModifiedData = try Data(contentsOf: modifiedFile)

        XCTAssertEqual(beforeUntouchedMtime, afterUntouchedMtime)
        XCTAssertNotEqual(beforeModifiedData, afterModifiedData)
    }

    // MARK: - Direct Disk Reload & Per-File Failures

    func testReloadLibraryFromDiskBypassesCacheAndReportsPerFileFailures() throws {
        let store = makeStore()
        let initial = sampleGroups()
        XCTAssertTrue(store.saveGroups(initial).didSave)

        let destination = root.appendingPathComponent("LibraryReload", isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: destination)
        XCTAssertTrue(migration.success, migration.message ?? "Migration failed")

        let dirStore = makeStore(at: destination, expectsExisting: true)
        let loaded = dirStore.loadGroups()
        XCTAssertEqual(loaded.count, 2)

        // Externally edit one group file on disk.
        let groupsDir = destination.appendingPathComponent(
            LibraryDirectoryFormat.groupsDirectoryName,
            isDirectory: true
        )
        let firstFile = groupsDir.appendingPathComponent(
            LibraryDirectoryFormat.fileName(for: loaded[0])
        )
        var editedGroup = loaded[0]
        editedGroup.snippets[0].replacementText = "External disk edit"
        let encoder = LibraryDirectoryFormat.deterministicEncoder()
        try encoder.encode(editedGroup).write(to: firstFile)

        // reloadLibraryFromDisk reads directly from disk without using _cachedGroups.
        let reloaded = dirStore.reloadLibraryFromDisk()
        guard case .reloaded(let refreshedGroups) = reloaded else {
            return XCTFail("Expected .reloaded, got \(reloaded)")
        }
        XCTAssertEqual(refreshedGroups[0].snippets[0].replacementText, "External disk edit")

        // Corrupt the second group file and confirm reloadLibraryFromDisk reports the failing file
        // and holds secret cleanup.
        let secondFile = groupsDir.appendingPathComponent(
            LibraryDirectoryFormat.fileName(for: loaded[1])
        )
        try Data("{ invalid json".utf8).write(to: secondFile)

        let partial = dirStore.reloadLibraryFromDisk()
        guard case .failed(_, let failedFiles) = partial else {
            return XCTFail("Expected .failed with per-file list, got \(partial)")
        }
        XCTAssertTrue(failedFiles.contains { $0.contains(secondFile.lastPathComponent) })
        XCTAssertTrue(dirStore.isSecretCleanupHeld)
    }

    // MARK: - Retry Rolling Backup

    func testRetryRollingBackupClearsSavedWithoutBackupWarning() throws {
        let store = makeStore()
        XCTAssertTrue(store.saveGroups(sampleGroups()).didSave)

        // Block the Backups directory by replacing it with a regular file.
        let backups = support.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.removeItem(at: backups)
        try Data("blocker".utf8).write(to: backups)

        var updated = sampleGroups()
        updated[0].snippets[0].replacementText = "Changed"
        let outcome = store.saveGroups(updated)
        guard case .savedWithoutBackup = outcome else {
            return XCTFail("Expected .savedWithoutBackup, got \(outcome)")
        }
        XCTAssertNotNil(store.lastBackupWarning)

        // Restore writability and retry backup.
        try FileManager.default.removeItem(at: backups)
        let retryOutcome = store.retryRollingBackup()
        XCTAssertEqual(retryOutcome, .saved)
        XCTAssertNil(store.lastBackupWarning)
    }

    // MARK: - Multi-Provider Conflict Detection & Resolution

    func testDetectsAndResolvesDropboxSyncthingOneDriveAndGitConflicts() throws {
        let store = makeStore()
        let initial = sampleGroups()
        XCTAssertTrue(store.saveGroups(initial).didSave)

        let destination = root.appendingPathComponent("LibraryConflicts", isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: destination)
        XCTAssertTrue(migration.success, migration.message ?? "Migration failed")

        let dirStore = makeStore(at: destination, expectsExisting: true)
        let loaded = dirStore.loadGroups()
        let groupsDir = destination.appendingPathComponent(
            LibraryDirectoryFormat.groupsDirectoryName,
            isDirectory: true
        )
        let firstGroupFile = groupsDir.appendingPathComponent(
            LibraryDirectoryFormat.fileName(for: loaded[0])
        )
        let stem = firstGroupFile.deletingPathExtension().lastPathComponent

        var remoteGroup = loaded[0]
        remoteGroup.snippets.append(
            SnippetModel(title: "Remote Snippet", triggerKeyword: ":rem", replacementText: "from remote")
        )
        let encoder = LibraryDirectoryFormat.deterministicEncoder()
        let remoteData = try encoder.encode(remoteGroup)

        // Dropbox conflict sibling
        let dropboxFile = groupsDir.appendingPathComponent("\(stem) (WorkMac's conflicted copy 2026-01-01).json")
        try remoteData.write(to: dropboxFile)

        // Syncthing conflict sibling
        let syncthingFile = groupsDir.appendingPathComponent("\(stem).sync-conflict-20260101-120000-ABC.json")
        try remoteData.write(to: syncthingFile)

        // OneDrive conflict sibling
        let onedriveFile = groupsDir.appendingPathComponent("\(stem)-Copy.json")
        try remoteData.write(to: onedriveFile)

        // pendingConflicts() is the snapshot the file watcher refreshes; these stores have no
        // watcher, so ask the file system directly.
        let detected = dirStore.unresolvedConflicts()
        let sources = Set(detected.map(\.source))
        XCTAssertTrue(sources.contains(.dropbox))
        XCTAssertTrue(sources.contains(.syncthing))
        XCTAssertTrue(sources.contains(.oneDrive))

        // Secret cleanup must stay held while conflicts exist.
        _ = dirStore.reloadLibraryFromDisk()
        XCTAssertTrue(dirStore.isSecretCleanupHeld)

        // Preview diff shows the remote addition.
        let diff = dirStore.previewConflictDiff()
        XCTAssertNotNil(diff)
        XCTAssertEqual(diff?.addedCount, 1)

        // Merge resolution preserves both local and remote snippets and cleans up conflict files.
        let resolution = dirStore.resolveConflicts(keeping: .merge)
        XCTAssertTrue(resolution.didAdopt)
        XCTAssertTrue(dirStore.pendingConflicts().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropboxFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: syncthingFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: onedriveFile.path))

        let mergedSnippets = dirStore.loadGroups().flatMap(\.snippets)
        XCTAssertTrue(mergedSnippets.contains { $0.triggerKeyword == ":pr" })
        XCTAssertTrue(mergedSnippets.contains { $0.triggerKeyword == ":rem" })

        // Git merge conflict markers in a group file are detected and resolvable.
        let localJSON = try XCTUnwrap(String(bytes: try encoder.encode(loaded[0]), encoding: .utf8))
        let remoteJSON = try XCTUnwrap(String(bytes: remoteData, encoding: .utf8))
        let gitConflicted = "<<<<<<< HEAD\n\(localJSON)\n=======\n\(remoteJSON)\n>>>>>>> origin/main\n"
        try Data(gitConflicted.utf8).write(to: firstGroupFile)

        let gitConflicts = dirStore.unresolvedConflicts()
        XCTAssertTrue(gitConflicts.contains { $0.source == .git })
        let gitResolution = dirStore.resolveConflicts(keeping: .local)
        XCTAssertTrue(gitResolution.didAdopt)
        XCTAssertTrue(dirStore.pendingConflicts().isEmpty)
    }

    /// A directory library with a base snapshot and one Dropbox conflict copy of the Engineering
    /// group file that adds `:rem`. Returns the directory store and its groups folder.
    private func makePerGroupConflictWithBaseSnapshot(named name: String) throws -> (SnippetStore, URL) {
        let store = makeStore()
        XCTAssertTrue(store.saveGroups(sampleGroups()).didSave)
        let destination = root.appendingPathComponent(name, isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: destination)
        XCTAssertTrue(migration.success, migration.message ?? "Migration failed")

        let dirStore = makeStore(at: destination, expectsExisting: true)
        let loaded = dirStore.loadGroups()
        XCTAssertEqual(loaded.map(\.name), ["Engineering", "Personal"])
        XCTAssertEqual(dirStore.currentBaseSnapshot()?.groups.map(\.name), ["Engineering", "Personal"])

        let groupsDir = destination.appendingPathComponent(LibraryDirectoryFormat.groupsDirectoryName, isDirectory: true)
        let engineeringFile = groupsDir.appendingPathComponent(LibraryDirectoryFormat.fileName(for: loaded[0]))
        var remoteEngineering = loaded[0]
        remoteEngineering.snippets.append(
            SnippetModel(title: "Remote Snippet", triggerKeyword: ":rem", replacementText: "from remote")
        )
        let stem = engineeringFile.deletingPathExtension().lastPathComponent
        try LibraryDirectoryFormat.deterministicEncoder().encode(remoteEngineering)
            .write(to: groupsDir.appendingPathComponent("\(stem) (WorkMac's conflicted copy 2026-01-01).json"))
        XCTAssertEqual(dirStore.unresolvedConflicts().map(\.source), [.dropbox])
        return (dirStore, groupsDir)
    }

    private func assertEveryGroupAndSnippetSurvives(
        _ groups: [SnippetGroup],
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(groups.map(\.name), ["Engineering", "Personal"], label, file: file, line: line)
        XCTAssertEqual(
            groups.first { $0.name == "Engineering" }?.snippets.map(\.triggerKeyword),
            [":pr", ":lgtm", ":rem"],
            label, file: file, line: line
        )
        XCTAssertEqual(
            groups.first { $0.name == "Personal" }?.snippets.map(\.triggerKeyword),
            [":eml"],
            label, file: file, line: line
        )
    }

    /// A per-group conflict copy is one group, not a whole library. Merge, the three-way
    /// preview and its per-item resolution must change only that group: every other group and
    /// snippet survives in the library on disk and in the new base snapshot.
    func testMergingAPerGroupConflictKeepsEveryGroupInTheLibraryAndBaseSnapshot() throws {
        let (dirStore, _) = try makePerGroupConflictWithBaseSnapshot(named: "MergeKeepsGroups")

        let preview = try XCTUnwrap(dirStore.previewThreeWayConflictMerge())
        XCTAssertTrue(preview.hasBaseSnapshot)
        XCTAssertEqual(preview.items.map(\.triggerKeyword), [":rem"], "only the remote addition differs")
        assertEveryGroupAndSnippetSurvives(preview.mergedDocument.groups, "preview")

        let resolution = dirStore.resolveConflicts(keeping: .merge)
        guard case .adopted = resolution else {
            return XCTFail("merge left work pending: \(resolution)")
        }
        XCTAssertTrue(dirStore.pendingConflicts().isEmpty)
        assertEveryGroupAndSnippetSurvives(dirStore.loadGroups(), "cached library")
        assertEveryGroupAndSnippetSurvives(try XCTUnwrap(dirStore.currentBaseSnapshot()).groups, "base snapshot")

        dirStore.reloadFromDisk()
        assertEveryGroupAndSnippetSurvives(dirStore.loadGroups(), "library reloaded from disk")
    }

    /// Keeping the remote copy of one group, or resolving it per item, replaces that group only.
    func testRemoteAndSelectiveResolutionOfAPerGroupConflictKeepEveryOtherGroup() throws {
        let (remoteStore, _) = try makePerGroupConflictWithBaseSnapshot(named: "RemoteKeepsGroups")
        XCTAssertTrue(remoteStore.resolveConflicts(keeping: .remote).didAdopt)
        assertEveryGroupAndSnippetSurvives(remoteStore.loadGroups(), "remote")
        remoteStore.reloadFromDisk()
        assertEveryGroupAndSnippetSurvives(remoteStore.loadGroups(), "remote reloaded from disk")

        let (selectiveStore, _) = try makePerGroupConflictWithBaseSnapshot(named: "SelectiveKeepsGroups")
        let item = try XCTUnwrap(selectiveStore.previewThreeWayConflictMerge()?.items.first)
        XCTAssertTrue(selectiveStore.resolveConflicts(keeping: .selective([item.snippetID: .remote])).didAdopt)
        assertEveryGroupAndSnippetSurvives(selectiveStore.loadGroups(), "selective")
    }

    func testDistinctProviderConflictsFoldAllVersionsOnRemoteAndPreviewDiff() throws {
        let store = makeStore()
        let initial = sampleGroups()
        XCTAssertTrue(store.saveGroups(initial).didSave)

        let destination = root.appendingPathComponent("LibraryMultiRemote", isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: destination)
        XCTAssertTrue(migration.success, migration.message ?? "Migration failed")

        let dirStore = makeStore(at: destination, expectsExisting: true)
        let loaded = dirStore.loadGroups()
        let groupsDir = destination.appendingPathComponent(
            LibraryDirectoryFormat.groupsDirectoryName,
            isDirectory: true
        )
        let firstGroupFile = groupsDir.appendingPathComponent(
            LibraryDirectoryFormat.fileName(for: loaded[0])
        )
        let stem = firstGroupFile.deletingPathExtension().lastPathComponent
        let sharedID = loaded[0].snippets[0].id
        let encoder = LibraryDirectoryFormat.deterministicEncoder()

        var dropboxGroup = loaded[0]
        dropboxGroup.snippets[0].replacementText = "dropbox edit"
        dropboxGroup.snippets[0].updatedAt = Date(timeIntervalSince1970: 150)
        dropboxGroup.snippets.append(
            SnippetModel(title: "Dropbox Only", triggerKeyword: ":drop", replacementText: "from dropbox", updatedAt: Date(timeIntervalSince1970: 150))
        )
        let dropboxFile = groupsDir.appendingPathComponent("\(stem) (WorkMac's conflicted copy 2026-01-01).json")
        try encoder.encode(dropboxGroup).write(to: dropboxFile)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 150)], ofItemAtPath: dropboxFile.path)

        var syncthingGroup = loaded[0]
        syncthingGroup.snippets[0].replacementText = "syncthing newest edit"
        syncthingGroup.snippets[0].updatedAt = Date(timeIntervalSince1970: 350)
        syncthingGroup.snippets.append(
            SnippetModel(title: "Syncthing Only", triggerKeyword: ":sync", replacementText: "from syncthing", updatedAt: Date(timeIntervalSince1970: 350))
        )
        let syncthingFile = groupsDir.appendingPathComponent("\(stem).sync-conflict-20260101-120000-ABC.json")
        try encoder.encode(syncthingGroup).write(to: syncthingFile)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: syncthingFile.path)

        var onedriveGroup = loaded[0]
        onedriveGroup.snippets[0].replacementText = "onedrive middle edit"
        onedriveGroup.snippets[0].updatedAt = Date(timeIntervalSince1970: 250)
        onedriveGroup.snippets.append(
            SnippetModel(title: "OneDrive Only", triggerKeyword: ":one", replacementText: "from onedrive", updatedAt: Date(timeIntervalSince1970: 250))
        )
        let onedriveFile = groupsDir.appendingPathComponent("\(stem)-Copy.json")
        try encoder.encode(onedriveGroup).write(to: onedriveFile)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: onedriveFile.path)

        // Multi-version previewConflictDiff must include additions from all 3 provider copies.
        let diff = try XCTUnwrap(dirStore.previewConflictDiff())
        let addedTriggers = Set(diff.allChanges.filter { $0.kind == .added }.map(\.triggerKeyword))
        XCTAssertEqual(addedTriggers, [":drop", ":sync", ":one"])

        // Remote adoption folds all 3 provider copies chronologically with newest-updatedAt precedence.
        let resolution = dirStore.resolveConflicts(keeping: .remote)
        XCTAssertTrue(resolution.didAdopt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropboxFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: syncthingFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: onedriveFile.path))

        let adoptedSnippets = dirStore.loadGroups().flatMap(\.snippets)
        XCTAssertTrue(adoptedSnippets.contains { $0.triggerKeyword == ":drop" })
        XCTAssertTrue(adoptedSnippets.contains { $0.triggerKeyword == ":sync" })
        XCTAssertTrue(adoptedSnippets.contains { $0.triggerKeyword == ":one" })
        XCTAssertEqual(adoptedSnippets.first(where: { $0.id == sharedID })?.replacementText, "syncthing newest edit")
    }

    func testMonolithicProviderConflictsFoldOnRemoteAndFailClosedOnCorruptCopy() throws {
        let store = makeStore()
        let groupID = UUID()
        let localGroups = [SnippetGroup(id: groupID, name: "Engineering", snippets: [
            SnippetModel(title: "Local", triggerKeyword: ":local", replacementText: "local only", updatedAt: Date(timeIntervalSince1970: 100))
        ])]
        XCTAssertTrue(store.saveGroups(localGroups).didSave)
        let originalBytes = try Data(contentsOf: file)

        let encoder = JSONEncoder()
        let dropboxFile = support.appendingPathComponent("snippets (MacA's conflicted copy 2026-01-01).json")
        let syncthingFile = support.appendingPathComponent("snippets.sync-conflict-20260101-120000-XYZ.json")
        let onedriveFile = support.appendingPathComponent("snippets-Copy.json")
        let corruptFile = support.appendingPathComponent("snippets (Broken's conflicted copy 2026-01-02).json")

        try encoder.encode(SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Engineering", snippets: [
                SnippetModel(title: "Dropbox", triggerKeyword: ":drop", replacementText: "d", updatedAt: Date(timeIntervalSince1970: 150))
            ])
        ])).write(to: dropboxFile)
        try encoder.encode(SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Engineering", snippets: [
                SnippetModel(title: "Syncthing", triggerKeyword: ":sync", replacementText: "s", updatedAt: Date(timeIntervalSince1970: 200))
            ])
        ])).write(to: syncthingFile)
        try encoder.encode(SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Engineering", snippets: [
                SnippetModel(title: "OneDrive", triggerKeyword: ":one", replacementText: "o", updatedAt: Date(timeIntervalSince1970: 250))
            ])
        ])).write(to: onedriveFile)
        try Data("{\"schemaVersion\":999,\"groups\":[]}".utf8).write(to: corruptFile)

        // Any undecodable or future-schema conflict copy must abort preview and resolution before touching disk.
        XCTAssertNil(store.previewConflictDiff())
        for choice in [SnippetStore.ConflictChoice.merge, .remote] {
            let failed = store.resolveConflicts(keeping: choice)
            guard case .adoptionFailed = failed else {
                return XCTFail("Expected .adoptionFailed for \(choice), got \(failed)")
            }
            XCTAssertEqual(try Data(contentsOf: file), originalBytes)
            XCTAssertTrue(FileManager.default.fileExists(atPath: dropboxFile.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: syncthingFile.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: onedriveFile.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: corruptFile.path))
        }

        // Removing the future-schema file allows all three distinct provider copies to fold on .remote.
        try FileManager.default.removeItem(at: corruptFile)
        let preview = try XCTUnwrap(store.previewConflictDiff())
        XCTAssertEqual(Set(preview.allChanges.filter { $0.kind == .added }.map(\.triggerKeyword)), [":drop", ":sync", ":one"])

        let resolution = store.resolveConflicts(keeping: .remote)
        XCTAssertTrue(resolution.didAdopt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropboxFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: syncthingFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: onedriveFile.path))

        let adoptedTriggers = Set(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(adoptedTriggers, [":drop", ":sync", ":one"])
    }

    // MARK: - LibraryDiff & Secret Masking

    func testLibraryDiffComputesChangesAndMasksSecrets() {
        let baseSecret = SnippetModel(
            title: "Prod Key",
            triggerKeyword: "",
            replacementText: "should-never-appear-1",
            isSecret: true
        )
        var updatedSecret = baseSecret
        updatedSecret.title = "Prod Key Rotated"
        updatedSecret.replacementText = "should-never-appear-2"

        let baseline = [SnippetGroup(name: "Vault", snippets: [baseSecret])]
        let candidate = [SnippetGroup(name: "Vault", snippets: [updatedSecret])]

        let diff = LibraryDiff.compute(from: baseline, to: candidate)
        XCTAssertEqual(diff.modifiedCount, 1)
        let change = diff.allChanges.first
        XCTAssertEqual(change?.isSecret, true)
        XCTAssertEqual(change?.beforeSummary, baseSecret.maskedReplacement)
        XCTAssertEqual(change?.afterSummary, baseSecret.maskedReplacement)
        XCTAssertFalse(change?.beforeSummary?.contains("should-never-appear") ?? false)
        XCTAssertFalse(change?.afterSummary?.contains("should-never-appear") ?? false)
    }

    // MARK: - Layout detection and concurrent sync safety

    func testIsDirectoryLibraryRequiresAnExistingDirectoryLayout() throws {
        let fm = FileManager.default
        let missing = root.appendingPathComponent("NotThereYet", isDirectory: false)
        XCTAssertFalse(LibraryDirectoryFormat.isDirectoryLibrary(at: missing),
                       "A missing or evicted location is not a directory library")

        let laidOut = root.appendingPathComponent("Laid Out", isDirectory: true)
        try fm.createDirectory(at: laidOut, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: LibraryDirectoryFormat.manifestURL(in: laidOut))
        XCTAssertTrue(LibraryDirectoryFormat.isDirectoryLibrary(at: laidOut))

        let emptyPackage = root.appendingPathComponent("EmptyLibrary.devtype", isDirectory: true)
        try fm.createDirectory(at: emptyPackage, withIntermediateDirectories: true)
        XCTAssertFalse(LibraryDirectoryFormat.isDirectoryLibrary(at: emptyPackage),
                       "An empty .devtype package defaults to monolithic snippets.json")

        let package = root.appendingPathComponent("Library.devtype", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: LibraryDirectoryFormat.manifestURL(in: package))
        XCTAssertTrue(LibraryDirectoryFormat.isDirectoryLibrary(at: package),
                      "A .devtype package with manifest.json uses the per-group layout")

        let unrelated = root.appendingPathComponent("Unrelated", isDirectory: true)
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: unrelated.appendingPathComponent("notes.txt"))
        XCTAssertFalse(LibraryDirectoryFormat.isDirectoryLibrary(at: unrelated))

        let empty = root.appendingPathComponent("Empty", isDirectory: true)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertTrue(LibraryDirectoryFormat.isDirectoryLibrary(at: empty),
                      "A fresh empty folder chosen for directory storage is adopted")
    }

    func testDifferentialWriteKeepsAGroupFileAnotherMacAddedConcurrently() throws {
        let dir = root.appendingPathComponent("Concurrent", isDirectory: true)
        let groups = sampleGroups()
        let first = try LibraryDirectoryFormat.writeDirectory(
            at: dir,
            document: SnippetDocument(groups: groups)
        )

        // Another Mac syncs in a brand-new group file DevType has never seen.
        let foreign = SnippetGroup(name: "From Laptop", snippets: [
            SnippetModel(title: "Remote", triggerKeyword: ":lap", replacementText: "added elsewhere")
        ])
        let foreignName = LibraryDirectoryFormat.fileName(for: foreign)
        let foreignURL = LibraryDirectoryFormat.groupsDirectoryURL(in: dir).appendingPathComponent(foreignName)
        try LibraryDirectoryFormat.deterministicEncoder().encode(foreign).write(to: foreignURL)

        // This Mac deletes one of its own groups and saves.
        let removedGroup = groups[1]
        let second = try LibraryDirectoryFormat.writeDirectory(
            at: dir,
            document: SnippetDocument(groups: [groups[0]]),
            previousDigests: first.fileDigests
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignURL.path),
                      "A group file DevType did not write must survive a differential save")
        let removedName = "\(LibraryDirectoryFormat.groupsDirectoryName)/\(LibraryDirectoryFormat.fileName(for: removedGroup))"
        XCTAssertEqual(second.removedRelativePaths, [removedName],
                       "The group this Mac deleted, unchanged on disk, is still removed")

        let reread = LibraryDirectoryFormat.readDirectory(at: dir)
        XCTAssertTrue(reread.document?.groups.contains { $0.id == foreign.id } ?? false,
                      "The concurrently added group is read back on the next load")
    }

    // MARK: - Typed LibraryLocation & Unified Migration Coordinator

    func testLibraryLocationResolvesAllThreeLayoutsAccurately() throws {
        let fm = FileManager.default

        // 1. Monolithic JSON file
        let looseDir = root.appendingPathComponent("LooseSync", isDirectory: true)
        try fm.createDirectory(at: looseDir, withIntermediateDirectories: true)
        let looseFile = looseDir.appendingPathComponent("snippets.json")
        let monoLocation = LibraryLocation.resolve(from: looseFile)
        XCTAssertEqual(monoLocation, .monolithicFile(looseFile))
        XCTAssertEqual(monoLocation.storageURL, looseFile)
        XCTAssertEqual(monoLocation.rootDirectory.standardizedFileURL, looseDir.standardizedFileURL)
        XCTAssertEqual(
            monoLocation.imagesDirectory.standardizedFileURL,
            looseDir.appendingPathComponent("Images", isDirectory: true).standardizedFileURL
        )
        XCTAssertNil(monoLocation.packageURL)
        XCTAssertEqual(monoLocation.persistedPath, looseFile.path)
        XCTAssertFalse(monoLocation.isDirectory)
        XCTAssertFalse(monoLocation.isPackage)

        // 2. .devtype package (resolved from both package URL and inner snippets.json URL)
        let pkgParent = root.appendingPathComponent("PackageParent", isDirectory: true)
        try fm.createDirectory(at: pkgParent, withIntermediateDirectories: true)
        let pkgURL = LibraryPackage.packageURL(in: pkgParent)
        try LibraryPackage.ensurePackageStructure(at: pkgURL)
        let pkgSnippets = LibraryPackage.snippetsFileURL(in: pkgURL)

        let fromPkg = LibraryLocation.resolve(from: pkgURL)
        let fromInnerFile = LibraryLocation.resolve(from: pkgSnippets)
        XCTAssertEqual(fromPkg, .package(packageURL: pkgURL))
        XCTAssertEqual(fromInnerFile, .package(packageURL: pkgURL))
        XCTAssertEqual(fromPkg.storageURL.standardizedFileURL, pkgSnippets.standardizedFileURL)
        XCTAssertEqual(fromPkg.rootDirectory.standardizedFileURL, pkgURL.standardizedFileURL)
        XCTAssertEqual(
            fromPkg.imagesDirectory.standardizedFileURL,
            LibraryPackage.imagesDirectoryURL(in: pkgURL).standardizedFileURL
        )
        XCTAssertEqual(fromPkg.packageURL?.standardizedFileURL, pkgURL.standardizedFileURL)
        XCTAssertEqual(fromPkg.persistedPath, pkgSnippets.path)
        XCTAssertFalse(fromPkg.isDirectory)
        XCTAssertTrue(fromPkg.isPackage)

        // 3. Per-group directory library
        let dirLib = root.appendingPathComponent("PerGroupLib", isDirectory: true)
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: dirLib,
            document: SnippetDocument(groups: sampleGroups())
        )
        let dirLocation = LibraryLocation.resolve(from: dirLib)
        XCTAssertEqual(dirLocation, .directory(dirLib))
        XCTAssertEqual(dirLocation.storageURL.standardizedFileURL, dirLib.standardizedFileURL)
        XCTAssertEqual(dirLocation.rootDirectory.standardizedFileURL, dirLib.standardizedFileURL)
        XCTAssertEqual(
            dirLocation.imagesDirectory.standardizedFileURL,
            dirLib.appendingPathComponent("Images", isDirectory: true).standardizedFileURL
        )
        XCTAssertNil(dirLocation.packageURL)
        XCTAssertEqual(dirLocation.persistedPath, dirLib.path)
        XCTAssertTrue(dirLocation.isDirectory)
        XCTAssertFalse(dirLocation.isPackage)
    }

    func testDirectoryLibraryStartupAndImageAdoptionUseLibraryDirInsteadOfParent() throws {
        let dirLib = root.appendingPathComponent("SyncedDirLib", isDirectory: true)
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: dirLib,
            document: SnippetDocument(groups: sampleGroups())
        )
        defaults.set(dirLib.path, forKey: SnippetStore.DeviceStateKey.storeLocationPath)

        let resolved = SnippetStore.resolveLocation(environment: [:], defaults: defaults)
        XCTAssertTrue(resolved.expectsExistingLibrary)
        XCTAssertEqual(resolved.libraryLocation, .directory(dirLib))
        XCTAssertEqual(resolved.fileURL.standardizedFileURL, dirLib.standardizedFileURL)

        let store = SnippetStore(
            location: resolved,
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )
        XCTAssertEqual(store.activeLibraryLocation, .directory(dirLib))
        XCTAssertEqual(
            SnippetStore.activeLibraryDirectory?.standardizedFileURL,
            dirLib.standardizedFileURL,
            "Startup on a directory library must point activeLibraryDirectory at the library folder, not its parent"
        )

        let expectedImagesDir = dirLib.appendingPathComponent("Images", isDirectory: true)
        let isolatedImageStore = ImageAttachmentStore(adoptedDirectory: support.appendingPathComponent("Images", isDirectory: true))
        isolatedImageStore.adoptLibraryLocation(dirLib, migrate: false)
        XCTAssertEqual(
            isolatedImageStore.imagesDirectory.standardizedFileURL,
            expectedImagesDir.standardizedFileURL,
            "Raw-URL adoptLibraryLocation must resolve directory libraries to <libraryDir>/Images"
        )

        let typedImageStore = ImageAttachmentStore(adoptedDirectory: support.appendingPathComponent("Images", isDirectory: true))
        typedImageStore.adoptLibraryLocation(.directory(dirLib), migrate: false)
        XCTAssertEqual(
            typedImageStore.imagesDirectory.standardizedFileURL,
            expectedImagesDir.standardizedFileURL
        )
    }

    func testMigrateDefaultLocalLibraryPersistsPathCopiesImagesAndReopensOnRelaunch() throws {
        let fm = FileManager.default
        let sourceImages = support.appendingPathComponent("Images", isDirectory: true)
        try fm.createDirectory(at: sourceImages, withIntermediateDirectories: true)
        let imagePayload = Data("png-attachment-bytes".utf8)
        try imagePayload.write(to: sourceImages.appendingPathComponent("badge.png"))

        let store = makeStore(expectsExisting: false)
        var groups = sampleGroups()
        groups[0].snippets.append(
            SnippetModel(title: "Badge", triggerKeyword: ":badge", replacementText: "", imagePath: "badge.png")
        )
        XCTAssertTrue(store.saveGroups(groups).didSave)
        let originalBytes = try Data(contentsOf: file)

        let imageStore = ImageAttachmentStore(adoptedDirectory: sourceImages)
        let targetDir = root.appendingPathComponent("MigratedDirLib", isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: targetDir, imageStore: imageStore)

        XCTAssertTrue(migration.success, migration.message ?? "Migration failed")
        XCTAssertEqual(migration.directoryURL?.standardizedFileURL, targetDir.standardizedFileURL)
        XCTAssertNotNil(migration.preMigrationBackupURL)
        XCTAssertEqual(try Data(contentsOf: file), originalBytes, "Original snippets.json must remain intact")
        XCTAssertTrue(store.isUsingConfiguredLocation, "Migrated default library must set expectsExistingLibrary")
        XCTAssertEqual(store.activeLibraryLocation, .directory(targetDir))
        XCTAssertEqual(
            SnippetStore.activeLibraryDirectory?.standardizedFileURL,
            targetDir.standardizedFileURL
        )
        XCTAssertEqual(
            defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath),
            targetDir.path,
            "Migrating a default local library must persist targetDir.path for relaunch"
        )

        let targetImages = targetDir.appendingPathComponent("Images", isDirectory: true)
        XCTAssertEqual(
            imageStore.imagesDirectory.standardizedFileURL,
            targetImages.standardizedFileURL,
            "ImageAttachmentStore must adopt <targetDir>/Images after migration"
        )
        XCTAssertEqual(
            try Data(contentsOf: targetImages.appendingPathComponent("badge.png")),
            imagePayload
        )

        // Relaunch via resolveLocation(defaults:) must reopen the directory library.
        let relaunchedLocation = SnippetStore.resolveLocation(environment: [:], defaults: defaults)
        XCTAssertTrue(relaunchedLocation.expectsExistingLibrary)
        XCTAssertEqual(relaunchedLocation.libraryLocation, .directory(targetDir))
        let relaunchedStore = SnippetStore(
            location: relaunchedLocation,
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )
        XCTAssertEqual(relaunchedStore.layoutMode, .directory)
        XCTAssertTrue(relaunchedStore.loadGroups().flatMap(\.snippets).contains { $0.triggerKeyword == ":badge" })
    }

    func testLinkSaveAsAndStopSyncingDirectoryLibraryPreservesImagesInExpectedLocations() throws {
        let fm = FileManager.default
        let syncedDir = root.appendingPathComponent("CloudDirLib", isDirectory: true)
        let syncedGroups = [
            SnippetGroup(name: "Docs", snippets: [
                SnippetModel(title: "Diagram", triggerKeyword: ":diag", replacementText: "", imagePath: "diagram.png")
            ])
        ]
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: syncedDir,
            document: SnippetDocument(groups: syncedGroups)
        )
        let syncedImages = syncedDir.appendingPathComponent("Images", isDirectory: true)
        try fm.createDirectory(at: syncedImages, withIntermediateDirectories: true)
        let diagramPayload = Data("diagram-bytes".utf8)
        try diagramPayload.write(to: syncedImages.appendingPathComponent("diagram.png"))

        let store = makeStore(expectsExisting: false)
        XCTAssertTrue(store.saveGroups(sampleGroups()).didSave)
        let imageStore = ImageAttachmentStore(
            adoptedDirectory: support.appendingPathComponent("Images", isDirectory: true)
        )

        // 1. Link the directory library
        let linkDone = expectation(description: "link directory library")
        var linkResult: SnippetStore.RelocationResult?
        store.linkToSnippetsAsync(at: syncedDir, imageStore: imageStore) { result in
            linkResult = result
            linkDone.fulfill()
        }
        wait(for: [linkDone], timeout: 5.0)

        let linked = try XCTUnwrap(linkResult)
        XCTAssertTrue(linked.success, linked.message ?? "Link failed")
        XCTAssertEqual(store.activeLibraryLocation, .directory(syncedDir))
        XCTAssertEqual(
            SnippetStore.activeLibraryDirectory?.standardizedFileURL,
            syncedDir.standardizedFileURL
        )
        XCTAssertEqual(
            imageStore.imagesDirectory.standardizedFileURL,
            syncedImages.standardizedFileURL
        )
        XCTAssertEqual(
            defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath),
            syncedDir.path
        )

        // 2. Save As from active directory library into a .devtype package
        let pkgParent = root.appendingPathComponent("CloudPackages", isDirectory: true)
        try fm.createDirectory(at: pkgParent, withIntermediateDirectories: true)
        let saveAsDone = expectation(description: "save directory library as package")
        var saveAsResult: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(toDirectory: pkgParent, imageStore: imageStore) { result in
            saveAsResult = result
            saveAsDone.fulfill()
        }
        wait(for: [saveAsDone], timeout: 5.0)

        let savedAs = try XCTUnwrap(saveAsResult)
        XCTAssertTrue(savedAs.success, savedAs.message ?? "Save As failed")
        let expectedPkg = LibraryPackage.packageURL(in: pkgParent)
        let expectedPkgImages = LibraryPackage.imagesDirectoryURL(in: expectedPkg)
        XCTAssertEqual(store.activeLibraryLocation, .package(packageURL: expectedPkg))
        XCTAssertEqual(
            imageStore.imagesDirectory.standardizedFileURL,
            expectedPkgImages.standardizedFileURL
        )
        XCTAssertEqual(
            try Data(contentsOf: expectedPkgImages.appendingPathComponent("diagram.png")),
            diagramPayload
        )

        // 3. Re-link to the directory library, then Stop Syncing back to local default
        let relinkDone = expectation(description: "relink directory library")
        store.linkToSnippetsAsync(at: syncedDir, imageStore: imageStore) { _ in
            relinkDone.fulfill()
        }
        wait(for: [relinkDone], timeout: 5.0)

        let stopDone = expectation(description: "stop syncing directory library")
        var stopResult: SnippetStore.RelocationResult?
        store.stopSyncingAsync(imageStore: imageStore) { result in
            stopResult = result
            stopDone.fulfill()
        }
        wait(for: [stopDone], timeout: 5.0)

        let stopped = try XCTUnwrap(stopResult)
        XCTAssertTrue(stopped.success, stopped.message ?? "Stop Syncing failed")
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
        let localImages = support.appendingPathComponent("Images", isDirectory: true)
        XCTAssertEqual(
            imageStore.imagesDirectory.standardizedFileURL,
            localImages.standardizedFileURL
        )
        XCTAssertEqual(
            try Data(contentsOf: localImages.appendingPathComponent("diagram.png")),
            diagramPayload
        )
    }

    func testMigrateToDirectoryLibraryRollsBackStagedImagesOnStagingOrVerificationFailure() throws {
        let fm = FileManager.default
        let sourceImages = support.appendingPathComponent("Images", isDirectory: true)
        try fm.createDirectory(at: sourceImages, withIntermediateDirectories: true)
        try Data("first-img".utf8).write(to: sourceImages.appendingPathComponent("a.png"))
        try Data("second-img".utf8).write(to: sourceImages.appendingPathComponent("b.png"))

        let store = makeStore(expectsExisting: false)
        XCTAssertTrue(store.saveGroups(sampleGroups()).didSave)
        let originalData = try Data(contentsOf: file)
        let imageStore = ImageAttachmentStore(adoptedDirectory: sourceImages)

        enum StagingFailure: Error { case diskFull }

        // A. Rollback when staging an image fails mid-copy
        let stagingFailDir = root.appendingPathComponent("StageFailLib", isDirectory: true)
        let stagingFailure = store.migrateToDirectoryLibrary(
            at: stagingFailDir,
            imageStore: imageStore,
            imageStager: { src, dst in
                if src.lastPathComponent == "b.png" {
                    throw StagingFailure.diskFull
                }
                try fm.copyItem(at: src, to: dst)
            }
        )
        XCTAssertFalse(stagingFailure.success)
        XCTAssertNil(stagingFailure.directoryURL)
        XCTAssertFalse(
            fm.fileExists(atPath: stagingFailDir.appendingPathComponent("Images/a.png").path),
            "Partially staged images must be rolled back on copy failure"
        )
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
        XCTAssertEqual(store.layoutMode, .monolithicFile)
        XCTAssertEqual(imageStore.imagesDirectory.standardizedFileURL, sourceImages.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: file), originalData)

        // B. Rollback when directory read-back verification fails
        let verifyFailDir = root.appendingPathComponent("VerifyFailLib", isDirectory: true)
        let verifyFailure = store.migrateToDirectoryLibrary(
            at: verifyFailDir,
            imageStore: imageStore,
            verifyDirectory: { _, _ in false }
        )
        XCTAssertFalse(verifyFailure.success)
        XCTAssertNil(verifyFailure.directoryURL)
        XCTAssertFalse(
            fm.fileExists(atPath: verifyFailDir.appendingPathComponent("Images/a.png").path),
            "Staged target images must be rolled back when directory verification fails"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: verifyFailDir.appendingPathComponent("Images/b.png").path)
        )
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
        XCTAssertEqual(store.layoutMode, .monolithicFile)
        XCTAssertEqual(imageStore.imagesDirectory.standardizedFileURL, sourceImages.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: file), originalData)
    }

    /// Builds before #337 pointed the active-library directory of a per-group directory library at
    /// its parent, so the images of an existing directory library live in `<parent>/Images`. After
    /// upgrade the library must keep finding them there until it has its own `Images/` folder.
    func testExistingDirectoryLibraryKeepsItsImagesBesideTheDirectoryAfterUpgrade() throws {
        let fm = FileManager.default
        let cloud = root.appendingPathComponent("Cloud", isDirectory: true)
        let dirLib = cloud.appendingPathComponent("DevTypeLibrary", isDirectory: true)
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: dirLib,
            document: SnippetDocument(groups: sampleGroups())
        )
        let legacyImages = cloud.appendingPathComponent("Images", isDirectory: true)
        try fm.createDirectory(at: legacyImages, withIntermediateDirectories: true)
        let payload = Data([0x89, 0x50, 0x4E, 0x47])
        try payload.write(to: legacyImages.appendingPathComponent("legacy.png"))
        defaults.set(dirLib.path, forKey: SnippetStore.DeviceStateKey.storeLocationPath)

        XCTAssertEqual(
            LibraryLocation.directory(dirLib).effectiveImagesDirectory.standardizedFileURL,
            legacyImages.standardizedFileURL
        )

        let store = SnippetStore(
            location: SnippetStore.resolveLocation(environment: [:], defaults: defaults),
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )
        XCTAssertEqual(store.activeLibraryLocation, .directory(dirLib))
        // Startup: a store following the active library resolves to the pre-#337 folder.
        let following = ImageAttachmentStore()
        XCTAssertEqual(following.imagesDirectory.standardizedFileURL, legacyImages.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: following.url(forImagePath: "legacy.png")), payload)

        // Link / relocation commit adopts the same folder.
        let adopting = ImageAttachmentStore(adoptedDirectory: support.appendingPathComponent("Images", isDirectory: true))
        adopting.adoptLibraryLocation(.directory(dirLib), migrate: false)
        XCTAssertEqual(adopting.imagesDirectory.standardizedFileURL, legacyImages.standardizedFileURL)

        // Once the library has its own Images/ folder, that one wins.
        let ownImages = dirLib.appendingPathComponent("Images", isDirectory: true)
        try fm.createDirectory(at: ownImages, withIntermediateDirectories: true)
        XCTAssertEqual(
            LibraryLocation.directory(dirLib).effectiveImagesDirectory.standardizedFileURL,
            ownImages.standardizedFileURL
        )
        XCTAssertEqual(ImageAttachmentStore().imagesDirectory.standardizedFileURL, ownImages.standardizedFileURL)
    }
}
