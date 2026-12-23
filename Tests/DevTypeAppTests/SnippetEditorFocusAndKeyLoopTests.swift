import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorFocusAndKeyLoopTests: XCTestCase {

    private var loc: LocalizationManager { .shared }
    private var guideWasDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
        // The editor shrinks to fit a small screen, and CI screens differ. These tests need room.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 2_560, height: 1_600)
    }

    override func tearDown() {
        WindowContentSizeLock.visibleFrameOverride = nil
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        GroupEditorSheet.dismiss()
        SnippetAppScopeSheet.dismiss()
        SnippetConflictResolverSheet.dismiss()
        SnippetImportPreviewSheet.dismiss()
        SnippetTemplatePanel.dismiss()
        ThemeEngine.shared.resetSimulation()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makePanel() -> FormKeyablePanel {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 690),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        return panel
    }

    private func makeController(
        existing: SnippetModel? = nil,
        groups: [SnippetGroup] = [SnippetGroup(name: "General")]
    ) -> (FormKeyablePanel, SnippetEditorController) {
        let panel = makePanel()
        let controller = SnippetEditorController(
            existing: existing,
            draft: nil,
            groups: groups,
            currentGroupID: groups.first?.id,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        return (panel, controller)
    }

    private func typeUncommitted(_ text: String, into field: GlassTokenField, in window: NSWindow) throws {
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        let end = (editor.string as NSString).length
        editor.replaceCharacters(in: NSRange(location: end, length: 0), with: text)
    }

    private func isEditing(_ field: NSTextField, in window: NSWindow) -> Bool {
        window.firstResponder === field
            || (window.firstResponder as? NSTextView)?.delegate as? NSTextField === field
    }

    private func walkLoop(from start: NSView, limit: Int = 64) -> [NSView] {
        var visited: [NSView] = []
        var current: NSView? = start
        while let view = current, visited.count < limit {
            visited.append(view)
            let next = view.nextKeyView
            if next === start {
                break
            }
            current = next
        }
        return visited
    }

    private func assertClosedLoop(
        _ expected: [NSView],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(expected.isEmpty, "loop must not be empty", file: file, line: line)
        for index in expected.indices {
            let next = expected[(index + 1) % expected.count]
            XCTAssertTrue(
                expected[index].nextKeyView === next,
                "expected \(Swift.type(of: expected[index])).nextKeyView to be \(Swift.type(of: next)) at index \(index)",
                file: file,
                line: line
            )
        }
    }

    private func renderIntoBitmap(_ view: NSView) throws {
        let size = view.bounds.size
        let width = max(1, Int(ceil(size.width)))
        let height = max(1, Int(ceil(size.height)))
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .calibratedRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: - KeyViewLoopCoordinator

    func testCoordinatorFiltersHiddenAndDisabledControlsIntoClosedLoop() {
        let panel = makePanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        panel.contentView = root

        let first = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        let hidden = NSButton(title: "Hidden", target: nil, action: nil)
        hidden.isHidden = true
        let disabled = NSButton(title: "Disabled", target: nil, action: nil)
        disabled.isEnabled = false
        let hiddenContainer = NSView(frame: .zero)
        hiddenContainer.isHidden = true
        let hiddenChild = NSButton(title: "Hidden Child", target: nil, action: nil)
        hiddenContainer.addSubview(hiddenChild)
        let last = NSButton(title: "Last", target: nil, action: nil)

        for view in [first, hidden, disabled, hiddenContainer, last] {
            root.addSubview(view)
        }

        let coordinator = KeyViewLoopCoordinator()
        let active = coordinator.update(
            sections: [
                [first, hidden],
                [disabled, hiddenChild],
                [last]
            ],
            in: panel,
            preferredInitialFirstResponder: first
        )

        XCTAssertEqual(active.count, 2)
        XCTAssertTrue(active[0] === first)
        XCTAssertTrue(active[1] === last)
        assertClosedLoop(active)
        XCTAssertNil(hidden.nextKeyView)
        XCTAssertNil(disabled.nextKeyView)
        XCTAssertNil(hiddenChild.nextKeyView)
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(panel.initialFirstResponder === first)

        // Enabling a previously disabled control inserts it into the closed loop.
        disabled.isEnabled = true
        let updated = coordinator.apply(to: panel, preferredInitialFirstResponder: disabled)
        XCTAssertEqual(updated.count, 3)
        XCTAssertTrue(updated[0] === first)
        XCTAssertTrue(updated[1] === disabled)
        XCTAssertTrue(updated[2] === last)
        assertClosedLoop(updated)
        XCTAssertTrue(panel.initialFirstResponder === disabled)
    }

    func testCoordinatorWorksWithModalSheetWindowAndPlainNSWindow() {
        let window = ModalSheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        window.contentView = root
        let first = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let hidden = NSButton(title: "Hidden", target: nil, action: nil)
        hidden.isHidden = true
        let second = NSButton(title: "Done", target: nil, action: nil)
        for subview in [first, hidden, second] {
            root.addSubview(subview)
        }

        let coordinator = KeyViewLoopCoordinator()
        let active = coordinator.update(
            sections: [[first, hidden], [second]],
            in: window,
            preferredInitialFirstResponder: first
        )
        XCTAssertEqual(active.count, 2)
        assertClosedLoop(active)
        XCTAssertNil(hidden.nextKeyView)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === first)
    }

    func testSnippetEditorGuideToggleAddsAndRemovesGuideButtonsFromKeyLoop() throws {
        SnippetEditorGuideView.isDismissed = false
        let (panel, controller) = makeController(existing: nil, groups: [SnippetGroup(name: "General")])
        defer { panel.close() }

        let guideView = try XCTUnwrap(controller.guideView)
        XCTAssertFalse(guideView.isHidden)
        XCTAssertEqual(guideView.starterButtons.count, 4)

        let visibleLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(visibleLoop)
        XCTAssertTrue(visibleLoop.contains(where: { $0 === guideView.hideButton }))
        for starter in guideView.starterButtons {
            XCTAssertTrue(visibleLoop.contains(where: { $0 === starter }))
        }

        // Hiding the guide removes hideButton and all four starterButtons and clears nextKeyView.
        controller.toggleGuide()
        XCTAssertTrue(guideView.isHidden)
        let hiddenLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(hiddenLoop)
        XCTAssertFalse(hiddenLoop.contains(where: { $0 === guideView.hideButton }))
        XCTAssertNil(guideView.hideButton.nextKeyView)
        for starter in guideView.starterButtons {
            XCTAssertFalse(hiddenLoop.contains(where: { $0 === starter }))
            XCTAssertNil(starter.nextKeyView)
        }

        // Showing the guide again restores all five buttons to the closed loop.
        controller.toggleGuide()
        XCTAssertFalse(guideView.isHidden)
        let restoredLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(restoredLoop)
        XCTAssertTrue(restoredLoop.contains(where: { $0 === guideView.hideButton }))
        for starter in guideView.starterButtons {
            XCTAssertTrue(restoredLoop.contains(where: { $0 === starter }))
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testGroupEditorAppScopeConflictImportPreviewAndTemplateKeyViewLoops() throws {
        // 1. GroupEditorSheet: closed loop skips inactive customDelimitersField and includes it when Custom is active.
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work"),
            validate: { _ in nil },
            completion: { _ in }
        )
        let groupPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first
        )
        let groupViews = descendants(of: try XCTUnwrap(groupPanel.contentView))
        let groupStart = try XCTUnwrap(groupPanel.initialFirstResponder)
        let customPlaceholder = loc.s("groupeditor.delimiterSet.custom.placeholder")
        let customDelimitersField = try XCTUnwrap(
            groupViews.compactMap { $0 as? NSTextField }.first {
                $0.placeholderAttributedString?.string == customPlaceholder
            }
        )
        let initialGroupLoop = walkLoop(from: groupStart)
        assertClosedLoop(initialGroupLoop)
        XCTAssertFalse(groupPanel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(customDelimitersField.isHidden)
        XCTAssertFalse(initialGroupLoop.contains(where: { $0 === customDelimitersField }))
        XCTAssertNil(customDelimitersField.nextKeyView)

        let segmentedControls = groupViews.compactMap { $0 as? NSSegmentedControl }
        let modeControl = try XCTUnwrap(
            segmentedControls.first { $0.accessibilityLabel() == loc.s("ax.groupeditor.expansionMode") }
        )
        let delimiterControl = try XCTUnwrap(
            segmentedControls.first { $0.accessibilityLabel() == loc.s("ax.groupeditor.delimiterSet") }
        )
        modeControl.selectedSegment = 1
        _ = modeControl.sendAction(modeControl.action, to: modeControl.target)
        delimiterControl.selectedSegment = 2
        _ = delimiterControl.sendAction(delimiterControl.action, to: delimiterControl.target)

        let customGroupLoop = walkLoop(from: groupStart)
        assertClosedLoop(customGroupLoop)
        XCTAssertFalse(customDelimitersField.isHidden)
        XCTAssertTrue(customGroupLoop.contains(where: { $0 === customDelimitersField }))
        GroupEditorSheet.dismiss()

        // 2. SnippetAppScopeSheet: closed loop skips disabled Remove button.
        SnippetAppScopeSheet.present(from: nil, scope: .unscoped) { _ in }
        let appScopePanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AppScopeKeyablePanel }.first
        )
        let appScopeStart = try XCTUnwrap(appScopePanel.initialFirstResponder)
        let appScopeViews = descendants(of: try XCTUnwrap(appScopePanel.contentView))
        let removeButton = try XCTUnwrap(
            appScopeViews.compactMap { $0 as? NSButton }.first { $0.title == loc.s("appscope.remove") }
        )
        let appScopeLoop = walkLoop(from: appScopeStart)
        assertClosedLoop(appScopeLoop)
        XCTAssertFalse(appScopePanel.autorecalculatesKeyViewLoop)
        XCTAssertFalse(removeButton.isEnabled)
        XCTAssertFalse(appScopeLoop.contains(where: { $0 === removeButton }))
        XCTAssertNil(removeButton.nextKeyView)
        SnippetAppScopeSheet.dismiss()

        // 3. SnippetConflictResolverSheet: closed loop includes tableView and Done button.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-conflict-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        SnippetConflictResolverSheet.present(from: nil, store: store)
        let conflictWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first { $0.contentViewController is SnippetConflictResolverSheet }
        )
        let conflictStart = try XCTUnwrap(conflictWindow.initialFirstResponder)
        let conflictLoop = walkLoop(from: conflictStart)
        assertClosedLoop(conflictLoop)
        XCTAssertFalse(conflictWindow.autorecalculatesKeyViewLoop)
        XCTAssertEqual(conflictLoop.count, 2)
        SnippetConflictResolverSheet.dismiss()

        // 4. SnippetImportPreviewSheet: closed loop skips filter chips on Importable tab and adds them on Diagnostics tab.
        let yaml = """
        matches:
          - trigger: ":hi"
            replace: "Hello"
        """
        let sourceURL = tempDir.appendingPathComponent("import-loop.yml")
        try yaml.write(to: sourceURL, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: sourceURL)
        let previewSet = SnippetStore.previewImportAllModes(plan, against: [])
        SnippetImportPreviewSheet.present(from: nil, previewSet: previewSet, onConfirm: { _ in })
        let importWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first { $0.contentViewController is SnippetImportPreviewSheet }
        )
        let importStart = try XCTUnwrap(importWindow.initialFirstResponder)
        let importViews = descendants(of: try XCTUnwrap(importWindow.contentView))
        let importTab = try XCTUnwrap(importViews.compactMap { $0 as? NSSegmentedControl }.first)
        let importLoopImportable = walkLoop(from: importStart)
        assertClosedLoop(importLoopImportable)
        XCTAssertFalse(importWindow.autorecalculatesKeyViewLoop)

        importTab.selectedSegment = SnippetImportPreviewSheet.ActiveTab.diagnostics.rawValue
        _ = importTab.sendAction(importTab.action, to: importTab.target)
        let importLoopDiagnostics = walkLoop(from: importStart)
        assertClosedLoop(importLoopDiagnostics)
        XCTAssertGreaterThan(
            importLoopDiagnostics.count,
            importLoopImportable.count,
            "Switching to Diagnostics tab must include visible filter buttons in the key-view loop"
        )
        SnippetImportPreviewSheet.dismiss()

        // 5. SnippetTemplatePanel: closed loop includes tableView, Cancel, and Use buttons.
        SnippetTemplatePanel.present(from: nil) { _ in }
        let templatePanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SnippetTemplateKeyablePanel }.first
        )
        let templateStart = try XCTUnwrap(templatePanel.initialFirstResponder)
        let templateLoop = walkLoop(from: templateStart)
        assertClosedLoop(templateLoop)
        XCTAssertFalse(templatePanel.autorecalculatesKeyViewLoop)
        XCTAssertEqual(templateLoop.count, 3)
        SnippetTemplatePanel.dismiss()
    }

    // MARK: - SnippetEditorSheet key-view loop across states

    func testSnippetEditorKeyLoopCoversPlainMarkdownPreviewImageAndDynamicTags() throws {
        let group = SnippetGroup(name: "General")
        let (panel, controller) = makeController(existing: nil, groups: [group])
        defer { panel.close() }

        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(panel.initialFirstResponder === controller.titleField)
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Plain Text ON, caseModePopup in loop, empty body (listenButton disabled).
        let plainLoop = walkLoop(from: controller.titleField)
        XCTAssertEqual(plainLoop.count, controller.keyViewLoopCoordinator.activeViews.count)
        assertClosedLoop(plainLoop)
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.replacementView }))
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.markdownPreviewView }))
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.markdownPreviewToggle }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.caseModePopup }))
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.removeImageButton }))
        // A blank trigger has nothing to alias (search-only, e83f707a5), so the strip is collapsed.
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.aliasTokenField }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.appScopeChip }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.tagTokenField }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.macroButton }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.fillInButton }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.imageButton }))

        // Typing a trigger reveals the alias field, between the trigger field and the composer.
        controller.triggerField.stringValue = ":loop"
        controller.triggerDidChange()
        let triggeredLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(triggeredLoop)
        let triggerIdx = try XCTUnwrap(triggeredLoop.firstIndex(where: { $0 === controller.triggerField }))
        let aliasIdx = try XCTUnwrap(triggeredLoop.firstIndex(where: { $0 === controller.aliasTokenField }))
        let bodyIdx = try XCTUnwrap(triggeredLoop.firstIndex(where: { $0 === controller.replacementView }))
        XCTAssertLessThan(triggerIdx, aliasIdx)
        XCTAssertLessThan(aliasIdx, bodyIdx)

        // Toggle Plain Text OFF -> Markdown toolbar buttons and Preview toggle enter the loop before replacementView.
        controller.chipTapped(controller.plainChip)
        let markdownLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(markdownLoop)
        XCTAssertEqual(controller.markdownFormatButtons.count, 5)
        for button in controller.markdownFormatButtons {
            XCTAssertTrue(markdownLoop.contains(where: { $0 === button }))
        }
        let previewToggle = try XCTUnwrap(controller.markdownPreviewToggle)
        let firstMarkdownIdx = try XCTUnwrap(markdownLoop.firstIndex(where: { $0 === controller.markdownFormatButtons[0] }))
        let previewToggleIdx = try XCTUnwrap(markdownLoop.firstIndex(where: { $0 === previewToggle }))
        let replacementIdx = try XCTUnwrap(markdownLoop.firstIndex(where: { $0 === controller.replacementView }))
        XCTAssertLessThan(firstMarkdownIdx, previewToggleIdx)
        XCTAssertLessThan(previewToggleIdx, replacementIdx)

        // Activate Markdown preview -> markdownPreviewView replaces replacementView in the loop.
        controller.toggleMarkdownPreview(nil)
        let previewLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(previewLoop)
        XCTAssertFalse(previewLoop.contains(where: { $0 === controller.replacementView }))
        XCTAssertTrue(previewLoop.contains(where: { $0 === controller.markdownPreviewView }))

        // Dynamic tags: hand-typed tag token + AI tag suggestions enter in reading order before tagTokenField.
        XCTAssertTrue(controller.addTag("urgent"))
        XCTAssertEqual(controller.keptExistingTags, ["urgent"])

        controller.applyTagSuggestion(SnippetTagSuggester.Suggestion(tags: ["docs"], groupName: "General"))
        XCTAssertEqual(controller.suggestionChips.count, 2)
        let tagLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(tagLoop)
        let suggestionIdx = try XCTUnwrap(tagLoop.firstIndex(where: { $0 === controller.suggestionChips[0] }))
        let tagFieldIdx = try XCTUnwrap(tagLoop.firstIndex(where: { $0 === controller.tagTokenField }))
        XCTAssertLessThan(suggestionIdx, tagFieldIdx)

        // Clearing suggestions removes them cleanly from the loop.
        let removedSuggestion = controller.suggestionChips[0]
        controller.clearSuggestionChips()
        let clearedLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(clearedLoop)
        XCTAssertFalse(clearedLoop.contains(where: { $0 === removedSuggestion }))
        XCTAssertNil(removedSuggestion.nextKeyView)

        // Image attachment -> Remove Image enters the loop while composer controls leave.
        controller.attachedImagePath = "example.png"
        controller.updateImageUI()
        let imageLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(imageLoop)
        XCTAssertTrue(imageLoop.contains(where: { $0 === controller.removeImageButton }))
        XCTAssertFalse(imageLoop.contains(where: { $0 === controller.replacementView }))
        XCTAssertFalse(imageLoop.contains(where: { $0 === controller.markdownPreviewView }))
        XCTAssertFalse(imageLoop.contains(where: { $0 === controller.macroButton }))

        // Frame stays strictly locked at 520x690 throughout all transitions.
        panel.layoutIfNeeded()
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)
    }

    func testSnippetEditorReplacementViewTabPlaceholdersKeyLoopOptionTabAndIMEDeferral() throws {
        let group = SnippetGroup(name: "General")
        let (panel, controller) = makeController(existing: nil, groups: [group])
        defer { panel.close() }

        let replacementTextView: NSTextView = controller.replacementView
        XCTAssertTrue(replacementTextView is FormMultilineTextView)
        XCTAssertTrue(controller.replacementView.plainTabInsertsLiteralTab)
        XCTAssertTrue(panel.makeFirstResponder(controller.replacementView))

        let initialBody = "A __FIRST__ B __SECOND__"
        controller.replacementView.string = initialBody
        controller.lastTextLength = (initialBody as NSString).length
        let firstRange = (initialBody as NSString).range(of: "__FIRST__")
        let secondRange = (initialBody as NSString).range(of: "__SECOND__")
        controller.placeholderRanges = [firstRange, secondRange]
        controller.placeholderCursor = 0

        // Plain Tab selects the first pending macro placeholder without leaving the editor or inserting a tab.
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: controller.replacementView,
                modifierFlags: []
            )
        )
        XCTAssertEqual(controller.replacementView.selectedRange(), firstRange)
        XCTAssertEqual(controller.placeholderCursor, 1)
        XCTAssertTrue(panel.firstResponder === controller.replacementView)
        XCTAssertEqual(controller.replacementView.string, initialBody)

        // Active IME marked text takes precedence over placeholder stepping, key-view loop movement, and Option-Tab.
        let endLocation = (controller.replacementView.string as NSString).length
        controller.replacementView.setSelectedRange(NSRange(location: endLocation, length: 0))
        controller.replacementView.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(controller.replacementView.hasMarkedText())
        let markedBody = controller.replacementView.string

        XCTAssertFalse(
            controller.textView(
                controller.replacementView,
                doCommandBy: #selector(NSResponder.insertTab(_:))
            )
        )
        XCTAssertFalse(
            controller.textView(
                controller.replacementView,
                doCommandBy: #selector(NSResponder.insertBacktab(_:))
            )
        )
        XCTAssertFalse(
            controller.textView(
                controller.replacementView,
                doCommandBy: #selector(NSResponder.insertTabIgnoringFieldEditor(_:))
            )
        )
        XCTAssertEqual(controller.placeholderCursor, 1)
        XCTAssertTrue(panel.firstResponder === controller.replacementView)
        XCTAssertEqual(controller.replacementView.string, markedBody)

        controller.replacementView.unmarkText()
        XCTAssertFalse(controller.replacementView.hasMarkedText())

        // Option-Tab inserts a literal tab even while macro placeholders remain pending.
        let beforeOptionTab = controller.replacementView.string
        controller.replacementView.setSelectedRange(
            NSRange(location: (beforeOptionTab as NSString).length, length: 0)
        )
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTabIgnoringFieldEditor(_:)),
                in: controller.replacementView,
                modifierFlags: .option
            )
        )
        XCTAssertEqual(controller.replacementView.string, beforeOptionTab + "\t")
        XCTAssertEqual(controller.placeholderCursor, 1)
        XCTAssertTrue(panel.firstResponder === controller.replacementView)

        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: controller.replacementView,
                modifierFlags: .option
            )
        )
        XCTAssertEqual(controller.replacementView.string, beforeOptionTab + "\t\t")
        XCTAssertEqual(controller.placeholderCursor, 1)
        XCTAssertTrue(panel.firstResponder === controller.replacementView)

        // Plain Tab resumes stepping to the remaining placeholder span.
        let bodyBeforeSecondTab = controller.replacementView.string
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: controller.replacementView,
                modifierFlags: []
            )
        )
        XCTAssertEqual(controller.replacementView.selectedRange(), secondRange)
        XCTAssertEqual(controller.placeholderCursor, 2)
        XCTAssertTrue(panel.firstResponder === controller.replacementView)
        XCTAssertEqual(controller.replacementView.string, bodyBeforeSecondTab)

        // Once placeholders are exhausted, plain Tab inserts a literal tab and keeps focus in the editor.
        controller.replacementView.setSelectedRange(
            NSRange(location: (bodyBeforeSecondTab as NSString).length, length: 0)
        )
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: controller.replacementView,
                modifierFlags: []
            )
        )
        XCTAssertTrue(panel.firstResponder === controller.replacementView)
        XCTAssertEqual(controller.replacementView.string, bodyBeforeSecondTab + "\t")

        // Control-Tab moves focus forward along the key-view loop without inserting a tab.
        let bodyBeforeControlTab = controller.replacementView.string
        let expectedNext = try XCTUnwrap(controller.replacementView.nextValidKeyView)
        XCTAssertFalse(expectedNext === controller.replacementView)
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: controller.replacementView,
                modifierFlags: .control
            )
        )
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.focusedControl(in: panel) === expectedNext ||
                panel.firstResponder === expectedNext
        )
        XCTAssertEqual(controller.replacementView.string, bodyBeforeControlTab)

        // Shift-Tab moves focus backward along the key-view loop without inserting a tab.
        XCTAssertTrue(panel.makeFirstResponder(controller.replacementView))
        let expectedPrevious = try XCTUnwrap(controller.replacementView.previousValidKeyView)
        XCTAssertFalse(expectedPrevious === controller.replacementView)
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertBacktab(_:)),
                in: controller.replacementView,
                modifierFlags: .shift
            )
        )
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.focusedControl(in: panel) === expectedPrevious ||
                panel.firstResponder === expectedPrevious
        )
        XCTAssertEqual(controller.replacementView.string, bodyBeforeControlTab)
    }

    // MARK: - DevTypeFocusRing

    func testFocusRingGeometryNeverOverflowsBoundsAndAdaptsToIncreaseContrastAndAppearance() throws {
        let bounds = NSRect(x: 0, y: 0, width: 96, height: 24)
        for increaseContrast in [false, true] {
            let lineWidth = DevTypeFocusRing.lineWidth(increaseContrast: increaseContrast)
            let ringRect = DevTypeFocusRing.ringRect(for: bounds, lineWidth: lineWidth)
            let strokedOuter = ringRect.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2)
            XCTAssertGreaterThanOrEqual(strokedOuter.minX, bounds.minX - 0.001)
            XCTAssertGreaterThanOrEqual(strokedOuter.minY, bounds.minY - 0.001)
            XCTAssertLessThanOrEqual(strokedOuter.maxX, bounds.maxX + 0.001)
            XCTAssertLessThanOrEqual(strokedOuter.maxY, bounds.maxY + 0.001)
        }

        XCTAssertGreaterThan(
            DevTypeFocusRing.lineWidth(increaseContrast: true),
            DevTypeFocusRing.lineWidth(increaseContrast: false)
        )

        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let darkAppearance = try XCTUnwrap(NSAppearance(named: .darkAqua))

        var lightHC: NSColor?
        var darkHC: NSColor?
        lightAppearance.performAsCurrentDrawingAppearance {
            lightHC = DevTypeFocusRing.strokeColor(increaseContrast: true).usingColorSpace(.sRGB)
        }
        darkAppearance.performAsCurrentDrawingAppearance {
            darkHC = DevTypeFocusRing.strokeColor(increaseContrast: true).usingColorSpace(.sRGB)
        }
        XCTAssertNotEqual(lightHC, darkHC)
    }

    func testCustomControlsShowFocusRingWhenFirstResponderInKeyWindowAndClearOnResign() throws {
        let panel = makePanel()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
        panel.contentView = root
        defer { panel.close() }

        let toggleChip = ToggleChip(title: "Enabled", symbol: "power", isOn: true, help: "Help", target: nil, action: nil)
        let actionChip = ActionChip(title: "All Apps", symbol: "macwindow.on.rectangle", isActive: false, help: "Scope", target: nil, action: nil)
        let composerPill = ComposerPillButton(title: "Macros", symbol: "curlybraces", shortcut: nil, target: nil, action: nil)
        let markdownPreview = MarkdownPreviewToggleButton(title: "Preview", symbol: "eye", target: nil, action: nil)
        let tagField = FocusRingTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        tagField.isBordered = false
        tagField.drawsBackground = false
        tagField.focusRingType = .none

        let fallback = NSTextField(frame: NSRect(x: 0, y: 120, width: 100, height: 22))

        let controls: [(String, NSView, () -> Bool, Bool)] = [
            ("ToggleChip", toggleChip, { toggleChip.isShowingFocusRing }, true),
            ("ActionChip", actionChip, { actionChip.isShowingFocusRing }, true),
            ("ComposerPillButton", composerPill, { composerPill.isShowingFocusRing }, true),
            ("MarkdownPreviewToggleButton", markdownPreview, { markdownPreview.isShowingFocusRing }, true),
            ("FocusRingTextField", tagField, { tagField.isShowingFocusRing }, false)
        ]

        for (index, (_, control, _, _)) in controls.enumerated() {
            control.frame = NSRect(x: CGFloat(index) * 80, y: 20, width: 76, height: 24)
            root.addSubview(control)
        }
        root.addSubview(fallback)

        DevTypeFocusRing.fullKeyboardAccessOverride = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        for (name, control, isShowing, requiresFKA) in controls {
            XCTAssertTrue(panel.makeFirstResponder(control), "\(name) must accept first responder")
            XCTAssertTrue(isShowing(), "\(name) must show focus ring while first responder in key window")
            try renderIntoBitmap(control)

            // Resigning window key status hides the focus ring.
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertFalse(isShowing(), "\(name) must clear focus ring when window resigns key")

            // Becoming key again restores the focus ring.
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            XCTAssertTrue(isShowing(), "\(name) must restore focus ring when window becomes key")

            // Full Keyboard Access off hides focus ring on buttons/chips but keeps it on text field.
            DevTypeFocusRing.fullKeyboardAccessOverride = false
            XCTAssertEqual(isShowing(), !requiresFKA, "\(name) FKA behavior mismatch")
            DevTypeFocusRing.fullKeyboardAccessOverride = true

            // Resigning first responder clears the focus ring.
            XCTAssertTrue(panel.makeFirstResponder(fallback))
            XCTAssertFalse(isShowing(), "\(name) must clear focus ring after resigning first responder")
        }
    }

    // MARK: - ToggleChip & ActionChip accessibility semantics

    func testToggleChipExposesCheckboxRoleWithNumericValuesAndInertHelp() {
        let chip = ToggleChip(
            title: "Enabled",
            symbol: "power",
            isOn: true,
            help: "Toggle snippet",
            target: nil,
            action: nil
        )
        XCTAssertEqual(chip.accessibilityRole(), .checkBox)
        XCTAssertEqual(chip.accessibilityValue() as? Int, 1)
        XCTAssertTrue(chip.isEnabled)
        XCTAssertEqual(chip.accessibilityHelp(), "Toggle snippet")

        chip.isOn = false
        XCTAssertEqual(chip.accessibilityValue() as? Int, 0)

        // An inert chip must not read as a live unchecked box: VoiceOver says "not applicable"
        // (main's contract before #129), whatever the stored on/off value is.
        chip.isOn = true
        chip.inertReason = "Not applicable for punctuation triggers"
        XCTAssertFalse(chip.isEnabled)
        XCTAssertEqual(chip.accessibilityHelp(), "Not applicable for punctuation triggers")
        XCTAssertEqual(
            chip.accessibilityValue() as? String,
            LocalizationManager.shared.s("ax.notApplicable")
        )
        chip.isOn = false
        XCTAssertEqual(
            chip.accessibilityValue() as? String,
            LocalizationManager.shared.s("ax.notApplicable"),
            "toggling the stored value of an inert chip must not make it read as live"
        )

        chip.inertReason = nil
        XCTAssertTrue(chip.isEnabled)
        XCTAssertEqual(chip.accessibilityHelp(), "Toggle snippet")
        XCTAssertEqual(chip.accessibilityValue() as? Int, 0)
    }

    func testActionChipExposesButtonRoleWithNoCheckboxValueAndAtomicUpdate() {
        let chip = ActionChip(
            title: "All Apps",
            symbol: "macwindow.on.rectangle",
            isActive: false,
            help: "Choose app scope",
            target: nil,
            action: nil
        )
        XCTAssertEqual(chip.accessibilityRole(), .button)
        XCTAssertEqual(chip.accessibilityLabel(), "All Apps")
        XCTAssertNil(chip.accessibilityValue())
        XCTAssertFalse(chip.isActive)
        let initialWidth = chip.intrinsicContentSize.width

        chip.update(title: "Only in 3 apps (Xcode, Terminal, Safari)", isActive: true)
        XCTAssertEqual(chip.title, "Only in 3 apps (Xcode, Terminal, Safari)")
        XCTAssertEqual(chip.accessibilityLabel(), "Only in 3 apps (Xcode, Terminal, Safari)")
        XCTAssertNil(chip.accessibilityValue())
        XCTAssertTrue(chip.isActive)
        XCTAssertGreaterThan(chip.intrinsicContentSize.width, initialWidth)
    }

    func testActionChipSupportsCustomAccessibilityLabelAndSuppressesNonColorCheckmark() {
        let defaultChip = ActionChip(
            title: "Scoped",
            symbol: "macwindow.on.rectangle",
            isActive: true,
            help: "Choose app scope",
            target: nil,
            action: nil
        )
        let removableChip = ActionChip(
            title: ":sig",
            symbol: "xmark.circle",
            isActive: true,
            help: "Click to remove",
            accessibilityLabel: "Remove trigger alias :sig",
            showsActiveCheckmark: false,
            target: nil,
            action: nil
        )

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(differentiateWithoutColor: true))

        XCTAssertEqual(removableChip.accessibilityRole(), .button)
        XCTAssertEqual(removableChip.accessibilityLabel(), "Remove trigger alias :sig")
        XCTAssertNil(removableChip.accessibilityValue())
        XCTAssertTrue(defaultChip.isShowingNonColorIndicator)
        XCTAssertFalse(removableChip.isShowingNonColorIndicator)
    }

    /// Ported onto `aliasTokenField` (#465 replaces alias chips with tokens). The chip-to-chip
    /// focus-transfer steps have no counterpart: tokens are not separate key views.
    func testRemovingAliasTokenDoesNotStealFocusFromAnotherField() {
        let target = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":one", ":two", ":three"],
            replacementText: "Best regards"
        )
        let group = SnippetGroup(name: "General", snippets: [target])
        let (panel, controller) = makeController(existing: target, groups: [group])
        defer { panel.close() }

        // Pointer removal while another field owns focus must not steal focus.
        XCTAssertTrue(panel.makeFirstResponder(controller.titleField))
        controller.addTriggerAlias(":four")
        XCTAssertEqual(controller.currentTriggerAliases.count, 4)
        controller.removeTriggerAlias(at: 3)
        XCTAssertEqual(controller.currentTriggerAliases, [":one", ":two", ":three"])
        XCTAssertTrue(ModalSheetKeyboardPolicy.focusedControl(in: panel) === controller.titleField)

        controller.removeTriggerAlias(at: 0)
        XCTAssertEqual(controller.currentTriggerAliases, [":two", ":three"])
        XCTAssertTrue(ModalSheetKeyboardPolicy.focusedControl(in: panel) === controller.titleField)
    }

    func testConflictResolverKeyLoopIncludesRowActionsInlineRenameAndBusyGuard() throws {
        // Duplicates only have a winner while the runtime picker is off.
        let previousPicker = EventTapEngine.isTriggerConflictPickerEnabled
        EventTapEngine.isTriggerConflictPickerEnabled = false
        defer { EventTapEngine.isTriggerConflictPickerEnabled = previousPicker }
        let previousDetection = SnippetStore.isConflictDetectionEnabled
        SnippetStore.isConflictDetectionEnabled = true
        defer { SnippetStore.isConflictDetectionEnabled = previousDetection }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-conflict-populated-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let winnerSnippet = SnippetModel(title: "Winner Snippet", triggerKeyword: ":dup", replacementText: "One")
        let shadowedSnippet = SnippetModel(title: "Shadowed Snippet", triggerKeyword: ":dup", replacementText: "Two")
        let emptySnippet = SnippetModel(title: "Empty Trigger Snippet", triggerKeyword: "", replacementText: "Three")
        XCTAssertTrue(store.saveGroups([
            SnippetGroup(name: "General", snippets: [winnerSnippet, shadowedSnippet, emptySnippet])
        ]).didSave)

        SnippetConflictResolverSheet.present(from: nil, store: store)
        defer { SnippetConflictResolverSheet.dismiss() }

        let conflictWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first {
                $0.contentViewController is SnippetConflictResolverSheet
            }
        )
        let controller = try XCTUnwrap(conflictWindow.contentViewController as? SnippetConflictResolverSheet)
        let contentView = try XCTUnwrap(conflictWindow.contentView)
        contentView.layoutSubtreeIfNeeded()
        conflictWindow.layoutIfNeeded()
        controller.rebuildKeyViewLoop(in: conflictWindow)

        let conflictStart = try XCTUnwrap(conflictWindow.initialFirstResponder)
        let initialViews = descendants(of: contentView)
        let renameButton = try XCTUnwrap(
            initialViews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.rename", "Winner Snippet")
            }
        )
        let editButton = try XCTUnwrap(
            initialViews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.edit", "Winner Snippet")
            }
        )
        let disableButton = try XCTUnwrap(
            initialViews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.disable", "Winner Snippet")
            }
        )
        let deleteButton = try XCTUnwrap(
            initialViews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.delete", "Winner Snippet")
            }
        )

        let populatedLoop = walkLoop(from: conflictStart)
        assertClosedLoop(populatedLoop)
        XCTAssertFalse(conflictWindow.autorecalculatesKeyViewLoop)
        XCTAssertTrue(populatedLoop.contains(where: { $0 === renameButton }))
        XCTAssertTrue(populatedLoop.contains(where: { $0 === editButton }))
        XCTAssertTrue(populatedLoop.contains(where: { $0 === disableButton }))
        XCTAssertTrue(populatedLoop.contains(where: { $0 === deleteButton }))

        // Winner, shadowed, and unusable status badges and container accessibility labels are surfaced.
        let badgeTexts = Set(initialViews.compactMap { ($0 as? NSTextField)?.stringValue })
        XCTAssertTrue(badgeTexts.contains(loc.s("conflict.resolver.badge.winner")))
        XCTAssertTrue(badgeTexts.contains(loc.s("conflict.resolver.badge.shadowed")))
        XCTAssertTrue(badgeTexts.contains(loc.s("conflict.resolver.badge.unusable")))

        let groupLabels = initialViews
            .filter { $0.accessibilityRole() == .group }
            .compactMap { $0.accessibilityLabel() }
        XCTAssertTrue(groupLabels.contains { $0.contains(loc.s("conflict.resolver.badge.winner")) })
        XCTAssertTrue(groupLabels.contains { $0.contains(loc.s("conflict.resolver.badge.shadowed")) })
        XCTAssertTrue(groupLabels.contains { $0.contains(loc.s("conflict.resolver.badge.unusable")) })

        // Expanding inline rename adds triggerField and cancelButton; saveButton joins once valid.
        _ = renameButton.sendAction(renameButton.action, to: renameButton.target)
        contentView.layoutSubtreeIfNeeded()
        conflictWindow.layoutIfNeeded()

        let expandedViews = descendants(of: contentView)
        let triggerField = try XCTUnwrap(
            expandedViews.compactMap { $0 as? NSTextField }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.renameField", "Winner Snippet")
            }
        )
        let saveButton = try XCTUnwrap(
            expandedViews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.saveRename", "Winner Snippet")
            }
        )
        let cancelButton = try XCTUnwrap(
            expandedViews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.cancelRename", "Winner Snippet")
            }
        )
        let activeEditButton = try XCTUnwrap(
            expandedViews.compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == loc.s("conflict.resolver.ax.edit", "Winner Snippet")
            }
        )

        let expandedLoop = walkLoop(from: conflictStart)
        assertClosedLoop(expandedLoop)
        XCTAssertTrue(expandedLoop.contains(where: { $0 === triggerField }))
        XCTAssertTrue(expandedLoop.contains(where: { $0 === cancelButton }))
        XCTAssertFalse(saveButton.isEnabled)
        XCTAssertFalse(expandedLoop.contains(where: { $0 === saveButton }))

        triggerField.stringValue = ":unique"
        triggerField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: triggerField)
        )
        let validRenameLoop = walkLoop(from: conflictStart)
        assertClosedLoop(validRenameLoop)
        XCTAssertTrue(saveButton.isEnabled)
        XCTAssertTrue(validRenameLoop.contains(where: { $0 === saveButton }))

        // Busy state disables row and inline rename controls and removes them from the key-view loop.
        controller.setResolving(true)
        XCTAssertTrue(controller.isResolving)
        XCTAssertFalse(activeEditButton.isEnabled)
        XCTAssertFalse(triggerField.isEnabled)
        XCTAssertFalse(saveButton.isEnabled)
        XCTAssertFalse(cancelButton.isEnabled)

        let busyLoop = walkLoop(from: conflictStart)
        assertClosedLoop(busyLoop)
        XCTAssertEqual(busyLoop.count, 2)
        XCTAssertFalse(busyLoop.contains(where: { $0 === activeEditButton }))
        XCTAssertFalse(busyLoop.contains(where: { $0 === triggerField }))
        XCTAssertNil(triggerField.nextKeyView)

        controller.setResolving(false)
        XCTAssertFalse(controller.isResolving)
        XCTAssertTrue(activeEditButton.isEnabled)
        XCTAssertTrue(triggerField.isEnabled)
        XCTAssertTrue(saveButton.isEnabled)
        XCTAssertTrue(cancelButton.isEnabled)

        let resumedLoop = walkLoop(from: conflictStart)
        assertClosedLoop(resumedLoop)
        XCTAssertTrue(resumedLoop.contains(where: { $0 === activeEditButton }))
        XCTAssertTrue(resumedLoop.contains(where: { $0 === triggerField }))
        XCTAssertTrue(resumedLoop.contains(where: { $0 === saveButton }))
    }

    func testConflictResolverRowCallbacksCoalesceIntoOneKeyViewLoopRebuild() throws {
        let previousDetection = SnippetStore.isConflictDetectionEnabled
        SnippetStore.isConflictDetectionEnabled = true
        defer { SnippetStore.isConflictDetectionEnabled = previousDetection }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-conflict-coalesce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        var snippets: [SnippetModel] = []
        for index in 0..<40 {
            snippets.append(SnippetModel(title: "A\(index)", triggerKeyword: ":dup\(index)", replacementText: "one"))
            snippets.append(SnippetModel(title: "B\(index)", triggerKeyword: ":dup\(index)", replacementText: "two"))
        }
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "General", snippets: snippets)]).didSave)

        let controller = SnippetConflictResolverSheet(store: store)
        _ = controller.view
        let rowCount = controller.numberOfRows(in: controller.tableView)
        XCTAssertGreaterThanOrEqual(rowCount, 40)

        // A reloadData pass delivers one didAdd/didRemove per visible row; each used to rebuild
        // the whole loop (O(n^2)). They must coalesce into a single rebuild per runloop pass.
        let before = controller.keyViewLoopRebuildCount
        for row in 0..<rowCount {
            controller.tableView(controller.tableView, didRemove: NSTableRowView(), forRow: row)
            controller.tableView(controller.tableView, didAdd: NSTableRowView(), forRow: row)
        }
        XCTAssertEqual(controller.keyViewLoopRebuildCount, before, "row callbacks must not rebuild synchronously")

        let deadline = Date().addingTimeInterval(5)
        while controller.keyViewLoopRebuildCount == before, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(controller.keyViewLoopRebuildCount, before + 1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(controller.keyViewLoopRebuildCount, before + 1, "exactly one coalesced rebuild")

        // An explicit rebuild before the deferred one runs satisfies it.
        controller.tableView(controller.tableView, didAdd: NSTableRowView(), forRow: 0)
        _ = controller.rebuildKeyViewLoop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(controller.keyViewLoopRebuildCount, before + 2)
    }

    // MARK: - Pending tag blur, save, validation, and dirty-state tracking

    func testPendingTagFlushesOnBlurAndClearsDuplicateAsNoOp() throws {
        let existing = SnippetModel(
            title: "Greeting",
            triggerKeyword: ":hi",
            replacementText: "Hello",
            tags: ["work"]
        )
        let group = SnippetGroup(name: "General", snippets: [existing])
        var announcements: [String] = []
        let panel = makePanel()
        defer { panel.close() }
        let controller = SnippetEditorController(
            existing: existing,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            announcement: { announcements.append($0) },
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        XCTAssertTrue(controller.tagTokenField.delegate === controller)
        XCTAssertFalse(controller.hasUnsavedChanges)

        // Whitespace-only text does not mark dirty or create a tag on blur.
        try typeUncommitted("   ", into: controller.tagTokenField, in: panel)
        XCTAssertFalse(controller.hasUnsavedChanges)
        XCTAssertTrue(panel.makeFirstResponder(controller.titleField))
        XCTAssertEqual(controller.keptExistingTags, ["work"])
        XCTAssertTrue(announcements.isEmpty)

        // Typing a valid tag marks dirty; blurring commits it as a token and clears the editor text.
        try typeUncommitted("Urgent", into: controller.tagTokenField, in: panel)
        XCTAssertTrue(controller.hasUnsavedChanges)
        XCTAssertTrue(panel.makeFirstResponder(controller.titleField))
        XCTAssertEqual(controller.keptExistingTags, ["work", "urgent"])
        XCTAssertTrue(controller.tagTokenField.uncommittedEditorText.isEmpty)
        XCTAssertTrue(announcements.isEmpty)

        let loop = walkLoop(from: controller.titleField)
        assertClosedLoop(loop)
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Exact duplicate of an already kept tag is a no-op that clears the editor text on blur.
        try typeUncommitted("WORK", into: controller.tagTokenField, in: panel)
        XCTAssertTrue(panel.makeFirstResponder(controller.titleField))
        XCTAssertEqual(controller.keptExistingTags, ["work", "urgent"])
        XCTAssertTrue(controller.tagTokenField.uncommittedEditorText.isEmpty)
        XCTAssertTrue(announcements.isEmpty)
    }

    func testPendingTagPersistsOnSaveAndCommandReturnWithoutPressingReturn() throws {
        let group = SnippetGroup(name: "General")

        // 1. Save button path.
        let saveButtonExpectation = expectation(description: "Save button persists pending tag")
        var persistedFromButton: SnippetModel?
        let buttonPanel = makePanel()
        defer { buttonPanel.close() }
        let buttonController = SnippetEditorController(
            existing: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            announcement: { _ in },
            persist: { snippet, _ in
                persistedFromButton = snippet
                saveButtonExpectation.fulfill()
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        buttonPanel.contentView = buttonController.view
        buttonPanel.layoutIfNeeded()
        buttonController.triggerField.stringValue = ":tagbtn"
        buttonController.replacementView.string = "Hello"
        buttonController.triggerDidChange()
        try typeUncommitted("release", into: buttonController.tagTokenField, in: buttonPanel)
        buttonController.saveTapped()

        wait(for: [saveButtonExpectation], timeout: 2.0)
        XCTAssertEqual(persistedFromButton?.tags, ["release"])
        XCTAssertTrue(buttonController.tagTokenField.uncommittedEditorText.isEmpty)

        // 2. Command-Return path via EditorKeyablePanel.
        let cmdReturnExpectation = expectation(description: "Command-Return persists pending tag")
        var persistedFromShortcut: SnippetModel?
        let panel = EditorKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.keyboardPolicy = .form
        defer { panel.close() }
        let shortcutController = SnippetEditorController(
            existing: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            announcement: { _ in },
            persist: { snippet, _ in
                persistedFromShortcut = snippet
                cmdReturnExpectation.fulfill()
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        panel.contentView = shortcutController.view
        panel.layoutIfNeeded()
        panel.saveHandler = { [weak shortcutController] in
            shortcutController?.saveFromKeyboard()
        }
        shortcutController.triggerField.stringValue = ":tagcmd"
        shortcutController.replacementView.string = "World"
        shortcutController.triggerDidChange()
        try typeUncommitted("shortcuts", into: shortcutController.tagTokenField, in: panel)

        let cmdReturnEvent = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            )
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturnEvent))

        wait(for: [cmdReturnExpectation], timeout: 2.0)
        XCTAssertEqual(persistedFromShortcut?.tags, ["shortcuts"])
        XCTAssertTrue(shortcutController.tagTokenField.uncommittedEditorText.isEmpty)
    }

    /// Ported onto `tagTokenField`. Comma now tokenizes tags (#465), so the delimiter-bearing case
    /// uses `;`. Pending text only exists while the field is being edited, so "Save moves focus
    /// back to the field" becomes "Save keeps focus in the field".
    func testInvalidPendingTagBlocksSaveKeepsTextFocusesFieldAndAnnouncesRejection() throws {
        let existing = SnippetModel(
            title: "Greeting",
            triggerKeyword: ":hi",
            replacementText: "Hello",
            tags: ["work"]
        )
        let group = SnippetGroup(name: "General", snippets: [existing])
        var announcements: [String] = []
        var persistCount = 0
        let panel = makePanel()
        defer { panel.close() }
        let controller = SnippetEditorController(
            existing: existing,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            announcement: { announcements.append($0) },
            persist: { _, _ in
                persistCount += 1
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)

        // Delimiter-bearing pending tag blocks Save, keeps text, keeps focus, shows inline error, and announces rejection.
        try typeUncommitted("bad;tag", into: controller.tagTokenField, in: panel)
        controller.saveTapped()
        XCTAssertEqual(persistCount, 0)
        XCTAssertFalse(controller.formState.isSaving)
        XCTAssertTrue(controller.tagTokenField.uncommittedEditorText.contains("bad;tag"))
        let punctuationError = loc.s("editor.error.tag.forbiddenPunctuation")
        XCTAssertEqual(announcements.last, punctuationError)
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.tagErrorLabel.stringValue, punctuationError)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertTrue(
            isEditing(controller.tagTokenField, in: panel),
            "Invalid pending tag on Save must keep focus in tagTokenField"
        )

        // Overlong pending tag also blocks Save, keeps text, shows inline error, and announces rejection.
        announcements.removeAll()
        let overlongTag = String(repeating: "t", count: SnippetTagSuggester.maximumTagLength + 1)
        let editor = try XCTUnwrap(controller.tagTokenField.currentEditor())
        let pending = controller.tagTokenField.uncommittedEditorText as NSString
        editor.replaceCharacters(
            in: NSRange(location: (editor.string as NSString).length - pending.length, length: pending.length),
            with: overlongTag
        )
        controller.saveTapped()
        XCTAssertEqual(persistCount, 0)
        XCTAssertTrue(controller.tagTokenField.uncommittedEditorText.contains(overlongTag))
        let tooLongError = loc.s("editor.error.tag.tooLong", SnippetTagSuggester.maximumTagLength)
        XCTAssertEqual(announcements.last, tooLongError)
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.tagErrorLabel.stringValue, tooLongError)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertTrue(isEditing(controller.tagTokenField, in: panel))

        // Exact duplicate of an already kept tag clears the pending text and allows Save.
        let savedExpectation = expectation(description: "Duplicate pending tag does not block save")
        let dupPanel = makePanel()
        defer { dupPanel.close() }
        let dupController = SnippetEditorController(
            existing: existing,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            announcement: { _ in },
            persist: { snippet, _ in
                XCTAssertEqual(snippet.tags, ["work"])
                savedExpectation.fulfill()
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        dupPanel.contentView = dupController.view
        dupPanel.layoutIfNeeded()
        try typeUncommitted("work", into: dupController.tagTokenField, in: dupPanel)
        dupController.saveTapped()
        wait(for: [savedExpectation], timeout: 2.0)
        XCTAssertTrue(dupController.tagTokenField.uncommittedEditorText.isEmpty)
    }

    func testInvalidTagAllowsBlurShowsInlineErrorRoutesFocusOnSaveAndClearsOnEdit() throws {
        let existing = SnippetModel(
            title: "Greeting",
            triggerKeyword: ":hi",
            replacementText: "Hello",
            tags: ["work"]
        )
        let group = SnippetGroup(name: "General", snippets: [existing])
        var announcements: [String] = []
        var persistCount = 0
        let panel = makePanel()
        defer { panel.close() }
        let controller = SnippetEditorController(
            existing: existing,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            announcement: { announcements.append($0) },
            persist: { _, _ in
                persistCount += 1
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        panel.layoutIfNeeded()

        try typeUncommitted("bad;tag", into: controller.tagTokenField, in: panel)
        let editor = try XCTUnwrap(controller.tagTokenField.currentEditor())
        XCTAssertTrue(
            controller.control(controller.tagTokenField, textShouldEndEditing: editor),
            "Blurring tagTokenField with an invalid tag must not trap focus"
        )

        // Leaving tagTokenField to titleField succeeds and surfaces the inline error + border tint.
        XCTAssertTrue(panel.makeFirstResponder(controller.titleField))
        XCTAssertTrue(isEditing(controller.titleField, in: panel))
        XCTAssertTrue(controller.tagTokenField.committedTokens.contains("bad;tag"))
        let expectedError = loc.s("editor.error.tag.forbiddenPunctuation")
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertEqual(controller.tagErrorLabel.stringValue, expectedError)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertGreaterThan(controller.tagErrorHeightConstraint?.constant ?? 0, 0)

        // Scroll the form back to the top, away from tagTokenField, then attempt Save from titleField.
        controller.sheetScroll?.bodyView.scroll(.zero)
        announcements.removeAll()
        controller.saveTapped()

        XCTAssertEqual(persistCount, 0)
        XCTAssertFalse(controller.formState.isSaving)
        XCTAssertTrue(
            isEditing(controller.tagTokenField, in: panel),
            "Save blocked by a committed invalid tag must route focus back to tagTokenField"
        )
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, false)
        XCTAssertTrue(controller.tagTokenField.isInvalid)
        XCTAssertEqual(announcements.last, expectedError)

        // Editing tagTokenField clears the inline error and border tint.
        controller.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: controller.tagTokenField)
        )
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, true)
        XCTAssertTrue(controller.tagErrorLabel.stringValue.isEmpty)
        XCTAssertFalse(controller.tagTokenField.isInvalid)
        XCTAssertEqual(controller.tagErrorHeightConstraint?.constant, 0)

        // Deleting all tokens and ending editing keeps the error collapsed without altering panel height.
        controller.tagTokenField.objectValue = []
        controller.normalizeCommittedTagTokens()
        XCTAssertEqual(controller.tagErrorStrip?.isHidden, true)
        XCTAssertFalse(controller.tagTokenField.isInvalid)
        XCTAssertEqual(controller.tagErrorHeightConstraint?.constant, 0)
        XCTAssertEqual(panel.contentLayoutRect.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)
    }
}
