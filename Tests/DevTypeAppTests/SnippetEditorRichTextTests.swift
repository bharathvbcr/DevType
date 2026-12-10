import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorRichTextTests: XCTestCase {

    private var loc: LocalizationManager { .shared }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func settle(_ panel: NSWindow) {
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        panel.layoutIfNeeded()
    }

    func testPlainTextToggleRevealsToolbarKeepsFixedPanelSizeAndPersistsRTF() throws {
        var savedSnippet: SnippetModel?
        let group = SnippetGroup(name: "Work")

        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            completion: { snippet, _ in
                savedSnippet = snippet
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        defer {
            if panel.isVisible { panel.close() }
        }
        settle(panel)

        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let textViews = views.compactMap { $0 as? NSTextView }
        let fields = views.compactMap { $0 as? NSTextField }
        let buttons = views.compactMap { $0 as? NSButton }

        let replacementView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.replacement") })
        )
        let triggerField = try XCTUnwrap(
            fields.first(where: { $0.isEditable && $0.accessibilityLabel() == loc.s("editor.trigger") })
        )
        let plainChip = try XCTUnwrap(
            views.compactMap { $0 as? ToggleChip }.first(where: { $0.accessibilityLabel() == loc.s("editor.plainText") })
        )
        let boldButton = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.format.bold") })
        )
        let saveButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("saveTapped") })
        )

        // Default new snippet starts in Plain Text mode.
        XCTAssertTrue(plainChip.isOn)
        XCTAssertFalse(replacementView.isRichText)
        XCTAssertTrue(boldButton.isHiddenOrHasHiddenAncestor)

        // Toggle Plain Text OFF → reveals formatting bar and enables rich text without growing panel.
        plainChip.performClick(nil)
        settle(panel)

        XCTAssertFalse(plainChip.isOn)
        XCTAssertTrue(replacementView.isRichText)
        XCTAssertFalse(boldButton.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Author trigger + bold text and save.
        triggerField.stringValue = ";boldsig"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: triggerField)
        replacementView.string = "Bold Name"
        replacementView.setSelectedRange(NSRange(location: 0, length: 4))
        boldButton.performClick(nil)
        settle(panel)

        saveButton.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let persisted = try XCTUnwrap(savedSnippet)
        XCTAssertFalse(persisted.isPlainText)
        XCTAssertEqual(persisted.replacementText, "Bold Name")
        let rtfData = try XCTUnwrap(persisted.richTextRTFData)
        let decoded = try XCTUnwrap(RichTextCodec.decodeRTF(rtfData))
        let font = try XCTUnwrap(decoded.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traitsOfFont(font).contains(.boldFontMask))
    }

    func testReopeningRichSnippetRestoresStylingAndEnablingPlainTextClearsRTF() throws {
        let boldFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 15), toHaveTrait: .boldFontMask)
        let styled = NSAttributedString(string: "Styled Body", attributes: [.font: boldFont])
        let rtfData = try XCTUnwrap(RichTextCodec.encodeRTF(styled))
        let existing = SnippetModel(
            title: "Styled",
            triggerKeyword: ";styled",
            replacementText: "Styled Body",
            isPlainText: false,
            richTextRTFData: rtfData
        )
        let group = SnippetGroup(name: "Work", snippets: [existing])
        var savedSnippet: SnippetModel?

        SnippetEditorSheet.present(
            from: nil,
            existing: existing,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            completion: { snippet, _ in
                savedSnippet = snippet
                return SnippetEditorPersistenceReceipt(outcome: .saved, rollback: { .saved }, finalize: {})
            }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        defer {
            if panel.isVisible { panel.close() }
        }
        settle(panel)

        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let replacementView = try XCTUnwrap(
            views.compactMap { $0 as? NSTextView }.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.replacement") })
        )
        let plainChip = try XCTUnwrap(
            views.compactMap { $0 as? ToggleChip }.first(where: { $0.accessibilityLabel() == loc.s("editor.plainText") })
        )
        let saveButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first(where: { $0.action == NSSelectorFromString("saveTapped") })
        )

        // Reopened rich snippet restores bold attribute in replacementView.
        XCTAssertFalse(plainChip.isOn)
        XCTAssertTrue(replacementView.isRichText)
        let restoredFont = try XCTUnwrap(
            replacementView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )
        XCTAssertTrue(NSFontManager.shared.traitsOfFont(restoredFont).contains(.boldFontMask))

        // Toggling Plain Text ON strips styling and saves nil richTextRTFData.
        plainChip.performClick(nil)
        settle(panel)
        XCTAssertTrue(plainChip.isOn)
        XCTAssertFalse(replacementView.isRichText)

        saveButton.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let persisted = try XCTUnwrap(savedSnippet)
        XCTAssertTrue(persisted.isPlainText)
        XCTAssertEqual(persisted.replacementText, "Styled Body")
        XCTAssertNil(persisted.richTextRTFData)
    }
}
