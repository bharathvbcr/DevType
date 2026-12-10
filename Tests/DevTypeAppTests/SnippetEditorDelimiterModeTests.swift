import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorDelimiterModeTests: XCTestCase {

    private var loc: LocalizationManager { .shared }
    private var guideWasDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
    }

    override func tearDown() {
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testTriggerRuleDescriptionCoversAllThreeModes() {
        let keep = TriggerRuleDescription.text(for: "brb", delimiterMode: .keepDelimiter, loc: loc)
        let abandon = TriggerRuleDescription.text(for: "brb", delimiterMode: .abandonDelimiter, loc: loc)
        let immediateWord = TriggerRuleDescription.text(for: "brb", delimiterMode: .immediate, loc: loc)
        let immediatePunct = TriggerRuleDescription.text(for: ";sig", delimiterMode: .immediate, loc: loc)
        let keepPunct = TriggerRuleDescription.text(for: ";sig", delimiterMode: .keepDelimiter, loc: loc)

        XCTAssertTrue(keep.contains("brb"))
        XCTAssertTrue(abandon.contains("brb"))
        XCTAssertTrue(immediateWord.contains("brb"))
        XCTAssertTrue(immediatePunct.contains(";sig"))
        XCTAssertTrue(keepPunct.contains(";sig"))
        XCTAssertNotEqual(keep, abandon)
        XCTAssertNotEqual(keep, immediateWord)
    }

    func testEditorExposesThreeStateDelimiterControlAndPreservesFixedPanelSize() throws {
        var savedSnippet: SnippetModel?
        let group = SnippetGroup(name: "General")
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
        let contentView = try XCTUnwrap(panel.contentView)
        let views = descendants(of: contentView)
        let segmented = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }.first)
        let fields = views.compactMap { $0 as? NSTextField }
        let textViews = views.compactMap { $0 as? NSTextView }
        let buttons = views.compactMap { $0 as? NSButton }

        let triggerField = try XCTUnwrap(
            fields.first(where: { $0.isEditable && $0.accessibilityLabel() == loc.s("editor.trigger") })
        )
        let replacementView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.replacement") })
        )
        let saveButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("saveTapped") })
        )
        let cancelButton = try XCTUnwrap(
            buttons.first(where: { $0.action == NSSelectorFromString("cancelTapped") })
        )
        defer {
            if panel.isVisible {
                cancelButton.performClick(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }

        XCTAssertEqual(segmented.segmentCount, 3)
        XCTAssertEqual(segmented.selectedSegment, 1, "New snippet should default to Keep Delimiter")
        XCTAssertEqual(panel.frame.size.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.size.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Typing a punctuation-started trigger auto-switches to Immediately.
        XCTAssertTrue(panel.makeFirstResponder(triggerField))
        let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
        editor.insertText(";sig", replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(segmented.selectedSegment, 0, "Punctuation trigger should auto-select Immediately")

        // User can explicitly select Keep Delimiter even on a punctuation-started trigger.
        segmented.selectedSegment = 1
        _ = segmented.sendAction(segmented.action, to: segmented.target)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(segmented.selectedSegment, 1)
        XCTAssertEqual(panel.frame.size.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.size.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Fill body and save — persisted snippet must carry `.keepDelimiter`.
        panel.makeFirstResponder(replacementView)
        replacementView.insertText("Best regards", replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        saveButton.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(savedSnippet?.triggerKeyword, ";sig")
        XCTAssertEqual(savedSnippet?.delimiterMode, .keepDelimiter)
    }
}
