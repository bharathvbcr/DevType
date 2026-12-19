import XCTest
@testable import ExpanderEngine

/// The store must never write a library it cannot read back. Library reads stop at
/// `LibraryConflictRecovery.maximumCandidateBytes`, so every write of a whole library, a per-group
/// file or a conflict adoption enforces that same bound before anything touches disk. A refused
/// write keeps the last good library in memory and on disk, so the next launch still reads it.
final class SnippetStoreWriteBoundTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeWriteBound-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        super.tearDown()
    }

    private var ceiling: Int { LibraryConflictRecovery.maximumCandidateBytes }

    private func makeStore(at url: URL, support: URL, expectsExisting: Bool = false) -> SnippetStore {
        SnippetStore(
            location: SnippetStore.Location(fileURL: url, expectsExistingLibrary: expectsExisting),
            localSupportDirectory: support,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore()),
            secretPurgeEnabled: false
        )
    }

    private func keptGroups() -> [SnippetGroup] {
        [SnippetGroup(name: "Kept", snippets: [
            SnippetModel(title: "Kept", triggerKeyword: ":kept", replacementText: "kept")
        ])]
    }

    /// A group whose one replacement text is `byteCount` ASCII bytes, so its encoding is at least
    /// that large.
    private func bulkyGroup(_ name: String, trigger: String, byteCount: Int) -> SnippetGroup {
        SnippetGroup(name: name, snippets: [
            SnippetModel(title: name, triggerKeyword: trigger, replacementText: String(repeating: "x", count: byteCount))
        ])
    }

    private func backupNames(in support: URL) -> Set<String> {
        let directory = support.appendingPathComponent("Backups", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names)
    }

    private func fileSize(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? -1
    }

    /// Saves the kept library into a fresh folder, runs `write` against it, and checks that the
    /// write was refused, that nothing on disk changed, and that a new store (the next launch)
    /// still reads the kept library.
    private func assertOverLimitWriteIsRefused(
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        write: (SnippetStore) -> SnippetStore.SaveOutcome
    ) throws -> SnippetStore.SaveOutcome {
        let folder = root.appendingPathComponent(label, isDirectory: true)
        let support = folder.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("snippets.json")
        let store = makeStore(at: url, support: support)
        XCTAssertTrue(store.saveGroups(keptGroups()).didSave, label, file: file, line: line)
        let goodBytes = try Data(contentsOf: url)
        let backupsBefore = backupNames(in: support)

        let outcome = write(store)

        XCTAssertFalse(
            outcome.didSave,
            "\(label): a library over the \(ceiling)-byte read limit was reported saved; "
                + "the file is now \(fileSize(url)) bytes",
            file: file, line: line
        )
        XCTAssertEqual(
            try Data(contentsOf: url), goodBytes,
            "\(label): the last good library on disk was replaced (now \(fileSize(url)) bytes)",
            file: file, line: line
        )
        XCTAssertEqual(
            backupNames(in: support), backupsBefore,
            "\(label): a refused write must not rotate or add backups", file: file, line: line
        )
        XCTAssertEqual(store.loadGroups().map(\.name), ["Kept"], "\(label): in-memory library", file: file, line: line)
        XCTAssertEqual(
            store.currentBaseSnapshot()?.groups.map(\.name), ["Kept"],
            "\(label): the base snapshot must still describe the library on disk", file: file, line: line
        )

        let relaunched = makeStore(at: url, support: support, expectsExisting: true)
        XCTAssertFalse(
            relaunched.isLibraryReadFailed,
            "\(label): the next launch cannot read the library: "
                + "\(String(describing: relaunched.libraryReadFailureReason))",
            file: file, line: line
        )
        XCTAssertEqual(
            relaunched.loadGroups().map(\.name), ["Kept"],
            "\(label): what the next launch shows", file: file, line: line
        )
        return outcome
    }

    private func assertTooLarge(
        _ outcome: SnippetStore.SaveOutcome,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case .libraryTooLarge(let byteCount, let limit) = outcome else {
            return XCTFail("\(label): expected .libraryTooLarge, got \(outcome)", file: file, line: line)
        }
        XCTAssertGreaterThan(byteCount, ceiling, label, file: file, line: line)
        XCTAssertEqual(limit, ceiling, "\(label): the write bound is the read bound", file: file, line: line)
        XCTAssertEqual(outcome.diagnosticLabel, "libraryTooLarge", file: file, line: line)
    }

    func testOverLimitSaveImportAndForcedOverwriteAreRefusedAndTheNextLaunchReadsTheLastGoodLibrary() throws {
        let oversized = bulkyGroup("Huge", trigger: ":huge", byteCount: ceiling + 1)

        assertTooLarge(try assertOverLimitWriteIsRefused("save") { store in
            store.saveGroups(store.loadGroups() + [oversized])
        }, "save")
        assertTooLarge(try assertOverLimitWriteIsRefused("import") { store in
            store.importGroups([oversized], mode: .intoNewGroup).outcome
        }, "import")
        assertTooLarge(try assertOverLimitWriteIsRefused("forced overwrite") { store in
            store.forceOverwriteLibrary(with: store.loadGroups() + [oversized]).outcome
        }, "forced overwrite")
    }

    /// The bound is inclusive: exactly the read ceiling is writable, one byte more is not.
    func testWriteBoundAcceptsExactlyTheReadCeilingAndRefusesOneByteMore() throws {
        XCTAssertNoThrow(try SnippetStore.requireWithinReadBound(Data(count: 16), ceiling: 16))
        XCTAssertThrowsError(try SnippetStore.requireWithinReadBound(Data(count: 17), ceiling: 16)) { error in
            XCTAssertEqual(
                error as? SnippetStore.OversizedLibraryWrite,
                SnippetStore.OversizedLibraryWrite(byteCount: 17, ceiling: 16)
            )
        }
        let message = SnippetStore.SaveOutcome.libraryTooLargeMessage(byteCount: ceiling + 1, limit: ceiling)
        XCTAssertFalse(message.contains("library.save.tooLarge"), "the refusal must have a user-facing string")
    }

    /// Each group's file is read with the same per-file bound, so a group file over it would make
    /// the whole directory library unreadable. The refusal comes before any file is rewritten.
    func testOverLimitGroupFileIsRefusedBeforeAnyFileOfADirectoryLibraryChanges() throws {
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let store = makeStore(at: root.appendingPathComponent("snippets.json"), support: support)
        XCTAssertTrue(store.saveGroups(keptGroups()).didSave)
        let destination = root.appendingPathComponent("Library", isDirectory: true)
        let migration = store.migrateToDirectoryLibrary(at: destination)
        XCTAssertTrue(migration.success, migration.message ?? "migration failed")

        let dirStore = makeStore(at: destination, support: support, expectsExisting: true)
        XCTAssertEqual(dirStore.loadGroups().map(\.name), ["Kept"])
        let before = LibraryDirectoryFormat.scanDigests(at: destination)
        let backupsBefore = backupNames(in: support)

        var renamed = dirStore.loadGroups()
        renamed[0].name = "Kept Renamed"
        let outcome = dirStore.saveGroups(renamed + [bulkyGroup("Huge", trigger: ":huge", byteCount: ceiling + 1)])

        XCTAssertFalse(outcome.didSave, "a group file over the read limit was reported saved")
        assertTooLarge(outcome, "directory save")
        XCTAssertEqual(
            LibraryDirectoryFormat.scanDigests(at: destination).fileDigests, before.fileDigests,
            "a refused save rewrote or added files in the directory library"
        )
        XCTAssertEqual(backupNames(in: support), backupsBefore, "a refused save must not add backups")
        XCTAssertEqual(dirStore.loadGroups().map(\.name), ["Kept"])

        let relaunched = makeStore(at: destination, support: support, expectsExisting: true)
        XCTAssertFalse(
            relaunched.isLibraryReadFailed,
            "the next launch cannot read the library: \(String(describing: relaunched.libraryReadFailureReason))"
        )
        XCTAssertEqual(relaunched.loadGroups().map(\.name), ["Kept"])
    }

    /// Two versions that are each under the limit can merge into a library over it. Adopting that
    /// merge must be refused before the live file is touched, and the conflict stays open.
    func testOverLimitConflictMergeIsRefusedBeforeTheLiveLibraryChanges() throws {
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("snippets.json")
        let store = makeStore(at: url, support: support)
        let half = ceiling / 2 + 1_024
        let local = bulkyGroup("Local", trigger: ":local", byteCount: half)
        XCTAssertTrue(store.saveGroups([local]).didSave)
        // No common ancestor: the merge is the union of both sides.
        store.baseSnapshots.invalidate(for: url)
        let goodBytes = try Data(contentsOf: url)

        let remote = bulkyGroup("Remote", trigger: ":remote", byteCount: half)
        let conflictCopy = root.appendingPathComponent("snippets (MacBook's conflicted copy 2026-04-01).json")
        try JSONEncoder().encode(SnippetDocument(groups: [remote])).write(to: conflictCopy, options: .atomic)
        XCTAssertLessThanOrEqual(fileSize(conflictCopy), ceiling)
        XCTAssertFalse(store.unresolvedConflicts().isEmpty)

        let result = store.resolveConflicts(keeping: .merge)

        XCTAssertFalse(result.didAdopt, "a merged library over the read limit was adopted: \(result)")
        if case .adoptionFailed(let message, let recoveryURL) = result {
            // The same localized text a refused save shows, naming the limit.
            let limit = ByteCountFormatter.string(fromByteCount: Int64(ceiling), countStyle: .file)
            XCTAssertTrue(message.contains(limit), "the refusal must name the limit (\(limit)): \(message)")
            XCTAssertFalse(message.contains("library.save.tooLarge"), "the refusal must be localized: \(message)")
            XCTAssertNil(recoveryURL, "nothing was written, so there is no recovery folder")
        } else {
            XCTFail("expected adoptionFailed, got \(result)")
        }
        XCTAssertEqual(
            try Data(contentsOf: url), goodBytes,
            "the live library was replaced by a refused merge (now \(fileSize(url)) bytes)"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: conflictCopy.path), "the conflict copy must stay")
        let relaunched = makeStore(at: url, support: support, expectsExisting: true)
        XCTAssertFalse(
            relaunched.isLibraryReadFailed,
            "the next launch cannot read the library: \(String(describing: relaunched.libraryReadFailureReason))"
        )
        XCTAssertEqual(relaunched.loadGroups().map(\.name), ["Local"])
    }
}
