import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class StarterPackAndAutoCorrectionUITests: XCTestCase {

    private func makeIsolatedStore() throws -> (SnippetStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarterPackUITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            localSupportDirectory: root
        )
        return (store, root)
    }

    func testSnippetTemplateCatalogExposesAllStarterPacksWithCounts() {
        let packs = SnippetTemplateCatalog.starterPacks
        XCTAssertEqual(packs.count, 3)
        XCTAssertEqual(
            Set(packs.map(\.id)),
            Set([
                StarterPackCatalog.commonEnglishTypos.id,
                StarterPackCatalog.symbols.id,
                StarterPackCatalog.emoji.id
            ])
        )
        for pack in packs {
            XCTAssertGreaterThan(pack.snippetCount, 0)
            XCTAssertFalse(pack.previewTriggers.isEmpty)
        }
    }

    func testSnippetTemplateControllerInstallsAndUninstallsStarterPack() throws {
        _ = NSApplication.shared
        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        var callbackCount = 0
        let controller = SnippetTemplateController(
            loc: .shared,
            store: store,
            onStarterPackChanged: { callbackCount += 1 },
            onFinish: { _ in }
        )
        _ = controller.view

        // Default tab is Templates; uninstall button stays hidden.
        XCTAssertEqual(controller.modeControlForTesting?.selectedSegment, 0)
        XCTAssertEqual(controller.uninstallButtonForTesting?.isHidden, true)

        // Switch to Starter Packs tab and install the first pack via primary action.
        controller.selectModeForTesting(.starterPacks)
        XCTAssertEqual(controller.numberOfRows(in: controller.tableView), 3)
        XCTAssertEqual(controller.uninstallButtonForTesting?.isHidden, true)

        controller.useSelectedFromKeyboard()
        XCTAssertEqual(callbackCount, 1)
        XCTAssertEqual(store.installedStarterPackIDs().count, 1)
        XCTAssertEqual(controller.uninstallButtonForTesting?.isHidden, false)

        // Uninstall via button action.
        controller.uninstallButtonForTesting?.performClick(nil)
        XCTAssertEqual(callbackCount, 2)
        XCTAssertTrue(store.installedStarterPackIDs().isEmpty)
        XCTAssertEqual(controller.uninstallButtonForTesting?.isHidden, true)
    }

    func testSnippetsPreferencesAutoCorrectionTogglesPersistToDefaults() throws {
        _ = NSApplication.shared
        let suiteName = "AutoCorrectionUITests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (store, root) = try makeIsolatedStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let vc = SnippetsPreferencesViewController(store: store, defaults: defaults)
        _ = vc.view

        // Both rules default to off (opt-in).
        XCTAssertEqual(vc.doubleInitialCapitalsSwitchForTesting.state, .off)
        XCTAssertEqual(vc.sentenceStartCapSwitchForTesting.state, .off)

        // Default exclusions (terminals & IDEs) are populated.
        XCTAssertEqual(
            vc.autoCorrectExcludedListStackForTesting.arrangedSubviews.count,
            AutoCorrectionRuleSet.defaultExcludedBundleIDs.count
        )

        // Flip both toggles via action target.
        vc.doubleInitialCapitalsSwitchForTesting.state = .on
        vc.doubleInitialCapitalsSwitchForTesting.sendAction(
            vc.doubleInitialCapitalsSwitchForTesting.action,
            to: vc.doubleInitialCapitalsSwitchForTesting.target
        )
        vc.sentenceStartCapSwitchForTesting.state = .on
        vc.sentenceStartCapSwitchForTesting.sendAction(
            vc.sentenceStartCapSwitchForTesting.action,
            to: vc.sentenceStartCapSwitchForTesting.target
        )

        XCTAssertTrue(AutoCorrectionPreferences.isFixDoubleInitialCapitalsEnabled(defaults: defaults))
        XCTAssertTrue(AutoCorrectionPreferences.isCapitalizeSentenceStartsEnabled(defaults: defaults))
    }
}
