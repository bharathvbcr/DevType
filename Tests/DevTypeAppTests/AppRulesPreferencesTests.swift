import AppKit
import Carbon.HIToolbox
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class AppRulesPreferencesTests: XCTestCase {

    private func makeTempDir(prefix: String = "DevTypeAppRulesPrefs") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The unified editor has no keystroke/backspace delay fields, so re-saving an app rule must
    /// keep the delays the rule already carries (set by the Delivery Rules editor before the rules
    /// moved into `app-rules.json`, or migrated from `injection-policies.json`).
    func testSavingAnAppRuleKeepsTheSettingsTheFormDoesNotShow() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        ruleStore.setRule(
            AppRule(
                enabled: false,
                aiIntentProfile: .email,
                aiActionOrderOverride: [.formal, .proofread],
                styleLearningPolicy: .mute,
                styleToneHint: "formal",
                aiEgressPolicy: .localOnly
            ),
            for: "com.example.hidden"
        )
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: InjectTimingStore(fileURL: dir.appendingPathComponent("inject-timing.json")),
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        editor.appForcePlainTextPopup.selectItem(at: 2) // true
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)

        let saved = try XCTUnwrap(ruleStore.rule(for: "com.example.hidden"))
        XCTAssertEqual(saved.injectionPolicy?.forcePlainText, true, "The edited field is saved")
        XCTAssertFalse(saved.enabled)
        XCTAssertEqual(saved.aiEgressPolicy, .localOnly)
        XCTAssertEqual(saved.aiIntentProfile, .email)
        XCTAssertEqual(saved.aiActionOrderOverride, [.formal, .proofread])
        XCTAssertEqual(saved.styleLearningPolicy, .mute)
        XCTAssertEqual(saved.styleToneHint, "formal")
    }

    func testResavingAnAppRuleKeepsItsKeystrokePacing() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        ruleStore.setInjectionPolicy(
            AppInjectionPolicy(backend: .unicode, keystrokeDelayMs: 8, backspaceDelayMs: 10),
            for: "com.example.paced"
        )
        let timingStore = InjectTimingStore(fileURL: dir.appendingPathComponent("inject-timing.json"))
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: timingStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.bundleIDField.stringValue, "com.example.paced")
        editor.appForcePlainTextPopup.selectItem(at: 2) // true
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)

        let saved = try XCTUnwrap(ruleStore.injectionPolicy(for: "com.example.paced"))
        XCTAssertEqual(saved.backend, .unicode)
        XCTAssertEqual(saved.forcePlainText, true)
        XCTAssertEqual(saved.keystrokeDelayMs, 8)
        XCTAssertEqual(saved.backspaceDelayMs, 10)

        // A rule whose only delivery override is pacing must not collapse to "no override".
        ruleStore.setInjectionPolicy(
            AppInjectionPolicy(backend: .auto, keystrokeDelayMs: 6, backspaceDelayMs: 6),
            for: "com.example.paceonly"
        )
        editor.reload()
        XCTAssertEqual(editor.rulesTableView.numberOfRows, 2)
        // Rows sort by bundle ID: com.example.paced, then com.example.paceonly.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.bundleIDField.stringValue, "com.example.paceonly")
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(ruleStore.injectionPolicy(for: "com.example.paceonly")?.keystrokeDelayMs, 6)
        XCTAssertEqual(ruleStore.injectionPolicy(for: "com.example.paceonly")?.backspaceDelayMs, 6)
    }

    /// Typing the bundle ID of an app that already has a rule, without selecting its row, must not
    /// replace that rule with the form's defaults.
    func testSavingATypedBundleIDThatHasARuleLoadsItInsteadOfOverwritingIt() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let blocked = AppRule(enabled: false, aiEgressPolicy: .blockAI)
        let localOnly = AppRule(aiEgressPolicy: .localOnly)
        ruleStore.setRule(blocked, for: "com.example.Blocked")
        ruleStore.setRule(localOnly, for: "com.example.local")
        let timingStore = InjectTimingStore()
        timingStore.setPostPasteSettleProfile(0.2, forBundleID: "com.example.Blocked")
        var announced: [String] = []
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: timingStore,
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { announced.append($0) },
            feedbackSound: {}
        )

        editor.bundleIDField.stringValue = "COM.EXAMPLE.BLOCKED"
        editor.saveRuleTapped()

        XCTAssertEqual(ruleStore.rule(for: "com.example.blocked"), blocked)
        XCTAssertEqual(timingStore.persistedPostPasteSettleProfile(forBundleID: "com.example.Blocked"), 0.2)
        XCTAssertNotNil(editor.validationFeedback)
        XCTAssertEqual(announced.last, editor.validationFeedback)
        XCTAssertEqual(editor.bundleIDField.stringValue, "com.example.Blocked")
        XCTAssertEqual(editor.appStatusPopup.selectedItem?.representedObject as? Bool, false)
        XCTAssertEqual(
            editor.appAIEgressPolicyPopup.selectedItem?.representedObject as? String,
            AIEgressPolicy.blockAI.rawValue
        )
        XCTAssertEqual(editor.appSettleDelayField.stringValue, "200")
        XCTAssertEqual(editor.rulesTableView.selectedRow, 0, "Remove must act on the rule the form shows")

        // The loaded rule is now being edited, so the next save applies.
        editor.appForcePlainTextPopup.selectItem(at: 2)
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        let saved = try XCTUnwrap(ruleStore.rule(for: "com.example.blocked"))
        XCTAssertEqual(saved.injectionPolicy?.forcePlainText, true)
        XCTAssertFalse(saved.enabled)
        XCTAssertEqual(saved.aiEgressPolicy, .blockAI)

        // A form filled from one row must not be saved over a different app's rule.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        editor.bundleIDField.stringValue = "com.example.LOCAL"
        editor.saveRuleTapped()
        XCTAssertEqual(ruleStore.rule(for: "com.example.local"), localOnly)
        XCTAssertNotNil(editor.validationFeedback)
        XCTAssertEqual(editor.rulesTableView.selectedRow, 1)
    }

    func testPickingAnAppThatHasARuleShowsTheStoredRule() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        ruleStore.setRule(AppRule(enabled: false, aiEgressPolicy: .blockAI), for: "com.example.Blocked")
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: InjectTimingStore(),
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )

        editor.fillBundleID("com.example.blocked")

        XCTAssertEqual(editor.bundleIDField.stringValue, "com.example.Blocked")
        XCTAssertEqual(editor.appStatusPopup.selectedItem?.representedObject as? Bool, false)
        XCTAssertEqual(
            editor.appAIEgressPolicyPopup.selectedItem?.representedObject as? String,
            AIEgressPolicy.blockAI.rawValue
        )
        XCTAssertEqual(editor.rulesTableView.selectedRow, 0)
    }

    func testFilterModeSwitchingAndUnifiedPerAppRuleCRUD() throws {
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

        // Switch global filter mode from .allExcept to .onlyListed.
        XCTAssertEqual(
            editor.filterModePopup.selectedItem?.representedObject as? String,
            AppFilterMode.allExcept.rawValue
        )
        editor.filterModePopup.selectItem(at: 1)
        editor.filterModeChanged()
        XCTAssertEqual(ruleStore.filterMode(), .onlyListed)

        // Empty bundle ID is rejected.
        editor.bundleIDField.stringValue = "   "
        editor.saveRuleTapped()
        XCTAssertNotNil(editor.validationFeedback)
        XCTAssertTrue(ruleStore.allRules().isEmpty)

        // Self bundle ID is rejected.
        editor.bundleIDField.stringValue = "COM.DEVTYPE.DEVTYPE"
        editor.saveRuleTapped()
        XCTAssertEqual(editor.validationFeedback, LocalizationManager.shared.s("applist.error.selfExcluded"))
        XCTAssertTrue(ruleStore.allRules().isEmpty)

        // Empty custom delimiter string is rejected when Custom delimiter set is chosen.
        editor.bundleIDField.stringValue = "com.microsoft.VSCode"
        editor.appTriggerModePopup.selectItem(at: 2) // .keepDelimiter
        editor.appTriggerModeChanged()
        editor.appDelimiterSetPopup.selectItem(at: 2) // .custom
        editor.appDelimiterSetChanged()
        editor.appCustomDelimitersField.stringValue = ""
        editor.saveRuleTapped()
        XCTAssertEqual(
            editor.validationFeedback,
            LocalizationManager.shared.s("prefs.general.appRules.error.emptyCustomDelimiters")
        )
        XCTAssertTrue(ruleStore.allRules().isEmpty)

        // Save a complete unified rule (disabled + custom delimiter + unicode + shortcut + settle delay).
        let ctrlShiftV = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_V),
            carbonModifiers: UInt32(controlKey | shiftKey)
        )
        editor.appStatusPopup.selectItem(at: 1) // Disable
        editor.appCustomDelimitersField.stringValue = ";:"
        editor.appBackendPopup.selectItem(at: 1) // .unicode
        editor.appShortcutRecorder.setShortcut(ctrlShiftV)
        editor.appPostPasteActionsPopup.selectItem(at: 2) // .cursorOnly
        editor.appForcePlainTextPopup.selectItem(at: 2) // true
        editor.appSettleDelayField.stringValue = "180"
        editor.saveRuleTapped()

        XCTAssertNil(editor.validationFeedback)
        XCTAssertEqual(editor.rulesTableView.numberOfRows, 1)

        let saved = try XCTUnwrap(ruleStore.rule(for: "com.microsoft.VSCode"))
        XCTAssertFalse(saved.enabled)
        XCTAssertEqual(
            saved.expansionPolicy,
            ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .custom(";:"))
        )
        XCTAssertEqual(saved.injectionPolicy?.backend, .unicode)
        XCTAssertEqual(saved.injectionPolicy?.pasteShortcut, PasteShortcut(shortcut: ctrlShiftV))
        XCTAssertEqual(saved.injectionPolicy?.postPasteActions, .cursorOnly)
        XCTAssertEqual(saved.injectionPolicy?.forcePlainText, true)
        XCTAssertEqual(
            timingStore.persistedPostPasteSettleProfile(forBundleID: "com.microsoft.VSCode") ?? 0,
            0.18,
            accuracy: 1e-9
        )

        // Selecting the saved row repopulates all controls.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.bundleIDField.stringValue, "com.microsoft.VSCode", "The typed bundle ID keeps its case")
        XCTAssertEqual(editor.appStatusPopup.selectedItem?.representedObject as? Bool, false)
        XCTAssertEqual(
            editor.appTriggerModePopup.selectedItem?.representedObject as? String,
            ExpansionDelimiterMode.keepDelimiter.rawValue
        )
        XCTAssertEqual(editor.appCustomDelimitersField.stringValue, ";:")
        XCTAssertEqual(editor.appSettleDelayField.stringValue, "180")
        XCTAssertTrue(editor.removeRuleButton.isEnabled)

        // Removing the selected row clears both ruleStore and timingStore.
        editor.removeSelectedRuleTapped()
        XCTAssertTrue(ruleStore.allRules().isEmpty)
        XCTAssertNil(timingStore.persistedPostPasteSettleProfile(forBundleID: "com.microsoft.VSCode"))
    }

    func testPerAppKeystrokeAndBackspaceDelayControlsSaveLoadOptOutAndClear() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir(prefix: "DevTypeAppRulesDelays")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(
            fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
            selfBundleIdentifierProvider: { "com.devtype.DevType" }
        )
        let editor = AppRulesEditorView(
            ruleStore: ruleStore,
            timingStore: InjectTimingStore(fileURL: dir.appendingPathComponent("inject-timing.json")),
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )
        let loc = LocalizationManager.shared

        // Initial placeholders use the default auto placeholder.
        let defaultPlaceholder = loc.s("prefs.general.deliveryRules.delayDefaultPlaceholder")
        XCTAssertEqual(editor.appKeystrokeDelayField.placeholderString, defaultPlaceholder)
        XCTAssertEqual(editor.appBackspaceDelayField.placeholderString, defaultPlaceholder)

        // Picking a known remote app shows its built-in preset values in the placeholders.
        editor.fillBundleID("com.citrix.workspace")
        XCTAssertEqual(
            editor.appKeystrokeDelayField.placeholderString,
            loc.s("prefs.general.deliveryRules.delayPresetPlaceholder", 12)
        )
        XCTAssertEqual(
            editor.appBackspaceDelayField.placeholderString,
            loc.s("prefs.general.deliveryRules.delayPresetPlaceholder", 16)
        )

        // Explicit 0 ms saves 0 (not nil) so the user can opt out of the built-in remote preset.
        editor.appKeystrokeDelayField.stringValue = "0"
        editor.appBackspaceDelayField.stringValue = "0"
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)

        let optOutPolicy = try XCTUnwrap(ruleStore.injectionPolicy(for: "com.citrix.workspace"))
        XCTAssertEqual(optOutPolicy.keystrokeDelayMs, 0)
        XCTAssertEqual(optOutPolicy.backspaceDelayMs, 0)
        let resolvedOptOut = ruleStore.resolvedInjectionPolicy(for: "com.citrix.workspace")
        XCTAssertEqual(resolvedOptOut.keystrokeDelayMs, 0)
        XCTAssertEqual(resolvedOptOut.backspaceDelayMs, 0)

        // Form resets fields and placeholders back to default after saving.
        XCTAssertEqual(editor.appKeystrokeDelayField.stringValue, "")
        XCTAssertEqual(editor.appBackspaceDelayField.stringValue, "")
        XCTAssertEqual(editor.appKeystrokeDelayField.placeholderString, defaultPlaceholder)
        XCTAssertEqual(editor.appBackspaceDelayField.placeholderString, defaultPlaceholder)

        // Table summary shows explicit 0 ms tokens.
        let rowLabel = try XCTUnwrap(
            editor.tableView(editor.rulesTableView, viewFor: nil, row: 0) as? NSTextField
        )
        XCTAssertTrue(rowLabel.stringValue.contains(loc.s("prefs.general.deliveryRules.keystrokeDelayValue", 0)))
        XCTAssertTrue(rowLabel.stringValue.contains(loc.s("prefs.general.deliveryRules.backspaceDelayValue", 0)))

        // Selecting the row reloads "0" into both fields and restores the Citrix preset placeholders.
        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        editor.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        XCTAssertEqual(editor.appKeystrokeDelayField.stringValue, "0")
        XCTAssertEqual(editor.appBackspaceDelayField.stringValue, "0")
        XCTAssertEqual(
            editor.appKeystrokeDelayField.placeholderString,
            loc.s("prefs.general.deliveryRules.delayPresetPlaceholder", 12)
        )
        XCTAssertEqual(
            editor.appBackspaceDelayField.placeholderString,
            loc.s("prefs.general.deliveryRules.delayPresetPlaceholder", 16)
        )

        // Clearing both fields saves nil so resolution falls back to the built-in Citrix preset.
        editor.appKeystrokeDelayField.stringValue = ""
        editor.appBackspaceDelayField.stringValue = ""
        editor.saveRuleTapped()
        XCTAssertNil(editor.validationFeedback)
        XCTAssertNil(ruleStore.injectionPolicy(for: "com.citrix.workspace"))
        let resolvedFallback = ruleStore.resolvedInjectionPolicy(for: "com.citrix.workspace")
        XCTAssertEqual(resolvedFallback.keystrokeDelayMs, 12)
        XCTAssertEqual(resolvedFallback.backspaceDelayMs, 16)
    }

    func testGeneralPreferencesUsesUnifiedAppRulesEditor() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir(prefix: "DevTypeGeneralAppRules")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        ruleStore.setFilterMode(.onlyListed)
        ruleStore.setGlobalInjectionPolicy(AppInjectionPolicy(backend: .clipboard))

        let controller = GeneralPreferencesViewController(ruleStore: ruleStore)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(
            controller.appRulesEditor.filterModePopup.selectedItem?.representedObject as? String,
            AppFilterMode.onlyListed.rawValue
        )
        XCTAssertEqual(
            controller.appRulesEditor.globalBackendPopup.selectedItem?.representedObject as? String,
            InjectionBackendMode.clipboard.rawValue
        )
        XCTAssertTrue(controller.mutedAppsField === controller.appRulesEditor.bundleIDField)
    }

    func testImportFlowRestoresAppRulesSidecarWhenOptedInAndSkipsByDefault() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir(prefix: "DevTypeImportAppRules")
        defer { try? FileManager.default.removeItem(at: dir) }

        let packageURL = dir.appendingPathComponent("Rules.devtype", isDirectory: true)
        let incomingRules = AppRuleSnapshot(
            filterMode: .onlyListed,
            globalInjectionPolicy: AppInjectionPolicy(backend: .unicode),
            rules: ["com.apple.notes": AppRule(enabled: true)]
        )
        let group = SnippetGroup(
            name: "Imported",
            snippets: [SnippetModel(title: "Test", triggerKeyword: ";t", replacementText: "Test")]
        )
        try SnippetExporter.writeDevTypePackage(
            from: [group],
            to: packageURL,
            appRules: incomingRules
        )

        let store = SnippetStore(fileURL: dir.appendingPathComponent("snippets.json"))
        let targetRuleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        let basePlan = try SnippetImporter.prepareImport(from: packageURL)
        let previewSet = store.previewImportAllModes(basePlan)

        let sheet = SnippetImportPreviewSheet(
            previewSet: previewSet,
            onConfirmPlan: { _, _ in },
            onCancel: nil
        )
        _ = sheet.view
        let checkbox = try XCTUnwrap(sheet.restoreAppRulesCheckbox)
        XCTAssertEqual(checkbox.state, .off)

        // Default commit skips replacing app rules.
        let skippedCommit = SnippetImportFlow.commitPlan(
            sheet.currentPlan,
            mode: .merge,
            store: store,
            appRuleStore: targetRuleStore
        )
        XCTAssertTrue(skippedCommit.result.notes.contains(.sidecarsSkipped))
        XCTAssertEqual(targetRuleStore.filterMode(), .allExcept)

        // Opting in replaces targetRuleStore with incomingRules.
        sheet.setRestoreAppRules(true)
        XCTAssertEqual(checkbox.state, .on)
        let restoredCommit = SnippetImportFlow.commitPlan(
            sheet.currentPlan,
            mode: .merge,
            store: store,
            appRuleStore: targetRuleStore
        )
        XCTAssertTrue(restoredCommit.result.notes.contains(.appRulesRestored))
        XCTAssertEqual(targetRuleStore.currentSnapshot(), incomingRules)
    }

    func testAppRulesLocalizationKeysResolveInAllLanguages() {
        let keys = [
            "alert.import.note.appRulesRestored",
            "alert.import.note.appRulesUnreadable",
            "import.preview.sidecars.appRules",
            "prefs.general.appRules",
            "prefs.general.appRules.hint",
            "prefs.general.appRules.filterMode",
            "prefs.general.appRules.filterMode.allExcept",
            "prefs.general.appRules.filterMode.onlyListed",
            "prefs.general.appRules.filterMode.hint.allExcept",
            "prefs.general.appRules.filterMode.hint.onlyListed",
            "prefs.general.appRules.perAppSection",
            "prefs.general.appRules.empty",
            "prefs.general.appRules.status",
            "prefs.general.appRules.status.allow",
            "prefs.general.appRules.status.disable",
            "prefs.general.appRules.triggerMode",
            "prefs.general.appRules.triggerMode.inherit",
            "prefs.general.appRules.triggerMode.immediate",
            "prefs.general.appRules.triggerMode.keepDelimiter",
            "prefs.general.appRules.triggerMode.abandonDelimiter",
            "prefs.general.appRules.delimiterSet",
            "prefs.general.appRules.delimiterSet.allNonWord",
            "prefs.general.appRules.delimiterSet.whitespaceOnly",
            "prefs.general.appRules.delimiterSet.custom",
            "prefs.general.appRules.customDelimiters",
            "prefs.general.appRules.customDelimiters.placeholder",
            "prefs.general.appRules.error.emptyCustomDelimiters",
            "prefs.general.appRules.saveRule",
            "prefs.general.appRules.announced.saved",
            "prefs.general.appRules.announced.removed"
        ]
        let loc = LocalizationManager.shared
        let previous = loc.language
        defer { loc.language = previous }

        for language in AppLanguage.allCases {
            loc.language = language
            for key in keys {
                let value = loc.s(key)
                XCTAssertNotEqual(value, key, "Missing localization for \(key) in \(language.rawValue)")
                XCTAssertFalse(value.isEmpty, "Empty localization for \(key) in \(language.rawValue)")
            }
        }
    }
}
