import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

/// Verifies the unified tabbed Library window (Snippets / Secrets / Stats), Preferences cleanup,
/// and trimmed menu bar status menu with a grouped Troubleshooting submenu.
final class TabbedLibraryAndCommandHubTests: XCTestCase {

    private var tempDir: URL!
    private var store: SnippetStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-library-hub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = try makeStore()
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeStore(
        secrets: [SecretModel] = [],
        snippets: [SnippetModel] = []
    ) throws -> SnippetStore {
        let file = tempDir.appendingPathComponent("library-\(UUID().uuidString).json")
        let document = SnippetDocument(
            groups: [SnippetGroup(name: "General", snippets: snippets)],
            secrets: secrets
        )
        try JSONEncoder().encode(document).write(to: file)
        return SnippetStore(fileURL: file)
    }

    func testLibraryWindowHostsThreeTabsAndSwitchesVisibility() {
        let controller = LibraryWindowViewController(store: store)
        _ = controller.view

        XCTAssertEqual(controller.selectedTab, .snippets)
        XCTAssertEqual(controller.children.count, 3)
        XCTAssertTrue(controller.children.contains { $0 === controller.snippetManager })
        XCTAssertTrue(controller.children.contains { $0 === controller.secretManager })
        XCTAssertTrue(controller.children.contains { $0 === controller.statsController })

        controller.select(.secrets)
        XCTAssertEqual(controller.selectedTab, .secrets)

        controller.select(.stats)
        XCTAssertEqual(controller.selectedTab, .stats)

        controller.select(.snippets)
        XCTAssertEqual(controller.selectedTab, .snippets)
    }

    func testLibraryLocalizationStateRestoresAcrossAllThreeTabs() {
        let undoManager = UndoManager()
        let initial = LibraryWindowViewController(
            store: store,
            initialTab: .secrets,
            snippetUndoManager: undoManager
        )
        _ = initial.view
        initial.secretManager.searchText = "prod-token"
        initial.statsController.currentPeriod = .week

        let snapshot = initial.localizationState()
        XCTAssertEqual(snapshot.selectedTab, .secrets)
        XCTAssertEqual(snapshot.secretsSearchText, "prod-token")
        XCTAssertEqual(snapshot.statsPeriod, .week)

        let rebuilt = LibraryWindowViewController(
            store: store,
            initialTab: snapshot.selectedTab,
            restorationState: snapshot,
            snippetUndoManager: initial.snippetUndoManager,
            snippetUndoTarget: initial.snippetUndoTarget
        )
        _ = rebuilt.view

        XCTAssertEqual(rebuilt.selectedTab, .secrets)
        XCTAssertEqual(rebuilt.secretManager.searchText, "prod-token")
        XCTAssertEqual(rebuilt.statsController.currentPeriod, .week)
        XCTAssertTrue(rebuilt.snippetUndoManager === undoManager)
        XCTAssertTrue(rebuilt.snippetUndoTarget.owner === rebuilt.snippetManager)
    }

    func testConflictBannerClickSwitchesToSnippetsFilteredByConflicts() {
        let controller = LibraryWindowViewController(store: store, initialTab: .stats)
        _ = controller.view
        XCTAssertEqual(controller.selectedTab, .stats)

        controller.conflictBannerTapped()

        XCTAssertEqual(controller.selectedTab, .snippets)
        XCTAssertEqual(controller.snippetManager.localizationState().filterChip, .conflicts)
    }

    func testSecretsTabNeverRevealsSecretValuesInRows() throws {
        let secret = SecretModel(
            title: "Production API Key",
            label: "prod",
            tags: ["prod"]
        )
        let secretStore = try makeStore(secrets: [secret])

        let controller = LibraryWindowViewController(store: secretStore, initialTab: .secrets)
        _ = controller.view
        controller.select(.secrets)

        let table = try XCTUnwrap(
            descendants(of: controller.secretManager.view).compactMap { $0 as? NSTableView }.first
        )
        XCTAssertEqual(table.numberOfRows, 1)
        let labels = descendants(of: controller.secretManager.view)
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertFalse(labels.contains { $0.contains("sk-live") })
    }

    func testPreferencesRetiresHomeAndRemovesStatsFromSnippetsPane() {
        XCTAssertEqual(PreferencesTab.allCases.first, .general)

        let snippetsPane = SnippetsPreferencesViewController()
        _ = snippetsPane.view
        XCTAssertFalse(
            snippetsPane.children.contains { $0 is StatsViewController },
            "StatsViewController must live in the Library Stats tab, not Preferences → Snippets"
        )
    }

    func testStatusMenuTrimsDuplicatesGroupsTroubleshootingAndRemovesUnmodifiedSShortcut() {
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()
        guard let menu = appDelegate.statusMenu else {
            XCTFail("Expected statusMenu after rebuildMenuForTesting()")
            return
        }

        let loc = LocalizationManager.shared
        let topLevelTitles = menu.items.map(\.title)
        XCTAssertFalse(topLevelTitles.contains(loc.s("menu.import")), "Duplicate Import must be removed from status menu")
        XCTAssertFalse(topLevelTitles.contains(loc.s("menu.export")), "Duplicate Export must be removed from status menu")

        let troubleshooting = menu.items.first { $0.title == loc.s("menu.troubleshooting") }
        XCTAssertNotNil(troubleshooting?.submenu, "Troubleshooting actions must be grouped into one submenu")

        let subItems = troubleshooting?.submenu?.items ?? []
        XCTAssertTrue(subItems.contains { $0 === appDelegate.permissionRecoveryMenuItemForTesting })
        XCTAssertTrue(subItems.contains { $0 === appDelegate.diagnosticsMenuItemForTesting })

        let diagnoseSecure = subItems.first { $0.title == loc.s("menu.diagnoseSecure") }
        XCTAssertNotNil(diagnoseSecure)
        XCTAssertEqual(
            diagnoseSecure?.keyEquivalent,
            "",
            "Unmodified 's' shortcut must be removed from Diagnose Secure Input"
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = [view]
        for subview in view.subviews {
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }
}
