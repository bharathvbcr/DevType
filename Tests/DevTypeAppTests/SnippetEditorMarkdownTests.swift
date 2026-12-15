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

        defer {
            SnippetEditorSheet.dismiss()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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

    func testMarkdownPreviewDelegateBlocksDisallowedURISchemes() throws {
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

        defer {
            SnippetEditorSheet.dismiss()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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

        let delegate = try XCTUnwrap(previewView.delegate)

        let allowedLinks = [
            "https://example.com",
            "HTTPS://EXAMPLE.COM/path",
            "http://example.com",
            "mailto:user@example.com"
        ]
        for raw in allowedLinks {
            let url = try XCTUnwrap(URL(string: raw))
            let blockedURL = try XCTUnwrap(delegate.textView?(previewView, clickedOnLink: url, at: 0))
            XCTAssertFalse(blockedURL, "Expected preview delegate to allow URL \(raw)")
            let blockedString = try XCTUnwrap(delegate.textView?(previewView, clickedOnLink: raw, at: 0))
            XCTAssertFalse(blockedString, "Expected preview delegate to allow string \(raw)")
        }

        let disallowedLinks = [
            "file:///System/Applications/Calculator.app",
            "smb://server/share",
            "javascript:inert",
            "data:text/html,hi",
            "custom-marker:inert-test",
            "//example.com/scheme-relative"
        ]
        for raw in disallowedLinks {
            let blockedString = try XCTUnwrap(delegate.textView?(previewView, clickedOnLink: raw, at: 0))
            XCTAssertTrue(blockedString, "Expected preview delegate to block string \(raw)")
            if let url = URL(string: raw) {
                let blockedURL = try XCTUnwrap(delegate.textView?(previewView, clickedOnLink: url, at: 0))
                XCTAssertTrue(blockedURL, "Expected preview delegate to block URL \(raw)")
            }
        }

        // Verify compiled preview strips unsafe links while keeping allowed links clickable.
        plainChip.performClick(nil)
        replacementView.string = "[Check](file:///System/Applications/Calculator.app) and [Safe](https://example.com)"
        previewButton.performClick(nil)
        settle(panel)

        XCTAssertEqual(previewView.string, "Check and Safe")
        let storage = try XCTUnwrap(previewView.textStorage)
        XCTAssertNil(storage.attribute(.link, at: 0, effectiveRange: nil))
        let safeOffset = ("Check and " as NSString).length
        let safeLink = storage.attribute(.link, at: safeOffset, effectiveRange: nil) as? URL
        XCTAssertEqual(safeLink?.absoluteString, "https://example.com")
    }

    func testPreviewDelegateCallbacksAreScopedToTheirOwnTextViews() throws {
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
        defer {
            SnippetEditorSheet.dismiss()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        let textViews = descendants(of: try XCTUnwrap(panel.contentView)).compactMap { $0 as? NSTextView }
        let previewView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.markdownPreview") })
        )
        let controller = try XCTUnwrap(previewView.delegate as? SnippetEditorController)
        XCTAssertTrue(controller.replacementView.delegate === controller)

        // The link policy belongs to the read-only preview only. A link click reported
        // for any other text view falls through to AppKit's default handling.
        let blocked = "file:///System/Applications/Calculator.app"
        XCTAssertTrue(controller.textView(previewView, clickedOnLink: blocked, at: 0))
        XCTAssertFalse(
            controller.textView(controller.replacementView, clickedOnLink: blocked, at: 0),
            "The preview link policy must not answer for the replacement editor"
        )

        // Text-change bookkeeping (placeholder ranges, dirty state, debounced preview refresh)
        // belongs to the replacement editor; a change notification from the preview is ignored.
        controller.previewRefreshWorkItem?.cancel()
        controller.previewRefreshWorkItem = nil
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: previewView))
        XCTAssertNil(
            controller.previewRefreshWorkItem,
            "A change notification from the preview must not schedule an editor refresh"
        )
        controller.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.replacementView)
        )
        XCTAssertNotNil(controller.previewRefreshWorkItem)
        controller.previewRefreshWorkItem?.cancel()
        controller.previewRefreshWorkItem = nil
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testLargeDocumentEditPatchesMarkdownPreviewIncrementally() throws {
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
        defer {
            SnippetEditorSheet.dismiss()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let buttons = views.compactMap { $0 as? NSButton }
        let textViews = views.compactMap { $0 as? NSTextView }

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
        let controller = try XCTUnwrap(previewView.delegate as? SnippetEditorController)

        plainChip.performClick(nil)
        var sections = (0..<80).map { idx in
            "## Section \(idx)\n\nParagraph \(idx) with **bold** text."
        }
        let initialDoc = sections.joined(separator: "\n\n")
        replacementView.string = initialDoc

        previewButton.performClick(nil)
        waitUntil { controller.lastMarkdownPreviewUpdate != nil }

        let initialExpected = MarkdownRichTextCompiler.compilePreview(initialDoc).plainText
        XCTAssertEqual(previewView.string, initialExpected)

        // Edit a single paragraph in the middle and trigger refreshPreview.
        let previousRevision = controller.lastMarkdownPreviewUpdate?.revision ?? 0
        sections[40] = "## Section 40\n\nParagraph 40 with **incrementally patched** text."
        let editedDoc = sections.joined(separator: "\n\n")
        replacementView.string = editedDoc
        controller.refreshPreview()

        waitUntil {
            (controller.lastMarkdownPreviewUpdate?.revision ?? 0) > previousRevision
        }

        let editedExpected = MarkdownRichTextCompiler.compilePreview(editedDoc).plainText
        XCTAssertEqual(previewView.string, editedExpected)
        XCTAssertEqual(controller.lastMarkdownPatchOutcome, .patchedIncrementally)
        XCTAssertEqual(controller.lastMarkdownPreviewUpdate?.changedBlockCount, 1)
        XCTAssertGreaterThan(controller.lastMarkdownPreviewUpdate?.reusedBlockCount ?? 0, 100)
    }

    func testRapidEditsCancelStaleMarkdownPreviewRevisions() throws {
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
        defer {
            SnippetEditorSheet.dismiss()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let buttons = views.compactMap { $0 as? NSButton }
        let textViews = views.compactMap { $0 as? NSTextView }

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
        let controller = try XCTUnwrap(previewView.delegate as? SnippetEditorController)

        plainChip.performClick(nil)
        replacementView.string = "Initial **text**"
        previewButton.performClick(nil)

        // Rapidly fire multiple preview refreshes back-to-back without settling.
        for idx in 1...10 {
            replacementView.string = "Revision **\(idx)** content"
            controller.refreshPreview()
        }
        let targetRevision = controller.markdownPreviewRevision

        waitUntil {
            controller.lastMarkdownPreviewUpdate?.revision == targetRevision
        }

        XCTAssertEqual(previewView.string, "Revision 10 content")
        XCTAssertEqual(controller.lastMarkdownPreviewUpdate?.revision, targetRevision)
    }
}
