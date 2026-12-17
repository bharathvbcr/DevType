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

    private func makeController(
        existing: SnippetModel? = nil,
        groups: [SnippetGroup],
        onPersist: ((SnippetModel, UUID?) -> Void)? = nil
    ) -> SnippetEditorController {
        let controller = SnippetEditorController(
            existing: existing,
            groups: groups,
            currentGroupID: groups.first?.id,
            loc: .shared,
            announcement: { _ in },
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

        // Delimiter-bearing tag blocks Save, preserves text in the field editor, and announces rejection.
        XCTAssertTrue(window.makeFirstResponder(controller.tagTokenField))
        let tagEditor = try XCTUnwrap(controller.tagTokenField.currentEditor())
        let tagEnd = (tagEditor.string as NSString).length
        tagEditor.replaceCharacters(in: NSRange(location: tagEnd, length: 0), with: "billing;urgent")

        controller.saveFromKeyboard()

        XCTAssertFalse(didPersist)
        XCTAssertEqual(announcements.last, LocalizationManager.shared.s("ax.announce.editor.tagRejected"))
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
        XCTAssertEqual(announcements.last, LocalizationManager.shared.s("ax.announce.editor.tagRejected"))
        XCTAssertTrue(controller.tagTokenField.uncommittedEditorText.contains(overlong))
    }
}
