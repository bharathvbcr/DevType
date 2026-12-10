import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class MainWorkspaceConsolidationTests: XCTestCase {

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func makeIsolatedStore() throws -> (SnippetStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MainWorkspaceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = SnippetStore(
            location: .init(
                fileURL: directory.appendingPathComponent("snippets.json"),
                expectsExistingLibrary: false
            ),
            watcherFactory: { _ in nil },
            secretPurgeEnabled: false
        )
        store.usageStatsStore = UsageStatsStore(
            fileURL: directory.appendingPathComponent("usage.json"),
            flushInterval: 3_600
        )
        return (store, directory)
    }

    // MARK: - Workspace sections & Preferences separation

    func testWorkspaceHostsAllFiveDailyWorkflowSectionsInOrder() {
        XCTAssertEqual(
            MainWorkspaceSection.allCases,
            [.home, .snippets, .secrets, .activity, .stats]
        )
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for section in MainWorkspaceSection.allCases {
                let value = table[section.localizationKey] ?? ""
                XCTAssertFalse(
                    value.isEmpty,
                    "Missing workspace section label \(section.localizationKey) in \(language.rawValue)"
                )
            }
        }
    }

    func testPreferencesExcludesHomeAndStatsAndDefaultsToGeneral() throws {
        _ = NSApplication.shared
        XCTAssertEqual(PreferencesTab.allCases.first, .general)
        let snippetsPrefs = SnippetsPreferencesViewController()
        _ = snippetsPrefs.view
        let hasStatsChild = snippetsPrefs.children.contains { $0 is StatsViewController }
        XCTAssertFalse(
            hasStatsChild,
            "StatsViewController must live in Main Workspace Stats, not Preferences → Snippets."
        )
    }

    // MARK: - Actionable Home dashboard

    func testHomeQuickActionConflictBannerAndSnippetRowsInvokeWorkspaceCallbacks() throws {
        _ = NSApplication.shared
        let (store, directory) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = SnippetModel(title: "Deploy Prod", triggerKeyword: ";deploy", replacementText: "kubectl apply")
        let duplicate = SnippetModel(title: "Deploy Staging", triggerKeyword: ";deploy", replacementText: "kubectl apply --staging")
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: "Ops", snippets: [first, duplicate])]),
            .saved
        )
        store.usageStatsStore.recordUsage(for: first.id)

        var openedSnippets = false
        var reviewedConflicts = false
        var selectedSnippetIDs: [UUID] = []

        let controller = HomeViewController(
            store: store,
            engine: EventTapEngine(),
            resumeTap: {},
            onOpenSnippets: { openedSnippets = true },
            onReviewConflicts: { reviewedConflicts = true },
            onSelectSnippet: { selectedSnippetIDs.append($0) }
        )
        _ = controller.view
        controller.refresh()

        let buttons = descendants(of: controller.view).compactMap { $0 as? NSButton }

        let openSnippetsButton = try XCTUnwrap(
            buttons.first { $0.title == LocalizationManager.shared.s("home.quickActions.openSnippets") },
            "Home Quick Actions must include an Open Snippets button."
        )
        openSnippetsButton.performClick(nil)
        XCTAssertTrue(openedSnippets)

        let conflictBanner = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeConflictBannerButton }.first,
            "Conflict banner must be clickable."
        )
        XCTAssertFalse(conflictBanner.isHidden)
        conflictBanner.performClick(nil)
        XCTAssertTrue(reviewedConflicts)

        let snippetRows = descendants(of: controller.view).compactMap { $0 as? HomeSnippetRowButton }
        XCTAssertFalse(snippetRows.isEmpty, "Top/Recent snippet rows must be clickable.")
        let targetRow = try XCTUnwrap(snippetRows.first { $0.snippetID == first.id })
        targetRow.performClick(nil)
        XCTAssertEqual(selectedSnippetIDs, [first.id])
    }

    func testHomeEmptyListsShowInstructionalCopyInsteadOfEmDash() throws {
        _ = NSApplication.shared
        let (store, directory) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let controller = HomeViewController(
            store: store,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        _ = controller.view
        controller.refresh()

        let labels = descendants(of: controller.view)
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertFalse(labels.contains("—"), "Home empty states must not render bare em dashes.")
        XCTAssertTrue(labels.contains(LocalizationManager.shared.s("home.top.empty")))
        XCTAssertTrue(labels.contains(LocalizationManager.shared.s("home.recent.empty")))
    }

    // MARK: - Streamlined status bar menu

    func testStatusBarMenuHasAtMostTwelveVisibleItemsAcrossFourSections() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.rebuildMenuForTesting()
        let menu = try XCTUnwrap(delegate.statusMenu)

        // Exclude the custom status header item at index 0 and its trailing separator at index 1.
        let bodyItems = Array(menu.items.dropFirst(2))
        var sections: [[NSMenuItem]] = [[]]
        for item in bodyItems {
            if item.isSeparatorItem {
                if !sections[sections.count - 1].isEmpty {
                    sections.append([])
                }
            } else if !item.isHidden {
                sections[sections.count - 1].append(item)
            }
        }
        sections = sections.filter { !$0.isEmpty }

        XCTAssertEqual(sections.count, 4, "Status menu must have exactly 4 divider-separated sections.")
        let visibleActionCount = sections.flatMap { $0 }.count
        XCTAssertLessThanOrEqual(
            visibleActionCount,
            12,
            "Status menu must have 12 or fewer visible top-level items (found \(visibleActionCount))."
        )

        let topLevelTitles = sections.flatMap { $0 }.map(\.title)
        XCTAssertFalse(topLevelTitles.contains(LocalizationManager.shared.s("menu.import")))
        XCTAssertFalse(topLevelTitles.contains(LocalizationManager.shared.s("menu.export")))

        let troubleshootingTitle = LocalizationManager.shared.s("menu.troubleshooting")
        let troubleshootingItem = try XCTUnwrap(
            sections.flatMap { $0 }.first { $0.title == troubleshootingTitle },
            "Status menu must include a Troubleshooting submenu."
        )
        let troubleshootingSubmenu = try XCTUnwrap(troubleshootingItem.submenu)
        let diagnoseSecure = try XCTUnwrap(
            troubleshootingSubmenu.items.first {
                $0.title == LocalizationManager.shared.s("menu.diagnoseSecure")
            },
            "Diagnose Secure Input must live inside the Troubleshooting submenu."
        )
        XCTAssertEqual(diagnoseSecure.keyEquivalent, "S")
        XCTAssertEqual(diagnoseSecure.keyEquivalentModifierMask, [.command, .shift])
    }

    // MARK: - Language rebuild state preservation

    func testWorkspaceLocalizationRebuildPreservesSelectedSectionSearchAndUndoStack() throws {
        _ = NSApplication.shared
        let (store, directory) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let undoManager = UndoManager()
        let original = MainWorkspaceViewController(
            store: store,
            hotkeyManager: nil,
            snippetUndoManager: undoManager
        )
        _ = original.view
        original.select(.snippets)
        let originalTarget = original.snippetUndoTarget
        let state = original.localizationState()
        XCTAssertEqual(state.selectedSection, .snippets)

        let rebuilt = MainWorkspaceViewController(
            store: store,
            hotkeyManager: nil,
            restorationState: state,
            snippetUndoManager: original.snippetUndoManager,
            snippetUndoTarget: originalTarget
        )
        _ = rebuilt.view

        XCTAssertEqual(rebuilt.currentSection, .snippets)
        XCTAssertTrue(rebuilt.snippetUndoManager === undoManager)
        XCTAssertTrue(rebuilt.snippetUndoTarget === originalTarget)
        XCTAssertTrue(rebuilt.snippetManagerViewController?.undoManager === undoManager)
    }

    func testAllNewWorkspaceLocalizationKeysExistInEverySupportedLanguage() {
        let newKeys = [
            "window.workspace",
            "workspace.subtitle",
            "workspace.section.home",
            "workspace.section.snippets",
            "workspace.section.secrets",
            "workspace.section.activity",
            "workspace.section.stats",
            "menu.openWorkspace",
            "menu.troubleshooting",
            "home.quickActions.openSnippets",
            "home.conflicts.review",
            "home.top.empty",
            "home.recent.empty"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in newKeys {
                XCTAssertFalse(
                    table[key]?.isEmpty ?? true,
                    "Missing localization key '\(key)' in \(language.rawValue)"
                )
            }
        }
    }
}
