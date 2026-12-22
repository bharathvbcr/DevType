import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ModalSheetCoordinatorTests: XCTestCase {
    private final class MarkedTextStubView: NSTextView {
        var simulatedHasMarkedText = false

        override func hasMarkedText() -> Bool {
            simulatedHasMarkedText
        }
    }

    /// The focused view, resolving a field editor to its owning control. Unlike
    /// `ModalSheetKeyboardPolicy.focusedControl(in:)` (NSControl only) this also reports a
    /// focused multi-line `NSTextView` such as the snippet replacement editor.
    private func focusedView(in window: NSWindow) -> NSView? {
        if let textView = window.firstResponder as? NSTextView,
           textView.isFieldEditor,
           let owner = textView.delegate as? NSView {
            return owner
        }
        return window.firstResponder as? NSView
    }

    /// The sheet key loop's next (or previous) stop from `view`: the first view along the
    /// `nextKeyView` / `previousKeyView` chain that is a visible, enabled control or text view.
    /// Unlike AppKit's `nextValidKeyView`, this does not depend on the host's Full Keyboard Access
    /// setting, which decides whether buttons are valid key views at all.
    private func keyLoopStop(from view: NSView, forward: Bool) -> NSView? {
        var visited = Set<ObjectIdentifier>([ObjectIdentifier(view)])
        var candidate = forward ? view.nextKeyView : view.previousKeyView
        while let current = candidate, visited.insert(ObjectIdentifier(current)).inserted {
            let focusable = (current is NSControl || current is NSTextView)
                && !current.isHiddenOrHasHiddenAncestor
                && (current as? NSControl)?.isEnabled != false
            if focusable { return current }
            candidate = forward ? current.nextKeyView : current.previousKeyView
        }
        return nil
    }

    /// Where Tab / Shift-Tab from `view` must put focus on this host: the key loop's stop when the
    /// host lets it take focus (buttons only can with Full Keyboard Access on), otherwise where
    /// AppKit's own key-view selection goes (`nextValidKeyView`, or `view` itself when the loop has
    /// no other valid key view). Call before the Tab command, while `view` is focused.
    private func expectedTabFocus(from view: NSView, stop: NSView, forward: Bool) -> NSView {
        if stop.canBecomeKeyView { return stop }
        return (forward ? view.nextValidKeyView : view.previousValidKeyView) ?? view
    }

    private final class MarkedTextFormView: FormMultilineTextView {
        var simulatedHasMarkedText = false

        override func hasMarkedText() -> Bool {
            simulatedHasMarkedText
        }
    }

    private final class DirtyProbeController: ModalSheetDirtyStateChecking {
        var hasUnsavedChanges: Bool

        init(hasUnsavedChanges: Bool) {
            self.hasUnsavedChanges = hasUnsavedChanges
        }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        FillInBuilderSheet.dismiss()
        AISandboxSheet.dismiss()
        SnippetAppScopeSheet.dismiss()
        GroupEditorSheet.dismiss()
        SnippetEditorSheet.dismiss()
        SecretEditorSheet.dismiss()
        MacroPalettePanel.dismiss()
        SnippetConflictResolverSheet.dismiss()
        SnippetImportPreviewSheet.dismiss()
        SnippetTemplatePanel.dismiss()
        VaultRecoverySheet.dismiss()
        super.tearDown()
    }

    private func keyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func makeHostWindow(withFocusView focusView: NSView) -> NSWindow {
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        focusView.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        host.contentView?.addSubview(focusView)
        host.makeKeyAndOrderFront(nil)
        host.makeFirstResponder(focusView)
        return host
    }

    private func makeImportPreview() throws -> SnippetStore.ImportPreviewSet {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-import-preview-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let yaml = """
        matches:
          - trigger: ":hello"
            replace: "Hello world"
        """
        let source = dir.appendingPathComponent("sample.yml")
        try yaml.write(to: source, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: source)
        return SnippetStore.previewImportAllModes(plan, against: [])
    }

    // MARK: - ModalSheetKeyboardPolicy unit tests

    func testPolicyDefersReturnAndEscapeDuringIMEMarkedTextComposition() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let textView = MarkedTextStubView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        textView.isEditable = true
        textView.string = "nihon"
        textView.simulatedHasMarkedText = true
        panel.contentView = textView
        panel.makeFirstResponder(textView)

        var submitCount = 0
        var cancelCount = 0
        let handlers = ModalSheetKeyboardHandlers(
            submit: { submitCount += 1 },
            cancel: { cancelCount += 1 }
        )

        let plainReturn = try keyEvent(keyCode: 36, characters: "\r")
        let keypadEnter = try keyEvent(keyCode: 76, characters: "\r")
        let commandReturn = try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)
        let escape = try keyEvent(keyCode: 53, characters: "\u{1b}")

        XCTAssertEqual(
            ModalSheetKeyboardPolicy.form.resolveKeyEquivalent(plainReturn, in: panel, handlers: handlers),
            .deferToTextInput
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.form.resolveKeyEquivalent(keypadEnter, in: panel, handlers: handlers),
            .deferToTextInput
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.form.resolveKeyEquivalent(commandReturn, in: panel, handlers: handlers),
            .deferToTextInput
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.form.resolveKeyEquivalent(escape, in: panel, handlers: handlers),
            .deferToTextInput
        )
        XCTAssertEqual(submitCount, 0)
        XCTAssertEqual(cancelCount, 0)
        XCTAssertEqual(textView.string, "nihon", "IME Return must not insert a newline directly")

        var paletteMoves: [Int] = []
        var paletteCommits = 0
        var paletteCancels = 0
        let actions = ModalSheetPaletteActions(
            moveSelection: { paletteMoves.append($0) },
            commit: { paletteCommits += 1 },
            cancel: { paletteCancels += 1 }
        )
        for selector in [
            #selector(NSResponder.moveUp(_:)),
            #selector(NSResponder.moveDown(_:)),
            #selector(NSResponder.insertNewline(_:)),
            #selector(NSResponder.cancelOperation(_:))
        ] {
            XCTAssertFalse(
                ModalSheetKeyboardPolicy.palette.dispatchPaletteCommand(selector, in: textView, actions: actions),
                "Palette commands must not interrupt active IME marked text"
            )
        }
        XCTAssertTrue(paletteMoves.isEmpty)
        XCTAssertEqual(paletteCommits, 0)
        XCTAssertEqual(paletteCancels, 0)

        textView.simulatedHasMarkedText = false
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.palette.dispatchPaletteCommand(
                #selector(NSResponder.moveDown(_:)),
                in: textView,
                actions: actions
            )
        )
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.palette.dispatchPaletteCommand(
                #selector(NSResponder.insertNewline(_:)),
                in: textView,
                actions: actions
            )
        )
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.palette.dispatchPaletteCommand(
                #selector(NSResponder.cancelOperation(_:)),
                in: textView,
                actions: actions
            )
        )
        XCTAssertEqual(paletteMoves, [1])
        XCTAssertEqual(paletteCommits, 1)
        XCTAssertEqual(paletteCancels, 1)
    }

    func testPolicyIgnoresKeyEquivalentsTargetedAtOtherWindows() throws {
        let targetPanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        otherWindow.isReleasedWhenClosed = false
        otherWindow.orderFront(nil)
        defer { otherWindow.close() }

        var triggered = false
        let handlers = ModalSheetKeyboardHandlers(
            submit: { triggered = true },
            cancel: { triggered = true }
        )

        let otherReturn = try keyEvent(keyCode: 36, characters: "\r", windowNumber: otherWindow.windowNumber)
        let otherEscape = try keyEvent(keyCode: 53, characters: "\u{1b}", windowNumber: otherWindow.windowNumber)

        XCTAssertEqual(
            ModalSheetKeyboardPolicy.palette.resolveKeyEquivalent(otherReturn, in: targetPanel, handlers: handlers),
            .passthrough
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.palette.resolveKeyEquivalent(otherEscape, in: targetPanel, handlers: handlers),
            .passthrough
        )
        XCTAssertFalse(triggered)
    }

    func testPolicyRoutesPlainReturnInMultilineTextViewToNewlineAndCommandReturnToSubmit() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        textView.isEditable = true
        textView.string = "Hello"
        textView.setSelectedRange(NSRange(location: 5, length: 0))
        panel.contentView = textView
        panel.makeFirstResponder(textView)

        var submitCount = 0
        panel.submitHandler = { submitCount += 1 }

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r")))
        XCTAssertEqual(textView.string, "Hello\n")
        XCTAssertEqual(submitCount, 0)

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertEqual(submitCount, 1)
    }

    func testFormTextViewTabCommandNavigatesLoopInsertsOptionTabAndDefersToIME() {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        panel.contentView = root
        defer { panel.close() }

        let firstField = NSTextField(frame: NSRect(x: 0, y: 180, width: 200, height: 24))
        let editor = MarkedTextStubView(frame: NSRect(x: 0, y: 60, width: 200, height: 100))
        editor.isEditable = true
        editor.string = "Hello"
        let lastField = NSTextField(frame: NSRect(x: 0, y: 10, width: 200, height: 24))

        root.addSubview(firstField)
        root.addSubview(editor)
        root.addSubview(lastField)

        let coordinator = KeyViewLoopCoordinator()
        coordinator.update(sections: [[firstField, editor, lastField]], in: panel, preferredInitialFirstResponder: firstField)

        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 5, length: 0))

        // Active IME composition takes precedence over Tab, Shift-Tab, and Option-Tab.
        editor.simulatedHasMarkedText = true
        XCTAssertFalse(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: editor,
                modifierFlags: []
            )
        )
        XCTAssertFalse(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertBacktab(_:)),
                in: editor,
                modifierFlags: .shift
            )
        )
        XCTAssertFalse(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTabIgnoringFieldEditor(_:)),
                in: editor,
                modifierFlags: .option
            )
        )
        XCTAssertTrue(panel.firstResponder === editor)
        XCTAssertEqual(editor.string, "Hello")

        // Plain Tab advances to lastField without inserting a tab character.
        editor.simulatedHasMarkedText = false
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: editor,
                modifierFlags: []
            )
        )
        XCTAssertTrue(ModalSheetKeyboardPolicy.focusedControl(in: panel) === lastField)
        XCTAssertEqual(editor.string, "Hello")

        // Shift-Tab reverses to firstField.
        XCTAssertTrue(panel.makeFirstResponder(editor))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertBacktab(_:)),
                in: editor,
                modifierFlags: .shift
            )
        )
        XCTAssertTrue(ModalSheetKeyboardPolicy.focusedControl(in: panel) === firstField)
        XCTAssertEqual(editor.string, "Hello")

        // Option-Tab inserts a literal tab character.
        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTabIgnoringFieldEditor(_:)),
                in: editor,
                modifierFlags: .option
            )
        )
        XCTAssertEqual(editor.string, "Hello\t")

        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: editor,
                modifierFlags: .option
            )
        )
        XCTAssertEqual(editor.string, "Hello\t\t")
    }

    // MARK: - ModalSheetPresenter focus capture & restoration

    func testPresenterRestoresHostFocusOnCancelAndSkipsWhenCommitMovesFocus() {
        let firstView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let secondView = NSTextView(frame: NSRect(x: 0, y: 110, width: 200, height: 100))
        let host = makeHostWindow(withFocusView: firstView)
        host.contentView?.addSubview(secondView)
        defer { host.close() }

        let presenter = ModalSheetPresenter(context: "TestSheet")
        let firstPanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(presenter.present(window: firstPanel, controller: nil, from: host))
        XCTAssertTrue(presenter.isOpen)
        XCTAssertFalse(
            presenter.present(window: firstPanel, controller: nil, from: host),
            "Single-instance presenter must refuse concurrent presentation"
        )

        // Simulate focus moving off firstView while the sheet was active.
        host.makeFirstResponder(host)
        presenter.dismiss()
        XCTAssertFalse(presenter.isOpen)
        XCTAssertTrue(host.firstResponder === firstView, "Cancelling must restore prior host first responder")

        // Now commit with an explicit focus move to secondView.
        let secondPanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 160),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(presenter.present(window: secondPanel, controller: nil, from: host))
        host.makeFirstResponder(host)
        presenter.dismiss {
            host.makeFirstResponder(secondView)
        }
        XCTAssertTrue(
            host.firstResponder === secondView,
            "Explicit focus movement in commit handler must not be overwritten by automatic restoration"
        )
    }

    func testPresenterWeaklyCapturesHostWindowAndResponder() {
        let presenter = ModalSheetPresenter(context: "WeakTest")
        weak var weakHost: NSWindow?
        weak var weakView: NSView?

        autoreleasepool {
            // A plain focusable view: AppKit's text system keeps an NSTextView alive past its
            // window closing even with no presenter involved, which would mask what this measures.
            let textView = WeakProbeFocusableView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
            let host = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            host.isReleasedWhenClosed = false
            host.contentView?.addSubview(textView)
            host.makeFirstResponder(textView)
            weakHost = host
            weakView = textView

            let panel = FormKeyablePanel(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            presenter.present(window: panel, controller: nil, from: host)
            presenter.dismiss()
            host.close()
        }

        XCTAssertNil(weakHost, "ModalSheetPresenter must not retain hostWindow")
        XCTAssertNil(weakView, "ModalSheetPresenter must not retain captured firstResponder")
    }

    // MARK: - Sheet UI regressions

    func testFillInBuilderSheetMultilineReturnInsertsNewlineAndEscapeRestoresHostFocus() throws {
        let replacementView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 160))
        replacementView.isEditable = true
        let host = makeHostWindow(withFocusView: replacementView)
        defer { host.close() }

        var savedTokens: [String] = []
        FillInBuilderSheet.present(
            from: host,
            initial: FillInSpec(kind: .area, name: "Notes", defaultValue: "Line 1"),
            isEditing: false,
            onSave: { savedTokens.append($0) }
        )
        defer { FillInBuilderSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? FillInBuilderKeyablePanel }.first
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let areaView = try XCTUnwrap(
            views.compactMap { $0 as? NSTextView }.first { $0.string == "Line 1" }
        )
        XCTAssertTrue(panel.makeFirstResponder(areaView))
        areaView.setSelectedRange(NSRange(location: 6, length: 0))

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r")))
        XCTAssertTrue(FillInBuilderSheet.isOpen, "Plain Return in multiline area must not dismiss FillInBuilderSheet")
        XCTAssertTrue(savedTokens.isEmpty)
        XCTAssertEqual(areaView.string, "Line 1\n")

        var discardPrompts = 0
        DevTypeAlert.presenterOverride = { _, _, style, buttons, window, handler in
            discardPrompts += 1
            XCTAssertEqual(style, .warning)
            XCTAssertEqual(buttons.count, 2)
            XCTAssertTrue(window === panel, "Discard prompt must attach to FillInBuilderSheet panel")
            handler?(0)
        }

        host.makeFirstResponder(host)
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(discardPrompts, 1, "Dirty FillInBuilderSheet must prompt before discarding")
        XCTAssertFalse(FillInBuilderSheet.isOpen)
        XCTAssertTrue(host.firstResponder === replacementView, "Cancelling FillInBuilderSheet must restore host focus")
    }

    func testSnippetAppScopeSheetPlainReturnTriggersInlineAddTypedWithoutDismissing() throws {
        var finishedScope: SnippetAppScope?
        SnippetAppScopeSheet.present(from: nil, scope: .unscoped) { finishedScope = $0 }
        defer { SnippetAppScopeSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AppScopeKeyablePanel }.first
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let placeholder = LocalizationManager.shared.s("appscope.bundleID.placeholder")
        let bundleField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        XCTAssertTrue(panel.makeFirstResponder(bundleField))
        bundleField.stringValue = "com.apple.Safari"

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r")))
        XCTAssertTrue(SnippetAppScopeSheet.isOpen, "Plain Return in bundleField must add entry without dismissing")
        XCTAssertNil(finishedScope)
        XCTAssertTrue(bundleField.stringValue.isEmpty, "addTyped clears bundleField after adding")

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertFalse(SnippetAppScopeSheet.isOpen)
        XCTAssertEqual(finishedScope?.includeApps, ["com.apple.Safari"])
    }

    func testGroupEditorSheetPlainReturnInSymbolFieldTriggersCustomSymbolWithoutDismissing() throws {
        var savedDraft: GroupDraft?
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work"),
            validate: { _ in nil },
            completion: { savedDraft = $0 }
        )
        defer { GroupEditorSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let placeholder = LocalizationManager.shared.s("groupeditor.symbol.placeholder")
        let symbolField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        XCTAssertTrue(panel.makeFirstResponder(symbolField))
        symbolField.stringValue = "star.fill"

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r")))
        XCTAssertTrue(GroupEditorSheet.isOpen, "Plain Return in symbolField must apply symbol without dismissing")
        XCTAssertNil(savedDraft)
        XCTAssertTrue(symbolField.stringValue.isEmpty, "customSymbolEntered clears symbolField on valid symbol")

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(savedDraft?.symbol, "star.fill")
    }

    func testGroupEditorSheetPreservesNonPresetCustomSymbolAcrossRoundTripAndPreviewsInHeader() throws {
        var savedDraft: GroupDraft?
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Release", symbol: "flame.fill"),
            validate: { _ in nil },
            completion: { savedDraft = $0 }
        )
        defer { GroupEditorSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let placeholder = LocalizationManager.shared.s("groupeditor.symbol.placeholder")
        let symbolField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        let nameLabel = LocalizationManager.shared.s("ax.groupeditor.name")
        let nameField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.accessibilityLabel() == nameLabel }
        )
        let headerBadge = try XCTUnwrap(views.compactMap { $0 as? IconBadgeView }.first)
        let badgeImageView = try XCTUnwrap(
            descendants(of: headerBadge).compactMap { $0 as? NSImageView }.first
        )
        let iconButtons = views.compactMap { $0 as? IconChoiceButton }

        XCTAssertEqual(symbolField.stringValue, "flame.fill")
        XCTAssertEqual(
            badgeImageView.image?.accessibilityDescription,
            DevTypeAccessibility.symbolDescription("flame.fill")
        )
        XCTAssertTrue(
            iconButtons.allSatisfy { ($0.accessibilityValue() as? Int) == 0 },
            "Non-preset custom symbol must leave all preset icon buttons unselected"
        )

        nameField.stringValue = "Release Notes"
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(savedDraft?.name, "Release Notes")
        XCTAssertEqual(savedDraft?.symbol, "flame.fill")
    }

    func testGroupEditorSheetNonPresetCustomSymbolUpdatesHeaderAndPresetSelectionClearsSymbolField() throws {
        var savedDraft: GroupDraft?
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work"),
            validate: { _ in nil },
            completion: { savedDraft = $0 }
        )
        defer { GroupEditorSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let placeholder = LocalizationManager.shared.s("groupeditor.symbol.placeholder")
        let symbolField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        let headerBadge = try XCTUnwrap(views.compactMap { $0 as? IconBadgeView }.first)
        let badgeImageView = try XCTUnwrap(
            descendants(of: headerBadge).compactMap { $0 as? NSImageView }.first
        )
        let starButton = try XCTUnwrap(
            views.compactMap { $0 as? IconChoiceButton }.first { $0.symbolName == "star.fill" }
        )

        XCTAssertTrue(panel.makeFirstResponder(symbolField))
        symbolField.stringValue = "  flame.fill  "
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r")))
        XCTAssertTrue(GroupEditorSheet.isOpen)
        XCTAssertEqual(symbolField.stringValue, "flame.fill")
        XCTAssertEqual(
            badgeImageView.image?.accessibilityDescription,
            DevTypeAccessibility.symbolDescription("flame.fill")
        )

        // Enter an invalid symbol to surface an inline error, then tap a preset icon.
        let invalidSymbol = "devtype.nonexistent.symbol.test"
        symbolField.stringValue = invalidSymbol
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r")))
        let expectedError = LocalizationManager.shared.s("groupeditor.error.unknownSymbol", invalidSymbol)
        let errorLabel = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.stringValue == expectedError }
        )
        XCTAssertFalse(errorLabel.isHidden)

        starButton.performClick(nil)
        XCTAssertTrue(symbolField.stringValue.isEmpty, "Selecting a preset icon must clear symbolField")
        XCTAssertTrue(errorLabel.isHidden, "Selecting a preset icon must clear inline validation feedback")
        XCTAssertEqual(
            badgeImageView.image?.accessibilityDescription,
            DevTypeAccessibility.symbolDescription("star.fill")
        )

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(savedDraft?.symbol, "star.fill")
    }

    func testGroupEditorSheetUncommittedSymbolFieldTriggersDiscardPromptOnCancel() throws {
        var didCompleteWithDraft: GroupDraft?
        var completed = false
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work", symbol: "flame.fill"),
            validate: { _ in nil },
            completion: {
                didCompleteWithDraft = $0
                completed = true
            }
        )
        defer { GroupEditorSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let placeholder = LocalizationManager.shared.s("groupeditor.symbol.placeholder")
        let symbolField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        XCTAssertEqual(symbolField.stringValue, "flame.fill")

        // Prefilled custom symbol starts clean: Escape without edits must not prompt.
        var discardPrompts = 0
        DevTypeAlert.presenterOverride = { _, _, style, buttons, window, handler in
            discardPrompts += 1
            XCTAssertEqual(style, .warning)
            XCTAssertEqual(buttons.count, 2)
            XCTAssertTrue(window === panel)
            handler?(0)
        }
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(discardPrompts, 0, "Unedited custom symbol sheet must close without a discard prompt")
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertTrue(completed)
        XCTAssertNil(didCompleteWithDraft)

        // Re-open and type an uncommitted symbol without pressing Return: Escape must prompt.
        completed = false
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work", symbol: "flame.fill"),
            validate: { _ in nil },
            completion: {
                didCompleteWithDraft = $0
                completed = true
            }
        )
        let secondPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        let secondViews = descendants(of: try XCTUnwrap(secondPanel.contentView))
        let secondSymbolField = try XCTUnwrap(
            secondViews.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        secondSymbolField.stringValue = "paperplane.fill"

        DevTypeAlert.presenterOverride = { _, _, style, buttons, window, handler in
            discardPrompts += 1
            XCTAssertEqual(style, .warning)
            XCTAssertEqual(buttons.count, 2)
            XCTAssertTrue(window === secondPanel)
            handler?(0)
        }
        XCTAssertTrue(secondPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(discardPrompts, 1, "Uncommitted symbolField text must trigger discard prompt on cancel")
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertTrue(completed)
        XCTAssertNil(didCompleteWithDraft)
    }

    func testGroupEditorSheetSaveValidatesAndCommitsUncommittedSymbolField() throws {
        var savedDraft: GroupDraft?
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work"),
            validate: { _ in nil },
            completion: { savedDraft = $0 }
        )
        defer { GroupEditorSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let placeholder = LocalizationManager.shared.s("groupeditor.symbol.placeholder")
        let symbolField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )

        // Invalid uncommitted symbol must block save and show inline error.
        let invalidSymbol = "devtype.unknown.uncommitted.symbol"
        symbolField.stringValue = invalidSymbol
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertTrue(GroupEditorSheet.isOpen, "Invalid uncommitted symbol must keep sheet open on save")
        XCTAssertNil(savedDraft)
        let expectedError = LocalizationManager.shared.s("groupeditor.error.unknownSymbol", invalidSymbol)
        let errorLabel = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.stringValue == expectedError }
        )
        XCTAssertFalse(errorLabel.isHidden)

        // Valid uncommitted symbol must commit on save without pressing Return first.
        symbolField.stringValue = "paperplane.fill"
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(savedDraft?.symbol, "paperplane.fill")
    }

    func testGroupEditorSheetClearingSymbolFieldOrKeepingUnavailableSymbolPreservesStoredSymbol() throws {
        // 1. Clearing symbolField to empty without tapping a preset preserves the active symbol.
        var firstSavedDraft: GroupDraft?
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work", symbol: "flame.fill"),
            validate: { _ in nil },
            completion: { firstSavedDraft = $0 }
        )
        defer { GroupEditorSheet.dismiss() }

        let firstPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        let firstViews = descendants(of: try XCTUnwrap(firstPanel.contentView))
        let placeholder = LocalizationManager.shared.s("groupeditor.symbol.placeholder")
        let firstSymbolField = try XCTUnwrap(
            firstViews.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        firstSymbolField.stringValue = "   "
        XCTAssertTrue(firstPanel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(firstSavedDraft?.symbol, "flame.fill")

        // 2. An existing group whose custom symbol is unavailable on the current OS preserves it if untouched.
        var secondSavedDraft: GroupDraft?
        let unavailableSymbol = "devtype.future.macos.symbol.v99"
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Legacy", symbol: unavailableSymbol),
            validate: { _ in nil },
            completion: { secondSavedDraft = $0 }
        )
        let secondPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        XCTAssertTrue(secondPanel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r", modifiers: .command)))
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(secondSavedDraft?.symbol, unavailableSymbol)
    }

    func testConflictResolverSheetEscapeCancelsInlineRenameBeforeDismissingAndRestoresRowFocus() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-conflict-escape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let group = SnippetGroup(
            name: "Conflicts",
            snippets: [
                SnippetModel(title: "First", triggerKeyword: ":dup", replacementText: "One"),
                SnippetModel(title: "Second", triggerKeyword: ":dup", replacementText: "Two")
            ]
        )
        _ = store.saveGroups([group])

        let hostFocusView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let host = makeHostWindow(withFocusView: hostFocusView)
        defer { host.close() }

        var dismissedCount = 0
        SnippetConflictResolverSheet.present(from: host, store: store) {
            dismissedCount += 1
        }
        defer { SnippetConflictResolverSheet.dismiss() }

        let sheetWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first
        )
        sheetWindow.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let views = descendants(of: try XCTUnwrap(sheetWindow.contentView))
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let renameTitle = LocalizationManager.shared.s("conflict.action.rename")
        let renameButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first { $0.title == renameTitle }
        )

        // Activate inline rename on the first conflict item.
        renameButton.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // First Escape cancels inline rename without dismissing the sheet and restores focus.
        XCTAssertTrue(sheetWindow.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertTrue(SnippetConflictResolverSheet.isOpen, "First Escape must only cancel active inline rename")
        XCTAssertEqual(dismissedCount, 0)
        let restoredResponder = sheetWindow.firstResponder
        let focusedRenameButton = (restoredResponder as? NSButton)?.title == renameTitle
        let focusedTable = restoredResponder === tableView
        XCTAssertTrue(
            focusedRenameButton || focusedTable,
            "Cancelling inline rename must restore focus to the row Rename button or tableView"
        )

        // Second Escape dismisses the sheet and restores host focus.
        host.makeFirstResponder(host)
        XCTAssertTrue(sheetWindow.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertFalse(SnippetConflictResolverSheet.isOpen)
        XCTAssertEqual(dismissedCount, 1)
        XCTAssertTrue(host.firstResponder === hostFocusView)
    }

    func testMacroPalettePanelCancelRestoresHostFocus() throws {
        let replacementView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 160))
        replacementView.isEditable = true
        let host = makeHostWindow(withFocusView: replacementView)
        defer { host.close() }

        XCTAssertTrue(MacroPalettePanel.present(from: host) { _ in })
        defer { MacroPalettePanel.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? MacroPaletteKeyablePanel }.first
        )
        host.makeFirstResponder(host)
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertFalse(MacroPalettePanel.isOpen)
        XCTAssertTrue(host.firstResponder === replacementView, "Cancelling MacroPalettePanel must restore host focus")
    }

    func testFillInPanelMultilineTabNavigationAndEscapeReleasesSuspension() throws {
        let fields = [
            FillField(id: 1, name: "Name", kind: .text, defaultValue: "Alex"),
            FillField(id: 2, name: "Notes", kind: .area, defaultValue: "Body"),
            FillField(id: 3, name: "Email", kind: .text, defaultValue: "alex@example.com")
        ]
        var completionValues: [[Int: String]?] = []
        let panel = FillInPanel.present(title: "Fill Test", fields: fields) { values in
            completionValues.append(values)
        }
        defer { panel.close() }

        XCTAssertTrue(EventTapEngine.shared.matchingSuspended)
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let textFields = views.compactMap { $0 as? GlassTextField }
        XCTAssertEqual(textFields.count, 2)
        let nameField = textFields[0]
        let emailField = textFields[1]
        let notesView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })

        XCTAssertTrue(panel.makeFirstResponder(notesView))
        notesView.setSelectedRange(NSRange(location: 4, length: 0))
        notesView.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.focusedControl(in: panel) === emailField,
            "Tab inside FillInPanel multiline area must advance to the next field"
        )
        XCTAssertEqual(notesView.string, "Body")

        XCTAssertTrue(panel.makeFirstResponder(notesView))
        notesView.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.focusedControl(in: panel) === nameField,
            "Shift-Tab inside FillInPanel multiline area must reverse to the previous field"
        )

        XCTAssertTrue(panel.makeFirstResponder(notesView))
        notesView.setSelectedRange(NSRange(location: 4, length: 0))
        notesView.doCommand(by: #selector(NSResponder.insertTabIgnoringFieldEditor(_:)))
        XCTAssertEqual(notesView.string, "Body\t", "Option-Tab must insert a literal tab")

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(EventTapEngine.shared.matchingSuspended, "Escape in FillInPanel must release EventTapEngine suspension")
        XCTAssertEqual(completionValues.count, 1)
        XCTAssertNil(completionValues[0])
    }

    func testFillInBuilderSheetMultilineEditorsTabWithoutTrapping() throws {
        FillInBuilderSheet.present(
            from: nil,
            initial: FillInSpec(kind: .popup, name: "Priority", defaultValue: "Low", options: ["Low", "High"]),
            isEditing: false,
            onSave: { _ in }
        )
        defer { FillInBuilderSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? FillInBuilderKeyablePanel }.first
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let optionsView = try XCTUnwrap(
            views.compactMap { $0 as? FormMultilineTextView }.first { $0.string == "Low\nHigh" }
        )
        let fields = views.compactMap { $0 as? GlassTextField }
        let nameField = try XCTUnwrap(fields.first { $0.stringValue == "Priority" })
        let popupDefaultField = try XCTUnwrap(fields.first { $0.stringValue == "Low" })

        XCTAssertTrue(panel.makeFirstResponder(optionsView))
        optionsView.setSelectedRange(NSRange(location: optionsView.string.count, length: 0))
        optionsView.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.focusedControl(in: panel) === popupDefaultField,
            "Tab inside popupOptionsView must advance to popupDefaultField"
        )
        XCTAssertEqual(optionsView.string, "Low\nHigh")

        XCTAssertTrue(panel.makeFirstResponder(optionsView))
        optionsView.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.focusedControl(in: panel) === nameField,
            "Shift-Tab inside popupOptionsView must reverse to nameField"
        )

        XCTAssertTrue(panel.makeFirstResponder(optionsView))
        optionsView.setSelectedRange(NSRange(location: optionsView.string.count, length: 0))
        optionsView.doCommand(by: #selector(NSResponder.insertTabIgnoringFieldEditor(_:)))
        XCTAssertEqual(optionsView.string, "Low\nHigh\t")
    }

    func testAISandboxSheetEditorTraversesTabShiftTabOptionTabAndIME() throws {
        AISandboxSheet.dismiss()
        AISandboxSheet.present(
            from: nil,
            initialText: "Draft text",
            readinessText: "Ready"
        )
        defer { AISandboxSheet.dismiss() }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AISandboxKeyablePanel }.first
        )
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        let editor = sheet.editorTextView

        XCTAssertEqual(editor.accessibilityLabel(), LocalizationManager.shared.s("home.aiSandbox.editor.axLabel"))
        XCTAssertEqual(editor.autoresizingMask, [.width])
        XCTAssertTrue(editor.isVerticallyResizable)
        XCTAssertEqual(editor.textContainer?.widthTracksTextView, true)

        // The key loop's stops either side of the editor are More Actions and the last footer
        // action. Whether Tab can focus a button depends on the host's Full Keyboard Access
        // setting, so focus is checked against `expectedTabFocus` (the stop itself whenever the
        // host lets it take focus).
        let moreActionsStop = try XCTUnwrap(keyLoopStop(from: editor, forward: true))
        XCTAssertEqual(
            moreActionsStop.identifier,
            NSUserInterfaceItemIdentifier("home.aiSandbox.moreActions"),
            "Tab inside AISandboxSheet editor must advance focus to the secondary actions menu"
        )
        let transformStop = try XCTUnwrap(keyLoopStop(from: editor, forward: false))
        XCTAssertEqual(
            transformStop.identifier,
            NSUserInterfaceItemIdentifier("home.aiSandbox.transform"),
            "Shift-Tab inside AISandboxSheet editor must reverse focus to the last footer action"
        )

        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: editor.string.count, length: 0))
        let tabFocus = expectedTabFocus(from: editor, stop: moreActionsStop, forward: true)
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(
            focusedView(in: panel) === tabFocus,
            "Tab inside AISandboxSheet editor must advance focus to the secondary actions menu"
        )
        XCTAssertEqual(editor.string, "Draft text")

        XCTAssertTrue(panel.makeFirstResponder(editor))
        let backtabFocus = expectedTabFocus(from: editor, stop: transformStop, forward: false)
        editor.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertTrue(
            focusedView(in: panel) === backtabFocus,
            "Shift-Tab inside AISandboxSheet editor must reverse focus to the last footer action"
        )
        XCTAssertEqual(editor.string, "Draft text")

        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: editor.string.count, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertTabIgnoringFieldEditor(_:)))
        XCTAssertEqual(editor.string, "Draft text\t", "Option-Tab must insert a literal tab")

        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: editor,
                modifierFlags: [.option]
            )
        )
        XCTAssertEqual(editor.string, "Draft text\t\t", "insertTab with .option must insert a literal tab")

        // Active IME marked text must take precedence over both beforeTabTraversal and focus traversal.
        let imePanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        imePanel.isReleasedWhenClosed = false
        defer { imePanel.close() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        imePanel.contentView = root
        let imeView = MarkedTextFormView(frame: NSRect(x: 0, y: 40, width: 280, height: 100))
        imeView.simulatedHasMarkedText = true
        var hookInvocations = 0
        imeView.beforeTabTraversal = { _ in
            hookInvocations += 1
            return true
        }
        let nextButton = NSButton(title: "Next", target: nil, action: nil)
        root.addSubview(imeView)
        root.addSubview(nextButton)
        imeView.nextKeyView = nextButton
        nextButton.nextKeyView = imeView
        XCTAssertTrue(imePanel.makeFirstResponder(imeView))

        XCTAssertFalse(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: imeView,
                modifierFlags: []
            ),
            "Active IME marked text must defer Tab to the input method"
        )
        XCTAssertEqual(hookInvocations, 0, "beforeTabTraversal must not run while IME has marked text")
        XCTAssertTrue(focusedView(in: imePanel) === imeView)
    }

    func testSnippetEditorReplacementAndMarkdownPreviewTabTraversalAndPlaceholders() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }

        let loc = LocalizationManager.shared
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        let replacement = controller.replacementView
        let preview = controller.markdownPreviewView

        XCTAssertEqual(replacement.accessibilityLabel(), loc.s("ax.editor.replacement"))
        XCTAssertEqual(preview.accessibilityLabel(), loc.s("ax.editor.markdownPreview"))
        XCTAssertEqual(replacement.autoresizingMask, [.width])
        XCTAssertTrue(replacement.isVerticallyResizable)
        XCTAssertEqual(replacement.textContainer?.widthTracksTextView, true)

        let nextAfterReplacement = try XCTUnwrap(keyLoopStop(from: replacement, forward: true))
        let previousBeforeReplacement = try XCTUnwrap(keyLoopStop(from: replacement, forward: false))

        // Plain Tab / Control-Tab / Shift-Tab / Option-Tab with no active macro placeholders.
        // Owner decision: plain Tab in the snippet body inserts a literal tab (bodies need them);
        // Control-Tab is the keyboard way out of the editor.
        replacement.string = "Hello"
        XCTAssertTrue(panel.makeFirstResponder(replacement))
        replacement.setSelectedRange(NSRange(location: 5, length: 0))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: replacement,
                modifierFlags: []
            )
        )
        XCTAssertTrue(
            focusedView(in: panel) === replacement,
            "Plain Tab inside replacementView with no active placeholders must keep focus in the editor"
        )
        XCTAssertEqual(replacement.string, "Hello\t", "Plain Tab inside replacementView must insert a literal tab")

        replacement.string = "Hello"
        XCTAssertTrue(panel.makeFirstResponder(replacement))
        replacement.setSelectedRange(NSRange(location: 5, length: 0))
        let controlTabFocus = expectedTabFocus(from: replacement, stop: nextAfterReplacement, forward: true)
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: replacement,
                modifierFlags: [.control]
            )
        )
        XCTAssertTrue(
            focusedView(in: panel) === controlTabFocus,
            "Control-Tab inside replacementView must advance focus"
        )
        XCTAssertEqual(replacement.string, "Hello")

        XCTAssertTrue(panel.makeFirstResponder(replacement))
        let replacementBacktabFocus = expectedTabFocus(from: replacement, stop: previousBeforeReplacement, forward: false)
        replacement.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertTrue(
            focusedView(in: panel) === replacementBacktabFocus,
            "Shift-Tab inside replacementView must reverse focus"
        )

        XCTAssertTrue(panel.makeFirstResponder(replacement))
        replacement.setSelectedRange(NSRange(location: 5, length: 0))
        replacement.doCommand(by: #selector(NSResponder.insertTabIgnoringFieldEditor(_:)))
        XCTAssertEqual(replacement.string, "Hello\t", "Option-Tab in replacementView must insert a literal tab")

        // Pending macro placeholders: Tab steps through each placeholder, then inserts a literal tab.
        replacement.string = "%filltext:name=Name:default=Value%"
        controller.placeholderRanges = [NSRange(location: 15, length: 4), NSRange(location: 28, length: 5)]
        controller.placeholderCursor = 0
        XCTAssertTrue(panel.makeFirstResponder(replacement))

        replacement.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(focusedView(in: panel) === replacement)
        XCTAssertEqual(replacement.selectedRange(), NSRange(location: 15, length: 4))

        replacement.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(focusedView(in: panel) === replacement)
        XCTAssertEqual(replacement.selectedRange(), NSRange(location: 28, length: 5))

        let afterPlaceholders = replacement.string
        replacement.setSelectedRange(NSRange(location: (afterPlaceholders as NSString).length, length: 0))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: replacement,
                modifierFlags: []
            )
        )
        XCTAssertTrue(
            focusedView(in: panel) === replacement,
            "Tab after final macro placeholder must stay in replacementView"
        )
        XCTAssertEqual(replacement.string, afterPlaceholders + "\t")
        XCTAssertTrue(controller.placeholderRanges.isEmpty)

        // Option-Tab inserts a literal tab even when placeholders are pending.
        replacement.string = "AB"
        controller.placeholderRanges = [NSRange(location: 0, length: 1)]
        controller.placeholderCursor = 0
        XCTAssertTrue(panel.makeFirstResponder(replacement))
        replacement.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(
                #selector(NSResponder.insertTab(_:)),
                in: replacement,
                modifierFlags: [.option]
            )
        )
        XCTAssertEqual(replacement.string, "AB\t")
        XCTAssertEqual(controller.placeholderCursor, 0)

        // Sandboxed WKWebView preview container traverses focus on Tab/Shift-Tab.
        defer { controller.tearDownMarkdownPreview() }
        controller.plainChip.isOn = false
        controller.updateMarkdownBarVisibility()
        controller.toggleMarkdownPreview(nil)
        XCTAssertTrue(controller.isMarkdownPreviewActive)
        XCTAssertTrue(preview is MarkdownPreviewContainerView)

        let nextAfterPreview = try XCTUnwrap(keyLoopStop(from: preview, forward: true))
        let previousBeforePreview = try XCTUnwrap(keyLoopStop(from: preview, forward: false))

        XCTAssertTrue(panel.makeFirstResponder(preview))
        let previewTabFocus = expectedTabFocus(from: preview, stop: nextAfterPreview, forward: true)
        preview.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(
            focusedView(in: panel) === previewTabFocus,
            "Tab inside markdownPreviewView must advance focus"
        )

        XCTAssertTrue(panel.makeFirstResponder(preview))
        let previewBacktabFocus = expectedTabFocus(from: preview, stop: previousBeforePreview, forward: false)
        preview.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertTrue(
            focusedView(in: panel) === previewBacktabFocus,
            "Shift-Tab inside markdownPreviewView must reverse focus"
        )
    }

    func testFourModalSheetsSetImmediateInitialFirstResponderOnPresent() throws {
        // 1. SnippetAppScopeSheet
        SnippetAppScopeSheet.present(from: nil, scope: .unscoped) { _ in }
        let appScopePanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AppScopeKeyablePanel }.first
        )
        XCTAssertNotNil(
            ModalSheetKeyboardPolicy.focusedControl(in: appScopePanel),
            "SnippetAppScopeSheet must set initial first responder immediately"
        )
        SnippetAppScopeSheet.dismiss()

        // 2. SnippetConflictResolverSheet
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-conflict-focus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        SnippetConflictResolverSheet.present(from: nil, store: store)
        let conflictWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first { $0.contentViewController is SnippetConflictResolverSheet }
        )
        XCTAssertTrue(
            conflictWindow.firstResponder is NSTableView,
            "SnippetConflictResolverSheet must focus its table immediately"
        )
        SnippetConflictResolverSheet.dismiss()

        // 3. SnippetImportPreviewSheet
        let preview = try makeImportPreview()
        SnippetImportPreviewSheet.present(from: nil, previewSet: preview, onConfirm: { _ in })
        let importWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first { $0.contentViewController is SnippetImportPreviewSheet }
        )
        let importFirstResponder = try XCTUnwrap(importWindow.firstResponder as? NSView)
        XCTAssertEqual(
            importFirstResponder.accessibilityRole(),
            .radioButton,
            "SnippetImportPreviewSheet must focus its selected mode card immediately"
        )
        SnippetImportPreviewSheet.dismiss()

        // 4. SnippetTemplatePanel
        SnippetTemplatePanel.present(from: nil) { _ in }
        let templatePanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SnippetTemplateKeyablePanel }.first
        )
        XCTAssertTrue(
            templatePanel.firstResponder is NSTableView,
            "SnippetTemplatePanel must focus its table immediately"
        )
        SnippetTemplatePanel.dismiss()
    }

    func testImportPreviewAndTemplatePanelRestoreHostFocusOnDismiss() throws {
        let hostFocusView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 160))
        hostFocusView.isEditable = true
        let host = makeHostWindow(withFocusView: hostFocusView)
        defer { host.close() }

        // SnippetImportPreviewSheet
        let preview = try makeImportPreview()
        var cancelCount = 0
        SnippetImportPreviewSheet.present(
            from: host,
            previewSet: preview,
            onConfirm: { _ in },
            onCancel: { cancelCount += 1 }
        )
        defer { SnippetImportPreviewSheet.dismiss() }

        let importWindow = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? ModalSheetWindow }.first { $0.contentViewController is SnippetImportPreviewSheet }
        )
        host.makeFirstResponder(host)
        XCTAssertTrue(importWindow.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertFalse(SnippetImportPreviewSheet.isOpen)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertTrue(
            host.firstResponder === hostFocusView,
            "Dismissing SnippetImportPreviewSheet must restore host focus"
        )

        // SnippetTemplatePanel
        SnippetTemplatePanel.present(from: host) { _ in }
        defer { SnippetTemplatePanel.dismiss() }

        let templatePanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SnippetTemplateKeyablePanel }.first
        )
        host.makeFirstResponder(host)
        XCTAssertTrue(templatePanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertFalse(SnippetTemplatePanel.isOpen)
        XCTAssertTrue(
            host.firstResponder === hostFocusView,
            "Dismissing SnippetTemplatePanel must restore host focus"
        )
    }

    // MARK: - Dirty-state dismissal guard tests

    func testPresenterRequestCancelDismissesCleanSheetImmediatelyAndGuardsDirtySheet() {
        let hostFocus = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let host = makeHostWindow(withFocusView: hostFocus)
        defer { host.close() }

        let presenter = ModalSheetPresenter(context: "DirtyGuardTest")

        // 1. Clean sheet dismisses immediately with zero alerts.
        var alertCount = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertCount += 1
        }
        let cleanPanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 180),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let cleanController = DirtyProbeController(hasUnsavedChanges: false)
        XCTAssertTrue(presenter.present(window: cleanPanel, controller: cleanController, from: host))
        host.makeFirstResponder(host)
        var afterDismissCount = 0
        presenter.requestCancel { afterDismissCount += 1 }
        XCTAssertEqual(alertCount, 0)
        XCTAssertEqual(afterDismissCount, 1)
        XCTAssertFalse(presenter.isOpen)
        XCTAssertTrue(host.firstResponder === hostFocus)

        // 2. Dirty sheet shows alert, blocks re-entrant calls, restores editor focus on Keep Editing,
        // and runs canDiscard + dismisses + restores host focus on Discard Changes.
        let dirtyPanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 180),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let editorField = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        dirtyPanel.contentView?.addSubview(editorField)
        let dirtyController = DirtyProbeController(hasUnsavedChanges: true)
        XCTAssertTrue(presenter.present(window: dirtyPanel, controller: dirtyController, from: host))
        dirtyPanel.makeFirstResponder(editorField)

        var pendingHandler: ((Int) -> Void)?
        var capturedTitle: String?
        var capturedButtons: [String] = []
        var capturedWindow: NSWindow?
        DevTypeAlert.presenterOverride = { title, _, style, buttons, window, handler in
            alertCount += 1
            capturedTitle = title
            capturedButtons = buttons
            capturedWindow = window
            XCTAssertEqual(style, .warning)
            pendingHandler = handler
        }

        var canDiscardCount = 0
        presenter.requestCancel(
            canDiscard: {
                canDiscardCount += 1
                return true
            },
            afterDismiss: { afterDismissCount += 1 }
        )
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(presenter.isConfirmingDiscard)
        XCTAssertTrue(presenter.isOpen)
        XCTAssertEqual(canDiscardCount, 0)
        XCTAssertEqual(capturedTitle, LocalizationManager.shared.s("editor.discardConfirm.title"))
        XCTAssertEqual(
            capturedButtons,
            [
                LocalizationManager.shared.s("editor.discardConfirm.confirm"),
                LocalizationManager.shared.s("editor.discardConfirm.cancel")
            ]
        )
        XCTAssertTrue(capturedWindow === dirtyPanel)

        // Re-entrant cancel while alert is active must not stack another alert.
        presenter.requestCancel()
        XCTAssertEqual(alertCount, 1)

        // Simulate focus moving off editorField while alert was open, then choose Keep Editing.
        dirtyPanel.makeFirstResponder(dirtyPanel)
        pendingHandler?(1)
        XCTAssertFalse(presenter.isConfirmingDiscard)
        XCTAssertTrue(presenter.isOpen)
        XCTAssertEqual(canDiscardCount, 0)
        XCTAssertEqual(afterDismissCount, 1)
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.focusedControl(in: dirtyPanel) === editorField,
            "Choosing Keep Editing must restore focus to the active editor field"
        )

        // Request cancel again and choose Discard Changes.
        host.makeFirstResponder(host)
        presenter.requestCancel(
            canDiscard: {
                canDiscardCount += 1
                return true
            },
            afterDismiss: { afterDismissCount += 1 }
        )
        XCTAssertEqual(alertCount, 2)
        pendingHandler?(0)
        XCTAssertFalse(presenter.isConfirmingDiscard)
        XCTAssertFalse(presenter.isOpen)
        XCTAssertEqual(canDiscardCount, 1)
        XCTAssertEqual(afterDismissCount, 2)
        XCTAssertTrue(host.firstResponder === hostFocus)
    }

    func testDirtySheetEscapeDefersToIMEMarkedTextWithoutShowingDiscardAlert() throws {
        var alertCount = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertCount += 1
        }

        FillInBuilderSheet.present(
            from: nil,
            initial: FillInSpec(kind: .text, name: "Name", defaultValue: ""),
            isEditing: false,
            onSave: { _ in }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? FillInBuilderKeyablePanel }.first
        )
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let nameField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.stringValue == "Name" }
        )
        nameField.stringValue = "Edited"

        let imeView = MarkedTextStubView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        imeView.simulatedHasMarkedText = true
        panel.contentView?.addSubview(imeView)
        XCTAssertTrue(panel.makeFirstResponder(imeView))

        let escape = try keyEvent(keyCode: 53, characters: "\u{1b}")
        XCTAssertFalse(panel.performKeyEquivalent(with: escape), "Active IME marked text must receive Escape")
        XCTAssertEqual(alertCount, 0, "IME Escape must not open discard confirmation")
        XCTAssertTrue(FillInBuilderSheet.isOpen)
    }

    func testGroupEditorSheetCleanAndDirtyDismissal() throws {
        var alertCount = 0
        var pendingHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            pendingHandler = handler
        }

        // Clean dismissal closes immediately with no prompt.
        var completions: [GroupDraft?] = []
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work"),
            validate: { _ in nil },
            completion: { completions.append($0) }
        )
        let cleanPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first
        )
        XCTAssertTrue(cleanPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 0)
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(completions[0])

        // Dirty dismissal prompts; Keep Editing preserves edits, Discard closes and calls completion(nil).
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work"),
            validate: { _ in nil },
            completion: { completions.append($0) }
        )
        let dirtyPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? GroupEditorKeyablePanel }.first { $0.isVisible }
        )
        let views = descendants(of: try XCTUnwrap(dirtyPanel.contentView))
        let nameField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.stringValue == "Work" }
        )
        nameField.stringValue = "Personal"

        XCTAssertTrue(dirtyPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(GroupEditorSheet.isOpen)
        XCTAssertEqual(completions.count, 1)

        pendingHandler?(1)
        XCTAssertTrue(GroupEditorSheet.isOpen)
        XCTAssertEqual(nameField.stringValue, "Personal")
        XCTAssertEqual(completions.count, 1)

        XCTAssertTrue(dirtyPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 2)
        pendingHandler?(0)
        XCTAssertFalse(GroupEditorSheet.isOpen)
        XCTAssertEqual(completions.count, 2)
        XCTAssertNil(completions[1])
    }

    func testSnippetAppScopeSheetCleanAndDirtyDismissal() throws {
        var alertCount = 0
        var pendingHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            pendingHandler = handler
        }

        var completions: [SnippetAppScope?] = []
        SnippetAppScopeSheet.present(from: nil, scope: .unscoped) { completions.append($0) }
        let cleanPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AppScopeKeyablePanel }.first
        )
        XCTAssertTrue(cleanPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 0)
        XCTAssertFalse(SnippetAppScopeSheet.isOpen)
        XCTAssertEqual(completions.count, 1)

        SnippetAppScopeSheet.present(from: nil, scope: .unscoped) { completions.append($0) }
        let dirtyPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AppScopeKeyablePanel }.first { $0.isVisible }
        )
        let views = descendants(of: try XCTUnwrap(dirtyPanel.contentView))
        let placeholder = LocalizationManager.shared.s("appscope.bundleID.placeholder")
        let bundleField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        XCTAssertTrue(dirtyPanel.makeFirstResponder(bundleField))
        bundleField.stringValue = "com.apple.Safari"
        XCTAssertTrue(dirtyPanel.performKeyEquivalent(with: try keyEvent(keyCode: 36, characters: "\r")))

        XCTAssertTrue(dirtyPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(SnippetAppScopeSheet.isOpen)

        pendingHandler?(1)
        XCTAssertTrue(SnippetAppScopeSheet.isOpen)

        XCTAssertTrue(dirtyPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 2)
        pendingHandler?(0)
        XCTAssertFalse(SnippetAppScopeSheet.isOpen)
        XCTAssertEqual(completions.count, 2)
        XCTAssertNil(completions[1])
    }

    func testSnippetEditorDirtyDetectionAndNestedFillInBuilderCancel() throws {
        var alertCount = 0
        var lastAlertWindow: NSWindow?
        var pendingHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, window, handler in
            alertCount += 1
            lastAlertWindow = window
            pendingHandler = handler
        }

        let groupA = SnippetGroup(name: "General")
        let groupB = SnippetGroup(name: "Work")
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [groupA, groupB],
            currentGroupID: groupA.id,
            loc: .shared,
            announcement: { _ in },
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = controller.view
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.titleField.stringValue = "Greeting"
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.titleField.stringValue = ""
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.triggerField.stringValue = ":hi"
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.triggerField.stringValue = ""
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.replacementView.string = "Hello"
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.replacementView.string = ""
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.enabledChip.isOn.toggle()
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.enabledChip.isOn.toggle()
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.regexChip.isOn.toggle()
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.regexChip.isOn.toggle()
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.appScope = SnippetAppScope(includeApps: ["com.apple.Safari"], excludeApps: [])
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.appScope = .unscoped
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.attachedImagePath = "sample.png"
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.attachedImagePath = ""
        XCTAssertFalse(controller.hasUnsavedChanges)

        // Nested FillInBuilderSheet inside SnippetEditorSheet evaluates only its own dirty state.
        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            draft: nil,
            groups: [groupA, groupB],
            currentGroupID: groupA.id,
            completion: { _, _ in .refused(.failed("test")) }
        )
        let editorPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? EditorKeyablePanel }.first { $0.isVisible }
        )
        FillInBuilderSheet.present(
            from: editorPanel,
            initial: FillInSpec(kind: .text, name: "Field", defaultValue: ""),
            isEditing: false,
            onSave: { _ in }
        )
        let nestedPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? FillInBuilderKeyablePanel }.first
        )
        let nestedViews = descendants(of: try XCTUnwrap(nestedPanel.contentView))
        let nestedName = try XCTUnwrap(
            nestedViews.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.stringValue == "Field" }
        )
        nestedName.stringValue = "Changed"

        XCTAssertTrue(nestedPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(lastAlertWindow === nestedPanel, "Nested discard alert must attach to the nested sheet")
        XCTAssertTrue(FillInBuilderSheet.isOpen)
        XCTAssertTrue(SnippetEditorSheet.isOpen)

        pendingHandler?(0)
        XCTAssertFalse(FillInBuilderSheet.isOpen)
        XCTAssertTrue(SnippetEditorSheet.isOpen, "Dismissing nested sheet must leave SnippetEditorSheet open")

        // Toggling Regex marks SnippetEditorSheet dirty and prompts before discarding on Escape.
        let editorViews = descendants(of: try XCTUnwrap(editorPanel.contentView))
        let editorRegexChip = try XCTUnwrap(
            editorViews.compactMap { $0 as? ToggleChip }.first {
                $0.title == LocalizationManager.shared.s("editor.regex")
            }
        )
        XCTAssertTrue(editorRegexChip.sendAction(editorRegexChip.action, to: editorRegexChip.target))
        XCTAssertTrue(editorRegexChip.isOn)
        XCTAssertTrue(editorPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 2)
        XCTAssertTrue(lastAlertWindow === editorPanel, "Regex discard alert must attach to SnippetEditorSheet")
        XCTAssertTrue(SnippetEditorSheet.isOpen)

        // Canceling the discard alert keeps the sheet open; toggling Regex back makes it clean again.
        pendingHandler?(1)
        XCTAssertTrue(SnippetEditorSheet.isOpen)
        XCTAssertTrue(editorRegexChip.sendAction(editorRegexChip.action, to: editorRegexChip.target))
        XCTAssertFalse(editorRegexChip.isOn)

        // Clean SnippetEditorSheet dismisses immediately on Escape.
        XCTAssertTrue(editorPanel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 2)
        XCTAssertFalse(SnippetEditorSheet.isOpen)
    }

    func testSecretEditorSheetDirtyGuardTouchIDLoadAndDelayedClear() throws {
        var alertCount = 0
        var pendingHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            pendingHandler = handler
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-secret-dirty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("library.json")
        let existingSecret = SecretModel(title: "API Key")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General")], secrets: [existingSecret])
        ).write(to: fileURL)
        let suite = "ModalSheetCoordinatorTests.Secret.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SnippetStore(
            location: .init(fileURL: fileURL, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: tempDir,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let noopResources = SnippetEditResourceAccess(
            importImage: { _ in .failure(.unavailable) },
            deleteImage: { _ in .failure(.unavailable) },
            readSecret: { _ in .missing },
            storeSecret: { _, _ in .success(()) },
            removeSecret: { _ in .success(()) },
            protectSecretFromOrphanPurge: { _ in nil }
        )

        // 1. Existing secret loaded via Touch ID without editing stays clean.
        let controller = SecretEditorController(
            existing: existingSecret,
            store: store,
            resources: noopResources,
            revealStoredValue: { _, completion in completion(.success(.secret("stored-token-value"))) },
            announce: { _, _ in },
            onDismiss: {}
        )
        _ = controller.view
        XCTAssertFalse(controller.hasUnsavedChanges)

        let showTitle = LocalizationManager.shared.s("secrets.value.show")
        let revealButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first { $0.title == showTitle }
        )
        revealButton.performClick(nil)
        XCTAssertEqual(controller.secretValue, "stored-token-value")
        XCTAssertFalse(
            controller.hasUnsavedChanges,
            "Inspecting a Touch-ID-loaded secret without modifying it must not mark the sheet dirty"
        )

        controller.revealedField.stringValue = "modified-token-value"
        XCTAssertTrue(controller.hasUnsavedChanges)
        controller.revealedField.stringValue = "stored-token-value"
        XCTAssertFalse(controller.hasUnsavedChanges)

        // 2. Presented SecretEditorSheet clears secret fields ONLY after discard is confirmed.
        let host = makeHostWindow(withFocusView: NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 50)))
        defer { host.close() }

        SecretEditorSheet.present(
            from: host,
            existing: nil,
            store: store,
            resources: noopResources,
            revealStoredValue: { _, completion in completion(.failure(.authenticationCancelled)) }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? SecretEditorKeyablePanel }.first
        )
        let sheetController = try XCTUnwrap(panel.contentViewController as? SecretEditorController)
        sheetController.valueField.stringValue = "synthetic-unsaved-secret"

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(SecretEditorSheet.isOpen)
        XCTAssertEqual(
            sheetController.valueField.stringValue,
            "synthetic-unsaved-secret",
            "Secret fields must not be cleared before discard is confirmed"
        )

        pendingHandler?(1)
        XCTAssertTrue(SecretEditorSheet.isOpen)
        XCTAssertEqual(
            sheetController.valueField.stringValue,
            "synthetic-unsaved-secret",
            "Choosing Keep Editing must keep secret value intact"
        )

        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertEqual(alertCount, 2)
        pendingHandler?(0)
        XCTAssertFalse(SecretEditorSheet.isOpen)
        XCTAssertTrue(sheetController.valueField.stringValue.isEmpty)
        XCTAssertTrue(sheetController.revealedField.stringValue.isEmpty)
    }

    func testDiscardConfirmationStringsExistAcrossAllLanguages() {
        let keys = [
            "editor.discardConfirm.title",
            "editor.discardConfirm.message",
            "editor.discardConfirm.confirm",
            "editor.discardConfirm.cancel"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                let value = table[key]
                XCTAssertNotNil(value, "Missing key \(key) for \(language)")
                XCTAssertFalse(value?.isEmpty ?? true, "Empty value for \(key) in \(language)")
            }
        }
    }

    // MARK: - Source-contract tests

    func testAllFiveModalSheetsEnforceSharedKeyboardPolicyAndPresenterContract() throws {
        let modalSheetFiles = [
            "Sources/DevTypeAppCore/FillInBuilderSheet.swift",
            "Sources/DevTypeAppCore/SnippetAppScopeSheet.swift",
            "Sources/DevTypeAppCore/GroupEditorSheet.swift",
            "Sources/DevTypeAppCore/SnippetEditorSheet.swift",
            "Sources/DevTypeAppCore/SecretEditorSheet.swift",
            "Sources/DevTypeAppCore/SnippetConflictResolverSheet.swift",
            "Sources/DevTypeAppCore/MacroPalettePanel.swift",
            "Sources/DevTypeAppCore/SnippetImportPreviewSheet.swift",
            "Sources/DevTypeAppCore/SnippetTemplatePanel.swift",
            "Sources/DevTypeAppCore/TestExpansionLab.swift",
            "Sources/DevTypeAppCore/VaultPassphraseSheetController.swift",
            "Sources/DevTypeAppCore/VaultRecoverySheet.swift"
        ]

        for path in modalSheetFiles {
            let source = try SourceTree.text(path)
            XCTAssertTrue(
                source.contains("ModalSheetPresenter("),
                "\(path) must present through ModalSheetPresenter"
            )
            XCTAssertTrue(
                source.contains(".keyboardPolicy ="),
                "\(path) must declare its keyboard behavior via ModalSheetKeyboardPolicy"
            )
        }

        let authoringSheetFiles = [
            "Sources/DevTypeAppCore/SnippetEditorSheet.swift",
            "Sources/DevTypeAppCore/GroupEditorSheet.swift",
            "Sources/DevTypeAppCore/FillInBuilderSheet.swift",
            "Sources/DevTypeAppCore/SnippetAppScopeSheet.swift",
            "Sources/DevTypeAppCore/SecretEditorSheet.swift"
        ]
        for path in authoringSheetFiles {
            let source = try SourceTree.text(path)
            XCTAssertTrue(
                source.contains("ModalSheetDirtyStateChecking"),
                "\(path) must conform to ModalSheetDirtyStateChecking"
            )
            XCTAssertTrue(
                source.contains("presenter.requestCancel("),
                "\(path) must route cancellation through ModalSheetPresenter.requestCancel"
            )
        }

        let secretEditor = try SourceTree.text("Sources/DevTypeAppCore/SecretEditorSheet.swift")
        XCTAssertTrue(secretEditor.contains("SecretEditorKeyablePanel: FormKeyablePanel"))

        let fillIn = try SourceTree.text("Sources/DevTypeAppCore/FillInBuilderSheet.swift")
        XCTAssertTrue(fillIn.contains("FillInBuilderKeyablePanel: FormKeyablePanel"))

        let appScope = try SourceTree.text("Sources/DevTypeAppCore/SnippetAppScopeSheet.swift")
        XCTAssertTrue(appScope.contains("AppScopeKeyablePanel: FormKeyablePanel"))
        XCTAssertTrue(appScope.contains("registerInlineReturnAction(for: controller.bundleField)"))

        let groupEditor = try SourceTree.text("Sources/DevTypeAppCore/GroupEditorSheet.swift")
        XCTAssertTrue(groupEditor.contains("GroupEditorKeyablePanel: FormKeyablePanel"))
        XCTAssertTrue(groupEditor.contains("registerInlineReturnAction(for: controller.symbolField)"))

        let conflictResolver = try SourceTree.text("Sources/DevTypeAppCore/SnippetConflictResolverSheet.swift")
        XCTAssertTrue(conflictResolver.contains("ModalSheetWindow("))
        XCTAssertTrue(conflictResolver.contains("inlineCancelHandler"))
        XCTAssertTrue(conflictResolver.contains("hasMarkedText()"))

        let macroPalette = try SourceTree.text("Sources/DevTypeAppCore/MacroPalettePanel.swift")
        XCTAssertTrue(macroPalette.contains("MacroPaletteKeyablePanel: FormKeyablePanel"))
        XCTAssertTrue(macroPalette.contains("dispatchPaletteCommand("))
        XCTAssertFalse(
            macroPalette.contains("NSEvent.addLocalMonitorForEvents"),
            "MacroPalettePanel must not install an unscoped local NSEvent key monitor"
        )
        XCTAssertFalse(macroPalette.contains("installKeyMonitor"))

        let coordinator = try SourceTree.text("Sources/DevTypeAppCore/ModalSheetCoordinator.swift")
        XCTAssertTrue(coordinator.contains("hasMarkedText()"))
        XCTAssertTrue(coordinator.contains("weak var hostWindow: NSWindow?"))
        XCTAssertTrue(coordinator.contains("weak var previousFirstResponder: NSResponder?"))
    }

    func testInlineSearchPolicyTrapsPopoverKeysAndRespectsIME() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let textView = MarkedTextStubView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        textView.isEditable = true
        textView.simulatedHasMarkedText = true
        panel.contentView = textView
        panel.makeFirstResponder(textView)

        var popoverOpen = false
        var dismissedPopover = 0
        var popoverMoves: [Int] = []
        var popoverCommits = 0
        var shortcuts: [ModalSheetShortcut] = []

        let handlers = ModalSheetKeyboardHandlers(
            shortcut: { shortcut, _ in
                shortcuts.append(shortcut)
                return true
            },
            isModalPopoverOpen: { popoverOpen },
            dismissModalPopover: {
                popoverOpen = false
                dismissedPopover += 1
            },
            moveModalPopoverSelection: { popoverMoves.append($0) },
            commitModalPopoverSelection: { popoverCommits += 1 }
        )

        // Active IME composition defers Return, Escape, Up, Down, and Command+digit.
        for (code, chars, mods) in [
            (UInt16(36), "\r", NSEvent.ModifierFlags()),
            (UInt16(53), "\u{1b}", NSEvent.ModifierFlags()),
            (UInt16(126), "", NSEvent.ModifierFlags()),
            (UInt16(125), "", NSEvent.ModifierFlags()),
            (UInt16(18), "1", NSEvent.ModifierFlags.command)
        ] {
            XCTAssertEqual(
                ModalSheetKeyboardPolicy.inlineSearchPalette.resolveKeyEquivalent(
                    try keyEvent(keyCode: code, characters: chars, modifiers: mods),
                    in: panel,
                    handlers: handlers
                ),
                .deferToTextInput
            )
        }

        // Open modal popover: unhandled keys are trapped, arrows/Return/shortcuts route to popover.
        textView.simulatedHasMarkedText = false
        popoverOpen = true
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.inlineSearchPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: 0, characters: "a"),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.inlineSearchPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: 125, characters: ""),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.inlineSearchPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: 36, characters: "\r"),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.inlineSearchPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: 51, characters: "\u{7f}", modifiers: .command),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.inlineSearchPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: 53, characters: "\u{1b}"),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(popoverMoves, [1])
        XCTAssertEqual(popoverCommits, 1)
        XCTAssertEqual(shortcuts, [.deleteItem])
        XCTAssertEqual(dismissedPopover, 1)
        XCTAssertFalse(popoverOpen)
    }

    func testAllThreeFloatingPanelsUseFormKeyablePanelPolicyAndKeyViewLoopWithoutKeyMonitors() throws {
        let floatingPanelFiles = [
            "Sources/DevTypeAppCore/AIPreviewPanel.swift",
            "Sources/DevTypeAppCore/AIActionPanel.swift",
            "Sources/DevTypeAppCore/InlineSearchPanel.swift"
        ]

        for path in floatingPanelFiles {
            let source = try SourceTree.text(path)
            XCTAssertTrue(
                source.contains("InteractiveOverlayCoordinator.shared.makePanel("),
                "\(path) must construct its FormKeyablePanel through InteractiveOverlayCoordinator"
            )
            XCTAssertTrue(
                source.contains("keyboardPolicy:"),
                "\(path) must declare its keyboard policy via ModalSheetKeyboardPolicy"
            )
            // A panel either owns a KeyViewLoopCoordinator directly, owns a WindowFocusManager
            // (whose coordinator is a KeyViewLoopCoordinator; AIPreviewPanel since #428), or
            // (InlineSearchPanel since #414) inherits one from AccessiblePanelController.
            XCTAssertTrue(
                source.contains("KeyViewLoopCoordinator()")
                    || source.contains("WindowFocusManager()")
                    || source.contains(": AccessiblePanelController"),
                "\(path) must manage Tab traversal via KeyViewLoopCoordinator"
            )
            XCTAssertFalse(
                source.contains("NSEvent.addLocalMonitorForEvents(matching: .keyDown)"),
                "\(path) must not install a local .keyDown NSEvent monitor"
            )
            XCTAssertFalse(
                source.contains("installKeyMonitor"),
                "\(path) must not define installKeyMonitor"
            )
        }

        let coordinator = try SourceTree.text("Sources/DevTypeAppCore/InteractiveOverlayCoordinator.swift")
        XCTAssertTrue(coordinator.contains("FormKeyablePanel("))
        XCTAssertTrue(coordinator.contains("WindowOrdering.orderNonActivatingKey("))
        let ordering = try SourceTree.text("Sources/DevTypeAppCore/WindowOrdering.swift")
        XCTAssertTrue(ordering.contains("DTOrderFrontRegardlessCatchingException(window)"))
        XCTAssertTrue(ordering.contains("DTMakeKeyCatchingException(window)"))

        let inlineSearch = try SourceTree.text("Sources/DevTypeAppCore/InlineSearchPanel.swift")
        if !inlineSearch.contains("KeyViewLoopCoordinator()") {
            let panelBase = try SourceTree.text("Sources/DevTypeAppCore/AccessiblePanelController.swift")
            XCTAssertTrue(panelBase.contains("var keyViewLoopCoordinator: KeyViewLoopCoordinator { focusManager.coordinator }"))
            let focusManager = try SourceTree.text("Sources/DevTypeAppCore/WindowFocusManager.swift")
            XCTAssertTrue(focusManager.contains("let coordinator: KeyViewLoopCoordinator"))
            XCTAssertTrue(focusManager.contains("coordinator: KeyViewLoopCoordinator = KeyViewLoopCoordinator()"))
            XCTAssertTrue(inlineSearch.contains("override var keyViewLoopSections: [[NSView]]"))
        }
        XCTAssertTrue(inlineSearch.contains("InteractiveOverlayCoordinator.shared.present("))
        XCTAssertTrue(inlineSearch.contains("setAccessibilityExpanded("))
        XCTAssertTrue(inlineSearch.contains("setAccessibilityRole(.menu)"))
        XCTAssertTrue(inlineSearch.contains("setAccessibilitySelected("))

        let actionPanel = try SourceTree.text("Sources/DevTypeAppCore/AIActionPanel.swift")
        XCTAssertTrue(actionPanel.contains("VoiceOverAnnouncementCoordinator("))
    }

    func testAIPreviewPolicyRoutesToggleDiffAndToggleDiffModeShortcuts() throws {
        XCTAssertTrue(ModalSheetKeyboardPolicy.aiPreview.supportedShortcuts.contains(.toggleDiff))
        XCTAssertTrue(ModalSheetKeyboardPolicy.aiPreview.supportedShortcuts.contains(.toggleDiffMode))

        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        var triggered: [ModalSheetShortcut] = []
        let handlers = ModalSheetKeyboardHandlers(
            shortcut: { shortcut, _ in
                triggered.append(shortcut)
                return true
            }
        )

        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(keyCode: 2, characters: "d", modifiers: [.command, .capsLock]),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(keyCode: 2, characters: "D", modifiers: [.command, .shift, .capsLock]),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(triggered, [.toggleDiff, .toggleDiffMode])

        // Declining the shortcut from the handler passes through cleanly.
        let decliningHandlers = ModalSheetKeyboardHandlers(shortcut: { _, _ in false })
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(keyCode: 2, characters: "d", modifiers: .command),
                in: panel,
                handlers: decliningHandlers
            ),
            .passthrough
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(keyCode: 2, characters: "D", modifiers: [.command, .shift]),
                in: panel,
                handlers: decliningHandlers
            ),
            .passthrough
        )
    }

    // MARK: - PopoverFocusPresenter, VaultRecoverySheet, and SecretManager focus contracts

    func testPopoverFocusPresenterFocusesFirstEnabledControlRestoresOnCloseAndSkipsOnHandoff() {
        let triggerButton = NSButton(title: "Protection", target: nil, action: nil)
        let otherButton = NSButton(title: "Other", target: nil, action: nil)
        let host = makeHostWindow(withFocusView: triggerButton)
        host.contentView?.addSubview(otherButton)
        defer { host.close() }

        let disabledButton = NSButton(title: "Disabled", target: nil, action: nil)
        disabledButton.isEnabled = false
        let enabledButton = NSButton(title: "Enabled", target: nil, action: nil)

        let popoverVC = NSViewController()
        let contentView = NSStackView(views: [disabledButton, enabledButton])
        contentView.frame = NSRect(x: 0, y: 0, width: 220, height: 90)
        popoverVC.view = contentView

        let presenter = PopoverFocusPresenter()
        var didCloseCount = 0
        _ = presenter.present(
            contentViewController: popoverVC,
            relativeTo: triggerButton,
            animates: false,
            fallbackResponder: triggerButton,
            focusCandidates: { [disabledButton, enabledButton] },
            onDidClose: { didCloseCount += 1 }
        )

        XCTAssertTrue(presenter.isOpen)
        XCTAssertTrue(
            popoverVC.view.window?.firstResponder === enabledButton,
            "PopoverFocusPresenter must focus the first enabled popover control on open"
        )

        // Simulate host focus moving off triggerButton; normal close restores it.
        host.makeFirstResponder(otherButton)
        presenter.close(handoffToAnotherWindow: false)
        XCTAssertFalse(presenter.isOpen)
        XCTAssertEqual(didCloseCount, 1)
        XCTAssertTrue(
            host.firstResponder === triggerButton,
            "Normal popover close must restore the captured host firstResponder"
        )

        // Re-present and close as a window handoff (e.g. opening Preferences).
        _ = presenter.present(
            contentViewController: popoverVC,
            relativeTo: triggerButton,
            animates: false,
            fallbackResponder: triggerButton,
            focusCandidates: { [disabledButton, enabledButton] }
        )
        host.makeFirstResponder(otherButton)
        presenter.close(handoffToAnotherWindow: true)
        XCTAssertFalse(presenter.isOpen)
        XCTAssertTrue(
            host.firstResponder === otherButton,
            "Window handoff close must suppress host focus restoration"
        )
    }

    func testPopoverFocusPresenterWeaklyCapturesHostWindowAndResponder() {
        let presenter = PopoverFocusPresenter()
        weak var weakHost: NSWindow?
        weak var weakView: NSView?

        autoreleasepool {
            let anchorView = WeakProbeFocusableView(frame: NSRect(x: 10, y: 10, width: 100, height: 32))
            let host = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            host.isReleasedWhenClosed = false
            host.contentView?.addSubview(anchorView)
            host.makeFirstResponder(anchorView)
            weakHost = host
            weakView = anchorView

            let popoverVC = NSViewController()
            let button = NSButton(title: "Action", target: nil, action: nil)
            popoverVC.view = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 80))
            popoverVC.view.addSubview(button)

            _ = presenter.present(
                contentViewController: popoverVC,
                relativeTo: anchorView,
                animates: false,
                fallbackResponder: anchorView,
                focusCandidates: { [button] }
            )
            presenter.close()
            host.close()
        }

        XCTAssertNil(weakHost, "PopoverFocusPresenter must not retain hostWindow after close")
        XCTAssertNil(weakView, "PopoverFocusPresenter must not retain captured firstResponder after close")
    }

    func testSecretProtectionPopoverFocusesFirstControlRestoresOnEscapeAndSkipsOnPreferencesHandoff() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let suite = "ModalSheetCoordinatorTests.popover.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let store = SnippetStore(
            location: .init(fileURL: directory.appendingPathComponent("library.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let gate = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID")),
            defaults: defaults
        )
        var openPreferencesCount = 0
        let manager = SecretManagerViewController(
            store: store,
            biometricGate: gate,
            defaults: defaults,
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {},
            onOpenPreferences: { openPreferencesCount += 1 }
        )

        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        host.contentViewController = manager
        defer { host.close() }
        // NSPopover shows only from a window on screen, as makeHostWindow does for the
        // presenter tests above.
        host.makeKeyAndOrderFront(nil)

        XCTAssertTrue(host.makeFirstResponder(manager.lockStatusButtonForTesting))
        manager.lockStatusButtonForTesting.performClick(nil)

        let popoverController = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        XCTAssertTrue(
            popoverController.view.window?.firstResponder === popoverController.toggleSwitchForTesting,
            "Opening protection popover must focus its first enabled control"
        )

        // Pressing Escape dismisses the popover and restores host focus to lockStatusButton.
        host.makeFirstResponder(host)
        XCTAssertTrue(
            popoverController.view.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}"))
        )
        XCTAssertNil(manager.protectionPopoverControllerForTesting)
        XCTAssertTrue(
            host.firstResponder === manager.lockStatusButtonForTesting,
            "Dismissing protection popover with Escape must return focus to lockStatusButton"
        )

        // Opening Preferences suppresses host focus restoration so Preferences stays active.
        manager.lockStatusButtonForTesting.performClick(nil)
        let secondPopover = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        host.makeFirstResponder(host)
        secondPopover.openPreferencesButtonForTesting.performClick(nil)
        XCTAssertEqual(openPreferencesCount, 1)
        XCTAssertNil(manager.protectionPopoverControllerForTesting)
        XCTAssertFalse(
            host.firstResponder === manager.lockStatusButtonForTesting,
            "Preferences handoff must suppress focus return to lockStatusButton"
        )
    }

    func testVaultRecoverySheetRestoresHostFocusOnDismissAndPreservesStandaloneWindowController() throws {
        let focusView = WeakProbeFocusableView(frame: NSRect(x: 0, y: 0, width: 120, height: 32))
        let host = makeHostWindow(withFocusView: focusView)
        defer { host.close() }

        let store = SecretStore(backing: InMemorySecretBackingStore())
        let monitor = VaultHealthMonitor(store: store)

        let sheetResult = VaultRecoverySheet.present(from: host, monitor: monitor, store: store)
        XCTAssertNil(sheetResult)
        XCTAssertTrue(VaultRecoverySheet.isOpen)
        let panel = try XCTUnwrap(host.attachedSheet as? VaultRecoveryKeyablePanel)

        host.makeFirstResponder(host)
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: 53, characters: "\u{1b}")))
        XCTAssertFalse(VaultRecoverySheet.isOpen)
        XCTAssertTrue(
            host.firstResponder === focusView,
            "Dismissing VaultRecoverySheet must restore host window firstResponder"
        )

        let standaloneController = try XCTUnwrap(
            VaultRecoverySheet.present(from: nil, monitor: monitor, store: store)
        )
        let standaloneWindow = try XCTUnwrap(standaloneController.window)
        defer { standaloneWindow.close() }
        XCTAssertEqual(standaloneWindow.title, LocalizationManager.shared.s("vault.recovery.title"))
    }

    func testSecretManagerDeleteSecretPassesHostWindowToDevTypeAlert() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("library.json")
        let secret = SecretModel(title: "Staging Token")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [])], secrets: [secret])
        ).write(to: file)

        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            localSupportDirectory: directory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let manager = SecretManagerViewController(
            store: store,
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {}
        )
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        host.contentViewController = manager
        defer { host.close() }

        manager.tableViewForTesting.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        var alertCalled = false
        var capturedWindow: NSWindow?
        DevTypeAlert.presenterOverride = { _, _, _, _, window, handler in
            alertCalled = true
            capturedWindow = window
            handler?(1) // Cancel
        }

        func allDescendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(allDescendants)
        }
        let deleteButton = try XCTUnwrap(
            allDescendants(manager.view)
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("deleteSecret") }
        )
        deleteButton.performClick(nil)

        XCTAssertTrue(alertCalled)
        XCTAssertTrue(
            capturedWindow === host,
            "SecretManagerViewController.deleteSecret() must pass view.window to DevTypeAlert.present"
        )
    }

    func testVaultSheetsUseModalSheetPresenterAndSecretManagerAlertsPassWindow() throws {
        let vaultSheetFiles = [
            "Sources/DevTypeAppCore/SecretEditorSheet.swift",
            "Sources/DevTypeAppCore/VaultPassphraseSheetController.swift",
            "Sources/DevTypeAppCore/VaultRecoverySheet.swift"
        ]
        for path in vaultSheetFiles {
            let source = try SourceTree.text(path)
            XCTAssertTrue(
                source.contains("ModalSheetPresenter("),
                "\(path) must present sheets through ModalSheetPresenter"
            )
            XCTAssertFalse(
                source.contains(".beginSheet("),
                "\(path) must not call beginSheet directly outside ModalSheetPresenter"
            )
            XCTAssertFalse(
                source.contains(".endSheet("),
                "\(path) must not call endSheet directly outside ModalSheetPresenter"
            )
        }

        let coordinator = try SourceTree.text("Sources/DevTypeAppCore/ModalSheetCoordinator.swift")
        XCTAssertTrue(coordinator.contains("final class PopoverFocusPresenter"))

        let secretManager = try SourceTree.text("Sources/DevTypeAppCore/SecretManagerViewController.swift")
        XCTAssertTrue(
            secretManager.contains("PopoverFocusPresenter()"),
            "SecretManagerViewController must delegate protection popover focus to PopoverFocusPresenter"
        )

        func extractCallArguments(for prefix: String, in source: String) -> [String] {
            var results: [String] = []
            var searchStart = source.startIndex
            while let range = source.range(of: prefix, range: searchStart..<source.endIndex) {
                var depth = 1
                var cursor = range.upperBound
                while cursor < source.endIndex && depth > 0 {
                    let ch = source[cursor]
                    if ch == "(" {
                        depth += 1
                    } else if ch == ")" {
                        depth -= 1
                    }
                    cursor = source.index(after: cursor)
                }
                results.append(String(source[range.upperBound..<cursor]))
                searchStart = cursor
            }
            return results
        }

        let alertPresentCalls = extractCallArguments(for: "DevTypeAlert.present(", in: secretManager)
        XCTAssertFalse(
            alertPresentCalls.isEmpty,
            "Expected DevTypeAlert.present calls in SecretManagerViewController.swift"
        )
        for callArgs in alertPresentCalls {
            XCTAssertTrue(
                callArgs.contains("window:"),
                "Every DevTypeAlert.present call in SecretManagerViewController must pass window: explicitly (got: \(callArgs))"
            )
        }
    }
}

/// First-responder-capable view with no text-system side tables, so its lifetime is owned
/// only by its window and whatever the code under test retains.
private final class WeakProbeFocusableView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
