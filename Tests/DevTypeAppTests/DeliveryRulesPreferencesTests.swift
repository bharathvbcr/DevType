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

    func testGlobalAndPerAppForcePlainTextPersistenceAndSummary() throws {
        _ = NSApplication.shared
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let editor = DeliveryRulesEditorView(
            policyStore: store,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        // Global default starts on Allow Rich Text (false).
        XCTAssertEqual(editor.globalForcePlainTextPopup.selectedItem?.representedObject as? Bool, false)
        // Per-app default starts on Use Default (nil).
        XCTAssertNil(editor.appForcePlainTextPopup.selectedItem?.representedObject)

        // Switching global popup to Force Plain Text persists to the store.
        editor.globalForcePlainTextPopup.selectItem(at: 1) // true
        editor.globalForcePlainTextChanged()
        XCTAssertEqual(store.globalPolicy().forcePlainText, true)
        XCTAssertTrue(store.resolvedPolicy(for: nil).forcePlainText)

        // Save per-app rule with explicit Force Plain Text (index 2).
        editor.bundleIDField.stringValue = "com.apple.Terminal"
        editor.appForcePlainTextPopup.selectItem(at: 2) // true
        editor.saveRuleTapped()

        XCTAssertEqual(store.policy(for: "com.apple.Terminal")?.forcePlainText, true)
        // After saving, per-app popup resets to Use Default (nil).
        XCTAssertNil(editor.appForcePlainTextPopup.selectedItem?.representedObject)

        // Table summary includes Force Plain Text label.
        let rowLabel = try XCTUnwrap(
            editor.tableView(editor.rulesTableView, viewFor: nil, row: 0) as? NSTextField
        )
        XCTAssertTrue(
            rowLabel.stringValue.contains(
                LocalizationManager.shared.s("prefs.general.deliveryRules.forcePlainText.on")
            )
        )

        // Selecting the saved row loads Force Plain Text into the editor popup.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.appForcePlainTextPopup.selectedItem?.representedObject as? Bool, true)

        // Updating the rule to Allow Rich Text (index 1) overrides global true with false.
        editor.appForcePlainTextPopup.selectItem(at: 1) // false
        editor.saveRuleTapped()
        XCTAssertEqual(store.policy(for: "com.apple.Terminal")?.forcePlainText, false)
        XCTAssertFalse(store.resolvedPolicy(for: "com.apple.Terminal").forcePlainText)

        // Updating the rule back to Use Default (index 0) restores nil inheritance.
        editor.bundleIDField.stringValue = "com.apple.Terminal"
        editor.appForcePlainTextPopup.selectItem(at: 0) // nil
        editor.saveRuleTapped()
        XCTAssertNil(store.policy(for: "com.apple.Terminal")?.forcePlainText)
        XCTAssertTrue(store.resolvedPolicy(for: "com.apple.Terminal").forcePlainText)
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

    func testPerAppKeystrokeAndBackspaceDelayValidationPresetsAndPersistence() throws {
        _ = NSApplication.shared
        let (dir, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        var announcements: [String] = []
        let editor = DeliveryRulesEditorView(
            policyStore: store,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { announcements.append($0) },
            feedbackSound: {}
        )

        // Default placeholder reflects Auto (0–50) for non-preset bundle IDs.
        XCTAssertEqual(
            editor.appKeystrokeDelayField.placeholderString,
            LocalizationManager.shared.s("prefs.general.deliveryRules.delayDefaultPlaceholder")
        )
        XCTAssertEqual(
            editor.appBackspaceDelayField.placeholderString,
            LocalizationManager.shared.s("prefs.general.deliveryRules.delayDefaultPlaceholder")
        )

        // Entering a remote preset bundle ID updates placeholders to show active preset values.
        editor.bundleIDField.stringValue = "com.microsoft.rdc.macos"
        editor.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: editor.bundleIDField)
        )
        XCTAssertEqual(
            editor.appKeystrokeDelayField.placeholderString,
            LocalizationManager.shared.s("prefs.general.deliveryRules.delayPresetPlaceholder", 8)
        )
        XCTAssertEqual(
            editor.appBackspaceDelayField.placeholderString,
            LocalizationManager.shared.s("prefs.general.deliveryRules.delayPresetPlaceholder", 12)
        )

        // Invalid keystroke delay (> 50 or non-numeric) is rejected and announced.
        editor.appKeystrokeDelayField.stringValue = "99"
        editor.saveRuleTapped()
        let expectedKeystrokeError = LocalizationManager.shared.s(
            "prefs.general.deliveryRules.error.invalidKeystrokeDelay"
        )
        XCTAssertEqual(editor.validationFeedback, expectedKeystrokeError)
        XCTAssertEqual(announcements.last, expectedKeystrokeError)
        XCTAssertNil(store.policy(for: "com.microsoft.rdc.macos"))

        // Invalid backspace delay (< 0) is rejected and announced.
        editor.appKeystrokeDelayField.stringValue = "10"
        editor.appBackspaceDelayField.stringValue = "-5"
        editor.saveRuleTapped()
        let expectedBackspaceError = LocalizationManager.shared.s(
            "prefs.general.deliveryRules.error.invalidBackspaceDelay"
        )
        XCTAssertEqual(editor.validationFeedback, expectedBackspaceError)
        XCTAssertEqual(announcements.last, expectedBackspaceError)
        XCTAssertNil(store.policy(for: "com.microsoft.rdc.macos"))

        // Valid explicit delays (including 0 ms override) save, show in summary, and reload on selection.
        editor.appKeystrokeDelayField.stringValue = "0"
        editor.appBackspaceDelayField.stringValue = "14"
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(store.policy(for: "com.microsoft.rdc.macos")?.keystrokeDelayMs, 0)
        XCTAssertEqual(store.policy(for: "com.microsoft.rdc.macos")?.backspaceDelayMs, 14)
        XCTAssertEqual(store.resolvedPolicy(for: "com.microsoft.rdc.macos").keystrokeDelayMs, 0)
        XCTAssertEqual(store.resolvedPolicy(for: "com.microsoft.rdc.macos").backspaceDelayMs, 14)

        let rowLabel = try XCTUnwrap(
            editor.tableView(editor.rulesTableView, viewFor: nil, row: 0) as? NSTextField
        )
        XCTAssertTrue(
            rowLabel.stringValue.contains(
                LocalizationManager.shared.s("prefs.general.deliveryRules.keystrokeDelayValue", 0)
            )
        )
        XCTAssertTrue(
            rowLabel.stringValue.contains(
                LocalizationManager.shared.s("prefs.general.deliveryRules.backspaceDelayValue", 14)
            )
        )

        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.appKeystrokeDelayField.stringValue, "0")
        XCTAssertEqual(editor.appBackspaceDelayField.stringValue, "14")

        // Clearing both fields removes explicit overrides and restores built-in preset resolution.
        editor.appKeystrokeDelayField.stringValue = ""
        editor.appBackspaceDelayField.stringValue = ""
        editor.saveRuleTapped()
        XCTAssertNil(store.policy(for: "com.microsoft.rdc.macos")?.keystrokeDelayMs)
        XCTAssertNil(store.policy(for: "com.microsoft.rdc.macos")?.backspaceDelayMs)
        XCTAssertEqual(store.resolvedPolicy(for: "com.microsoft.rdc.macos").keystrokeDelayMs, 8)
        XCTAssertEqual(store.resolvedPolicy(for: "com.microsoft.rdc.macos").backspaceDelayMs, 12)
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
            "prefs.general.deliveryRules.error.invalidSettleDelay",
            "prefs.general.deliveryRules.forcePlainText",
            "prefs.general.deliveryRules.globalForcePlainText",
            "prefs.general.deliveryRules.appForcePlainText",
            "prefs.general.deliveryRules.forcePlainText.off",
            "prefs.general.deliveryRules.forcePlainText.on",
            "prefs.general.deliveryRules.inheritForcePlainText",
            "prefs.general.deliveryRules.forcePlainText.help",
            "prefs.general.deliveryRules.keystrokeDelay",
            "prefs.general.deliveryRules.backspaceDelay",
            "prefs.general.deliveryRules.appKeystrokeDelay",
            "prefs.general.deliveryRules.appBackspaceDelay",
            "prefs.general.deliveryRules.keystrokeDelay.help",
            "prefs.general.deliveryRules.backspaceDelay.help",
            "prefs.general.deliveryRules.delayDefaultPlaceholder",
            "prefs.general.deliveryRules.delayPresetPlaceholder",
            "prefs.general.deliveryRules.keystrokeDelayValue",
            "prefs.general.deliveryRules.backspaceDelayValue",
            "prefs.general.deliveryRules.error.invalidKeystrokeDelay",
            "prefs.general.deliveryRules.error.invalidBackspaceDelay"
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
