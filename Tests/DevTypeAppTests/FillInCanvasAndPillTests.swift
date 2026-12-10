import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class FillInCanvasAndPillTests: XCTestCase {

    func testFillInPanelRendersInlineCanvasAndTogglesOptionalSectionDimmingAndSubmission() throws {
        _ = NSApplication.shared
        let template = "Hi %filltext:name=Name:default=Sarah%,\n%fillpart:name=Next Steps:default=yes%Next steps: %filltext:name=Detail:default=Friday%%fillpartend%"
        let document = MacroRenderer.renderFillInDocument(content: template, clipboardText: "")

        var submittedValues: [Int: String]?
        let panel = FillInPanel.present(title: "Client Follow-Up", document: document) { values in
            submittedValues = values
        }
        defer { panel.close() }

        panel.contentView?.layoutSubtreeIfNeeded()
        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)

        // Surrounding prose is rendered inside the unified canvas alongside live controls.
        let labels = views.compactMap { $0 as? NSTextField }.filter { !$0.isEditable }
        XCTAssertTrue(labels.contains { $0.stringValue.contains("Hi") })
        XCTAssertTrue(labels.contains { $0.stringValue.contains("Next") })

        // Optional section switch starts ON; toggling OFF dims its body and submits "no".
        let toggle = try XCTUnwrap(views.compactMap { $0 as? NSSwitch }.first)
        XCTAssertEqual(toggle.state, .on)
        toggle.state = .off
        _ = toggle.sendAction(toggle.action, to: toggle.target)

        // Nested field inside optional section should be disabled when toggled off.
        let editableFields = views.compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        XCTAssertEqual(editableFields.count, 2)
        XCTAssertTrue(editableFields[0].isEnabled)
        XCTAssertFalse(editableFields[1].isEnabled)

        // Submit and verify the optional section value is "no".
        let insertButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString("submitTapped") }
        )
        insertButton.performClick(nil)

        let values = try XCTUnwrap(submittedValues)
        XCTAssertEqual(values[0], "Sarah")
        XCTAssertEqual(values[1], "no")

        // Verify final macro expansion excludes the toggled-off section.
        let expanded = MacroRenderer.expand(content: template, fillValues: values, clipboardText: "")
        XCTAssertEqual(expanded.text, "Hi Sarah,\n")
    }

    func testFillInTokenCodecRoundTripsAllFillInTypesAndCopiesRawSyntax() {
        let raw = "Hi %filltext:name=Name:default=Sarah%,\n%fillarea:name=Notes:default=Hello%\nPriority: %fillpopup:name=Priority:High:Low:default=High%\n%fillpart:name=Footer:default=yes%Best regards%fillpartend%"
        let editor = FillInEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        editor.isRichText = true
        editor.setSerializedReplacementText(raw)

        // Raw macro strings should be replaced by visual FillInTokenAttachment pills.
        XCTAssertTrue(FillInTokenCodec.containsFillInAttachments(editor.attributedString()))
        XCTAssertFalse(editor.string.contains("%filltext:"))
        XCTAssertFalse(editor.string.contains("%fillarea:"))
        XCTAssertFalse(editor.string.contains("%fillpopup:"))
        XCTAssertFalse(editor.string.contains("%fillpart:"))

        // Serializing for save reproduces the exact macro syntax.
        XCTAssertEqual(editor.serializedReplacementText, raw)

        // Copying to NSPasteboard writes standard %fill...% syntax.
        editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("devtype.test.pillcopy.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(editor.writeSelection(to: pasteboard, types: [.string]))
        XCTAssertEqual(pasteboard.string(forType: .string), raw)
    }

    func testFillInPillInspectorRegeneratesMacrosAndValidatesFillPartContent() {
        var appliedAttachment: FillInTokenAttachment?
        let textInspector = FillInPillInspectorController(
            token: .fillText(name: "Recipient", defaultValue: "Alex"),
            onApply: { appliedAttachment = $0 },
            onCancel: {}
        )
        _ = textInspector.view
        textInspector.nameField.stringValue = "Customer"
        textInspector.defaultField.stringValue = "Jordan"
        XCTAssertTrue(textInspector.applyChanges())
        XCTAssertEqual(appliedAttachment?.rawMacro, "%filltext:name=Customer:default=Jordan%")

        // %fillpart validation via FillInBuilder.contentIsRepresentable(_:)
        var appliedPart: FillInTokenAttachment?
        let partInspector = FillInPillInspectorController(
            token: .fillPart(name: "Optional", defaultOn: true, content: "Safe text"),
            onApply: { appliedPart = $0 },
            onCancel: {}
        )
        _ = partInspector.view
        partInspector.multilineTextView.string = "Bad %fillpartend% marker"
        XCTAssertFalse(partInspector.isContentValid)
        XCTAssertFalse(partInspector.applyChanges())
        XCTAssertNil(appliedPart)

        partInspector.multilineTextView.string = "50% off valid content"
        partInspector.includeByDefaultSwitch.state = .off
        XCTAssertTrue(partInspector.isContentValid)
        XCTAssertTrue(partInspector.applyChanges())
        XCTAssertEqual(
            appliedPart?.rawMacro,
            "%fillpart:name=Optional:default=no%50% off valid content%fillpartend%"
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
