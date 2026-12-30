import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class FillDateUITests: XCTestCase {
    private static let fixedNow: Date = {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2_026
        components.month = 3
        components.day = 15
        components.hour = 9
        components.minute = 30
        components.second = 0
        return components.date!
    }()

    private static let utcTimeZone = TimeZone(secondsFromGMT: 0)!
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    // MARK: - FillInPanel Date Picker Controls

    func testFillInPanelRendersDatePickersUpdatesLivePreviewAndResetsToDefault() throws {
        _ = NSApplication.shared

        let template = "Invoice due %filldate:name=Due Date:format=iso:default=+7d%."
        let environment = MacroEnvironment(locale: Self.posixLocale, timeZone: Self.utcTimeZone)
        let context = MacroRenderContext(clipboardText: "", now: Self.fixedNow, environment: environment)
        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.count, 1)

        var completionCount = 0
        let panel = FillInPanel.present(
            title: "Invoice",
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

        let pickers = views.compactMap { $0 as? FocusObservableDatePicker }
        XCTAssertEqual(pickers.count, 2)

        let textStepperPicker = try XCTUnwrap(pickers.first { $0.datePickerStyle == .textFieldAndStepper })
        let calendarPicker = try XCTUnwrap(pickers.first { $0.datePickerStyle == .clockAndCalendar })

        XCTAssertEqual(textStepperPicker.accessibilityLabel(), "Due Date")
        XCTAssertNotNil(calendarPicker.accessibilityLabel())
        XCTAssertTrue(calendarPicker.accessibilityLabel()?.contains("Due Date") == true)

        // Verify live preview reflects the initial default (+7d from 2026-03-15 -> 2026-03-22).
        let previewView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first { !$0.isEditable })
        XCTAssertEqual(previewView.string, "Invoice due 2026-03-22.")

        // Change the date on the text-and-stepper picker and trigger its action.
        let newDate = try XCTUnwrap(
            DateFormatLibrary.parseFillDateString(
                "2026-04-10",
                format: "iso",
                locale: Self.posixLocale,
                timeZone: Self.utcTimeZone
            )
        )
        textStepperPicker.dateValue = newDate
        if let target = textStepperPicker.target, let action = textStepperPicker.action {
            _ = target.perform(action, with: textStepperPicker)
        }

        // Calendar picker stays synchronized and live preview updates.
        XCTAssertEqual(
            DateFormatLibrary.formatFillDate(calendarPicker.dateValue, format: "iso"),
            DateFormatLibrary.formatFillDate(newDate, format: "iso")
        )
        XCTAssertEqual(previewView.string, "Invoice due \(DateFormatLibrary.formatFillDate(newDate, format: "iso")).")

        // Reset button becomes visible and restores the baseline default value.
        let resetButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "fillin.resetFieldButton.0" }
        )
        XCTAssertFalse(resetButton.isHidden)
        if let target = resetButton.target, let action = resetButton.action {
            _ = target.perform(action, with: resetButton)
        }
        XCTAssertEqual(previewView.string, "Invoice due 2026-03-22.")
        XCTAssertTrue(resetButton.isHidden)
    }

    // MARK: - FillInTokenAttachment & FillInPillInspector

    func testFillInTokenCodecAndPillInspectorRoundTripFillDate() throws {
        _ = NSApplication.shared

        let raw = "%filldate:name=Deadline:format=yyyy-MM-dd HH:mm:remember=yes:default=+7d%"
        let spans = FillInTokenCodec.extractTokens(from: raw)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(
            spans[0].token,
            .fillDate(name: "Deadline", format: "yyyy-MM-dd HH:mm", defaultValue: "+7d", rememberLastValue: true)
        )
        XCTAssertEqual(try spans[0].token.buildMacro(), raw)

        var appliedAttachment: FillInTokenAttachment?
        let inspector = FillInPillInspectorController(
            token: spans[0].token,
            onApply: { attachment in appliedAttachment = attachment },
            onCancel: {}
        )
        _ = inspector.view
        XCTAssertTrue(inspector.applyChanges())
        XCTAssertEqual(appliedAttachment?.rawMacro, raw)
    }

    // MARK: - FillInBuilderController

    func testFillInBuilderControllerBuildsDateSpec() {
        _ = NSApplication.shared

        var emittedMacro: String?
        let spec = FillInSpec(
            kind: .date,
            name: "Follow-up",
            defaultValue: "+7d",
            rememberLastValue: true,
            dateFormat: "long"
        )
        let controller = FillInBuilderController(
            initial: spec,
            isEditing: false,
            onSave: { macro in emittedMacro = macro },
            onCancel: {}
        )
        _ = controller.view
        XCTAssertTrue(controller.keyViewLoopSections.flatMap { $0 }.contains { $0 is NSPopUpButton })
        XCTAssertTrue(controller.dateResolvedDefaultLabel.stringValue.contains(
            DateFormatLibrary.formatFillDate(
                DateFormatLibrary.resolveFillDate(defaultSpec: "+7d", format: "long"), format: "long"
            )
        ))
        controller.dateDefaultField.stringValue = "-1mo"
        controller.refreshState()
        XCTAssertEqual(
            controller.dateResolvedDefaultLabel.stringValue,
            LocalizationManager.shared.s("fillin.builder.dateDefault.unreadable")
        )
        controller.dateDefaultField.stringValue = "+7d"
        controller.refreshState()
        controller.saveTapped()
        XCTAssertEqual(emittedMacro, "%filldate:name=Follow-up:format=long:remember=yes:default=+7d%")
    }

    // MARK: - Helpers

    private func descendants(of root: NSView) -> [NSView] {
        var result: [NSView] = [root]
        for subview in root.subviews {
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }
}
