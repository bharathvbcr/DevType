import XCTest
@testable import ExpanderEngine

/// Conflict versions are folded oldest first, so each version's date must be the file's date
/// now, not one cached on a `URL` object that the store shares with its callers.
final class ConflictVersionOrderingTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeConflictOrder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func setModificationDate(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private let markers = Data("<<<<<<< ours\n{\"a\":1}\n=======\n{\"a\":2}\n>>>>>>> theirs\n".utf8)

    func testDiscoveryDatesAGitConflictByTheFileNotByAURLCachedValue() throws {
        let older = Date(timeIntervalSince1970: 1_780_000_000)
        let middle = older.addingTimeInterval(3_600)
        let newer = older.addingTimeInterval(7_200)

        let libraryPath = root.appendingPathComponent("snippets.json").path
        try markers.write(to: URL(fileURLWithPath: libraryPath))
        try setModificationDate(older, of: URL(fileURLWithPath: libraryPath))
        let copy = root.appendingPathComponent("snippets (MacBook's conflicted copy 2026-04-01).json")
        try markers.write(to: copy)
        try setModificationDate(middle, of: copy)

        // The store's library URL is one object, shared with whoever handed it over. Something
        // reads its date, then the file changes behind it.
        let shared = URL(fileURLWithPath: libraryPath)
        XCTAssertEqual(
            try shared.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, older
        )
        try (markers + Data("\n".utf8)).write(to: URL(fileURLWithPath: libraryPath))
        try setModificationDate(newer, of: URL(fileURLWithPath: libraryPath))

        let versions = SnippetStore.unresolvedConflicts(at: shared, iCloudVersions: { _ in [] })
        let git = try XCTUnwrap(versions.first { $0.source == .git })
        let dropbox = try XCTUnwrap(versions.first { $0.source == .dropbox })
        XCTAssertEqual(git.modificationDate, newer, "the git conflict was dated by a stale cached value")
        XCTAssertEqual(dropbox.modificationDate, middle)
        XCTAssertEqual(
            SnippetStore.chronologicalOrder(versions).map(\.source), [.dropbox, .git],
            "conflict versions must fold in the files' current date order"
        )
    }

    func testEqualDatesOrderByPathWhateverOrderDiscoveryReturns() throws {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        func version(
            _ name: String,
            _ source: SnippetStore.ConflictVersion.Source,
            device: String
        ) -> SnippetStore.ConflictVersion {
            SnippetStore.ConflictVersion(
                url: root.appendingPathComponent(name),
                modificationDate: date,
                deviceName: device,
                source: source,
                groupName: nil,
                targetFileURL: root.appendingPathComponent("snippets.json")
            )
        }
        let a = version("snippets (A's conflicted copy).json", .dropbox, device: "A")
        let b = version("snippets.sync-conflict-B.json", .syncthing, device: "B")
        let undated = SnippetStore.ConflictVersion(
            url: root.appendingPathComponent("snippets - Copy.json"),
            modificationDate: nil,
            deviceName: "C",
            source: .oneDrive,
            groupName: nil,
            targetFileURL: root.appendingPathComponent("snippets.json")
        )
        let expected = [undated.url, a.url, b.url]
        for permutation in [[a, b, undated], [b, undated, a], [undated, b, a], [b, a, undated]] {
            XCTAssertEqual(SnippetStore.chronologicalOrder(permutation).map(\.url), expected)
        }
    }
}
