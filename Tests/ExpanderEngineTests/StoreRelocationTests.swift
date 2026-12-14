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
        let written = target.appendingPathComponent(SnippetStore.syncedFileName)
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

        let resolved = SnippetStore.resolveLocation(defaults: defaults)
        XCTAssertEqual(resolved.fileURL, target.appendingPathComponent(SnippetStore.syncedFileName))
        XCTAssertTrue(resolved.expectsExistingLibrary,
                      "a user-chosen location must not be seeded with demo snippets when empty")
    }

    /// Overwriting a library that is already there must leave a copy behind first.
    func testSaveSnippetsAsBacksUpAnExistingLibraryAtTheTarget() throws {
        let store = try makeStore(named: "origin", seeded: [snippet("new")])
        let target = try dir("iCloud")
        let existing = target.appendingPathComponent(SnippetStore.syncedFileName)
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

    // MARK: - Raw-byte preservation (newer schema)

    private func newerSchemaPayload(schemaVersion: Int = 99, trigger: String = ":future") -> Data {
        let json = """
        {
          "schemaVersion": \(schemaVersion),
          "futureMetadata": {
            "preserved": true,
            "versionTag": "v\(schemaVersion)"
          },
          "groups": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Future",
              "snippets": [
                {
                  "id": "22222222-2222-2222-2222-222222222222",
                  "title": "Future Snippet",
                  "triggerKeyword": "\(trigger)",
                  "replacementText": "from-future"
                }
              ]
            }
          ],
          "secrets": []
        }
        """
        return Data(json.utf8)
    }

    func testSaveSnippetsAsPreservesNewerSchemaRawBytesAndLatch() throws {
        let home = try dir("newer-origin")
        let sourceFile = home.appendingPathComponent("snippets.json")
        let rawFuture = newerSchemaPayload(schemaVersion: 99)
        try rawFuture.write(to: sourceFile)

        let store = SnippetStore(
            location: .init(fileURL: sourceFile, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertEqual(store.blockedReason(), .blockedByNewerSchema)

        let target = try dir("newer-icloud")
        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertTrue(result.success, "newer-schema relocation failed: \(result.message ?? "no message")")
        XCTAssertTrue(result.preservedNewerSchema)
        let written = target.appendingPathComponent(SnippetStore.syncedFileName)
        XCTAssertEqual(try Data(contentsOf: written), rawFuture,
                       "relocating a newer-schema library must copy raw bytes without downgrading schemaVersion")
        XCTAssertEqual(store.blockedReason(), .blockedByNewerSchema,
                       "the .blockedByNewerSchema latch must stay active at the destination")
        XCTAssertEqual(store.saveGroups([]), .blockedByNewerSchema)
    }

    func testStopSyncingPreservesNewerSchemaRawBytesAndLatch() throws {
        let home = try dir("newer-stop-origin")
        let shared = try dir("newer-stop-shared")
        let sharedFile = shared.appendingPathComponent(SnippetStore.syncedFileName)
        let rawFuture = newerSchemaPayload(schemaVersion: 42)
        try rawFuture.write(to: sharedFile)

        let store = SnippetStore(
            location: .init(fileURL: sharedFile, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertEqual(store.blockedReason(), .blockedByNewerSchema)

        let result = store.stopSyncing()

        XCTAssertTrue(result.success, "stopSyncing failed: \(result.message ?? "no message")")
        XCTAssertTrue(result.preservedNewerSchema)
        let localFile = home.appendingPathComponent("snippets.json")
        XCTAssertEqual(try Data(contentsOf: localFile), rawFuture,
                       "stopSyncing must preserve newer-schema bytes identically")
        XCTAssertEqual(store.blockedReason(), .blockedByNewerSchema)
    }

    // MARK: - Fail-closed source guards

    func testSaveSnippetsAsFailsClosedWhenHardFailureIsLatched() throws {
        let home = try dir("corrupt-origin")
        let sourceFile = home.appendingPathComponent("snippets.json")
        try Data("{not-valid-json".utf8).write(to: sourceFile)

        let store = SnippetStore(
            location: .init(fileURL: sourceFile, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(store.isLibraryReadFailed)

        let target = try dir("corrupt-target")
        let existingTarget = target.appendingPathComponent(SnippetStore.syncedFileName)
        let intactTargetBytes = try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Existing", snippets: [snippet("keep-me")])]
        )
        try intactTargetBytes.write(to: existingTarget)

        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertFalse(result.success)
        XCTAssertNotNil(result.message)
        XCTAssertEqual(try Data(contentsOf: existingTarget), intactTargetBytes,
                       "target must remain untouched when source has a hardFailure")
        XCTAssertEqual(store.activeLocationURL, sourceFile)
        XCTAssertTrue(store.isLibraryReadFailed)
    }

    func testSaveSnippetsAsFailsClosedWhenPendingConflictsExist() throws {
        let store = try makeStore(named: "conflict-origin", seeded: [snippet("aaa")])
        let conflictURL = root.appendingPathComponent("conflict-version.json")
        store.saveBlockLock.lock()
        store._pendingConflicts = [
            SnippetStore.ConflictVersion(url: conflictURL, modificationDate: Date(), deviceName: "Other Mac")
        ]
        store.saveBlockLock.unlock()

        let target = try dir("conflict-target")
        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertFalse(result.success)
        XCTAssertNotNil(result.message)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: target.appendingPathComponent(SnippetStore.syncedFileName).path),
            "target must not be created while unresolved conflicts exist"
        )
    }

    func testSaveSnippetsAsFailsClosedWhenSourceIsEvictedInICloud() throws {
        let home = try dir("evicted-origin")
        let sourceFile = home.appendingPathComponent(SnippetStore.syncedFileName)
        let placeholder = home.appendingPathComponent(".\(SnippetStore.syncedFileName).icloud")
        try Data("evicted-placeholder".utf8).write(to: placeholder)

        let store = SnippetStore(
            location: .init(fileURL: sourceFile, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(SnippetStore.isPotentiallyMaterializing(sourceFile))

        let target = try dir("evicted-target")
        let result = store.saveSnippetsAs(toDirectory: target)

        XCTAssertFalse(result.success)
        XCTAssertNotNil(result.message)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: target.appendingPathComponent(SnippetStore.syncedFileName).path),
            "evicted source must fail closed without writing empty data to target"
        )
    }

    // MARK: - Package relocation (.snippetslibrary)

    func testSaveSnippetsAsPackageBundlesJSONManifestAndImagesTogether() throws {
        let home = try dir("pkg-origin")
        let imagesDir = home.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        let pngData = try TestPNG.makePNGData()
        try pngData.write(to: imagesDir.appendingPathComponent("logo.png"))

        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "Pkg", snippets: [snippet("pkg1")])]).didSave)

        let targetDir = try dir("pkg-icloud")
        let result = store.saveSnippetsAs(toDirectory: targetDir, asPackage: true)

        XCTAssertTrue(result.success, "package relocation failed: \(result.message ?? "no message")")
        XCTAssertNil(result.imageError)

        let packageURL = targetDir.appendingPathComponent(SnippetLibraryPackage.defaultPackageName, isDirectory: true)
        let snippetsURL = SnippetLibraryPackage.snippetsFileURL(for: packageURL)
        let manifestURL = SnippetLibraryPackage.manifestURL(for: packageURL)
        let copiedImageURL = SnippetLibraryPackage.imagesDirectoryURL(for: packageURL)
            .appendingPathComponent("logo.png")

        XCTAssertEqual(result.activeLocation, snippetsURL)
        XCTAssertEqual(store.activePackageURL, packageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snippetsURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
        XCTAssertEqual(try Data(contentsOf: copiedImageURL), pngData)
        XCTAssertEqual(try triggers(at: snippetsURL), ["pkg1"])

        let manifest = try XCTUnwrap(SnippetLibraryPackage.readManifest(at: packageURL))
        XCTAssertEqual(manifest.formatVersion, SnippetLibraryPackage.currentFormatVersion)
        XCTAssertEqual(manifest.snippetsFile, SnippetLibraryPackage.snippetsFileName)
        XCTAssertEqual(manifest.imagesDirectory, SnippetLibraryPackage.imagesDirectoryName)

        // Persisted path resolves back into the package's inner JSON on relaunch.
        let resolved = SnippetStore.resolveLocation(defaults: defaults)
        XCTAssertEqual(resolved.fileURL, snippetsURL)
        XCTAssertTrue(resolved.expectsExistingLibrary)
    }

    func testSaveSnippetsAsPackageFailsClosedOnEvictedImageAndLeavesNoPartialPackage() throws {
        let home = try dir("pkg-evicted-origin")
        let imagesDir = home.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try Data("evicted".utf8).write(to: imagesDir.appendingPathComponent(".missing.png.icloud"))

        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "Pkg", snippets: [snippet("pkg2")])]).didSave)

        let targetDir = try dir("pkg-evicted-target")
        let result = store.saveSnippetsAs(toDirectory: targetDir, asPackage: true)

        XCTAssertFalse(result.success)
        XCTAssertNotNil(result.imageError)
        let targetContents = try FileManager.default.contentsOfDirectory(atPath: targetDir.path)
        XCTAssertTrue(targetContents.isEmpty, "failed package relocation must leave no partial package: \(targetContents)")
        XCTAssertEqual(store.activeLocationURL, home.appendingPathComponent("snippets.json"))
    }

    func testLinkToSnippetsSupportsBothPackageAndLegacyLooseFileAndRejectsUnreadableTarget() throws {
        let store = try makeStore(named: "link-origin", seeded: [snippet("local")])

        // 1. Link to a `.snippetslibrary` package.
        let pkgParent = try dir("link-pkg-parent")
        let packageURL = pkgParent.appendingPathComponent("Team.snippetslibrary", isDirectory: true)
        try FileManager.default.createDirectory(
            at: SnippetLibraryPackage.imagesDirectoryURL(for: packageURL),
            withIntermediateDirectories: true
        )
        let pkgSnippetsURL = SnippetLibraryPackage.snippetsFileURL(for: packageURL)
        try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Team", snippets: [snippet("from-pkg")])]
        ).write(to: pkgSnippetsURL)

        let pkgResult = store.linkToSnippets(at: packageURL)
        XCTAssertTrue(pkgResult.success, pkgResult.message ?? "")
        XCTAssertEqual(store.activeLocationURL, pkgSnippetsURL)
        XCTAssertEqual(store.activePackageURL, packageURL)
        XCTAssertEqual(store.loadSnippets().map(\.triggerKeyword), ["from-pkg"])

        // 2. Linking to a corrupted target fails closed and keeps the active package intact.
        let badFile = try dir("link-bad").appendingPathComponent(SnippetStore.syncedFileName)
        try Data("{corrupt".utf8).write(to: badFile)
        let badResult = store.linkToSnippets(at: badFile)
        XCTAssertFalse(badResult.success)
        XCTAssertEqual(store.activeLocationURL, pkgSnippetsURL)
        XCTAssertFalse(store.isLibraryReadFailed)

        // 3. Linking to an evicted `.icloud` target fails closed.
        let evictedDir = try dir("link-evicted")
        let evictedTarget = evictedDir.appendingPathComponent(SnippetStore.syncedFileName)
        try Data("placeholder".utf8).write(
            to: evictedDir.appendingPathComponent(".\(SnippetStore.syncedFileName).icloud")
        )
        let evictedResult = store.linkToSnippets(at: evictedTarget)
        XCTAssertFalse(evictedResult.success)
        XCTAssertEqual(store.activeLocationURL, pkgSnippetsURL)

        // 4. Linking back to a legacy loose-file JSON still works.
        let legacyFile = try dir("link-legacy").appendingPathComponent(SnippetStore.syncedFileName)
        try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Legacy", snippets: [snippet("from-legacy")])]
        ).write(to: legacyFile)
        let legacyResult = store.linkToSnippets(at: legacyFile)
        XCTAssertTrue(legacyResult.success, legacyResult.message ?? "")
        XCTAssertEqual(store.activeLocationURL, legacyFile)
        XCTAssertNil(store.activePackageURL)
        XCTAssertEqual(store.loadSnippets().map(\.triggerKeyword), ["from-legacy"])
    }
}
