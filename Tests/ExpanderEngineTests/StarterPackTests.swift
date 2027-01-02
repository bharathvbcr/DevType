import XCTest
@testable import ExpanderEngine

final class StarterPackTests: XCTestCase {

    private func makeIsolatedStore() throws -> (SnippetStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarterPackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            localSupportDirectory: root
        )
        return (store, root)
    }

    // MARK: - SnippetGroup Backward-Compatible Codable

    func testSnippetGroupDecodesLegacyJSONWithoutStarterPackID() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy Group",
          "prefix": "",
          "enabled": true,
          "snippets": []
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let group = try JSONDecoder().decode(SnippetGroup.self, from: data)
        XCTAssertEqual(group.name, "Legacy Group")
        XCTAssertNil(group.starterPackID)
    }

    func testSnippetGroupRoundTripsStarterPackID() throws {
        let original = SnippetGroup(
            name: "Symbols",
            prefix: "",
            enabled: true,
            starterPackID: "starter.symbols",
            snippets: []
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SnippetGroup.self, from: data)
        XCTAssertEqual(decoded.starterPackID, "starter.symbols")
        XCTAssertEqual(decoded, original)
    }

    // MARK: - Bundled Starter Pack Catalog

    func testAllBundledStarterPacksLoadViaDevTypeJSONImporter() throws {
        XCTAssertEqual(StarterPackCatalog.all.count, 3)

        for descriptor in StarterPackCatalog.all {
            let groups = try StarterPackCatalog.loadGroups(for: descriptor)
            XCTAssertEqual(groups.count, 1, "Expected one group for pack \(descriptor.id)")
            let group = try XCTUnwrap(groups.first)
            XCTAssertEqual(group.starterPackID, descriptor.id)
            XCTAssertFalse(group.snippets.isEmpty, "Pack \(descriptor.id) should have snippets")
            for snippet in group.snippets {
                XCTAssertFalse(snippet.triggerKeyword.isEmpty)
                XCTAssertFalse(snippet.replacementText.isEmpty)
            }
        }
    }

    // MARK: - Install, Idempotent Update, Enable/Disable, Uninstall

    func testInstallStarterPackAvoidsDuplicatesEvenAfterRename() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let pack = StarterPackCatalog.symbols
        let initialCount = store.loadGroups().count

        let firstResult = try store.installStarterPack(pack, mode: .merge)
        XCTAssertEqual(firstResult.groupsCreated.count, 1)
        XCTAssertGreaterThan(firstResult.snippetsAdded, 0)
        XCTAssertEqual(store.loadGroups().count, initialCount + 1)
        XCTAssertTrue(store.installedStarterPackIDs().contains(pack.id))

        // Rename the installed group; re-installing should still match by starterPackID
        // instead of creating a duplicate group.
        _ = store.mutateGroups { groups in
            if let idx = groups.firstIndex(where: { $0.starterPackID == pack.id }) {
                groups[idx].name = "My Custom Symbols"
            }
        }

        let secondResult = try store.installStarterPack(pack, mode: .merge)
        XCTAssertTrue(secondResult.groupsCreated.isEmpty)
        XCTAssertEqual(secondResult.groupsUpdated.count, 1)
        XCTAssertEqual(store.loadGroups().count, initialCount + 1)
        XCTAssertEqual(store.installedStarterPackGroup(id: pack.id)?.starterPackID, pack.id)
    }

    func testSetStarterPackEnabledAndUninstallCleanlyRemovesGroup() throws {
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let pack = StarterPackCatalog.emoji
        _ = try store.installStarterPack(pack, mode: .merge)
        XCTAssertEqual(store.installedStarterPackGroup(id: pack.id)?.enabled, true)

        XCTAssertEqual(store.setStarterPackEnabled(false, packID: pack.id), .saved)
        XCTAssertEqual(store.installedStarterPackGroup(id: pack.id)?.enabled, false)

        XCTAssertEqual(store.setStarterPackEnabled(true, packID: pack.id), .saved)
        XCTAssertEqual(store.installedStarterPackGroup(id: pack.id)?.enabled, true)

        XCTAssertEqual(store.uninstallStarterPack(id: pack.id), .saved)
        XCTAssertNil(store.installedStarterPackGroup(id: pack.id))
        XCTAssertFalse(store.installedStarterPackIDs().contains(pack.id))

        // Uninstalling a pack that is not installed returns .saved cleanly without failing.
        XCTAssertEqual(store.uninstallStarterPack(id: pack.id), .saved)
    }
}
