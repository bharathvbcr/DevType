import AppKit
import Carbon.HIToolbox
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class DeliveryRulesPreferencesTests: XCTestCase {

    private func makeTempStore() throws -> (dir: URL, store: AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeDeliveryPrefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("policies.json")))
    }

    func testAddEditAndRemovePerAppDeliveryRules() throws {
        _ = NSApplication.shared
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let editor = DeliveryRulesEditorView(
            policyStore: store,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        // Empty bundle ID is rejected with inline feedback.
        editor.bundleIDField.stringValue = "   "
        editor.saveRuleTapped()
        XCTAssertNotNil(editor.validationFeedback)
        XCTAssertTrue(store.allAppPolicies().isEmpty)

        // Self bundle ID is rejected.
        editor.bundleIDField.stringValue = "COM.DEVTYPE.DEVTYPE"
        editor.saveRuleTapped()
        XCTAssertEqual(editor.validationFeedback, LocalizationManager.shared.s("applist.error.selfExcluded"))
        XCTAssertTrue(store.allAppPolicies().isEmpty)

        // Add a valid per-app rule with custom shortcut (Control+Shift+V).
        let ctrlShiftV = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_V),
            carbonModifiers: UInt32(controlKey | shiftKey)
        )
        editor.bundleIDField.stringValue = "com.utmapp.UTM"
        editor.appBackendPopup.selectItem(at: 1) // .unicode
        editor.appShortcutRecorder.setShortcut(ctrlShiftV)
        editor.saveRuleTapped()

        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(editor.rulesTableView.numberOfRows, 1)
        let saved = store.policy(for: "com.utmapp.UTM")
        XCTAssertEqual(saved?.backend, .unicode)
        XCTAssertEqual(saved?.pasteShortcut, PasteShortcut(shortcut: ctrlShiftV))

        // Selecting the row loads it into the editor for editing.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.bundleIDField.stringValue, "com.utmapp.UTM")
        XCTAssertEqual(editor.appShortcutRecorder.shortcut, ctrlShiftV)
        XCTAssertTrue(editor.removeRuleButton.isEnabled)

        // Removing the selected row clears it from the store.
        editor.removeSelectedRuleTapped()
        XCTAssertTrue(store.allAppPolicies().isEmpty)
        XCTAssertEqual(editor.rulesTableView.numberOfRows, 0)
    }

    func testGlobalAndPerAppPostPasteActionsAndSettleDelayPersistence() throws {
        _ = NSApplication.shared
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let timingURL = dir.appendingPathComponent("inject-timing.json")
        let timingStore = InjectTimingStore(fileURL: timingURL)
        let editor = DeliveryRulesEditorView(
            policyStore: store,
            timingStore: timingStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        // Global default popup starts on .disabled: unverified pastes post nothing unless opted in.
        XCTAssertEqual(
            editor.globalPostPasteActionsPopup.selectedItem?.representedObject as? String,
            PostPasteActionMode.disabled.rawValue
        )

        // Changing global post-paste mode persists to AppInjectionPolicyStore.
        editor.globalPostPasteActionsPopup.selectItem(at: 1) // .cursorOnly
        editor.globalPostPasteActionsChanged()
        XCTAssertEqual(store.globalPolicy().postPasteActions, .cursorOnly)
        XCTAssertEqual(store.resolvedPolicy(for: nil).postPasteActions, .cursorOnly)

        // Invalid settle delay is rejected with inline feedback.
        editor.bundleIDField.stringValue = "com.microsoft.VSCode"
        editor.appSettleDelayField.stringValue = "not-a-number"
        editor.saveRuleTapped()
        XCTAssertEqual(
            editor.validationFeedback,
            LocalizationManager.shared.s("prefs.general.deliveryRules.error.invalidSettleDelay")
        )
        XCTAssertNil(store.policy(for: "com.microsoft.VSCode"))

        // Save per-app rule with .cursorAndTrailingKeys and 220 ms settle delay.
        editor.appPostPasteActionsPopup.selectItem(at: 3) // .cursorAndTrailingKeys (index 0 is Use Default)
        editor.appSettleDelayField.stringValue = "220"
        editor.saveRuleTapped()

        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(
            store.policy(for: "com.microsoft.VSCode")?.postPasteActions,
            .cursorAndTrailingKeys
        )
        XCTAssertEqual(
            timingStore.persistedPostPasteSettleProfile(forBundleID: "com.microsoft.VSCode") ?? 0,
            0.22,
            accuracy: 1e-9
        )

        // Selecting the saved rule populates both post-paste mode and settle delay field.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(
            editor.appPostPasteActionsPopup.selectedItem?.representedObject as? String,
            PostPasteActionMode.cursorAndTrailingKeys.rawValue
        )
        XCTAssertEqual(editor.appSettleDelayField.stringValue, "220")

        // Out-of-bounds settle delays clamp to [0.03s, 0.50s].
        editor.appSettleDelayField.stringValue = "10"
        editor.saveRuleTapped()
        XCTAssertEqual(
            timingStore.persistedPostPasteSettleProfile(forBundleID: "com.microsoft.VSCode") ?? 0,
            InjectTiming.postPasteSettleFloor,
            accuracy: 1e-9
        )

        editor.bundleIDField.stringValue = "com.microsoft.VSCode"
        editor.appSettleDelayField.stringValue = "900"
        editor.saveRuleTapped()
        XCTAssertEqual(
            timingStore.persistedPostPasteSettleProfile(forBundleID: "com.microsoft.VSCode") ?? 0,
            InjectTiming.postPasteSettleCeiling,
            accuracy: 1e-9
        )

        // Removing the rule clears both the policy and the persisted settle profile.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.removeSelectedRuleTapped()
        XCTAssertNil(store.policy(for: "com.microsoft.VSCode"))
        XCTAssertNil(timingStore.persistedPostPasteSettleProfile(forBundleID: "com.microsoft.VSCode"))
    }

    func testPasteShortcutConversionRejectsModifierLessShortcut() {
        let bareV = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: 0)
        XCTAssertNil(PasteShortcut(shortcut: bareV))

        let modifierOnly = DevTypeShortcut.modifierOnly(.fn)
        XCTAssertNil(PasteShortcut(shortcut: modifierOnly))

        let shiftCmdV = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_V),
            carbonModifiers: UInt32(shiftKey | cmdKey)
        )
        let converted = PasteShortcut(shortcut: shiftCmdV)
        XCTAssertEqual(converted, PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.shift, .command]))
        XCTAssertEqual(converted?.devTypeShortcut, shiftCmdV)
    }

    func testGeneralPreferencesBuildsAndReloadsWithInjectedPolicyStore() throws {
        _ = NSApplication.shared
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        store.setGlobalPolicy(AppInjectionPolicy(backend: .unicode))
        let controller = GeneralPreferencesViewController(policyStore: store)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(
            controller.deliveryRulesEditor.globalBackendPopup.selectedItem?.representedObject as? String,
            InjectionBackendMode.unicode.rawValue
        )
    }

    func testDeliveryRulesLocalizationKeysResolveInAllLanguages() {
        let keys = [
            "prefs.general.deliveryRules",
            "prefs.general.deliveryRules.hint",
            "prefs.general.deliveryRules.globalSection",
            "prefs.general.deliveryRules.perAppSection",
            "prefs.general.deliveryRules.backend",
            "prefs.general.deliveryRules.pasteShortcut",
            "prefs.general.deliveryRules.globalBackend",
            "prefs.general.deliveryRules.globalShortcut",
            "prefs.general.deliveryRules.appBackend",
            "prefs.general.deliveryRules.appShortcut",
            "prefs.general.deliveryRules.backend.auto",
            "prefs.general.deliveryRules.backend.unicode",
            "prefs.general.deliveryRules.backend.clipboard",
            "prefs.general.deliveryRules.unicodeHint",
            "prefs.general.deliveryRules.resetShortcut",
            "prefs.general.deliveryRules.inheritShortcut",
            "prefs.general.deliveryRules.defaultShortcutLabel",
            "prefs.general.deliveryRules.empty",
            "prefs.general.deliveryRules.useRecent",
            "prefs.general.deliveryRules.saveRule",
            "prefs.general.deliveryRules.error.emptyBundleID",
            "prefs.general.deliveryRules.postPasteActions",
            "prefs.general.deliveryRules.globalPostPasteActions",
            "prefs.general.deliveryRules.appPostPasteActions",
            "prefs.general.deliveryRules.postPasteActions.disabled",
            "prefs.general.deliveryRules.postPasteActions.cursorOnly",
            "prefs.general.deliveryRules.postPasteActions.cursorAndTrailingKeys",
            "prefs.general.deliveryRules.inheritPostPasteActions",
            "prefs.general.deliveryRules.postPasteActions.help",
            "prefs.general.deliveryRules.postPasteHint",
            "prefs.general.deliveryRules.settleDelay",
            "prefs.general.deliveryRules.appSettleDelay",
            "prefs.general.deliveryRules.settleDelayPlaceholder",
            "prefs.general.deliveryRules.settleDelay.help",
            "prefs.general.deliveryRules.settleDelayValue",
            "prefs.general.deliveryRules.error.invalidSettleDelay"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(
                    table[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    "\(language.rawValue) has empty value for \(key)"
                )
            }
        }
    }
}
