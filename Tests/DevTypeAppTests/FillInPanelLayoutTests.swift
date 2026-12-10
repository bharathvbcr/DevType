import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class FillInPanelLayoutTests: XCTestCase {
    func testLargeMixedFormUsesOneScrollableFieldRegionAndKeepsActionsVisible() throws {
        _ = NSApplication.shared
        let fields = (0..<20).map { index in
            FillField(
                id: index,
                name: "Field \(index)",
                kind: index.isMultiple(of: 3) ? .area : .text,
                defaultValue: "value \(index)"
            )
        }
        var completionCount = 0
        let panel = FillInPanel.present(title: "Large form", fields: fields) { _ in
            completionCount += 1
        }
        defer {
            panel.close()
            XCTAssertEqual(completionCount, 1)
        }

        panel.contentView?.layoutSubtreeIfNeeded()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let formScroll = try XCTUnwrap(views.compactMap { $0 as? NSScrollView }.first { scroll in
            guard let document = scroll.documentView else { return false }
            let inputs = descendants(of: document).filter {
                $0 is NSTextField || $0 is NSTextView || $0 is NSPopUpButton || $0 is NSSwitch
            }
            return inputs.count >= fields.count
        })

        XCTAssertTrue(formScroll.hasVerticalScroller)
        XCTAssertLessThanOrEqual(panel.contentLayoutRect.height, 540)
        XCTAssertGreaterThan(
            formScroll.documentView?.fittingSize.height ?? 0,
            formScroll.contentSize.height,
            "A large form should scroll rather than compress or clip its fields"
        )

        let actions = views.compactMap { $0 as? NSButton }.filter {
            $0.action == NSSelectorFromString("submitTapped")
                || $0.action == NSSelectorFromString("cancelTapped")
        }
        XCTAssertEqual(actions.count, 2)
        XCTAssertTrue(actions.allSatisfy { !$0.isHidden && $0.window === panel })
    }

    func testSingleMultilineFieldGetsEnoughUsableViewportHeight() throws {
        _ = NSApplication.shared
        let panel = FillInPanel.present(
            title: "One area",
            fields: [FillField(id: 1, name: "Notes", kind: .area, defaultValue: "")]
        ) { _ in }
        defer { panel.close() }

        panel.contentView?.layoutSubtreeIfNeeded()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let actions = views.compactMap { $0 as? NSButton }.filter {
            $0.action == NSSelectorFromString("submitTapped")
                || $0.action == NSSelectorFromString("cancelTapped")
        }

        XCTAssertGreaterThanOrEqual(editor.enclosingScrollView?.frame.height ?? 0, 80)
        XCTAssertEqual(actions.count, 2)
        XCTAssertTrue(actions.allSatisfy { !$0.isHidden })
    }

    func testLivePreviewUpdatesAcrossAllControlKindsAndSurvivesCollapseExpand() throws {
        _ = NSApplication.shared
        let fields = [
            FillField(id: 0, name: "Recipient", kind: .text, defaultValue: "Sarah"),
            FillField(id: 1, name: "Priority", kind: .popup(["High", "Medium", "Low"]), defaultValue: "High"),
            FillField(id: 2, name: "Notes", kind: .area, defaultValue: "Initial note"),
            FillField(id: 3, name: "Next Steps", kind: .part, defaultValue: "yes")
        ]
        let preview: ([Int: String]) -> String = { values in
            let name = values[0] ?? ""
            let prio = values[1] ?? ""
            let notes = values[2] ?? ""
            let include = (values[3] ?? "yes") == "yes"
            return "Hi \(name) [\(prio)]: \(notes)" + (include ? " (Next steps)" : "")
        }

        let panel = FillInPanel.present(
            title: "Client Follow-Up",
            fields: fields,
            preview: preview
        ) { _ in }
        defer { panel.close() }

        panel.contentView?.layoutSubtreeIfNeeded()
        let contentView = try XCTUnwrap(panel.contentView)
        let views = descendants(of: contentView)

        let previewView = try XCTUnwrap(
            views.compactMap { $0 as? NSTextView }.first { !$0.isEditable }
        )
        XCTAssertEqual(previewView.string, "Hi Sarah [High]: Initial note (Next steps)")

        // Text field edit
        let textField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable }
        )
        textField.stringValue = "Alex"
        (textField.delegate as? NSTextFieldDelegate)?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: textField)
        )
        XCTAssertEqual(previewView.string, "Hi Alex [High]: Initial note (Next steps)")

        // Popup selection change
        let popup = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first)
        popup.selectItem(withTitle: "Low")
        _ = popup.sendAction(popup.action, to: popup.target)
        XCTAssertEqual(previewView.string, "Hi Alex [Low]: Initial note (Next steps)")

        // Text area edit
        let areaView = try XCTUnwrap(
            views.compactMap { $0 as? NSTextView }.first { $0.isEditable }
        )
        areaView.string = "Updated topic"
        areaView.delegate?.textDidChange?(
            Notification(name: NSText.didChangeNotification, object: areaView)
        )
        XCTAssertEqual(previewView.string, "Hi Alex [Low]: Updated topic (Next steps)")

        // Fill-part toggle change
        let toggle = try XCTUnwrap(views.compactMap { $0 as? NSSwitch }.first)
        toggle.state = .off
        _ = toggle.sendAction(toggle.action, to: toggle.target)
        XCTAssertEqual(previewView.string, "Hi Alex [Low]: Updated topic")

        // Collapse and expand preview while preserving width, height cap, and footer actions
        let togglePreviewButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("togglePreviewTapped")
            }
        )
        let actions = views.compactMap { $0 as? NSButton }.filter {
            $0.action == NSSelectorFromString("submitTapped")
                || $0.action == NSSelectorFromString("cancelTapped")
        }
        XCTAssertEqual(actions.count, 2)

        _ = togglePreviewButton.sendAction(togglePreviewButton.action, to: togglePreviewButton.target)
        contentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.width, 460, accuracy: 0.5)
        XCTAssertLessThanOrEqual(panel.contentLayoutRect.height, 620)
        XCTAssertTrue(previewView.enclosingScrollView?.superview?.isHidden == true)
        XCTAssertTrue(actions.allSatisfy { !$0.isHidden && $0.window === panel })

        _ = togglePreviewButton.sendAction(togglePreviewButton.action, to: togglePreviewButton.target)
        contentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.width, 460, accuracy: 0.5)
        XCTAssertFalse(previewView.enclosingScrollView?.superview?.isHidden == true)
        XCTAssertTrue(actions.allSatisfy { !$0.isHidden && $0.window === panel })
    }

    func testExpansionStageViewClickTogglesUnclampedPreviewPopover() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let stage = ExpansionStageView(frame: NSRect(x: 20, y: 30, width: 480, height: 60))
        window.contentView?.addSubview(stage)
        window.orderFront(nil)

        let longPreview = String(repeating: "Expanded snippet preview line. ", count: 12)
        XCTAssertGreaterThan(longPreview.count, MacroPreview.stagePreviewLimit)
        stage.updatePreview(longPreview, fillInsText: "2 fill-ins")

        XCTAssertFalse(stage.isPreviewPopoverShown)
        stage.togglePreviewPopover()
        XCTAssertTrue(stage.isPreviewPopoverShown)
        XCTAssertEqual(stage.popoverPreviewText, longPreview)

        stage.togglePreviewPopover()
        XCTAssertFalse(stage.isPreviewPopoverShown)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
