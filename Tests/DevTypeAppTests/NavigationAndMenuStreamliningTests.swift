import AppKit
import ExpanderEngine
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore

@MainActor
final class NavigationAndMenuStreamliningTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var tempDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
    }

    override func tearDown() {
        SnippetManagerViewController.libraryOverride = nil
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeStore(snippets: [SnippetModel]) throws -> SnippetStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeNavTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let file = directory.appendingPathComponent("library.json")
        var group = SnippetGroup(name: "General")
        group.snippets = snippets
        try JSONEncoder().encode(SnippetDocument(groups: [group])).write(to: file)
        return SnippetStore(fileURL: file)
    }

    private func descendants(of root: NSView) -> [NSView] {
        var result: [NSView] = [root]
        for child in root.subviews {
            result.append(contentsOf: descendants(of: child))
        }
        return result
    }

    private func allMenuItems(in menu: NSMenu) -> [NSMenuItem] {
        var result: [NSMenuItem] = []
        for item in menu.items {
            result.append(item)
            if let submenu = item.submenu {
                result.append(contentsOf: allMenuItems(in: submenu))
            }
        }
        return result
    }

    // MARK: - 1. Dedicated Secrets toolbar button & pure filter bar

    func testSnippetManagerHasDedicatedSecretsToolbarButtonAndPureFilterChips() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        controller.view.layoutSubtreeIfNeeded()

        let views = descendants(of: controller.view)
        let secretsButton = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "manager.secretsButton"
        })
        XCTAssertEqual(secretsButton.title, loc.s("secrets.title"))
        XCTAssertEqual(secretsButton.toolTip, loc.s("manager.secrets.tooltip"))
        XCTAssertTrue(secretsButton.target === controller)
        XCTAssertEqual(secretsButton.action, #selector(SnippetManagerViewController.openSecrets))

        let filterOverflow = try XCTUnwrap(views.compactMap { $0 as? NSScrollView }.first {
            $0.identifier?.rawValue == "manager.filterOverflow"
        })
        let chipTitles = Set(descendants(of: filterOverflow).compactMap { ($0 as? NSButton)?.title })
        XCTAssertFalse(chipTitles.contains(loc.s("manager.filter.secrets")))
        XCTAssertEqual(chipTitles, Set(SnippetFilterChip.allCases.map { loc.s($0.localizationKey) }))
    }

    func testSelectSnippetClearsStaleFilterAndSelectsTargetRow() throws {
        _ = NSApplication.shared
        let first = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "Alpha body")
        let second = SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "Beta body")
        let store = try makeStore(snippets: [first, second])
        SnippetManagerViewController.libraryOverride = store

        let controller = SnippetManagerViewController()
        controller.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        controller.view.layoutSubtreeIfNeeded()

        controller.activeFilter = .disabled
        controller.filterField.stringValue = "unmatched-query"
        controller.applyFilterAndReloadTable()
        XCTAssertTrue(controller.snippets.isEmpty)

        controller.selectSnippet(withID: second.id)

        XCTAssertEqual(controller.activeFilter, .all)
        XCTAssertEqual(controller.filterField.stringValue, "")
        XCTAssertNil(controller.selectedGroupID)
        XCTAssertEqual(controller.tableView.selectedRow, controller.snippets.firstIndex { $0.id == second.id })
    }

    // MARK: - 2 & 3. Home dashboard navigation, clickable rows, conflict banner, and empty states

    func testHomeQuickActionsIncludesOpenSnippetsButton() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let store = try makeStore(snippets: [])
        var didOpenManager = false

        let home = HomeViewController(
            store: store,
            openSnippetManager: { didOpenManager = true }
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        home.view.layoutSubtreeIfNeeded()
        // Home populates its lists and conflict banner in refresh(), which AppKit runs from
        // viewWillAppear; an offscreen test never appears, so drive it explicitly.
        home.refresh()

        let openSnippetsButton = try XCTUnwrap(
            descendants(of: home.view).compactMap { $0 as? NSButton }.first {
                $0.title == loc.s("home.quickActions.openSnippets")
            }
        )
        openSnippetsButton.performClick(nil)
        XCTAssertTrue(didOpenManager)
    }

    func testHomeEmptyStatesShowDescriptiveGuidanceInsteadOfBareDash() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let unused = SnippetModel(title: "Unused", triggerKeyword: ":unused", replacementText: "Body", usageCount: 0)
        let store = try makeStore(snippets: [unused])

        let home = HomeViewController(store: store)
        home.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        home.view.layoutSubtreeIfNeeded()
        // Home populates its lists and conflict banner in refresh(), which AppKit runs from
        // viewWillAppear; an offscreen test never appears, so drive it explicitly.
        home.refresh()

        let labels = descendants(of: home.view).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertFalse(labels.contains("—"), "Home empty states should not render a bare em dash")
        XCTAssertTrue(labels.contains(loc.s("home.top.empty")))
        XCTAssertTrue(labels.contains(loc.s("home.recent.empty")))
    }

    func testHomeConflictBannerIsInteractiveAndRoutesToConflictsFilter() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let first = SnippetModel(title: "One", triggerKeyword: ":dup", replacementText: "One")
        let second = SnippetModel(title: "Two", triggerKeyword: ":dup", replacementText: "Two")
        let store = try makeStore(snippets: [first, second])
        var openedFilter: SnippetFilterChip?

        let home = HomeViewController(
            store: store,
            openSnippetFilter: { openedFilter = $0 }
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        home.view.layoutSubtreeIfNeeded()
        // Home populates its lists and conflict banner in refresh(), which AppKit runs from
        // viewWillAppear; an offscreen test never appears, so drive it explicitly.
        home.refresh()

        let banner = try XCTUnwrap(
            descendants(of: home.view).compactMap { $0 as? HomeInteractiveBannerButton }.first
        )
        XCTAssertFalse(banner.isHidden)
        banner.performClick(nil)
        XCTAssertEqual(openedFilter, .conflicts)
    }

    func testHomeConflictBannerKeepsItsResolveButtonClickable() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let first = SnippetModel(title: "One", triggerKeyword: ":dup", replacementText: "One")
        let second = SnippetModel(title: "Two", triggerKeyword: ":dup", replacementText: "Two")
        let store = try makeStore(snippets: [first, second])

        let home = HomeViewController(store: store)
        home.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        home.view.layoutSubtreeIfNeeded()
        home.refresh()
        home.view.layoutSubtreeIfNeeded()

        let banner = try XCTUnwrap(
            descendants(of: home.view).compactMap { $0 as? HomeInteractiveBannerButton }.first
        )
        let container = try XCTUnwrap(banner.superview)
        XCTAssertEqual(container.accessibilityRole(), .group)
        XCTAssertTrue(
            descendants(of: banner).compactMap { $0 as? NSButton }.allSatisfy { $0 === banner },
            "Conflict banner button must not nest another NSButton inside itself"
        )
        let resolve = try XCTUnwrap(
            container.subviews.compactMap { $0 as? NSButton }.first {
                $0 !== banner && $0.title == loc.s("stats.insight.conflicts.action")
            }
        )
        let containerSuperview = try XCTUnwrap(container.superview)
        // The banner opens the Conflicts filter, and the sibling Resolve button inside
        // the banner container must still receive its own clicks rather than being swallowed.
        let resolveCenter = containerSuperview.convert(NSPoint(x: resolve.bounds.midX, y: resolve.bounds.midY), from: resolve)
        XCTAssertTrue(container.hitTest(resolveCenter) === resolve)
        let labelPoint = containerSuperview.convert(NSPoint(x: 20, y: banner.bounds.midY), from: banner)
        XCTAssertTrue(container.hitTest(labelPoint) === banner)
    }

    func testHomeTopAndRecentRowsAreClickableAndSelectSnippet() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let used = SnippetModel(title: "Signature", triggerKeyword: ":sig", replacementText: "Best,", usageCount: 5)
        let store = try makeStore(snippets: [used])
        // Last-used time lives in the usage sidecar (UsageStatsStore), not on SnippetModel.
        store.incrementUsage(for: used.id)
        var selectedIDs: [UUID] = []

        let home = HomeViewController(
            store: store,
            openSnippet: { selectedIDs.append($0) }
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
        home.view.layoutSubtreeIfNeeded()
        // Home populates its lists and conflict banner in refresh(), which AppKit runs from
        // viewWillAppear; an offscreen test never appears, so drive it explicitly.
        home.refresh()

        let rows = descendants(of: home.view).compactMap { $0 as? HomeSnippetRowButton }
        XCTAssertEqual(rows.count, 2, "Expected clickable rows in both Most Used and Recent Snippets cards")
        for row in rows {
            row.performClick(nil)
        }
        XCTAssertEqual(selectedIDs, [used.id, used.id])
    }

    // MARK: - 4. Dedicated Stats Preferences tab

    func testStatsHasDedicatedPreferencesTabAndURLRoute() throws {
        _ = NSApplication.shared
        XCTAssertTrue(PreferencesTab.visibleCases.contains(.stats))
        XCTAssertEqual(
            DevTypeURLParser.parse("devtype://preferences?tab=stats"),
            .command(.preferences(tab: .stats))
        )

        let controller = PreferencesWindowController()
        controller.show(tab: .stats, hotkeyManager: nil)
        defer { controller.window?.close() }

        let prefs = try XCTUnwrap(controller.window?.contentViewController as? PreferencesViewController)
        XCTAssertEqual(prefs.localizationState().selectedTab, .stats)

        let groupActions = try SourceTree.text("Sources/DevTypeAppCore/SnippetManagerViewController+GroupActions.swift")
        XCTAssertTrue(groupActions.contains("PreferencesWindowController.shared.show(tab: .stats"))

        let snippetsPrefs = try SourceTree.text("Sources/DevTypeAppCore/Preferences/SnippetsPreferencesViewController.swift")
        XCTAssertFalse(snippetsPrefs.contains("StatsViewController"))
    }

    // MARK: - 5. Streamlined status menu

    func testStatusMenuRemovesDuplicateImportExportGroupsTroubleshootingAndRemovesBareShortcut() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()

        let menu = try XCTUnwrap(appDelegate.statusMenuForTesting)
        let topTitles = menu.items.map(\.title)
        XCTAssertFalse(topTitles.contains(loc.s("menu.import")))
        XCTAssertFalse(topTitles.contains(loc.s("menu.export")))
        XCTAssertFalse(topTitles.contains(loc.s("menu.recovery")))
        XCTAssertFalse(topTitles.contains(loc.s("menu.diagnoseSecure")))

        let troubleshootingItem = try XCTUnwrap(appDelegate.troubleshootingMenuItemForTesting)
        XCTAssertTrue(troubleshootingItem.title.hasPrefix(loc.s("menu.troubleshooting")))
        let submenu = try XCTUnwrap(troubleshootingItem.submenu)
        let subTitles = submenu.items.map(\.title)
        XCTAssertTrue(subTitles.contains(loc.s("menu.recovery")))
        XCTAssertTrue(subTitles.contains { $0.hasPrefix(loc.s("menu.diagnostics")) })
        XCTAssertTrue(subTitles.contains(loc.s("menu.diagnoseSecure")))

        let diagnoseItem = try XCTUnwrap(submenu.items.first { $0.title == loc.s("menu.diagnoseSecure") })
        XCTAssertEqual(diagnoseItem.keyEquivalent, "", "Diagnose Secure Input must not use an unmodified single-letter shortcut")

        for item in allMenuItems(in: menu) where !item.keyEquivalent.isEmpty {
            XCTAssertFalse(
                item.keyEquivalentModifierMask.isEmpty,
                "Status menu item '\(item.title)' must not bind an unmodified key equivalent '\(item.keyEquivalent)'"
            )
        }
    }

    // MARK: - Localization coverage

    func testNewNavigationAndMenuKeysExistInAllLanguages() {
        let keys = [
            "manager.secrets.tooltip",
            "prefs.tab.stats",
            "prefs.tab.stats.subtitle",
            "menu.troubleshooting",
            "home.quickActions.openSnippets",
            "home.conflicts.tooltip",
            "home.top.empty",
            "home.recent.empty",
            "home.snippetRow.tooltip"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(table[key]?.isEmpty ?? true, "\(language.rawValue) has empty value for \(key)")
            }
        }
    }
}
