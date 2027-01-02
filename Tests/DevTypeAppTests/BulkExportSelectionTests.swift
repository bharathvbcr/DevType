import AppKit
import XCTest
import ExpanderEngine
import SourceTreeTestSupport
@testable import DevTypeAppCore

/// The bulk bar's "Export…" button.
///
/// The handler `bulkExportSelected` existed since the bulk bar was built, and all three
/// string tables already carried `manager.bulk.export` — but no `#selector` ever referenced
/// it, so the button was never constructed and the action could not fire. Wiring it up
/// exposed a second problem: the handler called `LibraryExporter.present(from:)`, which
/// reads `store.loadGroups()` and writes the *whole* library. Under a label reading
/// "3 selected" that silently exports all 400 snippets.
///
/// `restrict(_:to:)` is the narrowing that makes the button mean what it says. The save
/// panel itself is not exercised here — `present` needs an `NSSavePanel` and a window.
final class BulkExportSelectionTests: XCTestCase {

    private func snippet(_ trigger: String) -> SnippetModel {
        SnippetModel(title: trigger, triggerKeyword: trigger, replacementText: "body-\(trigger)")
    }

    private func group(_ name: String, _ snippets: [SnippetModel]) -> SnippetGroup {
        SnippetGroup(name: name, snippets: snippets)
    }

    /// The regression: a selection must not drag the rest of the library into the file.
    func testRestrictKeepsOnlySelectedSnippets() {
        let keep = snippet("aaa")
        let drop = snippet("bbb")
        let alsoKeep = snippet("ccc")
        let groups = [group("One", [keep, drop]), group("Two", [alsoKeep])]

        let result = LibraryExporter.restrict(groups, to: [keep.id, alsoKeep.id])

        let exported = result.flatMap(\.snippets).map(\.triggerKeyword).sorted()
        XCTAssertEqual(exported, ["aaa", "ccc"],
                       "Export must contain exactly the selected snippets, not the whole library.")
    }

    /// A group with nothing selected should not appear as an empty shell — Espanso and CSV
    /// re-import both treat an empty group as a real (useless) group.
    func testRestrictDropsGroupsWithNothingSelected() {
        let keep = snippet("aaa")
        let groups = [group("One", [keep]), group("Untouched", [snippet("bbb"), snippet("ccc")])]

        let result = LibraryExporter.restrict(groups, to: [keep.id])

        XCTAssertEqual(result.map(\.name), ["One"])
    }

    /// Surviving groups keep their identity so a round-trip re-import lands snippets back
    /// in the right group rather than in a flattened default.
    func testRestrictPreservesGroupMetadata() {
        let keep = snippet("aaa")
        let source = SnippetGroup(
            name: "Shell Commands",
            symbol: "terminal.fill",
            colorHex: "#F24A3D",
            snippets: [keep, snippet("bbb")]
        )

        let result = LibraryExporter.restrict([source], to: [keep.id])

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.id, source.id)
        XCTAssertEqual(result.first?.name, "Shell Commands")
        XCTAssertEqual(result.first?.symbol, "terminal.fill")
        XCTAssertEqual(result.first?.colorHex, "#F24A3D")
    }

    /// `nil` is the menu-bar / utility-bar path, which still exports everything.
    func testNilRestrictionExportsWholeLibrary() {
        let groups = [group("One", [snippet("aaa"), snippet("bbb")]), group("Two", [snippet("ccc")])]

        let result = LibraryExporter.restrict(groups, to: nil)

        XCTAssertEqual(result.flatMap(\.snippets).count, 3)
        XCTAssertEqual(result.map(\.name), ["One", "Two"])
    }

    /// Recursive group subtree collection preserves parent and descendant snippets while excluding unrelated groups.
    func testRestrictWithGroupTreeSubtreeCollectsParentAndDescendantSnippets() {
        let parentSnippet = snippet("parent-trigger")
        let childSnippet = snippet("child-trigger")
        let grandchildSnippet = snippet("grandchild-trigger")
        let unrelatedSnippet = snippet("other-trigger")

        let parent = SnippetGroup(name: "Parent", snippets: [parentSnippet])
        let child = SnippetGroup(name: "Child", snippets: [childSnippet], parentID: parent.id)
        let grandchild = SnippetGroup(name: "Grandchild", snippets: [grandchildSnippet], parentID: child.id)
        let other = SnippetGroup(name: "Other", snippets: [unrelatedSnippet])
        let allGroups = [parent, child, grandchild, other]

        let tree = SnippetGroupTree(groups: allGroups)
        let subtreeSnippetIDs = Set(tree.snippets(inSubtreeOf: parent.id).map(\.id))
        let result = LibraryExporter.restrict(allGroups, to: subtreeSnippetIDs)

        XCTAssertEqual(result.map(\.name), ["Parent", "Child", "Grandchild"])
        XCTAssertEqual(
            result.flatMap(\.snippets).map(\.triggerKeyword).sorted(),
            ["child-trigger", "grandchild-trigger", "parent-trigger"]
        )
    }

    /// An empty group subtree yields no snippet IDs and produces an empty export set.
    func testRestrictWithEmptySubtreeProducesEmptyResult() {
        let emptyParent = SnippetGroup(name: "EmptyParent", snippets: [])
        let emptyChild = SnippetGroup(name: "EmptyChild", snippets: [], parentID: emptyParent.id)
        let populated = SnippetGroup(name: "Populated", snippets: [snippet("keep")])
        let allGroups = [emptyParent, emptyChild, populated]

        let tree = SnippetGroupTree(groups: allGroups)
        let subtreeSnippetIDs = Set(tree.snippets(inSubtreeOf: emptyParent.id).map(\.id))

        XCTAssertTrue(subtreeSnippetIDs.isEmpty)
        XCTAssertTrue(LibraryExporter.restrict(allGroups, to: subtreeSnippetIDs).isEmpty)
    }

    /// The subset JSON path goes through the same envelope as a full export, so a
    /// selection export re-imports exactly like a library export does.
    func testSubsetJSONRoundTripsThroughTheLibraryEnvelope() throws {
        let keep = snippet("aaa")
        let groups = LibraryExporter.restrict(
            [group("One", [keep, snippet("bbb")])],
            to: [keep.id]
        )

        let data = try SnippetStore.exportLibraryData(groups: groups)
        let decoded = try SnippetStore.decodeSnippets(from: data)

        XCTAssertEqual(decoded.map(\.triggerKeyword), ["aaa"])
    }

    func testSlowExportIsSingleFlightVisibleAndDoesNotExposeRawErrors() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/LibraryExporter.swift")

        XCTAssertTrue(source.contains("SnippetOperationGate"))
        XCTAssertTrue(source.contains("DevTypeProgressPresentation.present("))
        XCTAssertTrue(source.contains("export.progress.title"))
        XCTAssertTrue(source.contains("DispatchQueue.global(qos: .userInitiated).async"))
        XCTAssertFalse(
            source.contains("message: error.localizedDescription"),
            "Filesystem and serializer descriptions can include paths or source payloads."
        )
        XCTAssertFalse(
            source.contains("loc.s(\"export.done.body\", count, url.path)"),
            "Success should identify the safe format without echoing an absolute destination path."
        )
    }

    func testExportFailureMessagesDiscardPathsAndSerializerPayloads() {
        let loc = LocalizationManager()
        let privateDetail = "/Users/private/export/token-secret"
        let failures: [Error] = [
            CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: privateDetail]),
            CocoaError(.fileWriteOutOfSpace, userInfo: [NSFilePathErrorKey: privateDetail]),
            SnippetExporter.ExportError.yamlSerializationFailed(privateDetail),
            NSError(
                domain: "private.provider.\(privateDetail)",
                code: 99,
                userInfo: [NSLocalizedDescriptionKey: privateDetail]
            )
        ]

        for failure in failures {
            let message = LibraryExporter.failureMessage(
                for: failure,
                choice: .espansoYAML,
                loc: loc
            )
            XCTAssertFalse(message.contains(privateDetail), "Private export detail leaked: \(message)")
            XCTAssertFalse(message.contains("/Users/private"), "Private export path leaked: \(message)")
            XCTAssertNotEqual(message, failure.localizedDescription)
            XCTAssertGreaterThan(message.count, 20, "Failure guidance should remain actionable.")
        }
    }

    func testFilesystemFailureThrowsInsteadOfProducingAnExportReceipt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-export-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocker = root.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blocker)
        let target = blocker.appendingPathComponent("snippets.json")

        XCTAssertThrowsError(
            try LibraryExporter.write(
                choice: .json,
                groups: [group("One", [snippet("aaa")])],
                to: target
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}

/// The Espanso *folder* export — one match file per group.
///
/// `SnippetExporter.espansoYAMLFiles(from:)` could already produce this layout but nothing
/// called it, so the exporter only ever offered a single concatenated document. Espanso
/// itself reads a `match/` directory, which is also what users keep in version control.
final class EspansoDirectoryExportTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-export-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func snippet(_ trigger: String) -> SnippetModel {
        SnippetModel(title: trigger, triggerKeyword: trigger, replacementText: "body-\(trigger)")
    }

    func testWritesOneFilePerGroup() throws {
        let target = root.appendingPathComponent("match")
        try LibraryExporter.writeEspansoDirectory(
            groups: [
                SnippetGroup(name: "Shell", snippets: [snippet("aaa")]),
                SnippetGroup(name: "Email", snippets: [snippet("bbb"), snippet("ccc")]),
            ],
            to: target
        )

        let written = try FileManager.default
            .contentsOfDirectory(atPath: target.path)
            .sorted()
        XCTAssertEqual(written.count, 2, "one file per group, got \(written)")
        let joined = try written
            .map { try String(contentsOf: target.appendingPathComponent($0), encoding: .utf8) }
            .joined()
        XCTAssertTrue(joined.contains("aaa"))
        XCTAssertTrue(joined.contains("bbb"))
        XCTAssertTrue(joined.contains("ccc"))
    }

    /// The staging directory must not survive a successful export.
    func testLeavesNoStagingDirectoryBehind() throws {
        try LibraryExporter.writeEspansoDirectory(
            groups: [SnippetGroup(name: "Shell", snippets: [snippet("aaa")])],
            to: root.appendingPathComponent("match")
        )

        let leftovers = try FileManager.default
            .contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".devtype-export-") }
        XCTAssertTrue(leftovers.isEmpty, "staging directory leaked: \(leftovers)")
    }

    /// Re-exporting over an existing folder replaces it rather than merging into it, so a
    /// group deleted since the last export does not linger as a stale match file.
    func testReexportReplacesRatherThanMerges() throws {
        let target = root.appendingPathComponent("match")
        try LibraryExporter.writeEspansoDirectory(
            groups: [
                SnippetGroup(name: "Shell", snippets: [snippet("aaa")]),
                SnippetGroup(name: "Retired", snippets: [snippet("bbb")]),
            ],
            to: target
        )
        try LibraryExporter.writeEspansoDirectory(
            groups: [SnippetGroup(name: "Shell", snippets: [snippet("aaa")])],
            to: target
        )

        let written = try FileManager.default.contentsOfDirectory(atPath: target.path)
        XCTAssertEqual(written.count, 1, "stale group file survived re-export: \(written)")
    }

    /// A selection export and a folder export compose: the folder holds only the selection.
    func testComposesWithSelectionRestriction() throws {
        let keep = snippet("aaa")
        let target = root.appendingPathComponent("match")
        let groups = LibraryExporter.restrict(
            [SnippetGroup(name: "Shell", snippets: [keep, snippet("bbb")])],
            to: [keep.id]
        )

        try LibraryExporter.writeEspansoDirectory(groups: groups, to: target)

        let files = try FileManager.default.contentsOfDirectory(atPath: target.path)
        let contents = try String(
            contentsOf: target.appendingPathComponent(files[0]),
            encoding: .utf8
        )
        XCTAssertTrue(contents.contains("aaa"))
        XCTAssertFalse(contents.contains("bbb"), "unselected snippet leaked into the export")
    }

    private func makePNGData(seed: UInt8) throws -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4 + Int(seed),
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep, let pixels = rep.bitmapData else {
            throw NSError(domain: "tests", code: 1, userInfo: [NSLocalizedDescriptionKey: "PNG buffer failed"])
        }
        let byteCount = rep.bytesPerRow * rep.pixelsHigh
        for index in 0..<byteCount {
            pixels[index] = seed
        }
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "PNG encode failed"])
        }
        return png
    }

    func testDirectoryExportPlacesImageBytesBesideTheMatchFile() throws {
        let images = root.appendingPathComponent("Images", isDirectory: true)
        let imageStore = ImageAttachmentStore(directory: images)
        let png = try makePNGData(seed: 8)
        let storedName = try imageStore.save(data: png, preferredExtension: "png")
        let snippet = SnippetModel(title: ":logo", triggerKeyword: ":logo", replacementText: "", imagePath: storedName)
        let target = root.appendingPathComponent("match", isDirectory: true)

        try LibraryExporter.writeEspansoDirectory(
            groups: [SnippetGroup(name: "Images", snippets: [snippet])],
            to: target,
            options: SnippetExporter.Options(imageStore: imageStore)
        )

        let files = try FileManager.default.contentsOfDirectory(atPath: target.path)
        let yamlName = try XCTUnwrap(files.first { $0.hasSuffix(".yml") })
        let yaml = try String(contentsOf: target.appendingPathComponent(yamlName), encoding: .utf8)
        XCTAssertTrue(yaml.contains("image_path: images/"))
        XCTAssertFalse(yaml.contains(images.path))
        XCTAssertFalse(yaml.contains("\\"))
        let imageURL = target.appendingPathComponent("images").appendingPathComponent(storedName)
        XCTAssertEqual(try Data(contentsOf: imageURL), png)

        let importedStore = ImageAttachmentStore(directory: root.appendingPathComponent("imported", isDirectory: true))
        let result = try EspansoImporter.importFrom(target, imageStore: importedStore)
        XCTAssertEqual(result.imageCount, 1)
        let imported = try XCTUnwrap(result.groups.flatMap(\.snippets).first)
        XCTAssertEqual(try Data(contentsOf: importedStore.url(forImagePath: imported.imagePath)), png)

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".devtype-export-") }
        XCTAssertTrue(leftovers.isEmpty, "staging directory leaked: \(leftovers)")
    }

    func testImageCopyFailureLeavesDestinationUntouchedAndRemovesStaging() throws {
        let images = root.appendingPathComponent("Images", isDirectory: true)
        let imageStore = ImageAttachmentStore(directory: images)
        let first = try makePNGData(seed: 1)
        let second = try makePNGData(seed: 2)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        try first.write(to: images.appendingPathComponent("one.png"), options: .atomic)
        try second.write(to: images.appendingPathComponent("two.png"), options: .atomic)
        let group = SnippetGroup(name: "Pics", snippets: [
            SnippetModel(title: ":one", triggerKeyword: ":one", replacementText: "", imagePath: "one.png"),
            SnippetModel(title: ":two", triggerKeyword: ":two", replacementText: "", imagePath: "two.png"),
        ])
        let target = root.appendingPathComponent("match", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let sentinel = target.appendingPathComponent("sentinel.txt")
        try Data("keep".utf8).write(to: sentinel)

        var copies = 0
        XCTAssertThrowsError(try LibraryExporter.writeEspansoDirectory(
            groups: [group],
            to: target,
            options: SnippetExporter.Options(imageStore: imageStore),
            writingImage: { url, data in
                copies += 1
                if copies > 1 { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            }
        ))
        XCTAssertEqual(copies, 2)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("images").path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".devtype-export-") }
        XCTAssertTrue(leftovers.isEmpty, "staging directory leaked: \(leftovers)")
    }
}
