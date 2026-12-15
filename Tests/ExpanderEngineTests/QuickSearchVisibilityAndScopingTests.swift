import XCTest
@testable import ExpanderEngine

final class QuickSearchVisibilityAndScopingTests: XCTestCase {

    override func setUp() {
        super.setUp()
        CommandPaletteCatalog.invalidateCache()
        SnippetSearch.invalidateIndexCache()
    }

    override func tearDown() {
        CommandPaletteCatalog.invalidateCache()
        SnippetSearch.invalidateIndexCache()
        super.tearDown()
    }

    // MARK: - SnippetGroup Codable migration

    func testLegacyGroupJSONWithoutIncludeInQuickSearchDecodesAsTrue() throws {
        let legacyJSON = """
        {
            "id": "11111111-1111-1111-1111-111111111111",
            "name": "Legacy Group",
            "enabled": true,
            "symbol": "folder.fill",
            "colorHex": "",
            "includeApps": [],
            "excludeApps": [],
            "snippets": []
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(SnippetGroup.self, from: data)
        XCTAssertEqual(decoded.name, "Legacy Group")
        XCTAssertTrue(decoded.includeInQuickSearch)
    }

    func testGroupIncludeInQuickSearchFalseRoundTripsThroughCodable() throws {
        let group = SnippetGroup(
            name: "Autocorrect",
            enabled: true,
            snippets: [
                SnippetModel(title: "Fix teh", triggerKeyword: "teh", replacementText: "the")
            ],
            includeInQuickSearch: false
        )
        let data = try JSONEncoder().encode(group)
        let decoded = try JSONDecoder().decode(SnippetGroup.self, from: data)
        XCTAssertFalse(decoded.includeInQuickSearch)
        XCTAssertEqual(decoded, group)
    }

    // MARK: - includeInQuickSearch filtering vs typed expansion

    func testIncludeInQuickSearchFalseHidesGroupFromInlineSearchWhileKeepingTypedExpansionActive() {
        let hiddenSnippet = SnippetModel(title: "Fix teh", triggerKeyword: "teh", replacementText: "the")
        let visibleSnippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello")
        let hiddenGroup = SnippetGroup(
            name: "Autocorrect",
            enabled: true,
            snippets: [hiddenSnippet],
            includeInQuickSearch: false
        )
        let visibleGroup = SnippetGroup(
            name: "General",
            enabled: true,
            snippets: [visibleSnippet],
            includeInQuickSearch: true
        )
        let groups = [hiddenGroup, visibleGroup]

        // Typed expansion still sees the hidden group's snippet as enabled.
        let expandable = SnippetStore.expandableSnippets(in: groups)
        let expandedHidden = expandable.first(where: { $0.id == hiddenSnippet.id })
        XCTAssertEqual(expandedHidden?.enabled, true)

        // Empty-query Inline Search omits the hidden group.
        let emptyRows = CommandPaletteCatalog.buildRows(
            query: "",
            groups: groups,
            loc: .shared,
            commandLimit: 0
        )
        let emptyIDs = snippetHits(in: emptyRows).map(\.snippet.id)
        XCTAssertTrue(emptyIDs.contains(visibleSnippet.id))
        XCTAssertFalse(emptyIDs.contains(hiddenSnippet.id))

        // Non-empty-query Inline Search also omits the hidden group.
        let queryRows = CommandPaletteCatalog.buildRows(
            query: "teh",
            groups: groups,
            loc: .shared,
            commandLimit: 0
        )
        XCTAssertTrue(snippetHits(in: queryRows).isEmpty)
    }

    // MARK: - Scoped section partitioning

    func testEmptyQueryShowsOnlyInScopeSnippetsAndOmitsOtherAppsSection() {
        let slackSnippet = SnippetModel(title: "Slack Standup", triggerKeyword: ";standup", replacementText: "Daily update")
        let xcodeSnippet = SnippetModel(title: "Xcode PR", triggerKeyword: ";pr", replacementText: "Pull request")
        let globalSnippet = SnippetModel(title: "Global Sig", triggerKeyword: ";sig", replacementText: "Best")

        let groups = [
            SnippetGroup(name: "Slack", includeApps: ["com.tinyspeck.slackmacgap"], snippets: [slackSnippet]),
            SnippetGroup(name: "Xcode", includeApps: ["com.apple.dt.Xcode"], snippets: [xcodeSnippet]),
            SnippetGroup(name: "General", snippets: [globalSnippet])
        ]

        let slackContext = ScopeMatchContext(bundleID: "com.tinyspeck.slackmacgap")
        let rows = CommandPaletteCatalog.buildRows(
            query: "",
            groups: groups,
            loc: .shared,
            commandLimit: 0,
            scopeContext: slackContext
        )

        let headers = sectionHeaders(in: rows)
        XCTAssertTrue(headers.contains(.snippets))
        XCTAssertFalse(headers.contains(.otherApps), "Empty query must not expose out-of-scope snippets.")

        let ids = snippetHits(in: rows).map(\.snippet.id)
        XCTAssertTrue(ids.contains(slackSnippet.id))
        XCTAssertTrue(ids.contains(globalSnippet.id))
        XCTAssertFalse(ids.contains(xcodeSnippet.id))
    }

    func testNonEmptyQueryPartitionsInScopeAheadOfDimmedOtherAppsSection() {
        let slackSnippet = SnippetModel(title: "Deploy Note", triggerKeyword: ";deploy-slack", replacementText: "Deployed to prod")
        let xcodeSnippet = SnippetModel(title: "Deploy Script", triggerKeyword: ";deploy", replacementText: "./deploy.sh")
        let excludedSnippet = SnippetModel(
            title: "Deploy Mail",
            triggerKeyword: ";deploy-mail",
            replacementText: "Deployment complete",
            excludeApps: ["com.tinyspeck.slackmacgap"]
        )

        let groups = [
            SnippetGroup(name: "Slack", includeApps: ["com.tinyspeck.slackmacgap"], snippets: [slackSnippet]),
            SnippetGroup(name: "Xcode", includeApps: ["com.apple.dt.Xcode"], snippets: [xcodeSnippet]),
            SnippetGroup(name: "General", snippets: [excludedSnippet])
        ]

        let slackContext = ScopeMatchContext(bundleID: "com.tinyspeck.slackmacgap")
        let rows = CommandPaletteCatalog.buildRows(
            query: "deploy",
            groups: groups,
            loc: .shared,
            commandLimit: 0,
            scopeContext: slackContext
        )

        let headers = sectionHeaders(in: rows)
        XCTAssertEqual(headers, [.snippets, .otherApps])

        guard let snippetsHeaderIdx = rows.firstIndex(of: .header(.snippets)),
              let otherAppsHeaderIdx = rows.firstIndex(of: .header(.otherApps)) else {
            return XCTFail("Expected both .snippets and .otherApps headers in \(rows)")
        }
        XCTAssertLessThan(snippetsHeaderIdx, otherAppsHeaderIdx)

        let primaryHits = snippetHits(in: Array(rows[(snippetsHeaderIdx + 1)..<otherAppsHeaderIdx]))
        let demotedHits = snippetHits(in: Array(rows[(otherAppsHeaderIdx + 1)...]))

        XCTAssertEqual(primaryHits.map(\.snippet.id), [slackSnippet.id])
        XCTAssertTrue(primaryHits.allSatisfy { !$0.isOutOfScope })

        let demotedIDs = Set(demotedHits.map(\.snippet.id))
        XCTAssertEqual(demotedIDs, Set([xcodeSnippet.id, excludedSnippet.id]))
        XCTAssertTrue(demotedHits.allSatisfy(\.isOutOfScope))
    }

    func testScopeContextIsPartOfPaletteCacheKey() {
        let slackSnippet = SnippetModel(title: "Standup", triggerKeyword: ";standup", replacementText: "Slack update")
        let groups = [
            SnippetGroup(name: "Slack", includeApps: ["com.tinyspeck.slackmacgap"], snippets: [slackSnippet])
        ]

        let slackRows = CommandPaletteCatalog.buildRows(
            query: "standup",
            groups: groups,
            loc: .shared,
            commandLimit: 0,
            scopeContext: ScopeMatchContext(bundleID: "com.tinyspeck.slackmacgap")
        )
        let safariRows = CommandPaletteCatalog.buildRows(
            query: "standup",
            groups: groups,
            loc: .shared,
            commandLimit: 0,
            scopeContext: ScopeMatchContext(bundleID: "com.apple.Safari")
        )

        XCTAssertEqual(sectionHeaders(in: slackRows), [.snippets])
        XCTAssertEqual(sectionHeaders(in: safariRows), [.otherApps])
        XCTAssertNotEqual(slackRows, safariRows)
    }

    // MARK: - Helpers

    private func sectionHeaders(in rows: [PaletteListRow]) -> [PaletteSection] {
        rows.compactMap { row in
            if case .header(let section) = row { return section }
            return nil
        }
    }

    private func snippetHits(in rows: [PaletteListRow]) -> [SearchHit] {
        rows.compactMap { row in
            if case .snippet(let hit) = row { return hit }
            return nil
        }
    }
}
