import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorAccessibilityAndKeyLoopTests: XCTestCase {

    private var loc: LocalizationManager { .shared }
    private var guideWasDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
    }

    override func tearDown() {
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeController(
        existing: SnippetModel? = nil,
        groups: [SnippetGroup] = [SnippetGroup(name: "General")]
    ) -> SnippetEditorController {
        let controller = SnippetEditorController(
            existing: existing,
            draft: nil,
            groups: groups,
            currentGroupID: groups.first?.id,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        _ = controller.view
        return controller
    }

    private func walkKeyViewLoop(
        from start: NSView,
        maxSteps: Int = 64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [NSView] {
        var visited: [NSView] = [start]
        var current = start.nextKeyView
        var steps = 0
        while let next = current, next !== start, steps < maxSteps {
            visited.append(next)
            current = next.nextKeyView
            steps += 1
        }
        XCTAssertTrue(
            current === start,
            "Key-view loop must wrap back to start view within \(maxSteps) steps",
            file: file,
            line: line
        )
        return visited
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func presentAndInspectPanel(
        existing: SnippetModel?,
        groups: [SnippetGroup] = [SnippetGroup(name: "General")]
    ) throws -> (panel: NSPanel, titleField: NSTextField, triggerField: NSTextField, cancelButton: NSButton) {
        SnippetEditorSheet.present(
            from: nil,
            existing: existing,
            draft: nil,
            groups: groups,
            currentGroupID: groups.first?.id,
            loc: loc,
            completion: { _, _ in .refused(.failed("test host")) }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            },
            "EditorKeyablePanel must be visible after present()"
        )
        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let fields = views.compactMap { $0 as? NSTextField }
        let buttons = views.compactMap { $0 as? NSButton }
        let titleField = try XCTUnwrap(
            fields.first(where: { $0.isEditable && $0.accessibilityLabel() == loc.s("editor.name") })
        )
        let triggerField = try XCTUnwrap(
            fields.first(where: { $0.isEditable && $0.accessibilityLabel() == loc.s("editor.trigger") })
        )
        let cancelButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("cancelTapped") })
        )
        return (panel, titleField, triggerField, cancelButton)
    }

    // MARK: - Panel Key Loop Configuration

    func testPanelDisablesAutoKeyLoopAndSetsInitialFirstResponderForNewSnippet() throws {
        let presented = try presentAndInspectPanel(existing: nil)
        defer {
            if presented.panel.isVisible {
                presented.cancelButton.performClick(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        XCTAssertFalse(presented.panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(presented.panel.initialFirstResponder === presented.titleField)
    }

    func testPanelDisablesAutoKeyLoopAndSetsInitialFirstResponderForEditSnippet() throws {
        let existing = SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")
        let presented = try presentAndInspectPanel(existing: existing)
        defer {
            if presented.panel.isVisible {
                presented.cancelButton.performClick(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        XCTAssertFalse(presented.panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(presented.panel.initialFirstResponder === presented.triggerField)
    }

    // MARK: - Dynamic Key-View Loop Transitions

    func testKeyViewLoopFollowsReadingOrderAndUpdatesForMarkdownPreviewAndCaseChips() throws {
        let controller = makeController()
        let imageButton = try XCTUnwrap(controller.imageButton)
        let listenButton = try XCTUnwrap(controller.listenButton)
        let appScopeChip = try XCTUnwrap(controller.appScopeChip)
        let cancelButton = try XCTUnwrap(controller.cancelButton)
        let saveButton = try XCTUnwrap(controller.saveButton)
        let markdownPreviewToggle = try XCTUnwrap(controller.markdownPreviewToggle)

        // Default new snippet: Plain Text ON, Case Sensitive ON, no image.
        let defaultLoop = walkKeyViewLoop(from: controller.titleField)
        let expectedDefault: [NSView] = [
            controller.titleField,
            controller.triggerField,
            controller.groupPopup,
            controller.aiTransformPopup,
            controller.replacementView,
            controller.macroButton,
            controller.fillInButton,
            imageButton,
            listenButton,
            controller.delimiterModePopup,
            controller.enabledChip,
            controller.caseChip,
            controller.plainChip,
            appScopeChip,
            controller.newTagField,
            cancelButton,
            saveButton
        ]
        XCTAssertEqual(defaultLoop.map(ObjectIdentifier.init), expectedDefault.map(ObjectIdentifier.init))

        // Turning Plain Text off reveals Markdown format buttons + Preview toggle before replacementView.
        controller.plainChip.performClick(nil)
        let markdownLoop = walkKeyViewLoop(from: controller.titleField)
        var expectedMarkdown: [NSView] = [
            controller.titleField,
            controller.triggerField,
            controller.groupPopup,
            controller.aiTransformPopup
        ]
        expectedMarkdown.append(contentsOf: controller.markdownFormatButtons)
        expectedMarkdown.append(contentsOf: [
            markdownPreviewToggle,
            controller.replacementView,
            controller.macroButton,
            controller.fillInButton,
            imageButton,
            listenButton,
            controller.delimiterModePopup,
            controller.enabledChip,
            controller.caseChip,
            controller.plainChip,
            appScopeChip,
            controller.newTagField,
            cancelButton,
            saveButton
        ])
        XCTAssertEqual(markdownLoop.map(ObjectIdentifier.init), expectedMarkdown.map(ObjectIdentifier.init))

        // Enabling Markdown Preview swaps replacementView for markdownPreviewView.
        markdownPreviewToggle.performClick(nil)
        let previewLoop = walkKeyViewLoop(from: controller.titleField)
        XCTAssertFalse(previewLoop.contains(where: { $0 === controller.replacementView }))
        XCTAssertTrue(previewLoop.contains(where: { $0 === controller.markdownPreviewView }))

        // Turning Case Sensitive off reveals propagateCaseChip between caseChip and plainChip.
        controller.caseChip.performClick(nil)
        let caseInsensitiveLoop = walkKeyViewLoop(from: controller.titleField)
        let caseIndex = try XCTUnwrap(caseInsensitiveLoop.firstIndex(where: { $0 === controller.caseChip }))
        let propagateIndex = try XCTUnwrap(caseInsensitiveLoop.firstIndex(where: { $0 === controller.propagateCaseChip }))
        let plainIndex = try XCTUnwrap(caseInsensitiveLoop.firstIndex(where: { $0 === controller.plainChip }))
        XCTAssertEqual(propagateIndex, caseIndex + 1)
        XCTAssertEqual(plainIndex, propagateIndex + 1)
    }

    func testKeyViewLoopSkipsComposerAndIncludesRemoveImageWhenImageAttached() throws {
        let controller = makeController()
        let removeImageButton = try XCTUnwrap(controller.removeImageButton)

        controller.attachedImagePath = "sample.png"
        controller.updateImageUI()

        let imageLoop = walkKeyViewLoop(from: controller.titleField)
        let aiIndex = try XCTUnwrap(imageLoop.firstIndex(where: { $0 === controller.aiTransformPopup }))
        let removeIndex = try XCTUnwrap(imageLoop.firstIndex(where: { $0 === removeImageButton }))
        let delimiterIndex = try XCTUnwrap(imageLoop.firstIndex(where: { $0 === controller.delimiterModePopup }))
        XCTAssertEqual(removeIndex, aiIndex + 1)
        XCTAssertEqual(delimiterIndex, removeIndex + 1)
        XCTAssertFalse(imageLoop.contains(where: { $0 === controller.replacementView }))
        XCTAssertFalse(imageLoop.contains(where: { $0 === controller.macroButton }))
        XCTAssertFalse(imageLoop.contains(where: { $0 === controller.fillInButton }))

        controller.clearImageDraft()
        let textLoop = walkKeyViewLoop(from: controller.titleField)
        XCTAssertFalse(textLoop.contains(where: { $0 === removeImageButton }))
        XCTAssertTrue(textLoop.contains(where: { $0 === controller.replacementView }))
    }

    func testKeyViewLoopUpdatesForAddedAndSuggestedTagChips() throws {
        let controller = makeController(groups: [SnippetGroup(name: "General"), SnippetGroup(name: "Work")])

        controller.newTagField.stringValue = "release"
        controller.newTagEntered()
        let addedChip = try XCTUnwrap(controller.existingTagChips.last)

        let loopAfterAdd = walkKeyViewLoop(from: controller.titleField)
        let addedIndex = try XCTUnwrap(loopAfterAdd.firstIndex(where: { $0 === addedChip }))
        let tagFieldIndex = try XCTUnwrap(loopAfterAdd.firstIndex(where: { $0 === controller.newTagField }))
        XCTAssertLessThan(addedIndex, tagFieldIndex)

        controller.applyTagSuggestion(SnippetTagSuggester.Suggestion(tags: ["notes"], groupName: "Work"))
        XCTAssertEqual(controller.suggestionChips.count, 2)
        let loopAfterSuggestion = walkKeyViewLoop(from: controller.titleField)
        for chip in controller.suggestionChips {
            let chipIndex = try XCTUnwrap(loopAfterSuggestion.firstIndex(where: { $0 === chip }))
            let fieldIndex = try XCTUnwrap(loopAfterSuggestion.firstIndex(where: { $0 === controller.newTagField }))
            XCTAssertLessThan(chipIndex, fieldIndex)
        }

        controller.clearSuggestionChips()
        let loopAfterClear = walkKeyViewLoop(from: controller.titleField)
        XCTAssertTrue(loopAfterClear.contains(where: { $0 === addedChip }))
        XCTAssertTrue(loopAfterClear.contains(where: { $0 === controller.newTagField }))
        XCTAssertEqual(loopAfterClear.count, loopAfterAdd.count)
    }

    // MARK: - Focus Rings

    func testCustomControlsUseExteriorFocusRingsAndRoundedMasks() throws {
        let controller = makeController()
        controller.view.layoutSubtreeIfNeeded()

        let controls: [NSControl] = [
            controller.enabledChip,
            controller.caseChip,
            controller.propagateCaseChip,
            controller.plainChip,
            try XCTUnwrap(controller.appScopeChip),
            controller.macroButton,
            controller.fillInButton,
            try XCTUnwrap(controller.imageButton),
            try XCTUnwrap(controller.listenButton),
            try XCTUnwrap(controller.markdownPreviewToggle),
            try XCTUnwrap(controller.removeImageButton),
            controller.newTagField
        ] + controller.markdownFormatButtons

        for control in controls {
            XCTAssertEqual(
                control.focusRingType,
                .exterior,
                "\(type(of: control)) must use native .exterior focus rings"
            )
        }

        // Verify non-empty focus ring mask bounds on custom controls once sized.
        let toggleChip = ToggleChip(title: "Test", symbol: "power", isOn: true, help: "Help", target: nil, action: nil)
        toggleChip.frame = NSRect(x: 0, y: 0, width: 80, height: 24)
        XCTAssertFalse(toggleChip.focusRingMaskBounds.isEmpty)

        let pill = ComposerPillButton(title: "Macros", symbol: "curlybraces", shortcut: nil, target: nil, action: nil)
        pill.frame = NSRect(x: 0, y: 0, width: 90, height: 24)
        XCTAssertFalse(pill.focusRingMaskBounds.isEmpty)

        let mdIcon = MarkdownIconButton(symbol: "bold", title: "Bold", target: nil, action: nil)
        mdIcon.frame = NSRect(x: 0, y: 0, width: 24, height: 20)
        XCTAssertFalse(mdIcon.focusRingMaskBounds.isEmpty)

        let mdPreview = MarkdownPreviewToggleButton(title: "Preview", symbol: "eye", target: nil, action: nil)
        mdPreview.frame = NSRect(x: 0, y: 0, width: 70, height: 20)
        XCTAssertFalse(mdPreview.focusRingMaskBounds.isEmpty)

        let tagField = InlineTagTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 20))
        XCTAssertFalse(tagField.focusRingMaskBounds.isEmpty)
    }

    // MARK: - ToggleChip & AppScopeChip Accessibility

    func testToggleChipReportsNumericCheckboxValuesAndInertAccessibilityHelp() {
        let chip = ToggleChip(
            title: "Enabled",
            symbol: "power",
            isOn: true,
            help: "Toggle snippet",
            target: nil,
            action: nil
        )
        XCTAssertEqual(chip.accessibilityRole(), .checkBox)
        XCTAssertEqual(chip.accessibilityValue() as? NSNumber, NSNumber(value: 1))
        XCTAssertTrue(chip.isEnabled)
        XCTAssertEqual(chip.accessibilityHelp(), "Toggle snippet")

        chip.isOn = false
        XCTAssertEqual(chip.accessibilityValue() as? NSNumber, NSNumber(value: 0))

        chip.inertReason = "Has no effect for punctuation triggers"
        XCTAssertFalse(chip.isEnabled)
        XCTAssertEqual(chip.accessibilityHelp(), "Has no effect for punctuation triggers")
        XCTAssertEqual(chip.accessibilityValue() as? NSNumber, NSNumber(value: 0))

        chip.inertReason = nil
        XCTAssertTrue(chip.isEnabled)
        XCTAssertEqual(chip.accessibilityHelp(), "Toggle snippet")
    }

    func testAppScopeChipReportsButtonRoleAndUpdatesAccessibilityLabel() throws {
        let controller = makeController()
        let scopeChip = try XCTUnwrap(controller.appScopeChip)

        let initialTitle = SnippetAppScopeSummary.chipTitle(include: [], exclude: [], loc: loc)
        XCTAssertEqual(scopeChip.accessibilityRole(), .button)
        XCTAssertNil(scopeChip.accessibilityValue())
        XCTAssertEqual(scopeChip.accessibilityLabel(), initialTitle)

        let updatedScope = SnippetAppScope(
            includeApps: ["com.apple.TextEdit", "com.microsoft.VSCode"],
            excludeApps: []
        )
        controller.applyAppScope(updatedScope)

        let expectedTitle = SnippetAppScopeSummary.chipTitle(
            include: updatedScope.includeApps,
            exclude: updatedScope.excludeApps,
            loc: loc
        )
        XCTAssertEqual(scopeChip.accessibilityRole(), .button)
        XCTAssertNil(scopeChip.accessibilityValue())
        XCTAssertEqual(scopeChip.title, expectedTitle)
        XCTAssertEqual(scopeChip.accessibilityLabel(), expectedTitle)
    }
}
