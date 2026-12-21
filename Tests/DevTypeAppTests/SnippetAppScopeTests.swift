import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

/// The words the app-scope UI puts on screen.
///
/// The model rule itself (`appliesTo(bundleID:)`, and the matcher that consults it) is covered
/// in `ExpanderEngineTests/SnippetAppScopeTests` — it belongs with the engine, and asserting it
/// twice would leave two owners for one rule.
///
/// `SnippetModel.includeApps` / `excludeApps` have been honoured by the matcher on every
/// keystroke since §4.4, exported as `apps:` / `exclude_apps:`, and read back by
/// `EspansoImporter`. Nothing could create one without hand-editing the library JSON, so the
/// rule that mattered most — what happens when both lists are set — had never been stated
/// anywhere a user could see it.
final class SnippetAppScopeSummaryTests: XCTestCase {

    private let loc = LocalizationManager.shared

    private func snippet(include: [String] = [], exclude: [String] = []) -> SnippetModel {
        var s = SnippetModel(title: "T", triggerKeyword: ":t", replacementText: "v")
        s.includeApps = include
        s.excludeApps = exclude
        return s
    }

    // MARK: - Chip summary

    func testTheChipSaysAllAppsWhenNothingIsScoped() {
        XCTAssertEqual(
            SnippetAppScopeSummary.chipTitle(include: [], exclude: [], loc: loc),
            loc.s("appscope.chip.all")
        )
    }

    func testTheChipCountsAnIncludeList() {
        let title = SnippetAppScopeSummary.chipTitle(include: ["a", "b"], exclude: [], loc: loc)
        XCTAssertTrue(title.contains("2"), "the chip should say how many, got \"\(title)\"")
        XCTAssertNotEqual(title, loc.s("appscope.chip.all"))
    }

    func testTheChipCountsAnExcludeList() {
        let title = SnippetAppScopeSummary.chipTitle(include: [], exclude: ["a"], loc: loc)
        XCTAssertTrue(title.contains("1"))
        XCTAssertNotEqual(title, loc.s("appscope.chip.all"))
    }

    /// Singular and plural must differ, or the plural table entry is dead weight.
    func testTheChipDistinguishesOneAppFromSeveral() {
        XCTAssertNotEqual(
            SnippetAppScopeSummary.chipTitle(include: ["a"], exclude: [], loc: loc),
            SnippetAppScopeSummary.chipTitle(include: ["a", "b"], exclude: [], loc: loc)
        )
    }

    /// With both lists set the chip has to pick one story; it leads with the narrower rule.
    func testTheChipPrefersTheIncludeListWhenBothAreSet() {
        XCTAssertEqual(
            SnippetAppScopeSummary.chipTitle(include: ["a"], exclude: ["b"], loc: loc),
            SnippetAppScopeSummary.chipTitle(include: ["a"], exclude: [], loc: loc)
        )
    }

    // MARK: - Explanation

    /// Four distinct states must read as four distinct sentences — the "both" case is the one
    /// a user cannot infer, so it must not collapse into any of the others.
    func testEachScopeStateHasItsOwnSentence() {
        let sentences = [
            SnippetAppScopeSummary.explanation(include: [], exclude: [], loc: loc),
            SnippetAppScopeSummary.explanation(include: ["a"], exclude: [], loc: loc),
            SnippetAppScopeSummary.explanation(include: [], exclude: ["b"], loc: loc),
            SnippetAppScopeSummary.explanation(include: ["a"], exclude: ["b"], loc: loc),
        ]
        XCTAssertEqual(Set(sentences).count, 4, "each state needs its own wording")
        for sentence in sentences {
            XCTAssertFalse(sentence.hasPrefix("appscope."), "unresolved key: \(sentence)")
        }
    }

    // MARK: - Scope value

    func testIsScopedIsFalseOnlyWhenBothListsAreEmpty() {
        XCTAssertFalse(SnippetAppScope.unscoped.isScoped)
        XCTAssertTrue(SnippetAppScope(includeApps: ["a"], excludeApps: []).isScoped)
        XCTAssertTrue(SnippetAppScope(includeApps: [], excludeApps: ["b"]).isScoped)
        XCTAssertTrue(SnippetAppScope(includeApps: ["a"], excludeApps: ["b"]).isScoped)
        XCTAssertTrue(SnippetAppScope(includeWindowTitles: ["Pull Request *"]).isScoped)
        XCTAssertTrue(SnippetAppScope(excludeWindowTitles: ["Draft*"]).isScoped)
        XCTAssertTrue(SnippetAppScope(includeURLs: ["github.com/*/pull/*"]).isScoped)
        XCTAssertTrue(SnippetAppScope(excludeURLs: ["github.com/settings*"]).isScoped)
    }

    func testChipTitleCountsCombinedScopeRulesWhenTitlesOrURLsAreSet() {
        let scope = SnippetAppScope(
            includeApps: ["com.apple.Safari"],
            includeWindowTitles: ["Pull Request *"],
            includeURLs: ["github.com/*/pull/*"]
        )
        let title = SnippetAppScopeSummary.chipTitle(scope: scope, loc: loc)
        XCTAssertTrue(title.contains("3"), "expected rule count in chip title, got \"\(title)\"")
        XCTAssertFalse(title.hasPrefix("appscope."))
    }

    func testWindowTitleAndURLExplanationsResolveAllStates() {
        let states = [
            SnippetAppScope(),
            SnippetAppScope(includeWindowTitles: ["PR*"], includeURLs: ["github.com"]),
            SnippetAppScope(excludeWindowTitles: ["Draft*"], excludeURLs: ["github.com/settings*"]),
            SnippetAppScope(
                includeWindowTitles: ["PR*"],
                excludeWindowTitles: ["Draft*"],
                includeURLs: ["github.com"],
                excludeURLs: ["github.com/settings*"]
            )
        ]

        let titleExplanations = states.map {
            SnippetAppScopeSummary.explanation(scope: $0, target: .windowTitles, loc: loc)
        }
        let urlExplanations = states.map {
            SnippetAppScopeSummary.explanation(scope: $0, target: .urls, loc: loc)
        }

        XCTAssertEqual(Set(titleExplanations).count, 4)
        XCTAssertEqual(Set(urlExplanations).count, 4)
        for text in titleExplanations + urlExplanations {
            XCTAssertFalse(text.hasPrefix("appscope."), "unresolved key: \(text)")
        }
    }

    func testAutomationStatusSummaryFormatsAllSupportedBrowsersWithoutUnresolvedKeys() {
        let summary = SnippetAppScopeSummary.automationStatusSummary(
            statuses: [
                (.safari, .authorized),
                (.chrome, .denied),
                (.arc, .notDetermined),
                (.brave, .notRunning),
                (.edge, .unsupported)
            ],
            loc: loc
        )
        XCTAssertFalse(summary.hasPrefix("appscope."))
        XCTAssertTrue(summary.contains("Safari"))
        XCTAssertTrue(summary.contains("Google Chrome"))
        XCTAssertTrue(summary.contains("Arc"))
        XCTAssertTrue(summary.contains("Brave Browser"))
        XCTAssertTrue(summary.contains("Microsoft Edge"))
    }


    func testURLAccessibilityStatusResolvesTrustedAndUntrustedStatesWithoutUnresolvedKeys() {
        let ready = SnippetAppScopeSummary.urlAccessibilityStatus(isTrusted: true, loc: loc)
        let required = SnippetAppScopeSummary.urlAccessibilityStatus(isTrusted: false, loc: loc)
        XCTAssertNotEqual(ready, required)
        XCTAssertFalse(ready.hasPrefix("appscope."))
        XCTAssertFalse(required.hasPrefix("appscope."))
    }

    func testTheSheetOffersURLRulesWithAccessibilityStatusAndPersistsEditsOnSave() {
        var savedScope: SnippetAppScope?
        var trusted = true
        let initial = SnippetAppScope(includeURLs: ["github.com/*/pull/*"], excludeURLs: ["github.com/settings*"])
        let controller = AppScopeController(
            scope: initial,
            loc: loc,
            announcement: { _ in },
            feedbackSound: {},
            accessibilityTrustedProvider: { trusted },
            onFinish: { savedScope = $0 }
        )
        _ = controller.view

        XCTAssertTrue(SnippetAppScopeSheet.offersURLRules)
        XCTAssertEqual(controller.targetSegmentCountForTesting, 3, "Apps, Window Titles, and URLs segments must all be shown")
        XCTAssertEqual(controller.currentTargetForTesting, .urls, "Opening a URL-scoped item should focus the URLs tab")
        XCTAssertEqual(
            controller.urlAccessibilityStatusTextForTesting,
            SnippetAppScopeSummary.urlAccessibilityStatus(isTrusted: true, loc: loc)
        )

        // Add an include URL rule and an exclude URL rule, then save.
        controller.addEntries(["mail.google.com/*"])
        controller.selectExcludeModeForTesting(true)
        trusted = false
        controller.addEntries(["github.com/notifications*"])
        XCTAssertEqual(
            controller.urlAccessibilityStatusTextForTesting,
            SnippetAppScopeSummary.urlAccessibilityStatus(isTrusted: false, loc: loc)
        )

        controller.submitFromKeyboard()
        XCTAssertEqual(
            savedScope,
            SnippetAppScope(
                includeURLs: ["github.com/*/pull/*", "mail.google.com/*"],
                excludeURLs: ["github.com/settings*", "github.com/notifications*"]
            )
        )
    }

    @MainActor
    func testAppScopeControllerRendersAppIdentityRowViewForAppsAndPlainLabelForWindowTitlesAndURLs() throws {
        _ = NSApplication.shared
        let scope = SnippetAppScope(
            includeApps: ["com.uninstalled.ExampleApp"],
            includeWindowTitles: ["Pull Request *"],
            includeURLs: ["github.com/*/pull/*"]
        )
        let controller = AppScopeController(
            scope: scope,
            loc: loc,
            announcement: { _ in },
            feedbackSound: {},
            accessibilityTrustedProvider: { true },
            onFinish: { _ in }
        )
        _ = controller.view

        let table = try XCTUnwrap(
            controller.view.subviews.compactMap { findTableView(in: $0) }.first
        )
        let appCell = controller.tableView(table, viewFor: table.tableColumns.first, row: 0)
        let identityRow = try XCTUnwrap(appCell as? AppIdentityRowView)
        XCTAssertEqual(identityRow.primaryTextForTesting, "com.uninstalled.ExampleApp")
        XCTAssertEqual(identityRow.secondaryTextForTesting, "")
        XCTAssertNotNil(identityRow.iconImageForTesting)

        controller.selectTargetForTesting(.windowTitles)
        let titleCell = controller.tableView(table, viewFor: table.tableColumns.first, row: 0)
        let titleLabel = try XCTUnwrap(titleCell as? NSTextField)
        XCTAssertEqual(titleLabel.stringValue, "Pull Request *")

        controller.selectTargetForTesting(.urls)
        let urlCell = controller.tableView(table, viewFor: table.tableColumns.first, row: 0)
        let urlLabel = try XCTUnwrap(urlCell as? NSTextField)
        XCTAssertEqual(urlLabel.stringValue, "github.com/*/pull/*")
    }

    private func findTableView(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for subview in view.subviews {
            if let found = findTableView(in: subview) { return found }
        }
        return nil
    }
}
