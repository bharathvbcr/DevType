import Foundation
import XCTest
@testable import ExpanderEngine

final class SnippetGroupTreeAndPinTests: XCTestCase {

    // MARK: - Backward-Compatible Schema v3 Codable

    func testSchemaVersionRemainsThree() {
        XCTAssertEqual(SnippetDocument.currentSchemaVersion, 3)
    }

    func testLegacyV3JSONWithoutIsPinnedOrParentIDDecodesCleanly() throws {
        let json = """
        {
          "schemaVersion": 3,
          "secrets": [],
          "groups": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Legacy Group",
              "snippets": [
                {
                  "id": "22222222-2222-2222-2222-222222222222",
                  "title": "Hello",
                  "triggerKeyword": ";hi",
                  "replacementText": "Hello, world!",
                  "tags": ["greeting"],
                  "isEnabled": true
                }
              ]
            }
          ]
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let doc = try JSONDecoder().decode(SnippetDocument.self, from: data)
        XCTAssertEqual(doc.schemaVersion, 3)
        XCTAssertEqual(doc.groups.count, 1)
        XCTAssertNil(doc.groups[0].parentID)
        XCTAssertEqual(doc.groups[0].snippets.count, 1)
        XCTAssertFalse(doc.groups[0].snippets[0].isPinned)
    }

    func testIsPinnedAndParentIDRoundTripThroughCodable() throws {
        let root = SnippetGroup(
            name: "Engineering",
            snippets: [
                SnippetModel(
                    title: "Standup",
                    triggerKeyword: ";su",
                    replacementText: "Yesterday / Today / Blockers",
                    isPinned: true
                )
            ]
        )
        let child = SnippetGroup(
            name: "Swift",
            snippets: [
                SnippetModel(
                    title: "Guard",
                    triggerKeyword: ";gl",
                    replacementText: "guard let value else { return }",
                    isPinned: false
                )
            ],
            parentID: root.id
        )
        let doc = SnippetDocument(groups: [root, child])
        let encoded = try JSONEncoder().encode(doc)
        let decoded = try JSONDecoder().decode(SnippetDocument.self, from: encoded)

        XCTAssertEqual(decoded.schemaVersion, 3)
        XCTAssertEqual(decoded.groups.count, 2)
        XCTAssertNil(decoded.groups[0].parentID)
        XCTAssertTrue(decoded.groups[0].snippets[0].isPinned)
        XCTAssertEqual(decoded.groups[1].parentID, root.id)
        XCTAssertFalse(decoded.groups[1].snippets[0].isPinned)
    }

    // MARK: - SnippetGroupTree Hierarchy & Safety

    func testTreeHierarchyDepthsAndDescendantPools() {
        let sRoot = SnippetModel(title: "Root", triggerKeyword: ";r", replacementText: "r")
        let sMid = SnippetModel(title: "Mid", triggerKeyword: ";m", replacementText: "m")
        let sLeaf = SnippetModel(title: "Leaf", triggerKeyword: ";l", replacementText: "l")

        let root = SnippetGroup(name: "Root", snippets: [sRoot])
        let mid = SnippetGroup(name: "Mid", snippets: [sMid], parentID: root.id)
        let leaf = SnippetGroup(name: "Leaf", snippets: [sLeaf], parentID: mid.id)
        let other = SnippetGroup(name: "Other", snippets: [])

        let tree = SnippetGroupTree(groups: [root, mid, leaf, other])

        XCTAssertEqual(tree.rootGroups().map(\.id), [root.id, other.id])
        XCTAssertEqual(tree.children(of: root.id).map(\.id), [mid.id])
        XCTAssertEqual(tree.children(of: mid.id).map(\.id), [leaf.id])
        XCTAssertTrue(tree.children(of: leaf.id).isEmpty)

        XCTAssertEqual(tree.depth(of: root.id), 1)
        XCTAssertEqual(tree.depth(of: mid.id), 2)
        XCTAssertEqual(tree.depth(of: leaf.id), 3)

        XCTAssertEqual(tree.subtreeHeight(of: root.id), 3)
        XCTAssertEqual(tree.subtreeHeight(of: mid.id), 2)
        XCTAssertEqual(tree.subtreeHeight(of: leaf.id), 1)

        XCTAssertTrue(tree.canAddChild(to: root.id))
        XCTAssertTrue(tree.canAddChild(to: mid.id))
        XCTAssertFalse(tree.canAddChild(to: leaf.id), "Max depth is 3")

        XCTAssertEqual(tree.snippets(inSubtreeOf: root.id).map(\.id), [sRoot.id, sMid.id, sLeaf.id])
        XCTAssertEqual(tree.totalSnippetCount(inSubtreeOf: root.id), 3)
        XCTAssertEqual(tree.totalSnippetCount(inSubtreeOf: mid.id), 2)
        XCTAssertEqual(tree.totalSnippetCount(inSubtreeOf: leaf.id), 1)
    }

    func testOrphanParentIDPromotesToRoot() {
        let missingParentID = UUID()
        let orphan = SnippetGroup(name: "Orphan", snippets: [], parentID: missingParentID)
        let tree = SnippetGroupTree(groups: [orphan])

        XCTAssertEqual(tree.rootGroups().map(\.id), [orphan.id])
        XCTAssertEqual(tree.depth(of: orphan.id), 1)
        XCTAssertNil(tree.effectiveParentID(for: orphan.id))
    }

    func testCycleInParentIDsIsBrokenSafely() {
        let idA = UUID()
        let idB = UUID()
        let a = SnippetGroup(id: idA, name: "A", snippets: [], parentID: idB)
        let b = SnippetGroup(id: idB, name: "B", snippets: [], parentID: idA)

        let tree = SnippetGroupTree(groups: [a, b])
        XCTAssertFalse(tree.rootGroups().isEmpty, "Cycle must break so at least one node is a root")
        XCTAssertEqual(tree.flattenedGroupsWithDepth().count, 2)
    }

    func testReparentValidationRejectsSelfAncestorAndDepthOverflow() {
        let root = SnippetGroup(name: "Root", snippets: [])
        let child = SnippetGroup(name: "Child", snippets: [], parentID: root.id)
        let grand = SnippetGroup(name: "Grand", snippets: [], parentID: child.id)
        let sibling = SnippetGroup(name: "Sibling", snippets: [])
        let siblingChild = SnippetGroup(name: "SiblingChild", snippets: [], parentID: sibling.id)

        let tree = SnippetGroupTree(groups: [root, child, grand, sibling, siblingChild])

        // Reject self-parenting
        XCTAssertFalse(tree.canReparent(groupID: root.id, toParent: root.id))
        // Reject ancestor cycle
        XCTAssertFalse(tree.canReparent(groupID: root.id, toParent: child.id))
        XCTAssertFalse(tree.canReparent(groupID: root.id, toParent: grand.id))
        // Reject depth overflow (sibling has height 2, placing under child at depth 2 would yield depth 4)
        XCTAssertFalse(tree.canReparent(groupID: sibling.id, toParent: child.id))
        // Allow placing height-2 subtree under root (depth 1 + height 2 = 3 <= maxDepth)
        XCTAssertTrue(tree.canReparent(groupID: sibling.id, toParent: root.id))
        // Allow promoting deep node to root
        XCTAssertTrue(tree.canReparent(groupID: grand.id, toParent: nil))

        var reparented = [root, child, grand, sibling, siblingChild]
        XCTAssertTrue(SnippetGroupTree.reparenting(grand.id, toParent: nil, in: &reparented))
        let promoted = reparented.first { $0.id == grand.id }
        XCTAssertNil(promoted?.parentID)
    }

    // MARK: - Command Palette Pinned Section

    func testCommandPaletteEmitsPinnedSectionFirstOnEmptyQuery() {
        CommandPaletteCatalog.invalidateCache()
        defer { CommandPaletteCatalog.invalidateCache() }

        let pinned = SnippetModel(
            title: "Daily Standup",
            triggerKeyword: ";su",
            replacementText: "Standup notes",
            isPinned: true
        )
        let regular = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello!",
            isPinned: false
        )
        let disabledPinned = SnippetModel(
            title: "Disabled Pinned",
            triggerKeyword: ";dp",
            replacementText: "Hidden",
            enabled: false,
            isPinned: true
        )
        let groups = [SnippetGroup(name: "Work", snippets: [regular, pinned, disabledPinned])]

        let rows = CommandPaletteCatalog.buildRows(query: "", groups: groups, loc: .shared, context: .none)

        guard case .header(.pinned) = rows.first else {
            return XCTFail("Expected .header(.pinned) at top of empty-query palette rows, got \(String(describing: rows.first))")
        }

        // Collect snippet rows immediately after .header(.pinned) up to the next header.
        var pinnedSectionIDs: [UUID] = []
        for row in rows.dropFirst() {
            if case .header = row { break }
            if case .snippet(let hit) = row {
                pinnedSectionIDs.append(hit.snippet.id)
            }
        }
        XCTAssertEqual(pinnedSectionIDs, [pinned.id], "Only enabled pinned snippets should appear in .pinned section")

        // Ensure pinned snippet is not duplicated in .snippets section.
        let allSnippetIDs: [UUID] = rows.compactMap { row in
            if case .snippet(let hit) = row { return hit.snippet.id }
            return nil
        }
        XCTAssertEqual(allSnippetIDs.filter { $0 == pinned.id }.count, 1)
    }

    func testCommandPaletteOmitsPinnedSectionWhenNoSnippetsArePinned() {
        CommandPaletteCatalog.invalidateCache()
        defer { CommandPaletteCatalog.invalidateCache() }

        let regular = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello!")
        let groups = [SnippetGroup(name: "Work", snippets: [regular])]
        let rows = CommandPaletteCatalog.buildRows(query: "", groups: groups, loc: .shared, context: .none)

        let hasPinnedHeader = rows.contains { row in
            if case .header(.pinned) = row { return true }
            return false
        }
        XCTAssertFalse(hasPinnedHeader)
    }
}
