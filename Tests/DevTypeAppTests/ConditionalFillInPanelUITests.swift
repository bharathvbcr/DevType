import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class ConditionalFillInPanelUITests: XCTestCase {

    func testFillInPanelDynamicallyTogglesBranchRowsUpdatesKeyViewLoopAndRescuesFocus() throws {
        _ = NSApplication.shared

        let template = "Header: %filltext:name=Title:default=Update% | "
            + "%fillcond:name=Channel:default=Email%"
            + "%fillbranch:Email%To: %filltext:name=Email:default=ada@example.com%"
            + "%fillbranch:SMS%Tel: %filltext:name=Phone:default=555-0100%"
            + "%fillcondend%"
        let context = MacroRenderContext(clipboardText: "")
        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.count, 4)

        var completionCount = 0
        let panel = FillInPanel.present(
            title: "Conditional Notification",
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
        let emailField = try XCTUnwrap(textFields.first { $0.tag == 2 })
        let phoneField = try XCTUnwrap(textFields.first { $0.tag == 3 })
        let channelPopup = try XCTUnwrap(views.compactMap { $0 as? NSPopUpButton }.first)

        // Initially Email branch is active: Email row is visible, Phone row is hidden.
        XCTAssertFalse(emailField.superview?.isHidden ?? true)
        XCTAssertTrue(phoneField.superview?.isHidden ?? false)
        XCTAssertEqual(previewView.string, "Header: Update | To: ada@example.com")

        // Focus Email field, then switch Channel to SMS: Email hides, Phone shows, and focus is rescued.
        panel.makeFirstResponder(emailField)
        channelPopup.selectItem(withTitle: "SMS")
        if let target = channelPopup.target, let action = channelPopup.action {
            _ = target.perform(action, with: channelPopup)
        }
        panel.contentView?.layoutSubtreeIfNeeded()

        XCTAssertTrue(emailField.superview?.isHidden ?? false)
        XCTAssertFalse(phoneField.superview?.isHidden ?? true)
        XCTAssertEqual(previewView.string, "Header: Update | Tel: 555-0100")

        // Hidden Email control must not be in the active key view loop.
        var loopViews: [NSView] = []
        var cursor: NSView? = panel.initialFirstResponder
        for _ in 0..<12 {
            guard let current = cursor else { break }
            loopViews.append(current)
            cursor = current.nextKeyView
            if cursor === panel.initialFirstResponder { break }
        }
        XCTAssertFalse(loopViews.contains { $0 === emailField })
        XCTAssertTrue(loopViews.contains { $0 === phoneField })

        // Focus must not remain stranded inside the hidden Email field.
        if let responderView = panel.firstResponder as? NSView {
            XCTAssertFalse(responderView.isHiddenOrHasHiddenAncestor)
        }
    }

    func testBuilderSupportsConditionalSectionAndBlocksReservedMarkers() {
        _ = NSApplication.shared

        var savedTokens: [String] = []
        let controller = FillInBuilderController(
            initial: FillInSpec(kind: .text, name: "Channel"),
            isEditing: false,
            onSave: { savedTokens.append($0) },
            onCancel: {}
        )
        _ = controller.view

        // Switch to segment 4 (Conditional).
        controller.kindControl.selectedSegment = 4
        if let target = controller.kindControl.target, let action = controller.kindControl.action {
            _ = target.perform(action, with: controller.kindControl)
        }

        controller.nameField.stringValue = "Channel"
        controller.condBranchesView.string = "Email: Bad %fillcondend%\nSMS: Hi"
        controller.condDefaultField.stringValue = "Email"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.condBranchesView))

        XCTAssertFalse(controller.saveButton.isEnabled)
        XCTAssertFalse(controller.warningLabel.isHidden)
        for marker in FillInBuilder.reservedContentMarkers {
            XCTAssertTrue(controller.warningLabel.stringValue.contains(marker), marker)
        }

        controller.condBranchesView.string = "Email: Send email\nSMS: Send text"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.condBranchesView))

        XCTAssertTrue(controller.saveButton.isEnabled)
        XCTAssertTrue(controller.warningLabel.isHidden)
        controller.saveButton.performClick(nil)
        XCTAssertEqual(
            savedTokens.last,
            // FillInBuilder.fillConditional lists every branch label in the header, as
            // ConditionalSectionsAndScriptBridgeTests pins.
            "%fillcond:name=Channel:Email:SMS:default=Email%%fillbranch:Email%Send email%fillbranch:SMS%Send text%fillcondend%"
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
