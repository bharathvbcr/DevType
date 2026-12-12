import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ModalSheetKeyboardRoutingTests: XCTestCase {
    private var loc: LocalizationManager { .shared }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        MacroPalettePanel.dismiss()
        FillInBuilderSheet.dismiss()
        super.tearDown()
    }

    // MARK: - FormKeyablePanel IME marked-text guard

    func testFormKeyablePanelSkipsReturnAndEscapeDuringIMEMarkedText() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
        let textView = NSTextView(frame: NSRect(x: 10, y: 60, width: 300, height: 120))
        textView.isEditable = true

        final class TargetBox: NSObject {
            var submitCount = 0
            var cancelCount = 0
            @objc func submitTapped() { submitCount += 1 }
            @objc func cancelTapped() { cancelCount += 1 }
        }
        let target = TargetBox()
        let saveButton = NSButton(title: "Save", target: target, action: #selector(TargetBox.submitTapped))
        saveButton.keyEquivalent = "\r"
        let cancelButton = NSButton(title: "Cancel", target: target, action: #selector(TargetBox.cancelTapped))
        cancelButton.keyEquivalent = "\u{1b}"

        root.addSubview(textView)
        root.addSubview(saveButton)
        root.addSubview(cancelButton)
        panel.contentView = root
        panel.submitHandler = { target.submitCount += 1 }
        panel.makeKeyAndOrderFront(nil)
        defer { panel.close() }

        XCTAssertTrue(panel.makeFirstResponder(textView))
        textView.setMarkedText(
            "にほん",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        let plainReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [])
        let keypadEnter = try keyEvent(window: panel, keyCode: 76, modifiers: [])
        let cmdReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [.command])
        let escape = try keyEvent(window: panel, keyCode: 53, modifiers: [])

        XCTAssertFalse(panel.performKeyEquivalent(with: plainReturn))
        XCTAssertFalse(panel.performKeyEquivalent(with: keypadEnter))
        XCTAssertFalse(panel.performKeyEquivalent(with: cmdReturn))
        XCTAssertFalse(panel.performKeyEquivalent(with: escape))
        XCTAssertEqual(target.submitCount, 0)
        XCTAssertEqual(target.cancelCount, 0)
        XCTAssertEqual(textView.string, "にほん")

        textView.unmarkText()
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertTrue(panel.performKeyEquivalent(with: plainReturn))
        XCTAssertEqual(textView.string, "にほん\n")
        XCTAssertEqual(target.submitCount, 0)

        XCTAssertTrue(panel.performKeyEquivalent(with: escape))
        XCTAssertEqual(target.cancelCount, 1)
    }

    // MARK: - FillInBuilderSheet multiline Return vs Command-Return

    func testFillInBuilderMultilineReturnInsertsNewlineAndCommandReturnSubmits() throws {
        let cases: [(FillInSpec, String, String)] = [
            (
                FillInSpec(kind: .popup, name: "Env", options: ["Staging"]),
                loc.s("fillin.builder.options"),
                "Staging"
            ),
            (
                FillInSpec(kind: .area, name: "Notes", defaultValue: "Line 1"),
                loc.s("fillin.builder.default"),
                "Line 1"
            ),
            (
                FillInSpec(kind: .part, name: "Section", content: "Body"),
                loc.s("fillin.builder.partContent"),
                "Body"
            )
        ]

        for (spec, accessibilityLabel, initialText) in cases {
            var savedToken: String?
            FillInBuilderSheet.present(
                from: nil,
                initial: spec,
                isEditing: false,
                loc: loc,
                onSave: { token in savedToken = token }
            )
            defer { FillInBuilderSheet.dismiss() }

            let panel = try visiblePanel(named: "FillInBuilderKeyablePanel")
            XCTAssertTrue(panel is FormKeyablePanel)
            let views = descendants(of: try XCTUnwrap(panel.contentView))
            let textView = try XCTUnwrap(
                views.compactMap { $0 as? NSTextView }.first {
                    $0.accessibilityLabel() == accessibilityLabel
                }
            )
            XCTAssertTrue(panel.makeFirstResponder(textView))
            textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))

            let plainReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [])
            XCTAssertTrue(panel.performKeyEquivalent(with: plainReturn))
            XCTAssertNil(savedToken, "Plain Return in \(spec.kind) multiline editor must not submit")
            XCTAssertEqual(textView.string, initialText + "\n")
            XCTAssertTrue(FillInBuilderSheet.isOpen)

            let cmdReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [.command])
            XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturn))
            XCTAssertNotNil(savedToken, "Command-Return must submit FillInBuilderSheet")
            XCTAssertFalse(FillInBuilderSheet.isOpen)
        }
    }

    // MARK: - SnippetAppScopeSheet inline bundleField Return vs Command-Return

    func testAppScopeBundleFieldPlainReturnAddsWithoutClosingAndCommandReturnSubmits() throws {
        var finishedScope: SnippetAppScope?
        SnippetAppScopeSheet.present(
            from: nil,
            scope: .unscoped,
            loc: loc
        ) { scope in
            finishedScope = scope
        }

        let panel = try visiblePanel(named: "AppScopeKeyablePanel")
        XCTAssertTrue(panel is FormKeyablePanel)
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let cancel = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString("cancelTapped") }
        )
        defer {
            if panel.isVisible {
                cancel.performClick(nil)
            }
        }

        let placeholder = loc.s("appscope.bundleID.placeholder")
        let bundleField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        bundleField.stringValue = "com.apple.Safari"
        XCTAssertTrue(panel.makeFirstResponder(bundleField))

        let plainReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [])
        XCTAssertTrue(panel.performKeyEquivalent(with: plainReturn))
        XCTAssertNil(finishedScope, "Plain Return in bundleField must run addTyped without closing")
        XCTAssertTrue(bundleField.stringValue.isEmpty)
        XCTAssertTrue(panel.isVisible)

        let cmdReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [.command])
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(finishedScope, SnippetAppScope(includeApps: ["com.apple.Safari"], excludeApps: []))
    }

    // MARK: - GroupEditorSheet inline symbolField Return vs Command-Return

    func testGroupEditorSymbolFieldPlainReturnAppliesSymbolWithoutClosingAndCommandReturnSubmits() throws {
        var finishedDraft: GroupDraft?
        GroupEditorSheet.present(
            from: nil,
            existing: SnippetGroup(name: "Work"),
            loc: loc,
            validate: { _ in nil }
        ) { draft in
            finishedDraft = draft
        }

        let panel = try visiblePanel(named: "GroupEditorKeyablePanel")
        XCTAssertTrue(panel is FormKeyablePanel)
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let cancel = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString("cancelTapped") }
        )
        defer {
            if panel.isVisible {
                cancel.performClick(nil)
            }
        }

        let placeholder = loc.s("groupeditor.symbol.placeholder")
        let symbolField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.placeholderString == placeholder }
        )
        symbolField.stringValue = "sparkles"
        XCTAssertTrue(panel.makeFirstResponder(symbolField))

        let plainReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [])
        XCTAssertTrue(panel.performKeyEquivalent(with: plainReturn))
        XCTAssertNil(finishedDraft, "Plain Return in symbolField must run customSymbolEntered without closing")
        XCTAssertTrue(symbolField.stringValue.isEmpty)
        XCTAssertTrue(panel.isVisible)

        let cmdReturn = try keyEvent(window: panel, keyCode: 36, modifiers: [.command])
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdReturn))
        XCTAssertEqual(finishedDraft?.symbol, "sparkles")
    }

    // MARK: - SnippetConflictResolverSheet Escape and focus restoration

    func testConflictResolverCancelOperationCancelsInlineRenameFirstAndRestoresFocusThenDismisses() throws {
        let initialDetection = SnippetStore.isConflictDetectionEnabled
        SnippetStore.isConflictDetectionEnabled = true
        defer { SnippetStore.isConflictDetectionEnabled = initialDetection }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-conflict-escape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("snippets.json")
        var group = SnippetGroup(name: "G")
        group.snippets = [
            SnippetModel(title: "First", triggerKeyword: ":dup", replacementText: "body 1"),
            SnippetModel(title: "Second", triggerKeyword: ":dup", replacementText: "body 2")
        ]
        try JSONEncoder().encode(SnippetDocument(groups: [group])).write(to: file)
        let store = SnippetStore(fileURL: file)

        var didDismiss = false
        let controller = SnippetConflictResolverSheet(store: store) {
            didDismiss = true
        }
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 680, height: 520))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        settle(window)

        let tableView = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSTableView }.first
        )
        let renameTitle = loc.s("conflict.action.rename")
        let renameButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first { $0.title == renameTitle }
        )

        // Open inline rename.
        renameButton.performClick(nil)
        settle(window)
        XCTAssertTrue(
            descendants(of: controller.view).contains { ($0 as? NSTextField)?.isEditable == true },
            "Clicking Rename must reveal the inline trigger field"
        )

        // First Escape cancels only the inline rename and restores focus to Rename button or tableView.
        controller.cancelOperation(nil)
        settle(window)
        XCTAssertFalse(didDismiss, "First Escape must cancel inline rename without closing the sheet")
        XCTAssertFalse(
            descendants(of: controller.view).contains { ($0 as? NSTextField)?.isEditable == true },
            "Inline rename field must be collapsed after Escape"
        )
        let restoredToRenameButton = (window.firstResponder as? NSButton)?.title == renameTitle
        let restoredToTable = window.firstResponder === tableView
        XCTAssertTrue(
            restoredToRenameButton || restoredToTable,
            "Focus must return to the row's Rename button or tableView, got \(String(describing: window.firstResponder))"
        )

        // Second Escape dismisses the sheet cleanly.
        controller.cancelOperation(nil)
        XCTAssertTrue(didDismiss, "Second Escape with no active inline rename must dismiss the sheet")
    }

    // MARK: - MacroPalettePanel responder routing & IME safety

    func testMacroPaletteUsesResponderChainWithoutKeyMonitorAndRespectsIMEMarkedText() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/MacroPalettePanel.swift")
        XCTAssertFalse(source.contains("addLocalMonitorForEvents"))
        XCTAssertFalse(source.contains("installKeyMonitor"))

        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        host.makeKeyAndOrderFront(nil)
        defer { host.close() }

        var inserted: MacroDescriptor?
        var cancelled = false
        XCTAssertTrue(
            MacroPalettePanel.present(
                from: host,
                loc: loc,
                onCancel: { cancelled = true },
                onInsert: { inserted = $0 }
            )
        )
        defer { MacroPalettePanel.dismiss() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let palette = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first { candidate in
                guard let content = candidate.contentView else { return false }
                return candidate.frame.size == MacroPalettePanel.panelSize
                    && descendants(of: content).contains { ($0 as? NSTextField)?.isEditable == true }
            }
        )
        let views = descendants(of: try XCTUnwrap(palette.contentView))
        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.isEditable })
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let delegate = try XCTUnwrap(searchField.delegate as? NSTextFieldDelegate)
        let fieldEditor = try XCTUnwrap(palette.fieldEditor(true, for: searchField) as? NSTextView)

        let initialSelectedRow = tableView.selectedRow
        XCTAssertGreaterThanOrEqual(initialSelectedRow, 0)

        // While IME marked text is active, Up/Down/Return/Escape must be declined.
        fieldEditor.setMarkedText(
            "かんじ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(fieldEditor.hasMarkedText())
        XCTAssertEqual(
            delegate.control?(searchField, textView: fieldEditor, doCommandBy: #selector(NSResponder.moveDown(_:))),
            false
        )
        XCTAssertEqual(
            delegate.control?(searchField, textView: fieldEditor, doCommandBy: #selector(NSResponder.moveUp(_:))),
            false
        )
        XCTAssertEqual(
            delegate.control?(searchField, textView: fieldEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))),
            false
        )
        XCTAssertEqual(
            delegate.control?(searchField, textView: fieldEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))),
            false
        )
        XCTAssertNil(inserted)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(tableView.selectedRow, initialSelectedRow)

        // Once marked text ends, responder commands navigate and cancel cleanly.
        fieldEditor.unmarkText()
        XCTAssertEqual(
            delegate.control?(searchField, textView: fieldEditor, doCommandBy: #selector(NSResponder.moveDown(_:))),
            true
        )
        XCTAssertGreaterThan(tableView.selectedRow, initialSelectedRow)

        XCTAssertEqual(
            delegate.control?(searchField, textView: fieldEditor, doCommandBy: #selector(NSResponder.moveUp(_:))),
            true
        )
        XCTAssertEqual(tableView.selectedRow, initialSelectedRow)

        XCTAssertEqual(
            delegate.control?(searchField, textView: fieldEditor, doCommandBy: #selector(NSResponder.cancelOperation(_:))),
            true
        )
        XCTAssertTrue(cancelled)
        XCTAssertFalse(MacroPalettePanel.isOpen)
    }

    // MARK: - Focus restoration to replacementView on cancel

    func testCancellingMacroPaletteOrFillInBuilderRestoresFocusToReplacementView() throws {
        let group = SnippetGroup(name: "General")
        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            completion: { _, _ in .refused(.failed("test host never persists")) }
        )

        let editorPanel = try visiblePanel(named: "EditorKeyablePanel")
        let editorViews = descendants(of: try XCTUnwrap(editorPanel.contentView))
        let editorCancel = try XCTUnwrap(
            editorViews.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString("cancelTapped") }
        )
        defer {
            if editorPanel.isVisible {
                editorCancel.performClick(nil)
            }
        }

        let replacementLabel = loc.s("ax.editor.replacement")
        let replacementView = try XCTUnwrap(
            editorViews.compactMap { $0 as? NSTextView }.first { $0.accessibilityLabel() == replacementLabel }
        )
        let titleLabel = loc.s("editor.name")
        let titleField = try XCTUnwrap(
            editorViews.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.accessibilityLabel() == titleLabel }
        )
        let macroButton = try XCTUnwrap(
            editorViews.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString("showMacroMenu:") }
        )
        let fillInButton = try XCTUnwrap(
            editorViews.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString("showFillInBuilder:") }
        )

        // Move focus away from replacementView, open MacroPalettePanel, then cancel via responder chain.
        XCTAssertTrue(editorPanel.makeFirstResponder(titleField))
        macroButton.performClick(nil)
        XCTAssertTrue(MacroPalettePanel.isOpen)
        let palette = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first { $0.frame.size == MacroPalettePanel.panelSize }
        )
        palette.contentViewController?.cancelOperation(nil)
        XCTAssertFalse(MacroPalettePanel.isOpen)
        XCTAssertTrue(
            editorPanel.firstResponder === replacementView,
            "Cancelling MacroPalettePanel must restore focus to replacementView"
        )

        // Move focus away from replacementView, open FillInBuilderSheet, then cancel.
        XCTAssertTrue(editorPanel.makeFirstResponder(titleField))
        fillInButton.performClick(nil)
        XCTAssertTrue(FillInBuilderSheet.isOpen)
        let builderPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                String(describing: type(of: $0)).contains("FillInBuilderKeyablePanel")
            }
        )
        let builderCancel = try XCTUnwrap(
            descendants(of: try XCTUnwrap(builderPanel.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("cancelTapped") }
        )
        builderCancel.performClick(nil)
        XCTAssertFalse(FillInBuilderSheet.isOpen)
        XCTAssertTrue(
            editorPanel.firstResponder === replacementView,
            "Cancelling FillInBuilderSheet must restore focus to replacementView"
        )
    }

    // MARK: - Helpers

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func visiblePanel(named className: String) throws -> NSPanel {
        try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains(className)
            },
            "\(className) must be visible after present()"
        )
    }

    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()
    }

    private func keyEvent(
        window: NSWindow,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        let chars = keyCode == 53 ? "\u{1b}" : "\r"
        return try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }
}
