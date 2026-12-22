import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class AllowlistAndTriggerOverrideUITests: XCTestCase {

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAppRulesEditorSavesReloadsAndValidatesPerAppExpansionPolicy() throws {
        _ = NSApplication.shared
        let dir = try makeTempDirectory(prefix: "DevTypeAppRulesTriggerUI")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let timingStore = InjectTimingStore(fileURL: dir.appendingPathComponent("timing.json"))
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: timingStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        // Default is inherit (index 0); delimiter row and custom field are hidden.
        XCTAssertEqual(editor.appTriggerModePopup.indexOfSelectedItem, 0)
        XCTAssertTrue(editor.appDelimiterRowForTesting?.isHidden ?? false)
        XCTAssertTrue(editor.appCustomDelimitersField.isHidden)

        // Selecting keepDelimiter + custom with empty text is rejected with validation feedback.
        editor.bundleIDField.stringValue = "com.apple.Terminal"
        editor.appTriggerModePopup.selectItem(at: 2) // .keepDelimiter
        editor.appTriggerModeChanged()
        XCTAssertFalse(editor.appDelimiterRowForTesting?.isHidden ?? true)

        editor.appDelimiterSetPopup.selectItem(at: 2) // custom
        editor.appDelimiterSetChanged()
        XCTAssertFalse(editor.appCustomDelimitersField.isHidden)

        editor.appCustomDelimitersField.stringValue = ""
        editor.saveRuleTapped()
        XCTAssertEqual(
            editor.validationFeedback,
            LocalizationManager.shared.s("prefs.general.appRules.error.emptyCustomDelimiters")
        )
        XCTAssertNil(ruleStore.rule(for: "com.apple.Terminal"))

        // Providing custom delimiters saves cleanly and round-trips on row selection.
        editor.appCustomDelimitersField.stringValue = ",;"
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(
            ruleStore.rule(for: "com.apple.Terminal")?.expansionPolicy,
            ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .custom(",;"))
        )

        // After save, controls reset to inherit.
        XCTAssertEqual(editor.appTriggerModePopup.indexOfSelectedItem, 0)
        XCTAssertTrue(editor.appDelimiterRowForTesting?.isHidden ?? false)

        // Selecting the saved row repopulates the trigger override controls.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.appTriggerModePopup.indexOfSelectedItem, 2)
        XCTAssertEqual(editor.appDelimiterSetPopup.indexOfSelectedItem, 2)
        XCTAssertEqual(editor.appCustomDelimitersField.stringValue, ",;")
        XCTAssertFalse(editor.appCustomDelimitersField.isHidden)
    }

    func testGeneralPreferencesGlobalAppFilterModeTogglePersistsToStore() throws {
        _ = NSApplication.shared
        let dir = try makeTempDirectory(prefix: "DevTypeGeneralFilterModeUI")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let muteStore = AppMuteStore(ruleStore: ruleStore)
        let timingStore = InjectTimingStore(fileURL: dir.appendingPathComponent("timing.json"))

        let vc = GeneralPreferencesViewController(
            ruleStore: ruleStore,
            timingStore: timingStore
        )
        vc.loadView()
        vc.reload()

        XCTAssertEqual(vc.appRulesEditor.filterModePopup.indexOfSelectedItem, 0)
        XCTAssertEqual(muteStore.mode, .denylist)

        vc.appRulesEditor.filterModePopup.selectItem(at: 1)
        vc.appRulesEditor.filterModeChanged()
        XCTAssertEqual(ruleStore.filterMode(), .onlyListed)
        XCTAssertEqual(muteStore.mode, .allowlist)

        muteStore.addListed("com.microsoft.VSCode")
        XCTAssertFalse(muteStore.isMuted("com.microsoft.VSCode"))
        XCTAssertTrue(muteStore.isMuted("com.apple.Safari"))

        vc.appRulesEditor.filterModePopup.selectItem(at: 0)
        vc.appRulesEditor.filterModeChanged()
        XCTAssertEqual(ruleStore.filterMode(), .allExcept)
        XCTAssertEqual(muteStore.mode, .denylist)
    }

    func testAppDelegateMenuFrontmostToggleMatchesAllowlistAndDenylistModes() throws {
        _ = NSApplication.shared
        let dir = try makeTempDirectory(prefix: "DevTypeAllowlistMenu")
        defer { try? FileManager.default.removeItem(at: dir) }

        let loc = LocalizationManager.shared
        let store = AppMuteStore(fileURL: dir.appendingPathComponent("muted-apps.json"))
        store.setMode(.allowlist)
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )

        var toasts: [(message: String, symbol: String)] = []
        let delegate = AppDelegate()
        delegate.appMuteStore = store
        delegate.lastExternalAppTracker = tracker
        delegate.ownBundleIDProvider = { "com.devtype.DevType" }
        delegate.frontmostAppBundleIDProvider = { "com.devtype.DevType" }
        delegate.muteToastPresenter = { message, symbol in
            toasts.append((message, symbol))
        }
        delegate.rebuildMenuForTesting()

        let muteItem = try XCTUnwrap(delegate.muteFrontmostMenuItemForTesting)
        XCTAssertFalse(muteItem.isEnabled)
        XCTAssertEqual(muteItem.title, loc.s("menu.allowlist.front"))

        tracker.recordActivation(
            bundleIdentifier: "com.microsoft.VSCode",
            localizedName: "Visual Studio Code",
            processIdentifier: 2_002
        )
        delegate.updateDynamicMenuItemsForTesting()
        XCTAssertTrue(muteItem.isEnabled)
        XCTAssertEqual(muteItem.title, loc.s("menu.allowlist.allow.named", "Visual Studio Code"))

        // First toggle adds app to allowlist.
        delegate.muteFrontmostApp(nil)
        XCTAssertFalse(store.isMuted("com.microsoft.VSCode"))
        XCTAssertFalse(delegate.isFrontmostAppMuted)
        XCTAssertEqual(muteItem.title, loc.s("menu.allowlist.remove.named", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.message, loc.s("toast.appAllowlisted", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.symbol, "checkmark.circle.fill")

        // Second toggle removes app from allowlist.
        delegate.muteFrontmostApp(nil)
        XCTAssertTrue(store.isMuted("com.microsoft.VSCode"))
        XCTAssertTrue(delegate.isFrontmostAppMuted)
        XCTAssertEqual(muteItem.title, loc.s("menu.allowlist.allow.named", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.message, loc.s("toast.appRemovedFromAllowlist", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.symbol, "xmark.circle.fill")
    }
}
