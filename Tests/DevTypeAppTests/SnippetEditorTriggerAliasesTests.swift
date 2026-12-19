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
}
