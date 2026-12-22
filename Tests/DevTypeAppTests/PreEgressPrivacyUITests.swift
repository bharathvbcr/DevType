import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

@MainActor
final class PreEgressPrivacyUITests: XCTestCase {

    private let loc = LocalizationManager.shared

    private func makeTempDir(prefix: String = "DevTypePreEgressUI") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAppRulesEditorPersistsAndReloadsAIEgressPolicy() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let timingStore = InjectTimingStore(fileURL: dir.appendingPathComponent("inject-timing.json"))
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: timingStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        editor.bundleIDField.stringValue = "com.example.bankapp"
        let localOnlyIndex = try XCTUnwrap(AIEgressPolicy.allCases.firstIndex(of: .localOnly))
        editor.appAIEgressPolicyPopup.selectItem(at: localOnlyIndex)
        editor.saveRuleTapped()

        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.aiEgressPolicy(for: "com.example.bankapp"), .localOnly)

        // Form resets back to .inherit after saving.
        XCTAssertEqual(
            editor.appAIEgressPolicyPopup.selectedItem?.representedObject as? String,
            AIEgressPolicy.inherit.rawValue
        )

        // Selecting the saved row restores the persisted AI egress policy.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(
            editor.appAIEgressPolicyPopup.selectedItem?.representedObject as? String,
            AIEgressPolicy.localOnly.rawValue
        )
    }

    func testAIPreferencesUpdatesProviderPillAndPrivacyNoticeForCloudRoute() {
        _ = NSApplication.shared
        let onDevicePane = AIPreferencesViewController(
            featureAvailable: true,
            showExperimentalLappi: false,
            routeLocalityProvider: { _ in .onDevice }
        )
        _ = onDevicePane.view
        onDevicePane.reload()
        XCTAssertEqual(
            onDevicePane.privacyNoteLabelForTesting?.stringValue,
            loc.s("prefs.ai.privacy")
        )

        let cloudPane = AIPreferencesViewController(
            featureAvailable: true,
            showExperimentalLappi: false,
            routeLocalityProvider: { _ in .cloud }
        )
        _ = cloudPane.view
        cloudPane.reload()
        XCTAssertEqual(
            cloudPane.privacyNoteLabelForTesting?.stringValue,
            loc.s("prefs.ai.privacy.cloud")
        )
        let cloudPillText = cloudPane.providerPillForTesting?.subviews
            .compactMap { $0 as? NSTextField }
            .first?
            .stringValue
        XCTAssertEqual(cloudPillText, loc.s("prefs.ai.pill.cloud"))
    }
}
