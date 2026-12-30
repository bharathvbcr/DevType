import AppKit
import Carbon.HIToolbox
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class DeliveryRulesPreferencesTests: XCTestCase {

    private func makeTempStore() throws -> (dir: URL, ruleStore: AppRuleStore, store: AppInjectionPolicyStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeDeliveryPrefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let policyStore = AppInjectionPolicyStore(fileURL: dir.appendingPathComponent("policies.json"))
        return (dir, ruleStore, policyStore)
    }

    func testAddEditAndRemovePerAppDeliveryRules() throws {
        _ = NSApplication.shared
        let (dir, ruleStore, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            legacyPolicyStore: store,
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
        let (dir, ruleStore, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let timingURL = dir.appendingPathComponent("inject-timing.json")
        let timingStore = InjectTimingStore(fileURL: timingURL)
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            legacyPolicyStore: store,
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

        // Retyping an app that has a rule first shows the stored rule and saves nothing.
        editor.bundleIDField.stringValue = "com.microsoft.VSCode"
        editor.saveRuleTapped()
        XCTAssertNotNil(editor.validationFeedback)
        XCTAssertEqual(editor.appSettleDelayField.stringValue, "30")
        XCTAssertEqual(store.policy(for: "com.microsoft.VSCode")?.postPasteActions, .cursorAndTrailingKeys)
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
        let (dir, ruleStore, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            legacyPolicyStore: store,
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
        // Retyping an app that has a rule first shows the stored rule and saves nothing.
        editor.bundleIDField.stringValue = "com.apple.Terminal"
        editor.saveRuleTapped()
        XCTAssertNotNil(editor.validationFeedback)
        XCTAssertEqual(editor.appForcePlainTextPopup.selectedItem?.representedObject as? Bool, false)
        XCTAssertEqual(store.policy(for: "com.apple.Terminal")?.forcePlainText, false)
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
        let (dir, _, store) = try makeTempStore()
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

    func testPerAppPacingPreservationAndVoiceOverAnnouncements() throws {
        _ = NSApplication.shared
        let (dir, ruleStore, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        ruleStore.setInjectionPolicy(
            AppInjectionPolicy(backend: .unicode, keystrokeDelayMs: 8, backspaceDelayMs: 12),
            for: "com.microsoft.rdc.macos"
        )

        var announcements: [String] = []
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            legacyPolicyStore: store,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { announcements.append($0) },
            feedbackSound: {}
        )

        // Invalid settle delay is rejected, announced, and does not overwrite existing pacing.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        editor.appSettleDelayField.stringValue = "not-a-number"
        editor.saveRuleTapped()
        let expectedSettleError = LocalizationManager.shared.s(
            "prefs.general.deliveryRules.error.invalidSettleDelay"
        )
        XCTAssertEqual(editor.validationFeedback, expectedSettleError)
        XCTAssertEqual(announcements.last, expectedSettleError)

        // Saving preserves existing keystroke/backspace pacing and announces confirmation.
        editor.appSettleDelayField.stringValue = ""
        editor.appForcePlainTextPopup.selectItem(at: 2) // true
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.injectionPolicy(for: "com.microsoft.rdc.macos")?.keystrokeDelayMs, 8)
        XCTAssertEqual(ruleStore.injectionPolicy(for: "com.microsoft.rdc.macos")?.backspaceDelayMs, 12)
        XCTAssertEqual(store.policy(for: "com.microsoft.rdc.macos")?.keystrokeDelayMs, 8)
        XCTAssertEqual(store.policy(for: "com.microsoft.rdc.macos")?.backspaceDelayMs, 12)
        XCTAssertEqual(
            announcements.last,
            LocalizationManager.shared.s("prefs.general.appRules.announced.saved", "com.microsoft.rdc.macos")
        )

        // Removing the rule clears both stores and announces confirmation.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.removeSelectedRuleTapped()
        XCTAssertNil(ruleStore.rule(for: "com.microsoft.rdc.macos"))
        XCTAssertNil(store.policy(for: "com.microsoft.rdc.macos"))
        XCTAssertEqual(
            announcements.last,
            LocalizationManager.shared.s("prefs.general.appRules.announced.removed", "com.microsoft.rdc.macos")
        )
    }

    func testPerAppKeystrokeAndBackspaceDelayValidationPlaceholdersAndSummary() throws {
        _ = NSApplication.shared
        let (dir, ruleStore, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        var announcements: [String] = []
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            legacyPolicyStore: store,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { announcements.append($0) },
            feedbackSound: {}
        )
        let loc = LocalizationManager.shared
        let defaultPlaceholder = loc.s("prefs.general.deliveryRules.delayDefaultPlaceholder")

        // Typing a known RDP bundle ID updates delay placeholders via NSTextFieldDelegate.
        editor.bundleIDField.stringValue = "com.microsoft.rdc.macos"
        editor.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: editor.bundleIDField)
        )
        XCTAssertEqual(
            editor.appKeystrokeDelayField.placeholderString,
            loc.s("prefs.general.deliveryRules.delayPresetPlaceholder", 8)
        )
        XCTAssertEqual(
            editor.appBackspaceDelayField.placeholderString,
            loc.s("prefs.general.deliveryRules.delayPresetPlaceholder", 12)
        )

        // Switching to a local app reverts placeholders to Auto (0-50).
        editor.bundleIDField.stringValue = "com.example.slowapp"
        editor.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: editor.bundleIDField)
        )
        XCTAssertEqual(editor.appKeystrokeDelayField.placeholderString, defaultPlaceholder)
        XCTAssertEqual(editor.appBackspaceDelayField.placeholderString, defaultPlaceholder)

        // Out-of-range, negative, decimal, and non-numeric keystroke delays are rejected.
        let expectedKeystrokeError = loc.s("prefs.general.deliveryRules.error.invalidKeystrokeDelay")
        for invalid in ["-1", "51", "12.5", "abc"] {
            editor.appKeystrokeDelayField.stringValue = invalid
            editor.appBackspaceDelayField.stringValue = ""
            editor.saveRuleTapped()
            XCTAssertEqual(editor.validationFeedback, expectedKeystrokeError, "Expected rejection for \(invalid)")
            XCTAssertEqual(announcements.last, expectedKeystrokeError)
            XCTAssertNil(store.policy(for: "com.example.slowapp"))
        }

        // Out-of-range, negative, decimal, and non-numeric backspace delays are rejected.
        let expectedBackspaceError = loc.s("prefs.general.deliveryRules.error.invalidBackspaceDelay")
        for invalid in ["-1", "51", "4.5", "xyz"] {
            editor.appKeystrokeDelayField.stringValue = "10"
            editor.appBackspaceDelayField.stringValue = invalid
            editor.saveRuleTapped()
            XCTAssertEqual(editor.validationFeedback, expectedBackspaceError, "Expected rejection for \(invalid)")
            XCTAssertEqual(announcements.last, expectedBackspaceError)
            XCTAssertNil(store.policy(for: "com.example.slowapp"))
        }

        // Valid whole-number delays (including upper bound 50) persist to both stores and show in summary.
        editor.appKeystrokeDelayField.stringValue = "15"
        editor.appBackspaceDelayField.stringValue = "50"
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.injectionPolicy(for: "com.example.slowapp")?.keystrokeDelayMs, 15)
        XCTAssertEqual(ruleStore.injectionPolicy(for: "com.example.slowapp")?.backspaceDelayMs, 50)
        XCTAssertEqual(store.policy(for: "com.example.slowapp")?.keystrokeDelayMs, 15)
        XCTAssertEqual(store.policy(for: "com.example.slowapp")?.backspaceDelayMs, 50)

        let rowLabel = try XCTUnwrap(
            editor.tableView(editor.rulesTableView, viewFor: nil, row: 0) as? NSTextField
        )
        XCTAssertTrue(rowLabel.stringValue.contains(loc.s("prefs.general.deliveryRules.keystrokeDelayValue", 15)))
        XCTAssertTrue(rowLabel.stringValue.contains(loc.s("prefs.general.deliveryRules.backspaceDelayValue", 50)))

        // Invalid input while editing an existing rule does not overwrite persisted pacing values.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.appKeystrokeDelayField.stringValue, "15")
        XCTAssertEqual(editor.appBackspaceDelayField.stringValue, "50")
        editor.appKeystrokeDelayField.stringValue = "99"
        editor.saveRuleTapped()
        XCTAssertEqual(editor.validationFeedback, expectedKeystrokeError)
        XCTAssertEqual(store.policy(for: "com.example.slowapp")?.keystrokeDelayMs, 15)
        XCTAssertEqual(store.policy(for: "com.example.slowapp")?.backspaceDelayMs, 50)

        // Updating to explicit 0 ms persists 0 (not nil), and clearing back to blank persists nil.
        editor.appKeystrokeDelayField.stringValue = "0"
        editor.appBackspaceDelayField.stringValue = ""
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(store.policy(for: "com.example.slowapp")?.keystrokeDelayMs, 0)
        XCTAssertNil(store.policy(for: "com.example.slowapp")?.backspaceDelayMs)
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
