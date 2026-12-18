import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class DynamicDefaultBuilderAndPanelUITests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        FillInDraftStore.shared.clearAll()
    }

    override func tearDown() {
        FillInDraftStore.shared.clearAll()
        super.tearDown()
    }

    // MARK: - FillInDraftStore stability

    func testDraftStoreKeyStaysStableWhenDynamicDefaultEvaluatesDifferently() {
        let store = FillInDraftStore()
        let firstFields = [
            FillField(
                id: 0,
                name: "Client",
                kind: .text,
                defaultValue: "Acme",
                rawDefaultValue: "{{clipboard}}"
            )
        ]
        let secondFields = [
            FillField(
                id: 0,
                name: "Client",
                kind: .text,
                defaultValue: "Globex",
                rawDefaultValue: "{{clipboard}}"
            )
        ]

        let firstKey = FillInDraftStore.Key(title: "Follow-Up", fields: firstFields)
        let secondKey = FillInDraftStore.Key(title: "Follow-Up", fields: secondFields)
        XCTAssertEqual(firstKey, secondKey)

        store.save([0: "Initech"], for: firstKey)
        XCTAssertEqual(store.restore(for: secondKey), [0: "Initech"])
    }

    // MARK: - FillInBuilderController dynamic picker & live preview

    func testBuilderPickerInsertsDynamicDefaultAndShowsLiveResolvedPreview() {
        let controller = FillInBuilderController(
            initial: FillInSpec(kind: .text, name: "Follow-Up Date", defaultValue: "Due "),
            isEditing: false,
            defaultPreviewEvaluator: { raw in
                MacroRenderer.evaluateDefaultValue(
                    raw,
                    clipboardText: "CLIP_VAL",
                    now: Date(timeIntervalSince1970: 1_700_000_000),
                    environment: MacroEnvironment(
                        locale: Locale(identifier: "en_US_POSIX"),
                        timeZone: TimeZone(secondsFromGMT: 0) ?? .current
                    )
                )
            },
            onSave: { _ in },
            onCancel: {}
        )
        _ = controller.view

        // Static default keeps the resolved-default preview hidden.
        XCTAssertTrue(controller.textResolvedDefaultLabel.isHidden)
        XCTAssertFalse(controller.textDynamicDefaultButton.accessibilityLabel()?.isEmpty ?? true)

        // Insert a dynamic default token into the text field.
        controller.insertDynamicDefaultToken("{{date:iso:+7d}}", for: .text)
        XCTAssertEqual(controller.defaultTextField.stringValue, "Due {{date:iso:+7d}}")
        XCTAssertFalse(controller.textResolvedDefaultLabel.isHidden)
        XCTAssertTrue(controller.textResolvedDefaultLabel.stringValue.contains("Due 2023-11-21"))

        // Key-view loop includes the picker button for the active text section.
        let textLoop = controller.updateKeyViewLoop()
        XCTAssertTrue(textLoop.contains { $0 === controller.textDynamicDefaultButton })
        XCTAssertFalse(textLoop.contains { $0 === controller.areaDynamicDefaultButton })

        // Switch to multi-line area section and insert a dynamic token.
        controller.kindControl.selectedSegment = 1
        if let target = controller.kindControl.target, let action = controller.kindControl.action {
            _ = target.perform(action, with: controller.kindControl)
        }
        controller.insertDynamicDefaultToken("{{clipboard}}", for: .area)
        XCTAssertEqual(controller.defaultAreaView.string, "{{clipboard}}")
        XCTAssertFalse(controller.areaResolvedDefaultLabel.isHidden)
        XCTAssertTrue(controller.areaResolvedDefaultLabel.stringValue.contains("CLIP_VAL"))

        let areaLoop = controller.updateKeyViewLoop()
        XCTAssertTrue(areaLoop.contains { $0 === controller.areaDynamicDefaultButton })
        XCTAssertFalse(areaLoop.contains { $0 === controller.textDynamicDefaultButton })
    }

    // MARK: - FillInPanel dynamic-default indicator & per-field reset

    func testFillInPanelDynamicDefaultIndicatorAndPerFieldReset() throws {
        let fields = [
            FillField(
                id: 0,
                name: "Client",
                kind: .text,
                defaultValue: "Acme",
                rawDefaultValue: "{{clipboard}}"
            ),
            FillField(
                id: 1,
                name: "Summary",
                kind: .text,
                defaultValue: "Static value",
                rawDefaultValue: "Static value"
            )
        ]

        let panel = FillInPanel.present(
            title: "Follow-Up",
            fields: fields,
            draftStore: FillInDraftStore(),
            preview: { values in
                FillInPreview(text: "\(values[0] ?? "") — \(values[1] ?? "")")
            },
            completion: { _ in }
        )
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let indicator = try XCTUnwrap(
            views.first { $0.identifier?.rawValue == "fillin.dynamicDefaultIndicator.0" }
        )
        XCTAssertTrue(indicator.toolTip?.contains("{{clipboard}}") ?? false)
        XCTAssertNil(views.first { $0.identifier?.rawValue == "fillin.dynamicDefaultIndicator.1" })

        let resetButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "fillin.resetFieldButton.0"
            }
        )
        XCTAssertNil(views.first { $0.identifier?.rawValue == "fillin.resetFieldButton.1" })
        XCTAssertTrue(resetButton.isHidden)
        XCTAssertTrue(resetButton.toolTip?.contains("{{clipboard}}") ?? false)
        XCTAssertFalse(resetButton.accessibilityLabel()?.isEmpty ?? true)

        let textFields = views.compactMap { $0 as? GlassTextField }
        let clientField = try XCTUnwrap(textFields.first { $0.tag == 0 })
        let summaryField = try XCTUnwrap(textFields.first { $0.tag == 1 })

        // Edit both fields: reset button appears for the dynamic field.
        clientField.stringValue = "Typo"
        clientField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: clientField)
        )
        summaryField.stringValue = "Custom summary"
        summaryField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: summaryField)
        )
        XCTAssertFalse(resetButton.isHidden)

        // Clicking per-field reset restores only the dynamic field and hides its reset button.
        resetButton.performClick(nil)
        XCTAssertEqual(clientField.stringValue, "Acme")
        XCTAssertEqual(summaryField.stringValue, "Custom summary")
        XCTAssertTrue(resetButton.isHidden)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
