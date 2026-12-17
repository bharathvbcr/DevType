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
        XCTAssertEqual(controller.formState.triggerValidation, .empty)
        XCTAssertTrue(controller.formState.isSaveEnabled)

        controller.saveTapped()
        wait(for: [savedExpectation], timeout: 2.0)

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
}
