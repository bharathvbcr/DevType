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
    }

    override func tearDown() {
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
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

    // MARK: - SnippetEditorSheet key-view loop across states

    func testSnippetEditorKeyLoopCoversPlainMarkdownPreviewImageAndDynamicTags() throws {
        let group = SnippetGroup(name: "General")
        let (panel, controller) = makeController(existing: nil, groups: [group])
        defer { panel.close() }

        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(panel.initialFirstResponder === controller.titleField)
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Plain Text ON, Case Sensitive ON (propagateCaseChip hidden), empty body (listenButton disabled).
        let plainLoop = walkLoop(from: controller.titleField)
        XCTAssertEqual(plainLoop.count, controller.keyViewLoopCoordinator.activeViews.count)
        assertClosedLoop(plainLoop)
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.replacementView }))
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.markdownPreviewView }))
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.markdownPreviewToggle }))
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.propagateCaseChip }))
        XCTAssertFalse(plainLoop.contains(where: { $0 === controller.removeImageButton }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.appScopeChip }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.newTagField }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.macroButton }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.fillInButton }))
        XCTAssertTrue(plainLoop.contains(where: { $0 === controller.imageButton }))

        // Toggle Case Sensitive OFF -> propagateCaseChip enters the loop.
        controller.chipTapped(controller.caseChip)
        let caseLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(caseLoop)
        XCTAssertTrue(caseLoop.contains(where: { $0 === controller.propagateCaseChip }))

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

        // Dynamic tags: hand-typed tag + AI tag suggestions enter in reading order before newTagField.
        controller.newTagField.stringValue = "urgent"
        controller.newTagEntered()
        XCTAssertEqual(controller.existingTagChips.count, 1)
        let typedChip = controller.existingTagChips[0]

        controller.applyTagSuggestion(SnippetTagSuggester.Suggestion(tags: ["docs"], groupName: "General"))
        XCTAssertEqual(controller.suggestionChips.count, 2)
        let tagLoop = walkLoop(from: controller.titleField)
        assertClosedLoop(tagLoop)
        let typedIdx = try XCTUnwrap(tagLoop.firstIndex(where: { $0 === typedChip }))
        let suggestionIdx = try XCTUnwrap(tagLoop.firstIndex(where: { $0 === controller.suggestionChips[0] }))
        let newTagIdx = try XCTUnwrap(tagLoop.firstIndex(where: { $0 === controller.newTagField }))
        XCTAssertLessThan(typedIdx, newTagIdx)
        XCTAssertLessThan(suggestionIdx, newTagIdx)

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
        let markdownIcon = MarkdownIconButton(symbol: "bold", title: "Bold", target: nil, action: nil)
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
            ("MarkdownIconButton", markdownIcon, { markdownIcon.isShowingFocusRing }, true),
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
}
