import AppKit
import XCTest
@testable import ExpanderEngine

/// Policy-driven safety backups for destructive mutations, backup-aware deferred image GC,
/// and non-blocking backup warning reporting.
final class LibraryMutationPolicyAndImageGCTests: XCTestCase {

    private var root: URL!
    private var support: URL!
    private var file: URL!
    private var imagesDir: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-policy-gc-\(UUID().uuidString)", isDirectory: true)
        support = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        file = support.appendingPathComponent("snippets.json")
        imagesDir = support.appendingPathComponent("Images", isDirectory: true)
        // The deferred sweep runs against `.shared`; make it follow this test's library.
        ImageAttachmentStore.shared.forgetAdoptedLibraryLocationForTesting()
        defaultsSuite = "devtype.policy.gc.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: defaultsSuite)
        if let walker = FileManager.default.enumerator(atPath: root.path) {
            for case let relative as String in walker {
                try? FilePermissions.setPOSIX(root.appendingPathComponent(relative), 0o700)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() -> SnippetStore {
        SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )
    }

    private func makeImageStore() -> ImageAttachmentStore {
        ImageAttachmentStore(directory: imagesDir)
    }

    private func makeTestPNGData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 2,
            pixelsHigh: 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func blockBackupsDirectory() throws {
        let backups = support.appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.removeItem(at: backups)
        try Data("not a directory".utf8).write(to: backups)
    }

    private func snippet(_ trigger: String, imagePath: String = "") -> SnippetModel {
        SnippetModel(
            title: trigger,
            triggerKeyword: trigger,
            replacementText: "body-\(trigger)",
            imagePath: imagePath
        )
    }

    // MARK: - Policy-driven backup escalation

    func testDeletingAGroupEscalatesToPreBulkDeleteAndFailsClosedWhenBackupsFail() throws {
        let store = makeStore()
        let keepGroup = SnippetGroup(name: "Keep", snippets: [snippet(":keep")])
        let dropGroup = SnippetGroup(name: "Drop", snippets: [snippet(":drop")])
        XCTAssertTrue(store.saveGroups([keepGroup, dropGroup]).didSave)
        let bytesBefore = try Data(contentsOf: file)

        // When backups are blocked, deleting a group must fail closed and leave snippets.json untouched.
        try blockBackupsDirectory()
        let refused = store.mutateGroups { groups in
            groups.removeAll { $0.id == dropGroup.id }
            return true
        }
        guard case .refused(.failed) = refused else {
            return XCTFail("Expected .refused(.failed) when Backups is blocked, got \(refused)")
        }
        XCTAssertEqual(try Data(contentsOf: file), bytesBefore)
        XCTAssertEqual(store.loadGroups().map(\.name), ["Keep", "Drop"])

        // Restore backups directory and verify deleting the group writes a .preBulkDelete backup.
        let backups = support.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.removeItem(at: backups)
        let committed = store.mutateGroups { groups in
            groups.removeAll { $0.id == dropGroup.id }
            return true
        }
        guard case .saved = committed else {
            return XCTFail("Expected .saved once Backups is writable, got \(committed)")
        }
        let newest = try XCTUnwrap(store.backups.entries().first)
        XCTAssertEqual(newest.kind, .preBulkDelete)
        XCTAssertEqual(try Data(contentsOf: newest.url), bytesBefore)
    }

    func testDeletingMultipleSnippetsEscalatesToPreBulkDeleteAndFailsClosed() throws {
        let store = makeStore()
        let group = SnippetGroup(name: "Work", snippets: [snippet(":a"), snippet(":b"), snippet(":c")])
        XCTAssertTrue(store.saveGroups([group]).didSave)
        let bytesBefore = try Data(contentsOf: file)

        try blockBackupsDirectory()
        let refused = store.mutateGroups { groups in
            groups[0].snippets = [groups[0].snippets[0]]
            return true
        }
        guard case .refused(.failed) = refused else {
            return XCTFail("Expected bulk snippet deletion to fail closed, got \(refused)")
        }
        XCTAssertEqual(try Data(contentsOf: file), bytesBefore)
        XCTAssertEqual(store.loadSnippets().count, 3)

        try FileManager.default.removeItem(at: support.appendingPathComponent("Backups"))
        let committed = store.mutateGroups { groups in
            groups[0].snippets = [groups[0].snippets[0]]
            return true
        }
        guard case .saved = committed else {
            return XCTFail("Expected bulk snippet deletion to save, got \(committed)")
        }
        XCTAssertEqual(store.backups.entries().first?.kind, .preBulkDelete)
    }

    func testResetToDefaultsEscalatesToPreResetAndFailsClosedWhenBackupsFail() throws {
        let store = makeStore()
        let custom = SnippetGroup(name: "Custom", snippets: [snippet(":custom")])
        XCTAssertTrue(store.saveGroups([custom]).didSave)
        let bytesBefore = try Data(contentsOf: file)

        try blockBackupsDirectory()
        let refused = store.resetToDefaults()
        guard case .refused(.failed) = refused else {
            return XCTFail("Expected resetToDefaults to fail closed, got \(refused)")
        }
        XCTAssertEqual(try Data(contentsOf: file), bytesBefore)
        XCTAssertEqual(store.loadGroups().map(\.name), ["Custom"])

        try FileManager.default.removeItem(at: support.appendingPathComponent("Backups"))
        let committed = store.resetToDefaults()
        guard case .saved = committed else {
            return XCTFail("Expected resetToDefaults to succeed, got \(committed)")
        }
        let newest = try XCTUnwrap(store.backups.entries().first)
        XCTAssertEqual(newest.kind, .preReset)
        XCTAssertEqual(try Data(contentsOf: newest.url), bytesBefore)
    }

    func testReplaceGroupImportEscalatesToPreReplaceImportAndFailsClosedWhenBackupsFail() throws {
        let store = makeStore()
        let existing = SnippetGroup(name: "Team", snippets: [snippet(":old")])
        XCTAssertTrue(store.saveGroups([existing]).didSave)
        let bytesBefore = try Data(contentsOf: file)

        let incoming = [SnippetGroup(name: "Team", snippets: [snippet(":new")])]
        try blockBackupsDirectory()
        let refused = store.importGroups(incoming, mode: .replaceGroup)
        XCTAssertFalse(refused.outcome.didSave, "replaceGroup import must fail closed when backup fails")
        XCTAssertEqual(try Data(contentsOf: file), bytesBefore)
        XCTAssertEqual(store.loadSnippets().map(\.triggerKeyword), [":old"])

        try FileManager.default.removeItem(at: support.appendingPathComponent("Backups"))
        let committed = store.importGroups(incoming, mode: .replaceGroup)
        XCTAssertTrue(committed.outcome.didSave)
        let newest = try XCTUnwrap(store.backups.entries().first)
        XCTAssertEqual(newest.kind, .preReplaceImport)
        XCTAssertEqual(try Data(contentsOf: newest.url), bytesBefore)
    }

    func testMergeImportUpdatingExistingSnippetsEscalatesToPreMergeImportAndFailsClosedWhenBackupsFail() throws {
        let store = makeStore()
        let existing = SnippetGroup(name: "Team", snippets: [snippet(":shared"), snippet(":local")])
        XCTAssertTrue(store.saveGroups([existing]).didSave)
        let bytesBefore = try Data(contentsOf: file)

        let incoming = [
            SnippetGroup(
                name: "Team",
                snippets: [
                    SnippetModel(title: ":shared", triggerKeyword: ":shared", replacementText: "updated-body")
                ]
            )
        ]
        try blockBackupsDirectory()
        let refused = store.importGroups(incoming, mode: .merge)
        XCTAssertFalse(refused.outcome.didSave, "merge import updating existing snippets must fail closed when backup fails")
        XCTAssertEqual(try Data(contentsOf: file), bytesBefore)
        XCTAssertEqual(store.loadSnippets().first { $0.triggerKeyword == ":shared" }?.replacementText, "body-:shared")

        try FileManager.default.removeItem(at: support.appendingPathComponent("Backups"))
        let committed = store.importGroups(incoming, mode: .merge)
        XCTAssertEqual(committed.outcome, .saved)
        XCTAssertEqual(committed.snippetsUpdated, 1)
        let newest = try XCTUnwrap(store.backups.entries().first)
        XCTAssertEqual(newest.kind, .preMergeImport)
        XCTAssertEqual(try Data(contentsOf: newest.url), bytesBefore)
        XCTAssertEqual(store.loadSnippets().first { $0.triggerKeyword == ":shared" }?.replacementText, "updated-body")
    }

    func testMergeImportOverOversizedLibraryWritesPreMergeImportBackupInsteadOfSavedWithoutBackup() throws {
        // A single library file over the read bound is refused before it is written (see
        // SnippetStoreWriteBoundTests), and the rolling-backup bound is that same read bound. The
        // library whose backup is still too big for a rolling copy is a per-group directory: each
        // group file is under the per-file bound, while the whole-library backup envelope is not.
        let seed = makeStore()
        XCTAssertEqual(seed.saveGroups([SnippetGroup(name: "Team", snippets: [])]), .saved)
        let directory = support.appendingPathComponent("Library", isDirectory: true)
        let migration = seed.migrateToDirectoryLibrary(at: directory)
        guard migration.success else { return XCTFail(migration.message ?? "migration failed") }
        let store = SnippetStore(
            location: .init(fileURL: directory, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )

        let half = LibraryBackupStore.maximumBackupBytes / 2 + 1_024
        let groups = [
            SnippetGroup(name: "Team", snippets: [
                SnippetModel(title: ":big", triggerKeyword: ":big", replacementText: String(repeating: "x", count: half))
            ]),
            SnippetGroup(name: "Other", snippets: [
                SnippetModel(title: ":other", triggerKeyword: ":other", replacementText: String(repeating: "y", count: half))
            ])
        ]
        XCTAssertEqual(store.saveGroups(groups), .saved)
        let bytesBefore = try SnippetStore.encodeLibrary(store.loadGroups())
        XCTAssertGreaterThan(bytesBefore.count, LibraryBackupStore.maximumBackupBytes)

        let incoming = [
            SnippetGroup(
                name: "Team",
                snippets: [
                    SnippetModel(title: ":big", triggerKeyword: ":big", replacementText: "updated-big")
                ]
            )
        ]
        let committed = store.importGroups(incoming, mode: .merge)
        XCTAssertEqual(committed.outcome, .saved)
        XCTAssertEqual(committed.snippetsUpdated, 1)
        let newest = try XCTUnwrap(store.backups.entries().first)
        XCTAssertEqual(newest.kind, .preMergeImport)
        let backup = try Data(contentsOf: newest.url)
        XCTAssertGreaterThan(backup.count, LibraryBackupStore.maximumBackupBytes)
        XCTAssertEqual(backup, bytesBefore, "the safety backup must be the pre-merge library, byte for byte")
        let restored = try SnippetStore.decodeDocument(from: backup)
        XCTAssertEqual(restored.groups.map(\.name), ["Team", "Other"])
        XCTAssertEqual(
            restored.groups.first?.snippets.first?.replacementText.count, half,
            "the safety backup must hold the library as it was before the merge"
        )
        XCTAssertEqual(store.loadSnippets().first { $0.triggerKeyword == ":big" }?.replacementText, "updated-big")
    }

    func testAdditiveOrUnchangedMergeImportStaysOnRollingBackups() throws {
        let store = makeStore()
        let existing = SnippetGroup(name: "Team", snippets: [snippet(":existing")])
        XCTAssertTrue(store.saveGroups([existing]).didSave)

        let additive = store.importGroups([SnippetGroup(name: "Team", snippets: [snippet(":added")])], mode: .merge)
        XCTAssertEqual(additive.outcome, .saved)
        XCTAssertEqual(additive.snippetsAdded, 1)
        XCTAssertEqual(additive.snippetsUpdated, 0)
        XCTAssertEqual(store.backups.entries().first?.kind, .save)

        let backupCountBeforeUnchanged = store.backups.entries().count
        let unchanged = store.importGroups([SnippetGroup(name: "Team", snippets: [snippet(":existing")])], mode: .merge)
        XCTAssertEqual(unchanged.outcome, .saved)
        XCTAssertEqual(unchanged.snippetsUpdated, 0)
        XCTAssertEqual(unchanged.snippetsUnchanged, 1)
        XCTAssertEqual(store.backups.entries().count, backupCountBeforeUnchanged)
        XCTAssertFalse(store.backups.entries().contains { $0.kind == .preMergeImport })

        try blockBackupsDirectory()
        let additiveWithoutBackup = store.importGroups(
            [SnippetGroup(name: "Team", snippets: [snippet(":added2")])],
            mode: .merge
        )
        guard case .savedWithoutBackup = additiveWithoutBackup.outcome else {
            return XCTFail("Expected additive merge to stay on rolling backup, got \(additiveWithoutBackup.outcome)")
        }
    }

    // MARK: - Backup warning channel

    func testSavedWithoutBackupPublishesBackupWarningAndClearsOnNextHealthySave() throws {
        let store = makeStore()
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":a")])]).didSave)
        try blockBackupsDirectory()

        var observed: [String?] = []
        let token = store.addBackupWarningListener { observed.append($0) }
        defer { store.removeListener(token: token) }

        let outcome = store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":b")])])
        guard case .savedWithoutBackup(let reason) = outcome else {
            return XCTFail("Expected .savedWithoutBackup, got \(outcome)")
        }
        XCTAssertNil(store.lastSaveFailure)
        XCTAssertEqual(store.lastBackupWarning, reason)
        XCTAssertEqual(observed.last.flatMap { $0 }, reason)

        try FileManager.default.removeItem(at: support.appendingPathComponent("Backups"))
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":c")])]), .saved)
        XCTAssertNil(store.lastBackupWarning)
        XCTAssertNil(observed.last.flatMap { $0 })
    }

    // MARK: - Deferred backup-aware image GC & restore survival

    func testDeletedImageSnippetSurvivesInBackupAndRestoresIntact() throws {
        let store = makeStore()
        let imageStore = makeImageStore()
        let png = try makeTestPNGData()
        let imageName = try imageStore.save(data: png, preferredExtension: "png")
        let orphanName = try imageStore.save(data: png, preferredExtension: "png")

        let withImage = SnippetGroup(name: "Media", snippets: [snippet(":logo", imagePath: imageName)])
        let plain = SnippetGroup(name: "General", snippets: [snippet(":hi")])
        XCTAssertTrue(store.saveGroups([plain, withImage]).didSave)

        // Delete the entire Media group — creates a .preBulkDelete backup referencing imageName.
        let deletion = store.mutateGroups { groups in
            groups.removeAll { $0.id == withImage.id }
            return true
        }
        guard case .saved = deletion else {
            return XCTFail("Expected group deletion to succeed, got \(deletion)")
        }

        // Running orphan GC must delete only the truly unreferenced orphan, keeping imageName protected.
        guard case .completed(let report) = store.collectOrphanedImagesChecked(dryRun: false, imageStore: imageStore) else {
            return XCTFail("Expected a completed, backup-aware orphan collection")
        }
        XCTAssertEqual(report.removed, [orphanName])
        XCTAssertEqual(report.protectedByBackups, [imageName])
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(imageName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(orphanName).path))

        // Restoring the .preBulkDelete backup recovers the snippet with its image file still loadable.
        let backup = try XCTUnwrap(store.backups.entries().first { $0.kind == .preBulkDelete })
        let restored = store.restoreLibrary(fromBackup: backup.url)
        XCTAssertTrue(restored.didRestore, "\(restored.outcome)")
        let restoredSnippet = try XCTUnwrap(store.loadSnippets().first { $0.triggerKeyword == ":logo" })
        XCTAssertEqual(restoredSnippet.imagePath, imageName)
        XCTAssertNotNil(imageStore.loadImage(path: restoredSnippet.imagePath))
    }

    func testPruneTriggersDeferredImageGCOnceNoBackupReferencesImage() throws {
        let store = makeStore()
        let imageStore = makeImageStore()
        let png = try makeTestPNGData()
        let imageName = try imageStore.save(data: png, preferredExtension: "png")

        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":img", imagePath: imageName)])]).didSave)
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":plain")])]).didSave)

        // Image is protected while the rolling backup referencing it still exists.
        XCTAssertEqual(
            store.collectOrphanedImagesChecked(dryRun: true, imageStore: imageStore),
            .completed(.init(removed: [], protectedByBackups: [imageName]))
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(imageName).path))

        // Delete all backup files that reference the image, then prune — onDidPrune must collect it.
        // The attachment is older than the deferred sweep's grace period.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * SnippetStore.deferredImageCollectionGracePeriod)],
            ofItemAtPath: imagesDir.appendingPathComponent(imageName).path
        )
        for entry in store.backups.entries() {
            try FileManager.default.removeItem(at: entry.url)
        }
        store.backups.prune()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(imageName).path),
            "Pruning backups must collect images no longer referenced by live library or retained backups"
        )
    }

    /// The sweep runs after every backup prune, i.e. right after ordinary saves. With nothing to
    /// delete it must not take the library's mutation lock at all: while it held that lock across
    /// the backup decode, every non-blocking authority check (`loadCurrentSecrets`, the orphan
    /// secret purge, a secret copy's selection check) failed for the duration.
    func testDeferredSweepWithNothingToCollectNeverWaitsForTheMutationLock() throws {
        let store = makeStore()
        let imageStore = makeImageStore()
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":plain")])]).didSave)

        let held = DispatchSemaphore(value: 0)
        let released = expectation(description: "the holder releases the mutation lock")
        Thread.detachNewThread {
            store.rmwLock.lock()
            held.signal()
            Thread.sleep(forTimeInterval: 2)
            store.rmwLock.unlock()
            released.fulfill()
        }
        XCTAssertEqual(held.wait(timeout: .now() + 5), .success)

        let started = Date()
        let result = store.collectDeferredOrphanedImages(imageStore: imageStore)
        let elapsed = Date().timeIntervalSince(started)
        wait(for: [released], timeout: 5)

        XCTAssertEqual(result, .completed(.init(removed: [])))
        XCTAssertLessThan(elapsed, 1, "a sweep with nothing to delete waited \(elapsed)s for the mutation lock")
    }

    func testDeferredPruneSweepNeverCollectsAFreshlyStagedAttachment() throws {
        let store = makeStore()
        let imageStore = makeImageStore()
        let png = try makeTestPNGData()
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":plain")])]).didSave)

        // An editor has written its picked image but has not committed the snippet yet.
        let staged = try imageStore.save(data: png, preferredExtension: "png")
        let stale = try imageStore.save(data: png, preferredExtension: "png")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-2 * SnippetStore.deferredImageCollectionGracePeriod)],
            ofItemAtPath: imagesDir.appendingPathComponent(stale).path
        )

        // An unrelated save's prune runs the automatic sweep.
        store.backups.prune()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(staged).path),
            "The automatic sweep must not delete an attachment staged moments ago by an in-flight edit"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(stale).path),
            "An old unreferenced attachment is still collected by the deferred sweep"
        )

        // The confirmed manual cleanup is not age-limited.
        XCTAssertEqual(
            store.collectOrphanedImagesChecked(dryRun: true, imageStore: imageStore),
            .completed(.init(removed: [staged]))
        )
    }

    func testOrphanCollectionFailsClosedWhenAnyRetainedBackupIsUnreadableOrOversized() throws {
        let store = makeStore()
        let imageStore = makeImageStore()
        let png = try makeTestPNGData()
        let orphanName = try imageStore.save(data: png, preferredExtension: "png")

        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":plain")])]).didSave)
        // Corrupt backup inside Backups/
        _ = try store.backups.backUp(Data("{not valid json".utf8), kind: .save)

        XCTAssertEqual(
            store.collectOrphanedImagesChecked(dryRun: false, imageStore: imageStore),
            .refusedUnreadableBackup
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(orphanName).path),
            "An unreadable retained backup must fail closed and delete nothing"
        )
    }

    func testNewerSchemaBackupHoldsCleanupWithADistinctStatus() throws {
        let store = makeStore()
        let imageStore = makeImageStore()
        let png = try makeTestPNGData()
        let orphanName = try imageStore.save(data: png, preferredExtension: "png")
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":plain")])]).didSave)

        // A readable backup written by a newer DevType: its references cannot be vouched for.
        let newer = SnippetDocument(
            schemaVersion: SnippetDocument.currentSchemaVersion + 1,
            groups: [SnippetGroup(name: "G", snippets: [snippet(":future")])]
        )
        _ = try store.backups.backUp(try JSONEncoder().encode(newer), kind: .save)

        XCTAssertEqual(
            store.collectOrphanedImagesChecked(dryRun: false, imageStore: imageStore),
            .refusedUnsupportedBackup,
            "A newer-schema backup is not unreadable; it must hold cleanup under its own status"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagesDir.appendingPathComponent(orphanName).path))
    }

    func testOrphanCleanupConfirmationNoLongerClaimsImagesAreOutsideBackups() throws {
        // Since backup-aware GC, files a retained backup references are kept, so the destructive
        // confirmation must not tell the user images are excluded from backups.
        let retired: [AppLanguage: String] = [
            .en: "Image attachments are not included in library backups",
            .ja: "画像添付ファイルはライブラリのバックアップに含まれない",
            .ko: "이미지 첨부 파일은 라이브러리 백업에 포함되지 않으므로",
        ]
        for (language, retiredClaim) in retired {
            let message = try XCTUnwrap(
                LocalizationTables.shared.tables[language]?["prefs.advanced.orphans.confirm.message"],
                "\(language) is missing the orphan cleanup confirmation"
            )
            XCTAssertFalse(message.contains(retiredClaim), "\(language): \(message)")
            XCTAssertTrue(message.contains("%d"), "\(language) must still show the file count")
        }
    }

    func testCollectOrphanedImagesAsyncRunsOffMainAndDeliversReportOnMain() throws {
        let store = makeStore()
        let imageStore = makeImageStore()
        let png = try makeTestPNGData()
        let orphanName = try imageStore.save(data: png, preferredExtension: "png")
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":plain")])]).didSave)

        let done = expectation(description: "async orphan collection completes on main thread")
        var delivered: SnippetStore.OrphanImageCleanupResult?
        store.collectOrphanedImagesAsync(dryRun: false, imageStore: imageStore) { result in
            XCTAssertTrue(Thread.isMainThread)
            delivered = result
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(delivered, .completed(.init(removed: [orphanName], protectedByBackups: [])))
    }
}
