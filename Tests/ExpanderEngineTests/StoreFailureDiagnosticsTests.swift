import XCTest
@testable import ExpanderEngine

/// Failure paths that used to be invisible: the secret archive quarantine move, and orphan
/// collection counting files it failed to remove.
final class StoreFailureDiagnosticsTests: XCTestCase {
    private var directory: URL!
    private var previousActiveLibraryDirectory: URL?

    override func setUpWithError() throws {
        previousActiveLibraryDirectory = SnippetStore.activeLibraryDirectory
        ImageAttachmentStore.shared.forgetAdoptedLibraryLocationForTesting()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeStoreFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        PersistedFileLoader.observer = nil
        SnippetStore.setActiveLibraryDirectory(previousActiveLibraryDirectory)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    func testSecretArchiveQuarantineMoveFailureLeavesAValueFreeNote() throws {
        try XCTSkipIf(getuid() == 0, "root ignores directory modes")
        let url = directory.appendingPathComponent("secrets.enc")
        let diagnostics = SecretAccessDiagnostics()
        let backing = ConsolidatedSecretBackingStore(
            fileURL: url, tier: InMemorySecretBackingStore(), diagnostics: diagnostics
        )
        // A first save creates the archive lock beside the file; then the archive goes bad.
        XCTAssertEqual(backing.set("seed", account: UUID().uuidString), errSecSuccess)
        try Data("not a sealed archive".utf8).write(to: url)
        // Read-only directory: the quarantine rename is refused.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)

        let account = "account-name-that-must-not-leak-\(UUID().uuidString)"
        _ = backing.set("secret-value-that-must-not-leak", account: account)

        let trail = diagnostics.trail().joined(separator: "\n")
        XCTAssertTrue(trail.contains("quarantine move failed"), trail)
        XCTAssertFalse(trail.contains(account), trail)
        XCTAssertFalse(trail.contains("secret-value-that-must-not-leak"), trail)
        XCTAssertFalse(trail.contains(directory.path), trail)
    }

    func testOrphanCollectionCountsOnlyActualRemovals() throws {
        let lock = NSLock()
        var lines: [String] = []
        PersistedFileLoader.observer = { lock.lock(); lines.append($0); lock.unlock() }

        let store = ImageAttachmentStore(directory: directory) { url in
            if url.lastPathComponent == "stuck.png" { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }
        for name in ["gone.png", "stuck.png"] {
            try Data([0]).write(to: directory.appendingPathComponent(name))
        }

        let removed = store.collectOrphans(referencedPaths: [])
        XCTAssertEqual(removed, ["gone.png"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("stuck.png").path))
        lock.lock(); defer { lock.unlock() }
        XCTAssertTrue(lines.joined().contains("Failed to remove 1 orphaned"), lines.joined())

        // A dry run still reports what would go.
        XCTAssertEqual(store.collectOrphans(referencedPaths: [], dryRun: true), ["stuck.png"])
    }

    // MARK: - Guarded orphan image cleanup

    private func makeOrphanFixture(
        libraryData: Data?,
        expectsExistingLibrary: Bool = true,
        imageNames: [String] = ["kept.png", "orphan.png"]
    ) throws -> (store: SnippetStore, libraryURL: URL, imageStore: ImageAttachmentStore, imagesDirectory: URL) {
        let root = directory.appendingPathComponent("fixture-\(UUID().uuidString)", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let imagesDirectory = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)

        let libraryURL = root.appendingPathComponent("snippets.json")
        if let libraryData {
            try libraryData.write(to: libraryURL)
        }
        for name in imageNames {
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imagesDirectory.appendingPathComponent(name))
        }

        let store = SnippetStore(
            location: .init(fileURL: libraryURL, expectsExistingLibrary: expectsExistingLibrary),
            localSupportDirectory: support,
            watcherFactory: { _ in nil }
        )
        let imageStore = ImageAttachmentStore(directory: imagesDirectory)
        return (store, libraryURL, imageStore, imagesDirectory)
    }

    private func encodedLibrary(referencing imagePath: String) throws -> Data {
        let snippet = SnippetModel(
            title: "Logo",
            triggerKeyword: ":logo",
            replacementText: "",
            imagePath: imagePath
        )
        let document = SnippetDocument(
            groups: [SnippetGroup(name: SnippetDocument.defaultGroupName, snippets: [snippet])]
        )
        return try JSONEncoder().encode(document)
    }

    func testGuardedOrphanImageCleanupRemovesOnlyUnreferencedFilesWhenHealthy() throws {
        let fixture = try makeOrphanFixture(libraryData: try encodedLibrary(referencing: "kept.png"))

        let preview = fixture.store.collectOrphanedImagesChecked(dryRun: true, imageStore: fixture.imageStore)
        XCTAssertEqual(preview, .completed(.init(removed: ["orphan.png"])))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))

        let result = fixture.store.collectOrphanedImagesChecked(dryRun: false, imageStore: fixture.imageStore)
        XCTAssertEqual(result, .completed(.init(removed: ["orphan.png"])))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))

        // Delegating convenience method also removes orphans when the library is healthy.
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fixture.imagesDirectory.appendingPathComponent("orphan2.png"))
        XCTAssertEqual(fixture.store.collectOrphanedImages(dryRun: false), ["orphan2.png"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan2.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))
    }

    func testGuardedOrphanImageCleanupRefusesCorruptLibrary() throws {
        let fixture = try makeOrphanFixture(libraryData: Data("{not valid json".utf8))

        XCTAssertEqual(
            fixture.store.collectOrphanedImagesChecked(dryRun: false, imageStore: fixture.imageStore),
            .refusedUnhealthy
        )
        XCTAssertEqual(fixture.store.collectOrphanedImages(dryRun: false), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan.png").path))
    }

    func testGuardedOrphanImageCleanupRefusesEvictedOrMissingLibrary() throws {
        let fixture = try makeOrphanFixture(libraryData: nil, expectsExistingLibrary: true)

        XCTAssertEqual(
            fixture.store.collectOrphanedImagesChecked(dryRun: false, imageStore: fixture.imageStore),
            .refusedUnhealthy
        )
        XCTAssertEqual(fixture.store.collectOrphanedImages(dryRun: false), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan.png").path))
    }

    func testGuardedOrphanImageCleanupRefusesBlankLibrary() throws {
        let fixture = try makeOrphanFixture(libraryData: Data())

        XCTAssertTrue(fixture.store.isSecretCleanupHeld)
        XCTAssertEqual(
            fixture.store.collectOrphanedImagesChecked(dryRun: false, imageStore: fixture.imageStore),
            .refusedUnhealthy
        )
        XCTAssertEqual(fixture.store.collectOrphanedImages(dryRun: false), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan.png").path))
    }

    func testGuardedOrphanImageCleanupRefusesConflictedLibrary() throws {
        let fixture = try makeOrphanFixture(libraryData: try encodedLibrary(referencing: "kept.png"))
        _ = fixture.store.storePendingConflicts([
            SnippetStore.ConflictVersion(url: fixture.libraryURL, modificationDate: nil, deviceName: "Other Mac")
        ])

        XCTAssertEqual(
            fixture.store.collectOrphanedImagesChecked(dryRun: false, imageStore: fixture.imageStore),
            .refusedUnhealthy
        )
        XCTAssertEqual(fixture.store.collectOrphanedImages(dryRun: false), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan.png").path))
    }

    func testGuardedOrphanImageCleanupDefersWhenLibraryChangedExternally() throws {
        let fixture = try makeOrphanFixture(libraryData: try encodedLibrary(referencing: "kept.png"))
        try encodedLibrary(referencing: "orphan.png").write(to: fixture.libraryURL)

        XCTAssertEqual(
            fixture.store.collectOrphanedImagesChecked(dryRun: false, imageStore: fixture.imageStore),
            .deferredRemoteChange
        )
        XCTAssertEqual(fixture.store.collectOrphanedImages(dryRun: false), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("kept.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.imagesDirectory.appendingPathComponent("orphan.png").path))
    }
}
