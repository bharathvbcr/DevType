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
            "prefs.general.deliveryRules.error.emptyBundleID"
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
