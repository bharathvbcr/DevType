import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class SnippetEditorFormStateTests: XCTestCase {

    private var loc: LocalizationManager {
        let manager = LocalizationManager()
        manager.language = .en
        return manager
    }

    // MARK: - Pure Reducer Tests (No NSWindow)

    func testTriggerValidationTransitionsAndAnnouncementsDeduplicate() {
        let loc = self.loc
        var state = SnippetEditorFormState()

        XCTAssertEqual(state.triggerValidation, .empty)
        XCTAssertTrue(state.isTriggerValid)
        XCTAssertTrue(state.isSaveEnabled)
        XCTAssertNil(state.triggerErrorMessage(loc: loc))
        XCTAssertNil(state.pendingAnnouncement)

        // Too-long trigger announces once.
        state.reduce(.triggerEvaluated(.tooLong(limit: 64)), loc: loc)
        let tooLongMessage = loc.s("editor.error.tooLong", 64)
        XCTAssertEqual(state.triggerValidation, .tooLong(limit: 64))
        XCTAssertFalse(state.isSaveEnabled)
        XCTAssertEqual(state.triggerErrorMessage(loc: loc), tooLongMessage)
        XCTAssertEqual(state.pendingAnnouncement, tooLongMessage)

        // Repeating the same trigger error does not re-announce.
        state.reduce(.triggerEvaluated(.tooLong(limit: 64)), loc: loc)
        XCTAssertNil(state.pendingAnnouncement)

        // Switching to a different error announces the new reason.
        state.reduce(.triggerEvaluated(.duplicate(trigger: ":eml")), loc: loc)
        let duplicateMessage = loc.s("editor.error.conflict.duplicate", ":eml")
        XCTAssertEqual(state.pendingAnnouncement, duplicateMessage)

        // Resolving to valid clears tracking so a later repeat announces again.
        state.reduce(.triggerEvaluated(.valid), loc: loc)
        XCTAssertTrue(state.isTriggerValid)
        XCTAssertTrue(state.isSaveEnabled)
        XCTAssertNil(state.pendingAnnouncement)
        XCTAssertNil(state.triggerErrorMessage(loc: loc))

        state.reduce(.triggerEvaluated(.duplicate(trigger: ":eml")), loc: loc)
        XCTAssertEqual(state.pendingAnnouncement, duplicateMessage)
    }

    func testParameterizedTriggerValidationErrorsAndDelimiterRequirement() {
        let loc = self.loc
        var state = SnippetEditorFormState()

        state.reduce(.triggerEvaluated(.invalidParameterizedTrigger(.unknownSlotKind("unknown"))), loc: loc)
        XCTAssertFalse(state.isTriggerValid)
        XCTAssertFalse(state.isSaveEnabled)
        XCTAssertEqual(
            state.triggerErrorMessage(loc: loc),
            loc.s("editor.error.parameterized.unknownKind", "unknown")
        )
        XCTAssertEqual(state.pendingAnnouncement, state.triggerErrorMessage(loc: loc))

        state.reduce(.triggerEvaluated(.invalidParameterizedTrigger(.missingPrefix)), loc: loc)
        XCTAssertEqual(
            state.triggerErrorMessage(loc: loc),
            loc.s("editor.error.parameterized.missingPrefix", ParameterizedTriggerTemplate.minimumPrefixLength)
        )

        state.reduce(.triggerEvaluated(.parameterizedRequiresDelimiter), loc: loc)
        XCTAssertEqual(
            state.triggerErrorMessage(loc: loc),
            loc.s("editor.error.parameterized.requiresDelimiter")
        )

        state.reduce(.triggerEvaluated(.valid), loc: loc)
        XCTAssertTrue(state.isTriggerValid)
        XCTAssertTrue(state.isSaveEnabled)
        XCTAssertNil(state.triggerErrorMessage(loc: loc))
    }

    func testSubmitWithEmptyTriggerProceedsToSavingForSearchOnlySnippet() {
        let loc = self.loc
        var state = SnippetEditorFormState()

        state.reduce(
            .submitAttempted(
                triggerValidation: .empty,
                hasImage: false,
                replacement: "Hello",
                aiTransformKind: nil,
                invocationMode: .searchOnly
            ),
            loc: loc
        )
        XCTAssertEqual(state.triggerValidation, .valid)
        XCTAssertNil(state.focusTarget)
        XCTAssertNil(state.shakeTarget)
        XCTAssertEqual(state.savePhase, .saving)
        XCTAssertNil(state.triggerErrorMessage(loc: loc))
        XCTAssertNil(state.footerErrorMessage)
    }

    func testSubmitWithInvalidTriggerRoutesFocusAndShakeToTriggerField() {
        let loc = self.loc
        var state = SnippetEditorFormState()

        state.reduce(
            .submitAttempted(
                triggerValidation: .empty,
                hasImage: false,
                replacement: "Hello",
                aiTransformKind: nil,
                invocationMode: .typedAndSearch
            ),
            loc: loc
        )
        XCTAssertEqual(state.triggerValidation, .emptySubmitted)
        XCTAssertEqual(state.focusTarget, .triggerField)
        XCTAssertEqual(state.shakeTarget, .triggerField)
        XCTAssertEqual(state.savePhase, .idle)
        XCTAssertEqual(state.pendingAnnouncement, loc.s("editor.error.emptyTrigger"))
        XCTAssertNil(state.footerErrorMessage)
    }

    func testTriggerEvaluatorAllowsEmptyTriggerUnlessRegexOrAliasesPresent() {
        let group = SnippetGroup(name: "General", snippets: [])

        let searchOnly = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: "   ",
            triggerAliases: [],
            isCaseSensitive: false,
            requireWordBoundary: true,
            isRegexTrigger: false,
            excludingID: nil,
            groupID: group.id,
            ignoreGroupAffixes: false,
            groups: [group]
        )
        XCTAssertEqual(searchOnly.trimmedTrigger, "")
        XCTAssertEqual(searchOnly.effectiveTrigger, "")
        XCTAssertEqual(searchOnly.validation, .empty)
        XCTAssertTrue(searchOnly.validation.isValid)

        let emptyRegex = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: "",
            triggerAliases: [],
            isCaseSensitive: false,
            requireWordBoundary: true,
            isRegexTrigger: true,
            excludingID: nil,
            groupID: group.id,
            ignoreGroupAffixes: false,
            groups: [group]
        )
        XCTAssertFalse(emptyRegex.validation.isValid)
        XCTAssertTrue(emptyRegex.validation.isError)

        let emptyWithAlias = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: "",
            triggerAliases: [":alias"],
            isCaseSensitive: false,
            requireWordBoundary: true,
            isRegexTrigger: false,
            excludingID: nil,
            groupID: group.id,
            ignoreGroupAffixes: false,
            groups: [group]
        )
        XCTAssertEqual(emptyWithAlias.validation, .emptySubmitted)
        XCTAssertFalse(emptyWithAlias.validation.isValid)
    }

    func testSubmitWithEmptyReplacementRoutesFocusToReplacementAndClearsOnEdit() {
        let loc = self.loc
        var state = SnippetEditorFormState()
        state.reduce(.triggerEvaluated(.valid), loc: loc)

        state.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "",
                aiTransformKind: nil
            ),
            loc: loc
        )
        XCTAssertEqual(state.bodyValidation, .emptyReplacement)
        XCTAssertEqual(state.focusTarget, .replacementView)
        XCTAssertEqual(state.shakeTarget, .replacementView)
        XCTAssertEqual(state.savePhase, .idle)
        XCTAssertEqual(state.bodyErrorMessage(loc: loc), loc.s("editor.error.emptyReplacement"))
        XCTAssertEqual(state.pendingAnnouncement, loc.s("editor.error.emptyReplacement"))
        XCTAssertNil(state.footerErrorMessage)

        // Typing clears the body error automatically.
        state.reduce(.bodyEdited, loc: loc)
        XCTAssertEqual(state.bodyValidation, .valid)
        XCTAssertNil(state.bodyErrorMessage(loc: loc))
        XCTAssertNil(state.focusTarget)
        XCTAssertNil(state.pendingAnnouncement)
    }

    func testSubmitWithBlankCustomAIInstructionsRoutesFocusToReplacementAndClearsOnTransformChange() {
        let loc = self.loc
        var state = SnippetEditorFormState()
        state.reduce(.triggerEvaluated(.valid), loc: loc)

        state.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "   \n  ",
                aiTransformKind: .custom
            ),
            loc: loc
        )
        XCTAssertEqual(state.bodyValidation, .missingCustomInstructions)
        XCTAssertEqual(state.focusTarget, .replacementView)
        XCTAssertEqual(state.shakeTarget, .replacementView)
        XCTAssertEqual(state.pendingAnnouncement, loc.s("editor.error.customInstructions"))
        XCTAssertEqual(state.savePhase, .idle)

        state.reduce(.aiTransformChanged, loc: loc)
        XCTAssertEqual(state.bodyValidation, .valid)
        XCTAssertNil(state.bodyErrorMessage(loc: loc))
    }

    func testBuiltInAITransformsAllowEmptyReplacementAndClearEmptyReplacementError() {
        let loc = self.loc
        for kind in AITransformKind.builtInPalette {
            var state = SnippetEditorFormState()
            state.reduce(.triggerEvaluated(.valid), loc: loc)
            state.reduce(
                .submitAttempted(
                    triggerValidation: .valid,
                    hasImage: false,
                    replacement: "",
                    aiTransformKind: kind
                ),
                loc: loc
            )
            XCTAssertEqual(state.bodyValidation, .valid, "\(kind.rawValue) must allow empty body")
            XCTAssertEqual(state.savePhase, .saving, "\(kind.rawValue) must proceed to saving")
        }

        // Switching AI transform also clears a prior empty-replacement validation error.
        var errorState = SnippetEditorFormState()
        errorState.reduce(.triggerEvaluated(.valid), loc: loc)
        errorState.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "",
                aiTransformKind: nil
            ),
            loc: loc
        )
        XCTAssertEqual(errorState.bodyValidation, .emptyReplacement)
        errorState.reduce(.aiTransformChanged, loc: loc)
        XCTAssertEqual(errorState.bodyValidation, .valid)
        XCTAssertNil(errorState.bodyErrorMessage(loc: loc))
    }

    func testCustomAITransformRejectsEmptyBodyWithCustomInstructionsErrorAndSavesWhenPopulated() {
        let loc = self.loc
        var state = SnippetEditorFormState()
        state.reduce(.triggerEvaluated(.valid), loc: loc)

        state.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "",
                aiTransformKind: .custom
            ),
            loc: loc
        )
        XCTAssertEqual(state.bodyValidation, .missingCustomInstructions)
        XCTAssertEqual(state.savePhase, .idle)

        state.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "Summarize in three bullets",
                aiTransformKind: .custom
            ),
            loc: loc
        )
        XCTAssertEqual(state.bodyValidation, .valid)
        XCTAssertEqual(state.savePhase, .saving)
    }

    func testImageAttachmentExemptsEmptyReplacement() {
        let loc = self.loc
        var state = SnippetEditorFormState()
        state.reduce(.triggerEvaluated(.valid), loc: loc)

        state.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: true,
                replacement: "",
                aiTransformKind: nil
            ),
            loc: loc
        )
        XCTAssertEqual(state.bodyValidation, .valid)
        XCTAssertEqual(state.savePhase, .saving)
        XCTAssertEqual(state.pendingAnnouncement, loc.s("editor.saving"))
    }

    func testSaveLockLifecycleAndFailureRecovery() {
        let loc = self.loc
        var state = SnippetEditorFormState()
        state.reduce(.triggerEvaluated(.valid), loc: loc)

        state.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "team@devtype.app",
                aiTransformKind: nil
            ),
            loc: loc
        )
        XCTAssertTrue(state.isSaving)
        XCTAssertFalse(state.isSaveEnabled)
        XCTAssertFalse(state.isCancelEnabled)
        XCTAssertFalse(state.areControlsEditable)
        XCTAssertEqual(state.pendingAnnouncement, loc.s("editor.saving"))

        // Duplicate submit while saving is ignored.
        state.reduce(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "team@devtype.app",
                aiTransformKind: nil
            ),
            loc: loc
        )
        XCTAssertTrue(state.isSaving)
        XCTAssertNil(state.pendingAnnouncement)

        // Failure restores controls and populates only the footer error.
        let failureMessage = loc.s("editor.transaction.saveFailed")
        state.reduce(.saveFailed(failureMessage), loc: loc)
        XCTAssertFalse(state.isSaving)
        XCTAssertTrue(state.isSaveEnabled)
        XCTAssertTrue(state.isCancelEnabled)
        XCTAssertTrue(state.areControlsEditable)
        XCTAssertEqual(state.footerErrorMessage, failureMessage)
        XCTAssertEqual(state.pendingAnnouncement, failureMessage)
        XCTAssertNil(state.triggerErrorMessage(loc: loc))
        XCTAssertNil(state.bodyErrorMessage(loc: loc))

        // Subsequent edit clears stale footer error.
        state.reduce(.bodyEdited, loc: loc)
        XCTAssertEqual(state.savePhase, .idle)
        XCTAssertNil(state.footerErrorMessage)
    }

    func testRollbackFailureShowsFooterErrorAndAnnounces() {
        let loc = self.loc
        var state = SnippetEditorFormState()
        let rollbackMessage = loc.s("editor.transaction.rollbackFailed")

        state.reduce(.rollbackFailed(rollbackMessage), loc: loc)
        XCTAssertEqual(state.savePhase, .failed(rollbackMessage))
        XCTAssertEqual(state.footerErrorMessage, rollbackMessage)
        XCTAssertEqual(state.pendingAnnouncement, rollbackMessage)
    }

    // MARK: - ExpansionStageView Accessibility Tests

    @MainActor
    func testExpansionStageAccessibilityValueReflectsExactTriggerValidationReason() {
        _ = NSApplication.shared
        let loc = self.loc
        let stage = ExpansionStageView(frame: NSRect(x: 0, y: 0, width: 480, height: 60))
        stage.updateTrigger(":eml")

        let cases: [(SnippetEditorTriggerValidation, String)] = [
            (.tooLong(limit: 64), loc.s("editor.error.tooLong", 64)),
            (.duplicate(trigger: ":eml"), loc.s("editor.error.conflict.duplicate", ":eml")),
            (.caseShadow(trigger: ":eml"), loc.s("editor.error.conflict.caseShadow", ":eml")),
            (.prefixShadow(trigger: ":e", blocked: ":eml"), loc.s("editor.error.conflict.prefixShadow", ":e", ":eml")),
            (
                .unsupportedRegexFeature(detail: "Lookarounds (?=...) are not supported"),
                loc.s("editor.error.regex.unsupported", "Lookarounds (?=...) are not supported")
            ),
            (
                .invalidRegex(detail: "Unclosed group '('"),
                loc.s("editor.error.regex.invalid", "Unclosed group '('")
            )
        ]

        for (validation, expectedReason) in cases {
            stage.applyTriggerValidation(validation, loc: loc)
            let axValue = stage.accessibilityValue() as? String ?? ""
            XCTAssertTrue(
                axValue.contains(expectedReason),
                "Expected stage accessibilityValue '\(axValue)' to contain '\(expectedReason)'"
            )
            XCTAssertFalse(
                axValue.contains(loc.s("editor.error.duplicateLive")),
                "Stage accessibilityValue must not fall back to hardcoded duplicateLive"
            )
        }

        stage.applyTriggerValidation(.valid, loc: loc)
        let validValue = stage.accessibilityValue() as? String ?? ""
        XCTAssertFalse(validValue.contains(loc.s("editor.error.tooLong", 64)))
        XCTAssertFalse(validValue.contains(loc.s("editor.error.duplicateLive")))
    }

    // MARK: - Controller Integration Tests

    @MainActor
    func testErrorsRenderInDedicatedNonDuplicatedSlotsAndAnnounceViaInjectedClosure() {
        _ = NSApplication.shared
        let loc = self.loc
        var announcements: [String] = []
        // A new draft starts case-sensitive (the editor's §5 default), so the existing trigger
        // must be case-sensitive too for ":eml" to be an exact duplicate rather than a case
        // shadow of a case-insensitive ":eml".
        let existingSnippet = SnippetModel(
            title: "Existing",
            triggerKeyword: ":eml",
            replacementText: "team@devtype.app",
            isCaseSensitive: true
        )
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [existingSnippet])],
            currentGroupID: nil,
            loc: loc,
            announcement: { announcements.append($0) },
            persist: { _, _ in .refused(.failed("disk error")) },
            onDismiss: {}
        )
        _ = controller.view

        // 1. Trigger conflict renders only in triggerRuleLabel; body strip and footer stay hidden.
        controller.triggerField.stringValue = ":eml"
        controller.triggerDidChange()
        let duplicateMessage = loc.s("editor.error.conflict.duplicate", ":eml")
        XCTAssertEqual(controller.triggerRuleLabel.stringValue, duplicateMessage)
        XCTAssertTrue(controller.errorLabel.isHidden)
        XCTAssertEqual(controller.bodyErrorStrip?.isHidden, true)
        XCTAssertEqual(announcements.last, duplicateMessage)

        // 2. Fix trigger, submit empty replacement -> body strip only; footer stays hidden.
        controller.triggerField.stringValue = ":new"
        controller.triggerDidChange()
        controller.replacementView.string = ""
        controller.saveTapped()
        let emptyBodyMessage = loc.s("editor.error.emptyReplacement")
        XCTAssertEqual(controller.bodyErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.bodyErrorLabel.stringValue, emptyBodyMessage)
        XCTAssertTrue(controller.errorLabel.isHidden)
        XCTAssertEqual(announcements.last, emptyBodyMessage)

        // 3. Typing in replacement clears body error strip.
        controller.replacementView.string = "Hello"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertEqual(controller.bodyErrorStrip?.isHidden, true)
        XCTAssertTrue(controller.bodyErrorLabel.stringValue.isEmpty)

        // 4. Failed persistence renders only in footer errorLabel.
        let saveFailedExpectation = expectation(description: "footer error populated after failed save")
        controller.saveTapped()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if !controller.isSaving, !controller.errorLabel.isHidden {
                saveFailedExpectation.fulfill()
            }
        }
        wait(for: [saveFailedExpectation], timeout: 10)
        XCTAssertFalse(controller.errorLabel.isHidden)
        XCTAssertEqual(controller.errorLabel.stringValue, loc.s("editor.transaction.saveFailed"))
        XCTAssertEqual(controller.bodyErrorStrip?.isHidden, true)
    }

    @MainActor
    func testAsyncSaveLocksFooterControlsSwapsHintsAndBlocksEscapeDismissal() throws {
        _ = NSApplication.shared
        let loc = self.loc
        let enteredPersist = DispatchSemaphore(value: 0)
        let releasePersist = DispatchSemaphore(value: 0)
        let dismissed = expectation(description: "dismissed after save completes")
        var dismissCount = 0

        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [])],
            currentGroupID: nil,
            loc: loc,
            announcement: { _ in },
            persist: { _, _ in
                enteredPersist.signal()
                _ = releasePersist.wait(timeout: .now() + 5)
                return SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: { .saved },
                    finalize: {}
                )
            },
            onDismiss: {
                dismissCount += 1
                dismissed.fulfill()
            }
        )
        let panel = EditorKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        defer { panel.close() }

        controller.triggerField.stringValue = ":lock"
        controller.replacementView.string = "saved body"
        controller.triggerDidChange()

        controller.saveTapped()
        XCTAssertEqual(enteredPersist.wait(timeout: .now() + 5), .success)

        XCTAssertTrue(controller.isSaving)
        XCTAssertEqual(controller.saveButton?.isEnabled, false)
        XCTAssertEqual(controller.cancelButton?.isEnabled, false)
        XCTAssertEqual(controller.hintStack?.isHidden, true)
        XCTAssertEqual(controller.savingStatusStack?.isHidden, false)
        XCTAssertEqual(controller.savingStatusLabel?.stringValue, loc.s("editor.saving"))
        XCTAssertFalse(controller.titleField.isEnabled)
        XCTAssertFalse(controller.triggerField.isEnabled)
        XCTAssertFalse(controller.replacementView.isEditable)
        // The save lock must re-form #129's Tab loop: no locked control may stay in it.
        let lockedLoop = controller.keyViewLoopCoordinator.activeViews
        XCTAssertFalse(lockedLoop.contains { $0 === controller.titleField }, "titleField is disabled while saving")
        XCTAssertFalse(lockedLoop.contains { $0 === controller.triggerField }, "triggerField is disabled while saving")
        XCTAssertFalse(lockedLoop.contains { ($0 as? NSControl)?.isEnabled == false }, "\(lockedLoop)")

        // Escape must not dismiss while saving.
        let escape = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false,
                keyCode: UInt16(kVK_Escape)
            )
        )
        _ = panel.performKeyEquivalent(with: escape)
        controller.cancelTapped()
        XCTAssertEqual(dismissCount, 0)

        releasePersist.signal()
        wait(for: [dismissed], timeout: 5)
        XCTAssertFalse(controller.isSaving)
    }

    @MainActor
    func testEditorContainerMaintainsMinimumHeightWithGuideAndBodyErrorAcrossLanguages() {
        _ = NSApplication.shared
        // The editor shrinks to fit a small screen, and CI screens differ. This test needs room.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 2_560, height: 1_600)
        defer { WindowContentSizeLock.visibleFrameOverride = nil }
        let previousGuideDismissed = SnippetEditorGuideView.isDismissed
        defer { SnippetEditorGuideView.isDismissed = previousGuideDismissed }
        SnippetEditorGuideView.isDismissed = false

        for language in AppLanguage.concreteCases {
            let manager = LocalizationManager()
            manager.language = language
            let controller = SnippetEditorController(
                existing: nil,
                draft: nil,
                groups: [SnippetGroup(name: "General", snippets: [])],
                currentGroupID: nil,
                loc: manager,
                announcement: { _ in },
                persist: { _, _ in .refused(.failed("test")) },
                onDismiss: {}
            )
            let panel = EditorKeyablePanel(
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
            panel.contentView = controller.view
            panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
            defer { panel.close() }

            controller.triggerField.stringValue = ":ai"
            controller.triggerDidChange()
            // Select Custom AI with blank body to trigger the longest 2-line body error.
            if let customIdx = AITransformKind.allCases.firstIndex(of: .custom) {
                controller.aiTransformPopup.selectItem(at: customIdx + 1)
            }
            controller.replacementView.string = "   "
            controller.saveTapped()

            panel.contentView?.layoutSubtreeIfNeeded()
            panel.layoutIfNeeded()

            XCTAssertEqual(controller.guideView?.isHidden, false, "\(language): guide must be visible")
            XCTAssertEqual(controller.bodyErrorStrip?.isHidden, false, "\(language): body error strip must be visible")
            XCTAssertGreaterThanOrEqual(
                controller.editorContainer.frame.height,
                88,
                "\(language): editorContainer height \(controller.editorContainer.frame.height) fell below 88pt floor"
            )
            XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
            XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)
        }
    }

    @MainActor
    func testBuiltInAITransformShowsBannerUpdatesStagePreservesDraftAndSavesUntitledWithKindName() throws {
        _ = NSApplication.shared
        // The editor shrinks to fit a small screen, and CI screens differ. This test needs room.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 2_560, height: 1_600)
        defer { WindowContentSizeLock.visibleFrameOverride = nil }
        let loc = self.loc
        var announcements: [String] = []
        var savedSnippet: SnippetModel?
        let dismissed = expectation(description: "dismissed after built-in AI save")

        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [])],
            currentGroupID: nil,
            loc: loc,
            announcement: { announcements.append($0) },
            persist: { snippet, _ in
                savedSnippet = snippet
                return SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: { .saved },
                    finalize: {}
                )
            },
            onDismiss: {
                dismissed.fulfill()
            }
        )
        let panel = EditorKeyablePanel(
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
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        defer { panel.close() }

        controller.triggerField.stringValue = ":pf"
        controller.triggerDidChange()
        controller.replacementView.string = "unsaved draft body"

        // Switch to built-in Proofread transform.
        let proofreadIdx = try XCTUnwrap(AITransformKind.allCases.firstIndex(of: .proofread))
        controller.aiTransformPopup.selectItem(at: proofreadIdx + 1)
        controller.aiTransformPopupChanged()

        let kindName = loc.s(AITransformKind.proofread.localizationKey)
        let expectedHint = loc.s("editor.aiTransform.hint", kindName)
        XCTAssertFalse(controller.aiTransformBanner.isHidden)
        XCTAssertTrue(controller.editorContainer.isHidden)
        XCTAssertEqual(controller.aiTransformTitleLabel.stringValue, kindName)
        XCTAssertEqual(controller.aiTransformHintLabel.stringValue, expectedHint)
        XCTAssertEqual(announcements.last, expectedHint)
        let stageAX = controller.stage.accessibilityValue() as? String ?? ""
        XCTAssertTrue(stageAX.contains("✦ \(kindName)"), "Expected stage AX '\(stageAX)' to contain AI mode")
        XCTAssertFalse(controller.keyViewLoopCoordinator.activeViews.contains { $0 === controller.replacementView })

        // Fixed panel size must hold when banner is active.
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Switching back to None restores the composer with unsaved draft text intact.
        controller.aiTransformPopup.selectItem(at: 0)
        controller.aiTransformPopupChanged()
        XCTAssertTrue(controller.aiTransformBanner.isHidden)
        XCTAssertFalse(controller.editorContainer.isHidden)
        XCTAssertEqual(controller.replacementView.string, "unsaved draft body")

        // Switch back to Proofread with blank title and save cleanly.
        controller.aiTransformPopup.selectItem(at: proofreadIdx + 1)
        controller.aiTransformPopupChanged()
        controller.titleField.stringValue = ""
        controller.saveTapped()

        wait(for: [dismissed], timeout: 5)
        XCTAssertEqual(savedSnippet?.title, kindName)
        XCTAssertEqual(savedSnippet?.aiTransform, AITransformKind.proofread.rawValue)
        XCTAssertEqual(savedSnippet?.replacementText, "")
    }

    @MainActor
    func testCustomAITransformLabelsComposerUpdatesStageAndSavesWhenPopulated() throws {
        _ = NSApplication.shared
        let loc = self.loc
        var savedSnippet: SnippetModel?
        let dismissed = expectation(description: "dismissed after custom AI save")

        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [])],
            currentGroupID: nil,
            loc: loc,
            announcement: { _ in },
            persist: { snippet, _ in
                savedSnippet = snippet
                return SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: { .saved },
                    finalize: {}
                )
            },
            onDismiss: {
                dismissed.fulfill()
            }
        )
        _ = controller.view

        controller.triggerField.stringValue = ":haiku"
        controller.triggerDidChange()

        let customIdx = try XCTUnwrap(AITransformKind.allCases.firstIndex(of: .custom))
        controller.aiTransformPopup.selectItem(at: customIdx + 1)
        controller.aiTransformPopupChanged()

        XCTAssertTrue(controller.aiTransformBanner.isHidden)
        XCTAssertFalse(controller.editorContainer.isHidden)
        XCTAssertEqual(controller.replacementCaption?.stringValue, loc.s("ai.panel.customPrompt"))
        XCTAssertEqual(controller.replacementView.accessibilityLabel(), loc.s("ai.panel.customPrompt"))

        // Blank custom instructions must fail validation.
        controller.replacementView.string = ""
        controller.saveTapped()
        XCTAssertEqual(controller.bodyErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.bodyErrorLabel.stringValue, loc.s("editor.error.customInstructions"))
        XCTAssertNil(savedSnippet)

        // Populated instructions update stage preview and save cleanly.
        controller.replacementView.string = "Rewrite as a haiku"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        let stageAX = controller.stage.accessibilityValue() as? String ?? ""
        XCTAssertTrue(stageAX.contains("✦ \(loc.s(AITransformKind.custom.localizationKey))"))

        controller.saveTapped()
        wait(for: [dismissed], timeout: 5)
        XCTAssertEqual(savedSnippet?.aiTransform, AITransformKind.custom.rawValue)
        XCTAssertEqual(savedSnippet?.replacementText, "Rewrite as a haiku")
    }

    /// Literal, parameterized and regex triggers are exclusive in the editor: with the Regex chip
    /// on, braces are quantifiers (never placeholder syntax) and the saved snippet is regex only;
    /// with it off, placeholder syntax saves a parameterized (never regex) trigger.
    @MainActor
    func testRegexChipAndPlaceholderSyntaxSaveMutuallyExclusiveTriggerKinds() throws {
        _ = NSApplication.shared
        var saved: [SnippetModel] = []
        let persisted = expectation(description: "both drafts persisted")
        persisted.expectedFulfillmentCount = 2
        func makeController() -> SnippetEditorController {
            SnippetEditorController(
                existing: nil,
                draft: nil,
                groups: [SnippetGroup(name: "General", snippets: [])],
                currentGroupID: nil,
                loc: loc,
                announcement: { _ in },
                persist: { snippet, _ in
                    DispatchQueue.main.async {
                        saved.append(snippet)
                        persisted.fulfill()
                    }
                    return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
                },
                onDismiss: {}
            )
        }

        let regexEditor = makeController()
        _ = regexEditor.view
        regexEditor.regexChip.isOn = true
        regexEditor.triggerField.stringValue = #":t\d{2}"#
        regexEditor.triggerDidChange()
        XCTAssertEqual(regexEditor.evaluateTriggerValidation(), .valid)
        regexEditor.replacementView.string = "regex body"
        regexEditor.saveTapped()

        let parameterizedEditor = makeController()
        _ = parameterizedEditor.view
        parameterizedEditor.regexChip.isOn = false
        parameterizedEditor.triggerField.stringValue = ":pr{num:digits}"
        parameterizedEditor.triggerDidChange()
        XCTAssertEqual(parameterizedEditor.evaluateTriggerValidation(), .valid)
        parameterizedEditor.replacementView.string = "PR {{num}}"
        parameterizedEditor.saveTapped()

        wait(for: [persisted], timeout: 5)
        let regex = try XCTUnwrap(saved.first { $0.triggerKeyword == #":t\d{2}"# })
        XCTAssertTrue(regex.isRegexTrigger)
        XCTAssertFalse(regex.isParameterizedTrigger)
        let parameterized = try XCTUnwrap(saved.first { $0.triggerKeyword == ":pr{num:digits}" })
        XCTAssertTrue(parameterized.isParameterizedTrigger)
        XCTAssertFalse(parameterized.isRegexTrigger)
    }

    func testSearchOnlyModeAllowsEmptyAndRetainedTriggersWhileTypedModeStillRequiresTrigger() {
        let loc = self.loc
        let colliding = SnippetModel(title: "Existing", triggerKeyword: ";sig", replacementText: "Existing body")
        let group = SnippetGroup(name: "General", snippets: [colliding])

        let emptySearchOnly = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: "",
            isCaseSensitive: false,
            requireWordBoundary: true,
            isRegexTrigger: false,
            excludingID: nil,
            groupID: group.id,
            ignoreGroupAffixes: false,
            groups: [group],
            detectionEnabled: true,
            invocationMode: .searchOnly
        )
        XCTAssertEqual(emptySearchOnly.validation, .valid)
        XCTAssertEqual(emptySearchOnly.effectiveTrigger, "")

        let retainedColliding = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: ";sig",
            isCaseSensitive: false,
            requireWordBoundary: true,
            isRegexTrigger: false,
            excludingID: nil,
            groupID: group.id,
            ignoreGroupAffixes: false,
            groups: [group],
            detectionEnabled: true,
            invocationMode: .searchOnly
        )
        XCTAssertEqual(retainedColliding.validation, .valid)
        XCTAssertEqual(retainedColliding.effectiveTrigger, "")

        var searchOnlyState = SnippetEditorFormState()
        searchOnlyState.reduce(
            .submitAttempted(
                triggerValidation: .empty,
                hasImage: false,
                replacement: "Search only body",
                aiTransformKind: nil,
                invocationMode: .searchOnly
            ),
            loc: loc
        )
        XCTAssertEqual(searchOnlyState.triggerValidation, .valid)
        XCTAssertEqual(searchOnlyState.savePhase, .saving)

        var typedState = SnippetEditorFormState()
        typedState.reduce(
            .submitAttempted(
                triggerValidation: .empty,
                hasImage: false,
                replacement: "Typed body",
                aiTransformKind: nil,
                invocationMode: .typedAndSearch
            ),
            loc: loc
        )
        XCTAssertEqual(typedState.triggerValidation, .emptySubmitted)
        XCTAssertEqual(typedState.savePhase, .idle)
    }

    @MainActor
    func testEditorSheetSearchOnlyToggleAndOneClickSwitchSaveTriggerlessSnippet() {
        _ = NSApplication.shared
        var savedSnippet: SnippetModel?
        let persisted = expectation(description: "searchOnly snippet persisted")
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [])],
            currentGroupID: nil,
            loc: loc,
            announcement: { _ in },
            persist: { snippet, _ in
                DispatchQueue.main.async {
                    savedSnippet = snippet
                    persisted.fulfill()
                }
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        _ = controller.view

        controller.titleField.stringValue = "Runbook"
        controller.triggerField.stringValue = ""
        controller.replacementView.string = "Step 1: Check status"
        controller.triggerDidChange()

        // Attempting to save without a trigger in typed mode reveals the one-click switch button.
        controller.saveTapped()
        XCTAssertEqual(controller.formState.triggerValidation, .emptySubmitted)
        XCTAssertEqual(controller.switchToSearchOnlyButton?.isHidden, false)
        XCTAssertNil(savedSnippet)

        // Switching to Search Only clears the error, hides the button, and allows saving.
        controller.switchToSearchOnlyTapped()
        XCTAssertTrue(controller.searchOnlyChip.isOn)
        XCTAssertEqual(controller.switchToSearchOnlyButton?.isHidden, true)
        XCTAssertEqual(controller.evaluateTriggerValidation(), .valid)

        controller.saveTapped()
        wait(for: [persisted], timeout: 5)
        XCTAssertEqual(savedSnippet?.invocationMode, .searchOnly)
        XCTAssertEqual(savedSnippet?.triggerKeyword, "")
        XCTAssertEqual(savedSnippet?.replacementText, "Step 1: Check status")
    }

    @MainActor
    func testBlankingTriggerOnAliasedTypedSnippetRevealsSearchOnlySwitchAndBlocksSave() {
        _ = NSApplication.shared
        let existing = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":signature"],
            replacementText: "Best regards"
        )
        var savedSnippet: SnippetModel?
        let controller = SnippetEditorController(
            existing: existing,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [existing])],
            currentGroupID: nil,
            loc: loc,
            announcement: { _ in },
            persist: { snippet, _ in
                savedSnippet = snippet
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        _ = controller.view

        controller.triggerField.stringValue = ""
        controller.triggerDidChange()

        XCTAssertEqual(controller.formState.triggerValidation, .emptySubmitted)
        XCTAssertFalse(controller.formState.isSaveEnabled)
        XCTAssertEqual(controller.switchToSearchOnlyButton?.isHidden, false)

        controller.saveTapped()
        XCTAssertNil(savedSnippet)

        controller.switchToSearchOnlyTapped()
        XCTAssertTrue(controller.searchOnlyChip.isOn)
        XCTAssertEqual(controller.switchToSearchOnlyButton?.isHidden, true)
        XCTAssertEqual(controller.evaluateTriggerValidation(), .valid)
    }
}
