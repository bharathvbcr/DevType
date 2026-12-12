import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorMarkdownTests: XCTestCase {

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

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func settle(_ panel: NSWindow) {
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        panel.layoutIfNeeded()
    }

    func testTurningOffPlainTextRevealsMarkdownBarAndPreviewWithinFixedFrame() throws {
        let group = SnippetGroup(name: "General")
        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            completion: { _, _ in .refused(.failed("test host")) }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let buttons = views.compactMap { $0 as? NSButton }
        let textViews = views.compactMap { $0 as? NSTextView }

        let cancelButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("cancelTapped") })
        )
        defer {
            if panel.isVisible {
                cancelButton.performClick(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        let plainChip = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.plainText") })
        )
        let boldButton = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.markdown.bold") })
        )
        let previewButton = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.markdown.preview") })
        )
        let replacementView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.replacement") })
        )
        let previewView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.markdownPreview") })
        )

        settle(panel)
        // Initially Plain Text is ON: Markdown bar is hidden and replacementView is plain text.
        XCTAssertFalse(replacementView.isRichText)
        XCTAssertTrue(boldButton.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(previewButton.isHiddenOrHasHiddenAncestor)

        // Turn Plain Text OFF: Markdown helper bar and Preview toggle become visible.
        plainChip.performClick(nil)
        settle(panel)
        XCTAssertFalse(boldButton.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(previewButton.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(replacementView.isRichText)

        // Wrap selected text using the Bold helper button.
        replacementView.string = "Hello world"
        replacementView.setSelectedRange(NSRange(location: 6, length: 5))
        boldButton.performClick(nil)
        settle(panel)
        XCTAssertEqual(replacementView.string, "Hello **world**")

        // Activate Preview mode: read-only styled text view renders compiled Markdown.
        previewButton.performClick(nil)
        settle(panel)
        XCTAssertFalse(previewView.isEditable)
        XCTAssertTrue(previewView.isRichText)
        XCTAssertFalse(previewView.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(previewView.string, "Hello world")

        // Frame remains strictly 520x690.
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Turn Plain Text back ON: Markdown bar hides and Preview exits.
        plainChip.performClick(nil)
        settle(panel)
        XCTAssertTrue(boldButton.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(previewView.isHiddenOrHasHiddenAncestor)
    }

    func testMarkdownPreviewBlocksAllLinkClicks() throws {
        let group = SnippetGroup(name: "General")
        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            completion: { _, _ in .refused(.failed("test host")) }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let buttons = views.compactMap { $0 as? NSButton }
        let textViews = views.compactMap { $0 as? NSTextView }

        let cancelButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("cancelTapped") })
        )
        defer {
            if panel.isVisible {
                cancelButton.performClick(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        let plainChip = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.plainText") })
        )
        let previewButton = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.markdown.preview") })
        )
        let replacementView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.replacement") })
        )
        let previewView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.markdownPreview") })
        )

        settle(panel)
        plainChip.performClick(nil)
        settle(panel)

        replacementView.string = "[Safe](https://example.com) and [Blocked](file:///etc/passwd)"
        previewButton.performClick(nil)
        settle(panel)

        let delegate = try XCTUnwrap(previewView.delegate)
        let candidateLinks: [Any] = [
            try XCTUnwrap(URL(string: "https://example.com")),
            try XCTUnwrap(URL(string: "http://example.com")),
            try XCTUnwrap(URL(string: "mailto:user@example.com")),
            try XCTUnwrap(URL(string: "file:///etc/passwd")),
            try XCTUnwrap(URL(string: "smb://fileserver/share")),
            try XCTUnwrap(URL(string: "javascript:alert(1)")),
            try XCTUnwrap(URL(string: "data:text/html,hello")),
            try XCTUnwrap(URL(string: "custom-marker:inert-test")),
            "https://example.com"
        ]
        for link in candidateLinks {
            XCTAssertEqual(
                delegate.textView?(previewView, clickedOnLink: link, at: 0),
                true,
                "Expected preview delegate to consume click for \(link)"
            )
        }

        let storage = try XCTUnwrap(previewView.textStorage)
        let previewNSString = storage.string as NSString
        let safeRange = previewNSString.range(of: "Safe")
        let blockedRange = previewNSString.range(of: "Blocked")
        XCTAssertNotEqual(safeRange.location, NSNotFound)
        XCTAssertNotEqual(blockedRange.location, NSNotFound)
        XCTAssertEqual(
            storage.attribute(.link, at: safeRange.location, effectiveRange: nil) as? URL,
            URL(string: "https://example.com")
        )
        XCTAssertNil(storage.attribute(.link, at: blockedRange.location, effectiveRange: nil))
    }
}
