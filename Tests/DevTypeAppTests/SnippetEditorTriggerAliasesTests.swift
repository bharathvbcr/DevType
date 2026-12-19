import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorTriggerAliasesTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        super.tearDown()
    }

    private func makeController(
        existing: SnippetModel? = nil,
        groups: [SnippetGroup],
        announcement: @escaping (String) -> Void = { _ in },
        onPersist: ((SnippetModel, UUID?) -> Void)? = nil
    ) -> SnippetEditorController {
        let controller = SnippetEditorController(
            existing: existing,
            groups: groups,
            currentGroupID: groups.first?.id,
            loc: .shared,
            announcement: announcement,
            persist: { snippet, groupID in
                onPersist?(snippet, groupID)
                return SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: { .saved },
                    finalize: {}
                )
            },
            onDismiss: {}
        )
        _ = controller.view
        return controller
    }

    private func makeCommandReturnEvent(windowNumber: Int = 0) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            )
        )
    }

    func testEditorSurfacesConflictAndOverlongAliasErrorsAndRecoversOnRemoval() {
        let other = SnippetModel(
            title: "Existing",
            triggerKeyword: ":taken",
            replacementText: "Already used"
        )
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards"],
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [other, target])
        let controller = makeController(existing: target, groups: [group])

        XCTAssertEqual(controller.currentTriggerAliases, [":regards"])
        XCTAssertEqual(controller.formState.triggerValidation, .valid)
        XCTAssertTrue(controller.formState.isSaveEnabled)

        // Adding a conflicting alias blocks Save with duplicate validation error.
        controller.addTriggerAlias(":taken")
        XCTAssertEqual(controller.formState.triggerValidation, .duplicate(trigger: ":taken"))
        XCTAssertFalse(controller.formState.isSaveEnabled)

        // Removing the conflicting alias re-enables Save.
        controller.removeTriggerAlias(at: 1)
        XCTAssertEqual(controller.currentTriggerAliases, [":regards"])
        XCTAssertEqual(controller.formState.triggerValidation, .valid)
        XCTAssertTrue(controller.formState.isSaveEnabled)

        // Adding an overlong alias surfaces .tooLong and disables Save.
        let overlong = ":" + String(repeating: "x", count: AbbreviationMatcher.matchableTriggerLimit)
        controller.addTriggerAlias(overlong)
        XCTAssertEqual(
            controller.formState.triggerValidation,
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
        XCTAssertFalse(controller.formState.isSaveEnabled)

        // Removing the overlong alias and adding a valid alias persists cleanly.
        controller.removeTriggerAlias(at: 1)
        controller.addTriggerAlias(":thanks")
        XCTAssertEqual(controller.formState.triggerValidation, .valid)
        XCTAssertTrue(controller.formState.isSaveEnabled)

        let savedExpectation = expectation(description: "Snippet saved")
        var persistedSnippet: SnippetModel?
        let saveController = makeController(existing: target, groups: [group]) { snippet, _ in
            persistedSnippet = snippet
            savedExpectation.fulfill()
        }
        saveController.addTriggerAlias(":thanks")
        saveController.saveTapped()

        wait(for: [savedExpectation], timeout: 2.0)
        XCTAssertEqual(persistedSnippet?.triggerKeyword, ":sig")
        XCTAssertEqual(persistedSnippet?.triggerAliases, [":regards", ":thanks"])
    }

    func testEditorRejectsTooManyAliasesAndClearsAliasesForRegexMode() {
        let group = SnippetGroup(name: "General")
        let controller = makeController(groups: [group])
        controller.triggerField.stringValue = ":base"
        controller.replacementView.string = "Body"
        controller.triggerDidChange()

        for index in 1...(SnippetModel.maxTriggerAliases + 1) {
            controller.addTriggerAlias(":a\(index)")
        }
        XCTAssertEqual(
            controller.formState.triggerValidation,
            .tooManyAliases(limit: SnippetModel.maxTriggerAliases)
        )
        XCTAssertFalse(controller.formState.isSaveEnabled)

        // Switching to Regex mode hides the alias strip and ignores aliases during validation.
        controller.chipTapped(controller.regexChip)
        XCTAssertTrue(controller.aliasScrollView?.isHidden ?? false)
        XCTAssertEqual(controller.formState.triggerValidation, .valid)
        XCTAssertTrue(controller.formState.isSaveEnabled)
    }

    func testTriggerAuthoringValidatorChecksAliases() {
        let existing = SnippetModel(
            title: "Existing",
            triggerKeyword: ":eml",
            triggerAliases: [":email"],
            replacementText: "user@example.com"
        )
        let group = SnippetGroup(name: "General", snippets: [existing])

        let conflict = SnippetTriggerAuthoringValidator.conflict(
            trigger: ":contact",
            triggerAliases: [":email"],
            caseSensitive: false,
            requireWordBoundary: true,
            groupID: group.id,
            excludingID: nil,
            groups: [group],
            detectionEnabled: true,
            ignoreGroupAffixes: false
        )
        XCTAssertEqual(conflict?.kind, .duplicateTrigger)
        XCTAssertEqual(conflict?.trigger, ":email")
    }

    func testAliasChipsUseAccessibleActionChipButtonRoleAndSuppressNonColorCheckmark() {
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards", ":cheers"],
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        let controller = makeController(existing: target, groups: [group])

        XCTAssertEqual(controller.aliasChips.count, 2)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(differentiateWithoutColor: true))

        for (chip, alias) in zip(controller.aliasChips, [":regards", ":cheers"]) {
            XCTAssertEqual(chip.title, alias)
            XCTAssertEqual(chip.accessibilityRole(), .button)
            XCTAssertNil(chip.accessibilityValue())
            XCTAssertEqual(
                chip.accessibilityLabel(),
                LocalizationManager.shared.s("ax.editor.aliases.remove", alias)
            )
            XCTAssertEqual(
                chip.accessibilityHelp(),
                LocalizationManager.shared.s("editor.aliases.chip.help")
            )
            XCTAssertTrue(chip.isActive)
            XCTAssertFalse(chip.isShowingNonColorIndicator)
        }
    }

    func testAliasAddPostsVoiceOverAnnouncementOnlyWhenValid() {
        let other = SnippetModel(
            title: "Existing",
            triggerKeyword: ":taken",
            replacementText: "Already used"
        )
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [other, target])
        var announcements: [String] = []
        let controller = makeController(
            existing: target,
            groups: [group],
            announcement: { announcements.append($0) }
        )

        // Valid alias addition posts the localized added confirmation.
        announcements.removeAll()
        controller.newAliasField.stringValue = ":thanks"
        controller.newAliasEntered()
        XCTAssertEqual(controller.currentTriggerAliases, [":thanks"])
        XCTAssertTrue(controller.newAliasField.stringValue.isEmpty)
        XCTAssertEqual(
            announcements.last,
            LocalizationManager.shared.s("ax.announce.editor.aliasAdded", ":thanks")
        )

        // Conflicting alias suppresses the success announcement so the validation error stands.
        announcements.removeAll()
        controller.newAliasField.stringValue = ":taken"
        controller.newAliasEntered()
        XCTAssertTrue(controller.formState.triggerValidation.isError)
        XCTAssertFalse(
            announcements.contains(LocalizationManager.shared.s("ax.announce.editor.aliasAdded", ":taken"))
        )

        // Empty/whitespace alias posts the rejection announcement.
        announcements.removeAll()
        controller.newAliasField.stringValue = "   "
        controller.newAliasEntered()
        XCTAssertEqual(
            announcements.last,
            LocalizationManager.shared.s("ax.announce.editor.aliasRejected")
        )
    }

    func testPendingAliasPersistsOnSaveAndCommandReturnWithoutPressingReturn() throws {
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards"],
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [target])

        // 1. Save button path flushes pending alias.
        let saveExpectation = expectation(description: "Save button persists pending alias")
        var savedFromButton: SnippetModel?
        let buttonController = makeController(existing: target, groups: [group]) { snippet, _ in
            savedFromButton = snippet
            saveExpectation.fulfill()
        }
        buttonController.newAliasField.stringValue = "  :thanks  "
        buttonController.saveTapped()

        wait(for: [saveExpectation], timeout: 2.0)
        XCTAssertEqual(savedFromButton?.triggerAliases, [":regards", ":thanks"])
        XCTAssertTrue(buttonController.newAliasField.stringValue.isEmpty)

        // 2. Command-Return path via EditorKeyablePanel flushes pending alias.
        let cmdReturnExpectation = expectation(description: "Command-Return persists pending alias")
        var savedFromShortcut: SnippetModel?
        let panel = EditorKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.keyboardPolicy = .form
        defer { panel.close() }
        let shortcutController = makeController(existing: target, groups: [group]) { snippet, _ in
            savedFromShortcut = snippet
            cmdReturnExpectation.fulfill()
        }
        panel.contentView = shortcutController.view
        panel.saveHandler = { [weak shortcutController] in
            shortcutController?.saveFromKeyboard()
        }
        shortcutController.newAliasField.stringValue = ":cheers"

        let cmdReturnEvent = try makeCommandReturnEvent(windowNumber: panel.windowNumber)
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturnEvent))

        wait(for: [cmdReturnExpectation], timeout: 2.0)
        XCTAssertEqual(savedFromShortcut?.triggerAliases, [":regards", ":cheers"])
        XCTAssertTrue(shortcutController.newAliasField.stringValue.isEmpty)
    }

    func testPendingAliasFlushesOnBlurValidatesLiveAndTracksDirtyState() {
        let other = SnippetModel(
            title: "Existing",
            triggerKeyword: ":taken",
            replacementText: "Already used"
        )
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards"],
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [other, target])
        let controller = makeController(existing: target, groups: [group])

        XCTAssertTrue(controller.newAliasField.delegate === controller)
        XCTAssertFalse(controller.hasUnsavedChanges)

        // Whitespace-only input does not mark dirty or create a chip on blur.
        controller.newAliasField.stringValue = "   "
        XCTAssertFalse(controller.hasUnsavedChanges)
        controller.newAliasField.delegate?.controlTextDidEndEditing?(
            Notification(name: NSControl.textDidEndEditingNotification, object: controller.newAliasField)
        )
        XCTAssertEqual(controller.currentTriggerAliases, [":regards"])

        // Live edits in newAliasField evaluate conflicts immediately and update triggerRuleLabel and saveButton.
        controller.newAliasField.stringValue = ":taken"
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.newAliasField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: controller.newAliasField)
        )
        XCTAssertEqual(controller.formState.triggerValidation, .duplicate(trigger: ":taken"))
        XCTAssertFalse(controller.formState.isSaveEnabled)
        XCTAssertEqual(controller.saveButton?.isEnabled, false)
        XCTAssertEqual(
            controller.triggerRuleLabel.stringValue,
            SnippetEditorTriggerValidation.duplicate(trigger: ":taken").errorMessage(loc: .shared)
        )

        // Fixing the pending alias recovers live validation and blur commits it into a chip.
        controller.newAliasField.stringValue = ":thanks"
        controller.newAliasField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: controller.newAliasField)
        )
        XCTAssertEqual(controller.formState.triggerValidation, .valid)
        XCTAssertTrue(controller.formState.isSaveEnabled)
        XCTAssertEqual(controller.saveButton?.isEnabled, true)

        controller.newAliasField.delegate?.controlTextDidEndEditing?(
            Notification(name: NSControl.textDidEndEditingNotification, object: controller.newAliasField)
        )
        XCTAssertEqual(controller.currentTriggerAliases, [":regards", ":thanks"])
        XCTAssertTrue(controller.newAliasField.stringValue.isEmpty)
        XCTAssertTrue(controller.hasUnsavedChanges)
    }

    func testInvalidPendingAliasBlocksSaveShowsInlineErrorAndAnnounces() throws {
        let other = SnippetModel(
            title: "Existing",
            triggerKeyword: ":taken",
            replacementText: "Already used"
        )
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards"],
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [other, target])

        // 1. Conflicting alias blocks Save, shows inline error, and announces.
        var conflictAnnouncements: [String] = []
        var conflictPersistCount = 0
        let conflictController = makeController(
            existing: target,
            groups: [group],
            announcement: { conflictAnnouncements.append($0) },
            onPersist: { _, _ in conflictPersistCount += 1 }
        )
        conflictController.newAliasField.stringValue = ":taken"
        conflictController.saveTapped()
        XCTAssertEqual(conflictPersistCount, 0)
        XCTAssertFalse(conflictController.formState.isSaving)
        XCTAssertEqual(conflictController.formState.triggerValidation, .duplicate(trigger: ":taken"))
        let expectedDuplicate = try XCTUnwrap(
            SnippetEditorTriggerValidation.duplicate(trigger: ":taken").errorMessage(loc: .shared)
        )
        XCTAssertEqual(conflictController.triggerRuleLabel.stringValue, expectedDuplicate)
        XCTAssertTrue(conflictAnnouncements.contains(expectedDuplicate))

        // 2. Duplicate of an existing draft alias blocks Save.
        var dupAnnouncements: [String] = []
        var dupPersistCount = 0
        let dupController = makeController(
            existing: target,
            groups: [group],
            announcement: { dupAnnouncements.append($0) },
            onPersist: { _, _ in dupPersistCount += 1 }
        )
        dupController.newAliasField.stringValue = ":regards"
        dupController.saveTapped()
        XCTAssertEqual(dupPersistCount, 0)
        XCTAssertEqual(dupController.formState.triggerValidation, .duplicate(trigger: ":regards"))
        let expectedSelfDup = try XCTUnwrap(
            SnippetEditorTriggerValidation.duplicate(trigger: ":regards").errorMessage(loc: .shared)
        )
        XCTAssertEqual(dupController.triggerRuleLabel.stringValue, expectedSelfDup)
        XCTAssertTrue(dupAnnouncements.contains(expectedSelfDup))

        // 3. Overlong pending alias blocks Save.
        var overlongAnnouncements: [String] = []
        var overlongPersistCount = 0
        let overlongController = makeController(
            existing: target,
            groups: [group],
            announcement: { overlongAnnouncements.append($0) },
            onPersist: { _, _ in overlongPersistCount += 1 }
        )
        overlongController.newAliasField.stringValue =
            ":" + String(repeating: "x", count: AbbreviationMatcher.matchableTriggerLimit)
        overlongController.saveTapped()
        XCTAssertEqual(overlongPersistCount, 0)
        XCTAssertEqual(
            overlongController.formState.triggerValidation,
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
        let expectedOverlong = try XCTUnwrap(
            SnippetEditorTriggerValidation
                .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
                .errorMessage(loc: .shared)
        )
        XCTAssertEqual(overlongController.triggerRuleLabel.stringValue, expectedOverlong)
        XCTAssertTrue(overlongAnnouncements.contains(expectedOverlong))

        // 4. Excess alias past SnippetModel.maxTriggerAliases blocks Save.
        var excessAnnouncements: [String] = []
        var excessPersistCount = 0
        let excessController = makeController(
            groups: [group],
            announcement: { excessAnnouncements.append($0) },
            onPersist: { _, _ in excessPersistCount += 1 }
        )
        excessController.triggerField.stringValue = ":base"
        excessController.replacementView.string = "Body"
        excessController.triggerDidChange()
        for index in 1...SnippetModel.maxTriggerAliases {
            excessController.addTriggerAlias(":a\(index)")
        }
        excessController.newAliasField.stringValue = ":extra"
        excessController.saveTapped()
        XCTAssertEqual(excessPersistCount, 0)
        XCTAssertEqual(
            excessController.formState.triggerValidation,
            .tooManyAliases(limit: SnippetModel.maxTriggerAliases)
        )
        let expectedExcess = try XCTUnwrap(
            SnippetEditorTriggerValidation
                .tooManyAliases(limit: SnippetModel.maxTriggerAliases)
                .errorMessage(loc: .shared)
        )
        XCTAssertEqual(excessController.triggerRuleLabel.stringValue, expectedExcess)
        XCTAssertTrue(excessAnnouncements.contains(expectedExcess))
    }

    func testPendingAliasIsIgnoredWhenRegexOrParameterizedDisallowsAliases() {
        let group = SnippetGroup(name: "General")

        // 1. Regex mode: pending alias is neither committed on blur nor validated/saved.
        let regexSaved = expectation(description: "Regex snippet saves without committing pending alias")
        var savedRegexSnippet: SnippetModel?
        let regexController = makeController(groups: [group]) { snippet, _ in
            savedRegexSnippet = snippet
            regexSaved.fulfill()
        }
        regexController.triggerField.stringValue = "foo\\d+"
        regexController.replacementView.string = "Matched"
        regexController.chipTapped(regexController.regexChip)
        regexController.newAliasField.stringValue = ":ignored"
        regexController.newAliasField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: regexController.newAliasField)
        )
        regexController.newAliasField.delegate?.controlTextDidEndEditing?(
            Notification(name: NSControl.textDidEndEditingNotification, object: regexController.newAliasField)
        )
        XCTAssertTrue(regexController.currentTriggerAliases.isEmpty)
        XCTAssertEqual(regexController.formState.triggerValidation, .valid)
        regexController.saveTapped()
        wait(for: [regexSaved], timeout: 2.0)
        XCTAssertEqual(savedRegexSnippet?.triggerAliases, [])

        // 2. Parameterized trigger: pending alias is neither committed on blur nor validated/saved.
        let paramSaved = expectation(description: "Parameterized snippet saves without committing pending alias")
        var savedParamSnippet: SnippetModel?
        let paramController = makeController(groups: [group]) { snippet, _ in
            savedParamSnippet = snippet
            paramSaved.fulfill()
        }
        paramController.regexChip.isOn = false
        paramController.triggerField.stringValue = ":pr{num:digits}"
        paramController.replacementView.string = "PR {{num}}"
        paramController.triggerDidChange()
        paramController.newAliasField.stringValue = ":ignored"
        paramController.newAliasField.delegate?.controlTextDidEndEditing?(
            Notification(name: NSControl.textDidEndEditingNotification, object: paramController.newAliasField)
        )
        XCTAssertTrue(paramController.currentTriggerAliases.isEmpty)
        XCTAssertEqual(paramController.formState.triggerValidation, .valid)
        paramController.saveTapped()
        wait(for: [paramSaved], timeout: 2.0)
        XCTAssertEqual(savedParamSnippet?.triggerAliases, [])
    }
}
