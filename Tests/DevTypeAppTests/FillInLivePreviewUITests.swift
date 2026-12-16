import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class FillInLivePreviewUITests: XCTestCase {

    // MARK: - FillInPanel split live preview

    func testSplitPanelUses740WidthAndUpdatesLivePreviewOnFieldEdits() throws {
        _ = NSApplication.shared

        // Grammar (MacroParser): `default=` is the last clause, and `%%` inside a macro body is an
        // escaped percent, so a macro cannot be directly followed by another `%` token.
        let template = "Hi %filltext:name=Name:default=Ada% (%fillpopup:name=Role:Dev:PM:default=Dev%)%fillpart:name=Note:default=yes% — %fillarea:name=Notes:default=Hello%.%fillpartend%"
        let context = MacroRenderContext(clipboardText: "")
        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)

        var completionCount = 0
        let panel = FillInPanel.present(
            title: "Greeting",
            fields: probe.fillFields,
            preview: { values in
                MacroRenderer.preview(content: template, fillValues: values, context: context)
            },
            completion: { _ in completionCount += 1 }
        )
        defer {
            panel.close()
            XCTAssertEqual(completionCount, 1)
        }

        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.frame.width, FillInPanel.splitPaneWidth, accuracy: 0.5)
        XCTAssertLessThanOrEqual(panel.contentLayoutRect.height, 540)

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        // The preview NSTextView is the non-editable text view in the right pane.
        let previewView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { !$0.isEditable })
        XCTAssertEqual(previewView.string, "Hi Ada (Dev) — Hello.")

        // Edit the single-line text field and notify its delegate
        let nameField = try XCTUnwrap(views.compactMap { $0 as? GlassTextField }.first)
        nameField.stringValue = "Grace"
        nameField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: nameField))
        XCTAssertEqual(previewView.string, "Hi Grace (Dev) — Hello.")

        // Change the popup selection and trigger its action
        let popup = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first)
        popup.selectItem(withTitle: "PM")
        if let target = popup.target, let action = popup.action {
            _ = target.perform(action, with: popup)
        }
        XCTAssertEqual(previewView.string, "Hi Grace (PM) — Hello.")

        // Toggle the optional part switch off and trigger its action
        let toggle = try XCTUnwrap(views.compactMap { $0 as? NSSwitch }.first)
        toggle.state = .off
        if let target = toggle.target, let action = toggle.action {
            _ = target.perform(action, with: toggle)
        }
        XCTAssertEqual(previewView.string, "Hi Grace (PM)")
    }

    func testSplitPanelDeduplicatesRepeatedFieldsAndHighlightsAllOccurrences() throws {
        _ = NSApplication.shared

        let template = "Hi %filltext:name=Name:default=Ada%, welcome back %filltext:name=Name%! Role: %filltext:name=Role:default=Dev%."
        let context = MacroRenderContext(clipboardText: "")
        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.count, 2)

        var completionCount = 0
        let panel = FillInPanel.present(
            title: "Repeated Greeting",
            fields: probe.fillFields,
            preview: { values in
                MacroRenderer.preview(content: template, fillValues: values, context: context)
            },
            completion: { _ in completionCount += 1 }
        )
        defer {
            panel.close()
            XCTAssertEqual(completionCount, 1)
        }

        panel.contentView?.layoutSubtreeIfNeeded()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let previewView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { !$0.isEditable })
        let textFields = views.compactMap { $0 as? GlassTextField }

        // Only one input control is rendered per repeated field name.
        XCTAssertEqual(textFields.count, 2)
        XCTAssertEqual(previewView.string, "Hi Ada, welcome back Ada! Role: Dev.")

        let nameField = try XCTUnwrap(textFields.first { $0.tag == 0 })
        nameField.stringValue = "Grace"
        nameField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: nameField))
        XCTAssertEqual(previewView.string, "Hi Grace, welcome back Grace! Role: Dev.")
        XCTAssertEqual(highlightedSubstrings(in: previewView), ["Grace", "Grace"])

        let roleField = try XCTUnwrap(textFields.first { $0.tag == 1 })
        roleField.stringValue = "PM"
        roleField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: roleField))
        XCTAssertEqual(previewView.string, "Hi Grace, welcome back Grace! Role: PM.")
        XCTAssertEqual(highlightedSubstrings(in: previewView), ["PM"])
    }

    func testSplitPanelPreSelectsInlineDefaultFillPopupAndPreservesAllOptions() throws {
        _ = NSApplication.shared

        let template = "Shipping %fillpopup:name=When:yesterday:default=today:tomorrow%."
        let context = MacroRenderContext(clipboardText: "")
        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)

        var completionCount = 0
        let panel = FillInPanel.present(
            title: "Inline Popup Default",
            fields: probe.fillFields,
            preview: { values in
                MacroRenderer.preview(content: template, fillValues: values, context: context)
            },
            completion: { _ in completionCount += 1 }
        )
        defer {
            panel.close()
            XCTAssertEqual(completionCount, 1)
        }

        panel.contentView?.layoutSubtreeIfNeeded()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let previewView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { !$0.isEditable })
        let popup = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first)

        XCTAssertEqual(popup.itemTitles, ["yesterday", "today", "tomorrow"])
        XCTAssertEqual(popup.titleOfSelectedItem, "today")
        XCTAssertEqual(previewView.string, "Shipping today.")

        popup.selectItem(withTitle: "tomorrow")
        if let target = popup.target, let action = popup.action {
            _ = target.perform(action, with: popup)
        }
        XCTAssertEqual(previewView.string, "Shipping tomorrow.")
    }

    // MARK: - FillInBuilderController validation & token building

    func testBuilderBuildsAllFourTokenTypesAndValidatesPartContentLive() throws {
        _ = NSApplication.shared

        var savedTokens: [String] = []
        let controller = FillInBuilderController(
            initial: FillInSpec(kind: .text, name: "Customer", defaultValue: "Ada"),
            isEditing: false,
            onSave: { savedTokens.append($0) },
            onCancel: {}
        )
        _ = controller.view

        // 1. Single-line text
        XCTAssertTrue(controller.saveButton.isEnabled)
        XCTAssertTrue(controller.warningLabel.isHidden)
        XCTAssertEqual(controller.tokenPreviewLabel.stringValue, "%filltext:name=Customer:default=Ada%")
        controller.saveButton.performClick(nil)
        XCTAssertEqual(savedTokens.last, "%filltext:name=Customer:default=Ada%")

        // 2. Multi-line area
        controller.kindControl.selectedSegment = 1
        if let target = controller.kindControl.target, let action = controller.kindControl.action {
            _ = target.perform(action, with: controller.kindControl)
        }
        controller.nameField.stringValue = "Notes"
        controller.defaultAreaView.string = "Line 1\nLine 2"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.defaultAreaView))
        controller.saveButton.performClick(nil)
        XCTAssertEqual(savedTokens.last, "%fillarea:name=Notes:default=Line 1\nLine 2%")

        // 3. Popup menu
        controller.kindControl.selectedSegment = 2
        if let target = controller.kindControl.target, let action = controller.kindControl.action {
            _ = target.perform(action, with: controller.kindControl)
        }
        controller.nameField.stringValue = "Priority"
        controller.popupOptionsView.string = "Low\nHigh"
        controller.popupDefaultField.stringValue = "High"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.popupOptionsView))
        controller.saveButton.performClick(nil)
        XCTAssertEqual(savedTokens.last, "%fillpopup:name=Priority:Low:High:default=High%")

        // 4. Optional section with invalid content disables Save and shows warning
        controller.kindControl.selectedSegment = 3
        if let target = controller.kindControl.target, let action = controller.kindControl.action {
            _ = target.perform(action, with: controller.kindControl)
        }
        controller.nameField.stringValue = "Signature"
        controller.partIncludeSwitch.state = .off
        controller.partContentView.string = "Bad %fillpartend% token"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.partContentView))
        XCTAssertFalse(controller.saveButton.isEnabled)
        XCTAssertFalse(controller.warningLabel.isHidden)
        for marker in FillInBuilder.reservedContentMarkers {
            XCTAssertTrue(controller.warningLabel.stringValue.contains(marker), marker)
        }
        XCTAssertFalse(controller.warningLabel.stringValue.contains("%@"))

        // Fixing content clears warning and re-enables Save
        controller.partContentView.string = "50% off today"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.partContentView))
        XCTAssertTrue(controller.saveButton.isEnabled)
        XCTAssertTrue(controller.warningLabel.isHidden)
        controller.saveButton.performClick(nil)
        XCTAssertEqual(savedTokens.last, "%fillpart:name=Signature:default=no%50% off today%fillpartend%")
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func highlightedSubstrings(in textView: NSTextView) -> [String] {
        guard let storage = textView.textStorage else { return [] }
        let fullRange = NSRange(location: 0, length: storage.length)
        let nsText = storage.string as NSString
        var results: [String] = []
        storage.enumerateAttribute(.backgroundColor, in: fullRange, options: []) { value, range, _ in
            if value != nil {
                results.append(nsText.substring(with: range))
            }
        }
        return results
    }
}
