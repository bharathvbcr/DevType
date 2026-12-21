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

    func testClearingTriggerHidesAliasStripAndClearsAliasesOnSave() {
        let target = SnippetModel(
            title: "Template",
            triggerKeyword: ":tpl",
            triggerAliases: [":tmpl"],
            replacementText: "Search-only body"
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        let savedExpectation = expectation(description: "Triggerless snippet saved")
        var persistedSnippet: SnippetModel?
        let controller = makeController(existing: target, groups: [group]) { snippet, _ in
            persistedSnippet = snippet
            savedExpectation.fulfill()
        }

        controller.triggerField.stringValue = ""
        controller.triggerDidChange()

        XCTAssertTrue(controller.aliasScrollView?.isHidden ?? false)
        XCTAssertEqual(controller.formState.triggerValidation, .emptySubmitted)
        XCTAssertFalse(controller.formState.isSaveEnabled)
        XCTAssertEqual(controller.switchToSearchOnlyButton?.isHidden, false)

        controller.saveTapped()
        XCTAssertNil(persistedSnippet)

        controller.switchToSearchOnlyTapped()
        XCTAssertEqual(controller.formState.triggerValidation, .valid)
        XCTAssertTrue(controller.formState.isSaveEnabled)

        controller.saveTapped()
        wait(for: [savedExpectation], timeout: 2.0)

        XCTAssertEqual(persistedSnippet?.invocationMode, .searchOnly)
        XCTAssertEqual(persistedSnippet?.triggerKeyword, "")
        XCTAssertEqual(persistedSnippet?.triggerAliases, [])
        XCTAssertEqual(persistedSnippet?.isRegexTrigger, false)
        XCTAssertEqual(persistedSnippet?.isParameterizedTrigger, false)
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

    private func makeWindowedController(
        existing: SnippetModel? = nil,
        groups: [SnippetGroup],
        announcement: @escaping (String) -> Void = { _ in },
        onPersist: ((SnippetModel, UUID?) -> Void)? = nil
    ) -> (NSWindow, SnippetEditorController) {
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
        let window = NSWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SnippetEditorSheet.panelWidth,
                height: SnippetEditorSheet.panelHeight
            ),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // Closed explicitly by each test; ARC owns the window, so close must not also release it.
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.layoutIfNeeded()
        return (window, controller)
    }

    func testAliasTokenFieldPreservesCommasAndTagTokenFieldTokenizesCommas() {
        let group = SnippetGroup(name: "General")
        let controller = makeController(groups: [group])

        let comma: Unicode.Scalar = ","
        let newline: Unicode.Scalar = "\n"
        XCTAssertFalse(
            controller.aliasTokenField.tokenizingCharacterSet.contains(comma),
            "Alias NSTokenField must not tokenize commas because literal triggers may contain commas"
        )
        XCTAssertTrue(
            controller.aliasTokenField.tokenizingCharacterSet.contains(newline),
            "Alias NSTokenField must tokenize Return/newline"
        )
        XCTAssertTrue(
            controller.tagTokenField.tokenizingCharacterSet.contains(comma),
            "Tag NSTokenField must tokenize commas"
        )
        XCTAssertTrue(
            controller.tagTokenField.tokenizingCharacterSet.contains(newline),
            "Tag NSTokenField must tokenize Return/newline"
        )

        let acceptedAlias = controller.tokenField(
            controller.aliasTokenField,
            shouldAdd: [":hello,world"],
            at: 0
        ) as? [String]
        XCTAssertEqual(acceptedAlias, [":hello,world"])
    }

    func testSaveFinalizesUncommittedAliasAndTagTextAndMergesAISuggestions() throws {
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards"],
            replacementText: "Best regards",
            tags: ["work"]
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        let savedExpectation = expectation(description: "Snippet saved with finalized tokens")
        var persistedSnippet: SnippetModel?
        let (window, controller) = makeWindowedController(existing: target, groups: [group]) { snippet, _ in
            persistedSnippet = snippet
            savedExpectation.fulfill()
        }
        defer { window.close() }

        // Accept an AI tag suggestion chip alongside custom token field tags.
        controller.applyTagSuggestion(SnippetTagSuggester.Suggestion(tags: ["email"], groupName: nil))
        let suggestionChip = try XCTUnwrap(controller.suggestionChips.first)
        suggestionChip.performClick(nil)

        // Type an uncommitted alias without pressing Return, then move focus to tagTokenField.
        XCTAssertTrue(window.makeFirstResponder(controller.aliasTokenField))
        let aliasEditor = try XCTUnwrap(controller.aliasTokenField.currentEditor())
        let aliasInsertLocation = (aliasEditor.string as NSString).length
        aliasEditor.replaceCharacters(in: NSRange(location: aliasInsertLocation, length: 0), with: ":cheers")

        // Moving focus out of aliasTokenField automatically finalizes ":cheers" into a token.
        XCTAssertTrue(window.makeFirstResponder(controller.tagTokenField))
        XCTAssertEqual(controller.currentTriggerAliases, [":regards", ":cheers"])

        // Type uncommitted comma-separated tags without pressing Return, then trigger ⌘Return save.
        let tagEditor = try XCTUnwrap(controller.tagTokenField.currentEditor())
        let tagInsertLocation = (tagEditor.string as NSString).length
        tagEditor.replaceCharacters(
            in: NSRange(location: tagInsertLocation, length: 0),
            with: "Urgent, Followup"
        )
        controller.saveFromKeyboard()

        wait(for: [savedExpectation], timeout: 2.0)
        XCTAssertEqual(persistedSnippet?.triggerAliases, [":regards", ":cheers"])
        XCTAssertEqual(persistedSnippet?.tags, ["work", "urgent", "followup", "email"])
    }

    func testUncommittedAliasAndTagTextTriggersUnsavedChangesDirtyState() throws {
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards"],
            replacementText: "Best regards",
            tags: ["work"]
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        let (window, controller) = makeWindowedController(existing: target, groups: [group])
        defer { window.close() }

        XCTAssertFalse(controller.hasUnsavedChanges)

        // Typing uncommitted text in aliasTokenField marks the draft dirty immediately.
        XCTAssertTrue(window.makeFirstResponder(controller.aliasTokenField))
        let aliasEditor = try XCTUnwrap(controller.aliasTokenField.currentEditor())
        let aliasEnd = (aliasEditor.string as NSString).length
        aliasEditor.replaceCharacters(in: NSRange(location: aliasEnd, length: 0), with: ":draft")
        XCTAssertTrue(controller.hasUnsavedChanges)

        // Deleting the uncommitted alias text restores clean state.
        aliasEditor.replaceCharacters(
            in: NSRange(location: aliasEnd, length: (":draft" as NSString).length),
            with: ""
        )
        XCTAssertFalse(controller.hasUnsavedChanges)

        // Typing uncommitted text in tagTokenField marks the draft dirty immediately.
        XCTAssertTrue(window.makeFirstResponder(controller.tagTokenField))
        let tagEditor = try XCTUnwrap(controller.tagTokenField.currentEditor())
        let tagEnd = (tagEditor.string as NSString).length
        tagEditor.replaceCharacters(in: NSRange(location: tagEnd, length: 0), with: "pending")
        XCTAssertTrue(controller.hasUnsavedChanges)
    }

    func testUncommittedInvalidAliasBlocksSaveWithTriggerRuleError() throws {
        let other = SnippetModel(
            title: "Other",
            triggerKeyword: ":taken",
            replacementText: "Taken body"
        )
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [other, target])
        var didPersist = false
        let (window, controller) = makeWindowedController(existing: target, groups: [group]) { _, _ in
            didPersist = true
        }
        defer { window.close() }

        XCTAssertTrue(window.makeFirstResponder(controller.aliasTokenField))
        let aliasEditor = try XCTUnwrap(controller.aliasTokenField.currentEditor())
        let aliasEnd = (aliasEditor.string as NSString).length
        aliasEditor.replaceCharacters(in: NSRange(location: aliasEnd, length: 0), with: ":taken")

        controller.saveFromKeyboard()

        XCTAssertFalse(didPersist)
        XCTAssertEqual(controller.formState.triggerValidation, .duplicate(trigger: ":taken"))
        XCTAssertFalse(controller.formState.isSaveEnabled)
        XCTAssertFalse(controller.triggerRuleLabel.stringValue.isEmpty)
    }

    func testInvalidTagsAreRejectedWithoutDataLossBlockSaveAndAnnounceToVoiceOver() throws {
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            replacementText: "Best regards",
            tags: ["work"]
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        var announcements: [String] = []
        var didPersist = false
        let (window, controller) = makeWindowedController(
            existing: target,
            groups: [group],
            announcement: { announcements.append($0) },
            onPersist: { _, _ in didPersist = true }
        )
        defer { window.close() }

        // Delimiter-bearing tag blocks Save, preserves text in the field editor, shows inline error, and announces rejection.
        XCTAssertTrue(window.makeFirstResponder(controller.tagTokenField))
        let tagEditor = try XCTUnwrap(controller.tagTokenField.currentEditor())
        let tagEnd = (tagEditor.string as NSString).length
        tagEditor.replaceCharacters(in: NSRange(location: tagEnd, length: 0), with: "billing;urgent")

        controller.saveFromKeyboard()

        XCTAssertFalse(didPersist)
        let punctuationError = LocalizationManager.shared.s("editor.error.tag.forbiddenPunctuation")
        XCTAssertEqual(announcements.last, punctuationError)
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.tagErrorLabel.stringValue, punctuationError)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertTrue(
            controller.tagTokenField.uncommittedEditorText.contains("billing;urgent"),
            "Rejected tag text must remain in the field editor for correction"
        )

        // Overlong tag is likewise rejected without silent data loss.
        announcements.removeAll()
        let overlong = String(repeating: "a", count: SnippetTagSuggester.maximumTagLength + 5)
        tagEditor.replaceCharacters(
            in: NSRange(location: tagEnd, length: ("billing;urgent" as NSString).length),
            with: overlong
        )
        controller.saveTapped()

        XCTAssertFalse(didPersist)
        let tooLongError = LocalizationManager.shared.s("editor.error.tag.tooLong", SnippetTagSuggester.maximumTagLength)
        XCTAssertEqual(announcements.last, tooLongError)
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.tagErrorLabel.stringValue, tooLongError)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertTrue(controller.tagTokenField.uncommittedEditorText.contains(overlong))
    }

    func testTagValidationReasonsShowInlineErrorAndClearOnEdit() {
        XCTAssertEqual(SnippetTagSuggester.validateTag("  ---  "), .invalid(.empty))
        XCTAssertEqual(
            SnippetTagSuggester.validateTag(String(repeating: "x", count: SnippetTagSuggester.maximumTagLength + 1)),
            .invalid(.tooLong)
        )
        XCTAssertEqual(SnippetTagSuggester.validateTag("billing;urgent"), .invalid(.forbiddenPunctuation))
        XCTAssertEqual(SnippetTagSuggester.validateTag("one two three four"), .invalid(.tooManyWords))
        XCTAssertEqual(SnippetTagSuggester.validateTag("Work", existing: ["work"]), .duplicate)
        XCTAssertEqual(SnippetTagSuggester.validateTag("  Meeting Notes "), .accept("meeting notes"))

        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            replacementText: "Best regards",
            tags: ["work"]
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        var announcements: [String] = []
        let controller = makeController(
            existing: target,
            groups: [group],
            announcement: { announcements.append($0) }
        )

        // More than 3 words shows the word-count error inline and announces it.
        XCTAssertFalse(controller.addTag("one two three four"))
        let tooManyWordsError = LocalizationManager.shared.s(
            "editor.error.tag.tooManyWords",
            SnippetTagSuggester.maximumTagWords
        )
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.tagErrorLabel.stringValue, tooManyWordsError)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertEqual(announcements.last, tooManyWordsError)

        // Punctuation-only tag that trims to empty shows the empty-tag error inline.
        XCTAssertFalse(controller.addTag("---"))
        let emptyError = LocalizationManager.shared.s("editor.error.tag.empty")
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.tagErrorLabel.stringValue, emptyError)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertEqual(announcements.last, emptyError)

        // Editing tagTokenField clears the inline error and border tint.
        controller.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: controller.tagTokenField)
        )
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, true)
        XCTAssertTrue(controller.tagErrorLabel.stringValue.isEmpty)
        XCTAssertFalse(controller.tagTokenField.isInvalid)
    }

    // MARK: - Tip tests ported onto aliasTokenField (lane A2: #465 replaces the alias chips)

    private func typeUncommitted(_ text: String, into field: GlassTokenField, in window: NSWindow) throws {
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        let end = (editor.string as NSString).length
        editor.replaceCharacters(in: NSRange(location: end, length: 0), with: text)
    }

    private func replaceUncommitted(with text: String, in field: GlassTokenField) throws {
        let editor = try XCTUnwrap(field.currentEditor())
        let uncommitted = field.uncommittedEditorText as NSString
        let full = editor.string as NSString
        let start = full.length - uncommitted.length
        editor.replaceCharacters(in: NSRange(location: start, length: uncommitted.length), with: text)
    }

    private func postAliasTextDidChange(_ controller: SnippetEditorController) {
        controller.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: controller.aliasTokenField)
        )
    }

    func testAliasTokensSeedInOrderWithAccessibleFieldLabelUnderDifferentiateWithoutColor() {
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":regards", ":cheers"],
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        let controller = makeController(existing: target, groups: [group])

        XCTAssertEqual(controller.currentTriggerAliases, [":regards", ":cheers"])
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(differentiateWithoutColor: true))
        XCTAssertEqual(controller.currentTriggerAliases, [":regards", ":cheers"])
        XCTAssertEqual(
            controller.aliasTokenField.accessibilityLabel(),
            LocalizationManager.shared.s("ax.editor.aliases")
        )
        XCTAssertTrue(controller.aliasTokenField.delegate === controller)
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
        controller.addTriggerAlias(":thanks")
        XCTAssertEqual(controller.currentTriggerAliases, [":thanks"])
        XCTAssertEqual(
            announcements.last,
            LocalizationManager.shared.s("ax.announce.editor.aliasAdded", ":thanks")
        )

        // Conflicting alias suppresses the success announcement so the validation error stands.
        announcements.removeAll()
        controller.addTriggerAlias(":taken")
        XCTAssertTrue(controller.formState.triggerValidation.isError)
        XCTAssertFalse(
            announcements.contains(LocalizationManager.shared.s("ax.announce.editor.aliasAdded", ":taken"))
        )

        // An empty/whitespace alias token is refused and posts the rejection announcement.
        announcements.removeAll()
        let added = controller.tokenField(controller.aliasTokenField, shouldAdd: ["   "], at: 0)
        XCTAssertTrue(added.isEmpty)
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

        // 1. Save button path commits the pending alias.
        let saveExpectation = expectation(description: "Save button persists pending alias")
        var savedFromButton: SnippetModel?
        let (window, buttonController) = makeWindowedController(existing: target, groups: [group]) { snippet, _ in
            savedFromButton = snippet
            saveExpectation.fulfill()
        }
        defer { window.close() }
        try typeUncommitted("  :thanks  ", into: buttonController.aliasTokenField, in: window)
        buttonController.saveTapped()

        wait(for: [saveExpectation], timeout: 2.0)
        XCTAssertEqual(savedFromButton?.triggerAliases, [":regards", ":thanks"])
        XCTAssertTrue(buttonController.aliasTokenField.uncommittedEditorText.isEmpty)

        // 2. Command-Return path via EditorKeyablePanel commits the pending alias.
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
        panel.layoutIfNeeded()
        panel.saveHandler = { [weak shortcutController] in
            shortcutController?.saveFromKeyboard()
        }
        try typeUncommitted(":cheers", into: shortcutController.aliasTokenField, in: panel)

        let cmdReturnEvent = try makeCommandReturnEvent(windowNumber: panel.windowNumber)
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturnEvent))

        wait(for: [cmdReturnExpectation], timeout: 2.0)
        XCTAssertEqual(savedFromShortcut?.triggerAliases, [":regards", ":cheers"])
        XCTAssertTrue(shortcutController.aliasTokenField.uncommittedEditorText.isEmpty)
    }

    func testPendingAliasFlushesOnBlurValidatesLiveAndTracksDirtyState() throws {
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
        let (window, controller) = makeWindowedController(existing: target, groups: [group])
        defer { window.close() }

        XCTAssertTrue(controller.aliasTokenField.delegate === controller)
        XCTAssertFalse(controller.hasUnsavedChanges)

        // Whitespace-only input does not mark dirty or create a token on blur.
        try typeUncommitted("   ", into: controller.aliasTokenField, in: window)
        XCTAssertFalse(controller.hasUnsavedChanges)
        XCTAssertTrue(window.makeFirstResponder(controller.titleField))
        XCTAssertEqual(controller.currentTriggerAliases, [":regards"])

        // Live edits evaluate conflicts immediately and update triggerRuleLabel and saveButton.
        try typeUncommitted(":taken", into: controller.aliasTokenField, in: window)
        XCTAssertTrue(controller.hasUnsavedChanges)
        postAliasTextDidChange(controller)
        XCTAssertEqual(controller.formState.triggerValidation, .duplicate(trigger: ":taken"))
        XCTAssertFalse(controller.formState.isSaveEnabled)
        XCTAssertEqual(controller.saveButton?.isEnabled, false)
        XCTAssertEqual(
            controller.triggerRuleLabel.stringValue,
            SnippetEditorTriggerValidation.duplicate(trigger: ":taken").errorMessage(loc: .shared)
        )

        // Fixing the pending alias recovers live validation and blur commits it into a token.
        try replaceUncommitted(with: ":thanks", in: controller.aliasTokenField)
        postAliasTextDidChange(controller)
        XCTAssertEqual(controller.formState.triggerValidation, .valid)
        XCTAssertTrue(controller.formState.isSaveEnabled)
        XCTAssertEqual(controller.saveButton?.isEnabled, true)

        XCTAssertTrue(window.makeFirstResponder(controller.titleField))
        XCTAssertEqual(controller.currentTriggerAliases, [":regards", ":thanks"])
        XCTAssertTrue(controller.aliasTokenField.uncommittedEditorText.isEmpty)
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

        func assertPendingAliasBlocksSave(
            _ pending: String,
            existing: SnippetModel?,
            expected: SnippetEditorTriggerValidation,
            prepare: (SnippetEditorController) -> Void = { _ in },
            line: UInt = #line
        ) throws {
            var announcements: [String] = []
            var persistCount = 0
            let (window, controller) = makeWindowedController(
                existing: existing,
                groups: [group],
                announcement: { announcements.append($0) },
                onPersist: { _, _ in persistCount += 1 }
            )
            defer { window.close() }
            prepare(controller)
            try typeUncommitted(pending, into: controller.aliasTokenField, in: window)
            controller.saveTapped()
            XCTAssertEqual(persistCount, 0, line: line)
            XCTAssertFalse(controller.formState.isSaving, line: line)
            XCTAssertEqual(controller.formState.triggerValidation, expected, line: line)
            let message = try XCTUnwrap(expected.errorMessage(loc: .shared), line: line)
            XCTAssertEqual(controller.triggerRuleLabel.stringValue, message, line: line)
            XCTAssertTrue(announcements.contains(message), line: line)
        }

        // 1. Conflicting alias blocks Save, shows inline error, and announces.
        try assertPendingAliasBlocksSave(":taken", existing: target, expected: .duplicate(trigger: ":taken"))
        // 2. Duplicate of an existing draft alias blocks Save.
        try assertPendingAliasBlocksSave(":regards", existing: target, expected: .duplicate(trigger: ":regards"))
        // 3. Overlong pending alias blocks Save.
        try assertPendingAliasBlocksSave(
            ":" + String(repeating: "x", count: AbbreviationMatcher.matchableTriggerLimit),
            existing: target,
            expected: .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
        // 4. Excess alias past SnippetModel.maxTriggerAliases blocks Save.
        try assertPendingAliasBlocksSave(
            ":extra",
            existing: nil,
            expected: .tooManyAliases(limit: SnippetModel.maxTriggerAliases),
            prepare: { controller in
                controller.triggerField.stringValue = ":base"
                controller.replacementView.string = "Body"
                controller.triggerDidChange()
                for index in 1...SnippetModel.maxTriggerAliases {
                    controller.addTriggerAlias(":a\(index)")
                }
            }
        )
    }

    /// Ported from #445. With the token field, the alias strip is hidden while aliases are
    /// disallowed, so there is no route to type and blur a pending alias there. What stays
    /// testable is the user-visible invariant: alias text left in the field neither changes
    /// validation nor is saved.
    func testPendingAliasIsIgnoredWhenRegexOrParameterizedDisallowsAliases() {
        let group = SnippetGroup(name: "General")

        // 1. Regex mode.
        let regexSaved = expectation(description: "Regex snippet saves without the leftover alias")
        var savedRegexSnippet: SnippetModel?
        let regexController = makeController(groups: [group]) { snippet, _ in
            savedRegexSnippet = snippet
            regexSaved.fulfill()
        }
        regexController.triggerField.stringValue = "foo\\d+"
        regexController.replacementView.string = "Matched"
        regexController.chipTapped(regexController.regexChip)
        XCTAssertEqual(regexController.aliasScrollView?.isHidden, true)
        regexController.aliasTokenField.objectValue = [":ignored"]
        regexController.triggerDidChange()
        XCTAssertEqual(regexController.formState.triggerValidation, .valid)
        regexController.saveTapped()
        wait(for: [regexSaved], timeout: 2.0)
        XCTAssertEqual(savedRegexSnippet?.triggerAliases, [])

        // 2. Parameterized trigger.
        let paramSaved = expectation(description: "Parameterized snippet saves without the leftover alias")
        var savedParamSnippet: SnippetModel?
        let paramController = makeController(groups: [group]) { snippet, _ in
            savedParamSnippet = snippet
            paramSaved.fulfill()
        }
        paramController.regexChip.isOn = false
        paramController.triggerField.stringValue = ":pr{num:digits}"
        paramController.replacementView.string = "PR {{num}}"
        paramController.triggerDidChange()
        XCTAssertEqual(paramController.aliasScrollView?.isHidden, true)
        paramController.aliasTokenField.objectValue = [":ignored"]
        paramController.triggerDidChange()
        XCTAssertEqual(paramController.formState.triggerValidation, .valid)
        paramController.saveTapped()
        wait(for: [paramSaved], timeout: 2.0)
        XCTAssertEqual(savedParamSnippet?.triggerAliases, [])
    }
}
