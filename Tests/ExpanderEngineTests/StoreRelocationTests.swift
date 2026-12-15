import XCTest
@testable import ExpanderEngine

/// Library relocation — "keep my snippets in iCloud/Dropbox".
///
/// `saveSnippetsAs`, `linkToSnippets` and `stopSyncing` were written, persisted their choice
/// under `DeviceStateKey.storeLocationPath`, and were read back by `resolveLocation` on every
/// launch — but nothing ever called them and nothing ever tested them. These tests
/// characterise the path before it is put behind a button, because it moves the user's
/// entire library and a mistake here is not recoverable from the UI.
///
/// Every store here is fully isolated: a temp library file, a temp `localSupportDirectory`
/// (so backups and the `stopSyncing` destination never touch the real Application Support),
/// a private `UserDefaults` suite, and no watcher.
final class StoreRelocationTests: XCTestCase {

    private var root: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-relocation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaultsSuite = "devtype.relocation.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }

    private func dir(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store whose every writable path lands inside `root`.
    private func makeStore(named name: String, seeded: [SnippetModel] = []) throws -> SnippetStore {
        let home = try dir(name)
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"),
                            expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        if !seeded.isEmpty {
            _ = store.saveGroups([SnippetGroup(name: "Test", snippets: seeded)])
        }
        return store
    }

    private func snippet(_ trigger: String) -> SnippetModel {
        SnippetModel(title: trigger, triggerKeyword: trigger, replacementText: "body-\(trigger)")
    }

    private func triggers(at url: URL) throws -> [String] {
        try SnippetStore.decodeSnippets(from: Data(contentsOf: url))
            .map(\.triggerKeyword)
            .sorted()
    }

    // MARK: - Save As

    func testSaveSnippetsAsWritesLibraryToTheNewDirectoryAndActivatesIt() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("aaa"), snippet("bbb")])
        let target = try dir("iCloud")

        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertTrue(result.success, "relocation failed: \(result.message ?? "no message")")
        let packageURL = LibraryPackage.packageURL(in: target)
        let written = LibraryPackage.snippetsFileURL(in: packageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: written.path))
        XCTAssertEqual(try triggers(at: written), ["aaa", "bbb"])
        XCTAssertEqual(result.activeLocation, written,
                       "the store must now be reading from the new location")
    }

    /// The whole point of the feature: the choice has to outlive the process.
    func testSaveSnippetsAsPersistsSoAFreshStoreResolvesToTheNewLocation() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("aaa")])
        let target = try dir("iCloud")

        XCTAssertTrue(store.saveSnippetsAs(toDirectory: target).success)

        let packageURL = LibraryPackage.packageURL(in: target)
        let resolved = SnippetStore.resolveLocation(defaults: defaults)
        XCTAssertEqual(resolved.fileURL, LibraryPackage.snippetsFileURL(in: packageURL))
        XCTAssertTrue(resolved.expectsExistingLibrary,
                      "a user-chosen location must not be seeded with demo snippets when empty")
    }

    /// Overwriting a library that is already there must leave a copy behind first.
    func testSaveSnippetsAsBacksUpAnExistingLibraryAtTheTarget() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("new")])
        let target = try dir("iCloud")
        let packageURL = LibraryPackage.packageURL(in: target)
        try LibraryPackage.ensurePackageStructure(at: packageURL)
        let existing = LibraryPackage.snippetsFileURL(in: packageURL)
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "Old", snippets: [snippet("old")])])
            .write(to: existing)

        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertTrue(result.success)
        let backup = try XCTUnwrap(result.backupURL, "existing library was overwritten with no backup")
        XCTAssertEqual(try triggers(at: backup), ["old"])
        XCTAssertEqual(try triggers(at: existing), ["new"])
    }

    // MARK: - Link

    func testLinkToSnippetsAdoptsAnExistingLibraryInsteadOfOverwritingIt() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("local")])
        let shared = try dir("shared")
        let sharedFile = shared.appendingPathComponent(SnippetStore.syncedFileName)
        try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Shared", snippets: [snippet("remote")])]
        ).write(to: sharedFile)

        let result = store.linkToSnippets(at: sharedFile)

        XCTAssertTrue(result.success, "link failed: \(result.message ?? "no message")")
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword), ["remote"],
                       "linking must adopt the target library, not push the local one over it")
        XCTAssertEqual(try triggers(at: sharedFile), ["remote"])
    }

    /// Since #237 a blank file is not an empty library: it latches a save block and the cache stays
    /// nil. Linking to a blank file must not slip an empty `[]` into the cache behind that latch
    /// (#266's commit only checked `hardFailure() == nil`, which a blank file passes).
    func testLinkToABlankLibraryLeavesTheCacheUnsetAndSavesBlocked() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("local")])
        let shared = try dir("shared-blank")
        let sharedFile = shared.appendingPathComponent(SnippetStore.syncedFileName)
        try Data(" \n".utf8).write(to: sharedFile)

        let result = store.linkToSnippets(at: sharedFile)

        XCTAssertTrue(result.success, "link failed: \(result.message ?? "no message")")
        store.lock.lock()
        let cached = store._cachedGroups
        store.lock.unlock()
        XCTAssertNil(cached, "a blank linked library must not become an empty cached library")
        XCTAssertEqual(store.lastLoadIssue, .emptyFile(path: sharedFile.path))
        XCTAssertFalse(store.saveGroups([]).didSave, "the blank-file latch must hold after linking")
        XCTAssertEqual(try Data(contentsOf: sharedFile), Data(" \n".utf8))
    }

    /// A link that went ahead without a local backup reports it in the success alert, which shows
    /// `result.message` verbatim — so the note must come from the localization tables.
    func testLinkWithoutALocalBackupReportsALocalizedNote() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("local")])
        let backups = root.appendingPathComponent("origin", isDirectory: true)
            .appendingPathComponent("Backups", isDirectory: true)
        try? FileManager.default.removeItem(at: backups)
        try Data("not a directory".utf8).write(to: backups)
        let shared = try dir("shared")
        let sharedFile = shared.appendingPathComponent(SnippetStore.syncedFileName)
        try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Shared", snippets: [snippet("remote")])]
        ).write(to: sharedFile)

        let result = store.linkToSnippets(at: sharedFile)

        XCTAssertTrue(result.success, "link failed: \(result.message ?? "no message")")
        XCTAssertNil(result.backupURL)
        let localizedPrefix = LocalizationManager.shared.s("prefs.snippets.library.done.noLocalBackup", "")
        XCTAssertNotEqual(localizedPrefix, "prefs.snippets.library.done.noLocalBackup", "key missing from the tables")
        let note = try XCTUnwrap(result.message)
        XCTAssertTrue(note.hasPrefix(localizedPrefix), note)
    }

    /// Linking discards the local library from view, so it must be recoverable.
    func testLinkToSnippetsBacksUpTheLocalLibraryFirst() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("local")])
        let shared = try dir("shared")
        let sharedFile = shared.appendingPathComponent(SnippetStore.syncedFileName)
        try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Shared", snippets: [snippet("remote")])]
        ).write(to: sharedFile)

        let result = store.linkToSnippets(at: sharedFile)

        let backup = try XCTUnwrap(result.backupURL, "local library vanished with no backup")
        XCTAssertEqual(try triggers(at: backup), ["local"])
    }

    // MARK: - Stop syncing

    func testStopSyncingCopiesTheLibraryBackToLocalAndClearsThePersistedPath() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("aaa")])
        let target = try dir("iCloud")
        XCTAssertTrue(store.saveSnippetsAs(toDirectory: target).success)
        XCTAssertNotNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))

        let result = store.stopSyncing()

        XCTAssertTrue(result.success, "stopSyncing failed: \(result.message ?? "no message")")
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath),
                     "the synced path must be cleared or the next launch goes straight back to it")
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword), ["aaa"],
                       "the library must survive the trip back to local")
        XCTAssertEqual(try triggers(at: result.activeLocation), ["aaa"])
    }

    // MARK: - Failure

    /// A relocation that cannot write must fail loudly and leave the store where it was,
    /// rather than pointing at a location that holds nothing.
    func testSaveSnippetsAsFailsClosedWhenTheTargetCannotBeWritten() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("aaa")])
        let before = store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword)

        // A regular file where the directory should go: createDirectory must fail.
        let blocked = root.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocked)

        let result = store.saveSnippetsAs(toDirectory: blocked)

        XCTAssertFalse(result.success, "writing into a file-as-directory reported success")
        XCTAssertNotNil(result.message)
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword), before,
                       "a failed relocation must not disturb the library it was moving")
    }

    // MARK: - Preflight health guards

    func testSaveSnippetsAsAbortsWhenLibraryHasHardFailure() throws {
        let home = try dir("corrupt-origin")
        let corruptFile = home.appendingPathComponent(SnippetStore.syncedFileName)
        try Data("{not valid json".utf8).write(to: corruptFile)

        let store = SnippetStore(
            location: .init(fileURL: corruptFile, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        let target = try dir("corrupt-target")

        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertFalse(result.success)
        XCTAssertEqual(result.failureKind, .healthBlocked)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: target.appendingPathComponent(SnippetStore.syncedFileName).path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: target.appendingPathComponent("Images", isDirectory: true).path
        ))
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
    }

    func testSaveSnippetsAsAbortsWhenLibraryHasNewerSchema() throws {
        let home = try dir("schema-origin")
        let newerFile = home.appendingPathComponent(SnippetStore.syncedFileName)
        try Data("{\"schemaVersion\":99,\"groups\":[]}".utf8).write(to: newerFile)

        let store = SnippetStore(
            location: .init(fileURL: newerFile, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        let target = try dir("schema-target")

        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertFalse(result.success)
        XCTAssertEqual(result.failureKind, .newerSchema)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: target.appendingPathComponent(SnippetStore.syncedFileName).path
        ))
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
    }

    func testSaveSnippetsAsAndStopSyncingAbortWhenConflictsAreUnresolved() throws {
        let store = try makeStore(named: "conflict-origin", seeded: [snippet("aaa")])
        let target = try dir("conflict-target")

        store.lock.lock()
        store._pendingConflicts = [
            SnippetStore.ConflictVersion(
                url: root.appendingPathComponent("conflict-copy.json"),
                modificationDate: Date(),
                deviceName: "Other Mac"
            )
        ]
        store.lock.unlock()

        let moveResult = store.saveSnippetsAs(toDirectory: target)
        XCTAssertFalse(moveResult.success)
        XCTAssertEqual(moveResult.failureKind, .unresolvedConflicts)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: target.appendingPathComponent(SnippetStore.syncedFileName).path
        ))
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))

        let stopResult = store.stopSyncing()
        XCTAssertFalse(stopResult.success)
        XCTAssertEqual(stopResult.failureKind, .unresolvedConflicts)
    }

    // MARK: - Async iCloud materialization & staged image relocation

    func testSaveSnippetsAsAsyncMaterializesEvictedLibraryAndImagesBeforeCommit() throws {
        let home = try dir("evicted-origin")
        let sourceFile = home.appendingPathComponent(SnippetStore.syncedFileName)
        let sourcePlaceholder = ImageAttachmentStore.ubiquitousPlaceholderURL(for: sourceFile)
        try Data("placeholder".utf8).write(to: sourcePlaceholder)

        let sourceImages = home.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceImages, withIntermediateDirectories: true)
        let sourceImage = sourceImages.appendingPathComponent("pic.png")
        let imagePlaceholder = ImageAttachmentStore.ubiquitousPlaceholderURL(for: sourceImage)
        try Data("img-placeholder".utf8).write(to: imagePlaceholder)

        let store = SnippetStore(
            location: .init(fileURL: sourceFile, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        let imageStore = ImageAttachmentStore(adoptedDirectory: sourceImages)
        let target = try dir("materialized-target")

        let libraryPayload = try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Cloud", snippets: [snippet("cloud")])]
        )
        let imagePayload = Data("fake-png-bytes".utf8)

        let done = expectation(description: "async relocation finished")
        var result: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: target,
            materializationTimeout: 5.0,
            materializationPollInterval: 0.01,
            imageStore: imageStore,
            startUbiquitousDownload: { url in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
                    if url == sourceFile {
                        try? libraryPayload.write(to: sourceFile)
                        try? FileManager.default.removeItem(at: sourcePlaceholder)
                    } else if url == sourceImage {
                        try? imagePayload.write(to: sourceImage)
                        try? FileManager.default.removeItem(at: imagePlaceholder)
                    }
                }
            },
            completion: { res in
                result = res
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5.0)

        let relocation = try XCTUnwrap(result)
        XCTAssertTrue(relocation.success, "relocation failed: \(relocation.message ?? "no message")")
        XCTAssertEqual(relocation.imageMigration?.copiedCount, 1)
        let targetPackage = LibraryPackage.packageURL(in: target)
        let targetFile = LibraryPackage.snippetsFileURL(in: targetPackage)
        XCTAssertEqual(try triggers(at: targetFile), ["cloud"])
        let targetImage = LibraryPackage.imagesDirectoryURL(in: targetPackage)
            .appendingPathComponent("pic.png")
        XCTAssertEqual(try Data(contentsOf: targetImage), imagePayload)
        // The snippets.json inside the package, not the package directory: a pre-package build
        // reads this key as a JSON file path (see SnippetStore.persistedLocationPath).
        XCTAssertEqual(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath), targetFile.path)
    }

    func testSaveSnippetsAsAsyncTimesOutWhenEvictedFilesNeverMaterialize() throws {
        let home = try dir("timeout-origin")
        let sourceFile = home.appendingPathComponent(SnippetStore.syncedFileName)
        try Data("placeholder".utf8).write(to: ImageAttachmentStore.ubiquitousPlaceholderURL(for: sourceFile))

        let sourceImages = home.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceImages, withIntermediateDirectories: true)
        let sourceImage = sourceImages.appendingPathComponent("stuck.png")
        try Data("img-placeholder".utf8).write(to: ImageAttachmentStore.ubiquitousPlaceholderURL(for: sourceImage))

        let store = SnippetStore(
            location: .init(fileURL: sourceFile, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        let imageStore = ImageAttachmentStore(adoptedDirectory: sourceImages)
        let target = try dir("timeout-target")

        let done = expectation(description: "async relocation timed out")
        var result: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: target,
            materializationTimeout: 0.08,
            materializationPollInterval: 0.01,
            imageStore: imageStore,
            startUbiquitousDownload: { _ in },
            completion: { res in
                result = res
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5.0)

        let relocation = try XCTUnwrap(result)
        XCTAssertFalse(relocation.success)
        if case .materializationTimedOut(let pending)? = relocation.failureKind {
            XCTAssertTrue(pending.contains(SnippetStore.syncedFileName))
            XCTAssertTrue(pending.contains("stuck.png"))
        } else {
            XCTFail("Expected .materializationTimedOut, got \(String(describing: relocation.failureKind))")
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: target.appendingPathComponent(SnippetStore.syncedFileName).path
        ))
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
    }

    func testSaveSnippetsAsAsyncCancelsCleanlyDuringMaterialization() throws {
        let store = try makeStore(named: "cancel-origin", seeded: [snippet("aaa")])
        let sourceDir = store.fileURL.deletingLastPathComponent()
        let sourceImages = sourceDir.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceImages, withIntermediateDirectories: true)
        let evictedImage = sourceImages.appendingPathComponent("slow.png")
        try Data("placeholder".utf8).write(to: ImageAttachmentStore.ubiquitousPlaceholderURL(for: evictedImage))

        let imageStore = ImageAttachmentStore(adoptedDirectory: sourceImages)
        let target = try dir("cancel-target")
        let token = SnippetStore.RelocationCancellationToken()

        let done = expectation(description: "async relocation cancelled")
        var result: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: target,
            cancellation: token,
            materializationTimeout: 5.0,
            materializationPollInterval: 0.01,
            imageStore: imageStore,
            startUbiquitousDownload: { _ in
                token.cancel()
            },
            completion: { res in
                result = res
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5.0)

        let relocation = try XCTUnwrap(result)
        XCTAssertFalse(relocation.success)
        XCTAssertEqual(relocation.failureKind, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: target.appendingPathComponent(SnippetStore.syncedFileName).path
        ))
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
    }

    func testSaveSnippetsAsAsyncRollsBackStagedImagesWhenImageCopyFails() throws {
        let store = try makeStore(named: "imgfail-origin", seeded: [snippet("aaa")])
        let sourceDir = store.fileURL.deletingLastPathComponent()
        let sourceImages = sourceDir.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceImages, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: sourceImages.appendingPathComponent("a.png"))
        try Data("second".utf8).write(to: sourceImages.appendingPathComponent("b.png"))

        let imageStore = ImageAttachmentStore(adoptedDirectory: sourceImages)
        let target = try dir("imgfail-target")
        let targetPackage = LibraryPackage.packageURL(in: target)
        let targetImages = LibraryPackage.imagesDirectoryURL(in: targetPackage)

        enum CopyFailure: Error { case diskFull }

        let done = expectation(description: "image staging failure handled")
        var result: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: target,
            imageStore: imageStore,
            imageStager: { src, dst in
                if src.lastPathComponent == "b.png" {
                    throw CopyFailure.diskFull
                }
                try FileManager.default.copyItem(at: src, to: dst)
            },
            completion: { res in
                result = res
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5.0)

        let relocation = try XCTUnwrap(result)
        XCTAssertFalse(relocation.success)
        if case .imageMigrationFailed(let migration)? = relocation.failureKind {
            XCTAssertEqual(migration.failedCount, 1)
            XCTAssertEqual(migration.failedFiles, ["b.png"])
        } else {
            XCTFail("Expected .imageMigrationFailed, got \(String(describing: relocation.failureKind))")
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: targetImages.appendingPathComponent("a.png").path
        ), "partially staged image must be rolled back on failure")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: LibraryPackage.snippetsFileURL(in: targetPackage).path
        ))
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
    }

    func testSaveSnippetsAsAsyncAbortsAndRollsBackOnConcurrentModification() throws {
        let store = try makeStore(named: "concurrent-origin", seeded: [snippet("v1")])
        let sourceDir = store.fileURL.deletingLastPathComponent()
        let sourceImages = sourceDir.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceImages, withIntermediateDirectories: true)
        try Data("img".utf8).write(to: sourceImages.appendingPathComponent("a.png"))

        let imageStore = ImageAttachmentStore(adoptedDirectory: sourceImages)
        let target = try dir("concurrent-target")
        let targetPackage = LibraryPackage.packageURL(in: target)
        let targetImages = LibraryPackage.imagesDirectoryURL(in: targetPackage)

        let done = expectation(description: "concurrent modification caught")
        var result: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: target,
            imageStore: imageStore,
            afterMaterializationHook: {
                _ = store.saveGroups([SnippetGroup(name: "Test", snippets: [self.snippet("v2")])])
            },
            completion: { res in
                result = res
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5.0)

        let relocation = try XCTUnwrap(result)
        XCTAssertFalse(relocation.success)
        XCTAssertEqual(relocation.failureKind, .concurrentModification)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: targetImages.appendingPathComponent("a.png").path
        ), "staged image must be rolled back when commit-time digest check fails")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: LibraryPackage.snippetsFileURL(in: targetPackage).path
        ))
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
    }

    func testLinkToSnippetsAsyncFailsClosedOnCorruptedTargetAndSucceedsWhenEvictedTargetMaterializes() throws {
        let store = try makeStore(named: "link-origin", seeded: [snippet("local")])
        let sharedDir = try dir("link-shared")
        let corruptTarget = sharedDir.appendingPathComponent("corrupt.json")
        try Data("not-json".utf8).write(to: corruptTarget)

        let imageStore = ImageAttachmentStore(
            adoptedDirectory: store.fileURL.deletingLastPathComponent().appendingPathComponent("Images", isDirectory: true)
        )

        let corruptDone = expectation(description: "corrupt link rejected")
        var corruptResult: SnippetStore.RelocationResult?
        store.linkToSnippetsAsync(
            at: corruptTarget,
            imageStore: imageStore,
            completion: { res in
                corruptResult = res
                corruptDone.fulfill()
            }
        )
        wait(for: [corruptDone], timeout: 5.0)

        let failedLink = try XCTUnwrap(corruptResult)
        XCTAssertFalse(failedLink.success)
        XCTAssertEqual(failedLink.failureKind, .targetUnreadable)
        XCTAssertNil(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword), ["local"])

        // Now link to an evicted iCloud library that materializes asynchronously.
        let evictedTarget = sharedDir.appendingPathComponent(SnippetStore.syncedFileName)
        let placeholder = ImageAttachmentStore.ubiquitousPlaceholderURL(for: evictedTarget)
        try Data("placeholder".utf8).write(to: placeholder)
        let remotePayload = try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Remote", snippets: [snippet("remote")])]
        )

        let okDone = expectation(description: "evicted link succeeded")
        var okResult: SnippetStore.RelocationResult?
        store.linkToSnippetsAsync(
            at: evictedTarget,
            materializationTimeout: 5.0,
            materializationPollInterval: 0.01,
            imageStore: imageStore,
            startUbiquitousDownload: { url in
                guard url == evictedTarget else { return }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
                    try? remotePayload.write(to: evictedTarget)
                    try? FileManager.default.removeItem(at: placeholder)
                }
            },
            completion: { res in
                okResult = res
                okDone.fulfill()
            }
        )
        wait(for: [okDone], timeout: 5.0)

        let linked = try XCTUnwrap(okResult)
        XCTAssertTrue(linked.success, "link failed: \(linked.message ?? "no message")")
        XCTAssertEqual(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath), evictedTarget.path)
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword), ["remote"])
    }
}
