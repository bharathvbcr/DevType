import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class AppRulesContextEditorAndMenuTests: XCTestCase {

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAppRulesEditorContextRuleCRUDReorderPrefillAndRegexValidation() throws {
        _ = NSApplication.shared
        let dir = try makeTempDirectory(prefix: "DevTypeContextEditorUI")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let timingStore = InjectTimingStore(fileURL: dir.appendingPathComponent("timing.json"))
        var activeContext: (bundleID: String?, windowTitle: String?, browserURL: String?) = (
            "com.google.Chrome",
            "Inbox - Gmail",
            "https://mail.google.com/mail/u/0/#inbox"
        )
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: timingStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            activeContextProvider: { activeContext },
            announcement: { _ in },
            feedbackSound: {}
        )

        // Prefill from active browser host.
        XCTAssertTrue(editor.useActiveContextButton.isEnabled)
        editor.useActiveContextTapped()
        XCTAssertEqual(editor.urlPatternField.stringValue, "mail.google.com")
        XCTAssertEqual(editor.windowTitlePatternField.stringValue, "")

        // The settle delay belongs to a whole app, so a site rule refuses it instead of dropping it.
        editor.appSettleDelayField.stringValue = "120"
        editor.saveRuleTapped()
        XCTAssertEqual(
            editor.validationFeedback,
            LocalizationManager.shared.s("prefs.general.appRules.error.settleDelayNeedsApp")
        )
        XCTAssertTrue(ruleStore.allContextRules().isEmpty)
        editor.appSettleDelayField.stringValue = ""

        // Save first context rule (URL-only disable).
        editor.appStatusPopup.selectItem(at: 1) // Disable
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.allContextRules().count, 1)
        XCTAssertEqual(ruleStore.allContextRules().first?.urlPattern, "mail.google.com")
        XCTAssertEqual(ruleStore.allContextRules().first?.rule.enabled, false)

        // Unsupported regex syntax in window title pattern is rejected inline.
        editor.windowTitlePatternField.stringValue = "regex:(?=secret)vault"
        editor.saveRuleTapped()
        XCTAssertNotNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.allContextRules().count, 1)

        // Prefill active window title when browser URL is absent.
        activeContext = ("com.apple.Notes", "Private Journal", nil)
        editor.refreshQuickAction()
        editor.useActiveContextTapped()
        XCTAssertEqual(editor.windowTitlePatternField.stringValue, "Private Journal")
        XCTAssertEqual(editor.bundleIDField.stringValue, "com.apple.Notes")

        // Save second context rule.
        editor.appStatusPopup.selectItem(at: 1) // Disable
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.allContextRules().count, 2)
        XCTAssertEqual(editor.rulesTableView.numberOfRows, 2)

        // Reorder second context rule up to index 0.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertTrue(editor.moveRuleUpButton.isEnabled)
        XCTAssertFalse(editor.moveRuleDownButton.isEnabled)
        editor.moveRuleUpTapped()
        XCTAssertEqual(ruleStore.allContextRules().first?.windowTitlePattern, "Private Journal")
        XCTAssertEqual(ruleStore.allContextRules().last?.urlPattern, "mail.google.com")

        // Edit selected context rule in place.
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        editor.appStatusPopup.selectItem(at: 0) // Allow
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.allContextRules().count, 2)
        XCTAssertEqual(ruleStore.allContextRules().first?.rule.enabled, true)

        // Delete selected context rule.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        editor.removeSelectedRuleTapped()
        XCTAssertEqual(ruleStore.allContextRules().count, 1)
    }

    func testAppDelegateContextualQuickMuteMenuTogglesSiteAndWindowTitleRules() throws {
        _ = NSApplication.shared
        let dir = try makeTempDirectory(prefix: "DevTypeContextMenu")
        defer { try? FileManager.default.removeItem(at: dir) }

        let loc = LocalizationManager.shared
        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let muteStore = AppMuteStore(ruleStore: ruleStore)

        let delegate = AppDelegate()
        delegate.appRuleStore = ruleStore
        delegate.appMuteStore = muteStore
        delegate.ownBundleIDProvider = { "com.devtype.DevType" }
        delegate.frontmostAppBundleIDProvider = { "com.google.Chrome" }
        var currentContext = EventTapEngine.FrontmostContext(
            bundleID: "com.google.Chrome",
            windowTitle: nil,
            browserURL: nil
        )
        delegate.frontmostContextProvider = { currentContext }
        var toasts: [String] = []
        delegate.muteToastPresenter = { message, _ in toasts.append(message) }

        delegate.rebuildMenu()
        let contextItem = try XCTUnwrap(delegate.muteContextMenuItem)
        // Hidden when neither browser URL nor window title is available.
        XCTAssertTrue(contextItem.isHidden)

        // Browser URL available -> shows Mute Site (github.com).
        currentContext = EventTapEngine.FrontmostContext(
            bundleID: "com.google.Chrome",
            windowTitle: "Pull Requests",
            browserURL: "https://github.com/bharathvbcr/DevType/pulls"
        )
        delegate.refreshMuteFrontmostMenuItem()
        XCTAssertFalse(contextItem.isHidden)
        XCTAssertEqual(contextItem.title, loc.s("menu.mute.context.site", "github.com"))

        // Clicking mutes site and updates menu title to Unmute Site.
        delegate.muteFrontmostContext(nil)
        XCTAssertEqual(ruleStore.allContextRules().count, 1)
        XCTAssertTrue(
            ruleStore.isBlocked("com.google.Chrome", windowTitle: "Pull Requests", browserURL: "https://github.com/org/repo")
        )
        XCTAssertEqual(contextItem.title, loc.s("menu.unmute.context.site", "github.com"))
        XCTAssertEqual(toasts.last, loc.s("toast.contextMuted", "github.com"))

        // Clicking again removes the site mute rule.
        delegate.muteFrontmostContext(nil)
        XCTAssertTrue(ruleStore.allContextRules().isEmpty)
        XCTAssertEqual(contextItem.title, loc.s("menu.mute.context.site", "github.com"))
        XCTAssertEqual(toasts.last, loc.s("toast.contextUnmuted", "github.com"))

        // Non-browser app with window title -> shows Mute Window (...).
        delegate.frontmostAppBundleIDProvider = { "com.apple.Notes" }
        currentContext = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Notes",
            windowTitle: "Secret Draft",
            browserURL: nil
        )
        delegate.refreshMuteFrontmostMenuItem()
        XCTAssertFalse(contextItem.isHidden)
        XCTAssertEqual(contextItem.title, loc.s("menu.mute.context.window", "Secret Draft"))

        delegate.muteFrontmostContext(nil)
        XCTAssertEqual(ruleStore.allContextRules().count, 1)
        XCTAssertTrue(ruleStore.isBlocked("com.apple.Notes", windowTitle: "Secret Draft", browserURL: nil))
        XCTAssertFalse(ruleStore.isBlocked("com.apple.Notes", windowTitle: "Other Note", browserURL: nil))
        XCTAssertEqual(contextItem.title, loc.s("menu.unmute.context.window", "Secret Draft"))
    }
}
