import XCTest
@testable import ExpanderEngine

/// Verifies that the Command Palette exposes navigation commands for Library, Secrets, Stats,
/// Activity, Permission Recovery, Diagnostics, and Preferences without altering snippet ranking.
final class CommandHubNavigationTests: XCTestCase {

    private var savedLanguage: String?

    override func setUp() {
        super.setUp()
        savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        UserDefaults.standard.set(AppLanguage.en.rawValue, forKey: LocalizationManager.deviceKey)
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        if let savedLanguage {
            UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
        }
        super.tearDown()
    }

    func testCatalogContainsAllUnifiedNavigationCommands() {
        let actions = Set(CommandPaletteCatalog.commands.compactMap { command -> PaletteNavigateAction? in
            if case .navigate(let action) = command.action { return action }
            return nil
        })

        let expected: Set<PaletteNavigateAction> = [
            .manageSnippets,
            .secrets,
            .statistics,
            .recentActivity,
            .permissionRecovery,
            .diagnostics,
            .preferences
        ]
        XCTAssertTrue(
            expected.isSubset(of: actions),
            "Missing navigation commands: \(expected.subtracting(actions))"
        )
    }

    func testSearchQueriesSurfaceUnifiedNavigationTargets() {
        let cases: [(query: String, expectedID: String)] = [
            ("library", "nav.snippets"),
            ("secrets", "nav.secrets"),
            ("stats", "nav.stats"),
            ("activity", "nav.activity"),
            ("permission recovery", "nav.recovery"),
            ("diagnostics", "nav.diagnostics"),
            ("preferences", "nav.preferences")
        ]

        for (query, expectedID) in cases {
            let rows = CommandPaletteCatalog.buildRows(query: query, groups: [], commandLimit: 10)
            let matchedIDs = rows.compactMap { row -> String? in
                if case .command(let hit) = row { return hit.command.id }
                return nil
            }
            XCTAssertTrue(
                matchedIDs.contains(expectedID),
                "Query '\(query)' should match '\(expectedID)' (got \(matchedIDs))"
            )
        }
    }
}
