import AppKit
import XCTest
@testable import ExpanderEngine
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

    func testCleanFormDismissesOnOutsideInteractionAndReleasesSuspension() throws {
        _ = NSApplication.shared
        var completionCount = 0
        var receivedValues: [Int: String]? = [:]
        let panel = FillInPanel.present(
            title: "Clean form",
            fields: [
                FillField(id: 1, name: "Name", kind: .text, defaultValue: "Alice"),
                FillField(id: 2, name: "Role", kind: .popup(options: ["Dev", "PM"]), defaultValue: ""),
                FillField(id: 3, name: "Include footer", kind: .part, defaultValue: "")
            ]
        ) { values in
            completionCount += 1
            receivedValues = values
        }
        defer { panel.close() }

        XCTAssertTrue(hasFillInSuspension(), "Presenting FillInPanel must suspend matching")
        FillInPanel.dismissFromOutsideInteraction()

        XCTAssertEqual(completionCount, 1)
        XCTAssertNil(receivedValues)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(hasFillInSuspension(), "Dismissing a clean form must release matching suspension")
    }

    func testDirtyFormStaysOpenAcrossAllFieldKindsAndTogglesSuspensionWithKeyStatus() throws {
        _ = NSApplication.shared
        let cases: [(String, [FillField], (NSView) throws -> Void, Int, String)] = [
            (
                "text",
                [FillField(id: 1, name: "Name", kind: .text, defaultValue: "Alice")],
                { root in
                    let field = try XCTUnwrap(self.descendants(of: root).compactMap { $0 as? NSTextField }.first(where: \.isEditable))
                    field.stringValue = "Bob"
                },
                1,
                "Bob"
            ),
            (
                "area",
                [FillField(id: 2, name: "Notes", kind: .area, defaultValue: "Draft")],
                { root in
                    let editor = try XCTUnwrap(self.descendants(of: root).compactMap { $0 as? NSTextView }.first)
                    editor.string = "Updated draft"
                },
                2,
                "Updated draft"
            ),
            (
                "popup",
                [FillField(id: 3, name: "Env", kind: .popup(options: ["Staging", "Prod"]), defaultValue: "Staging")],
                { root in
                    let popup = try XCTUnwrap(self.descendants(of: root).compactMap { $0 as? NSPopUpButton }.first)
                    popup.selectItem(at: 1)
                },
                3,
                "Prod"
            ),
            (
                "part",
                [FillField(id: 4, name: "Signature", kind: .part, defaultValue: "yes")],
                { root in
                    let toggle = try XCTUnwrap(self.descendants(of: root).compactMap { $0 as? NSSwitch }.first)
                    toggle.state = .off
                },
                4,
                "no"
            )
        ]

        for (label, fields, mutate, expectedID, expectedValue) in cases {
            var completionCount = 0
            var receivedValues: [Int: String]?
            let panel = FillInPanel.present(title: "Dirty \(label)", fields: fields) { values in
                completionCount += 1
                receivedValues = values
            }
            defer { panel.close() }

            let root = try XCTUnwrap(panel.contentView)
            let unsavedBadge = try XCTUnwrap(
                descendants(of: root).first { $0.identifier?.rawValue == "fillin.unsavedBadge" }
            )
            XCTAssertTrue(unsavedBadge.isHidden, "\(label): unsaved badge must start hidden")

            try mutate(root)

            // Outside click / resign key must keep the dirty panel open, show the badge,
            // and release matching suspension so other apps can expand normally.
            FillInPanel.dismissFromOutsideInteraction()
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)

            XCTAssertEqual(completionCount, 0, "\(label): dirty panel must not cancel on outside interaction")
            XCTAssertFalse(unsavedBadge.isHidden, "\(label): dirty panel must show unsaved-edits indicator")
            XCTAssertFalse(hasFillInSuspension(), "\(label): unfocused dirty panel must not hold matching suspension")

            // Clicking back into the panel re-acquires matching suspension.
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: panel)
            XCTAssertTrue(hasFillInSuspension(), "\(label): refocused dirty panel must re-suspend matching")

            // Submitting via Command-Return preserves the edited value and releases suspension.
            XCTAssertTrue(panel.performKeyEquivalent(with: try returnEvent(for: panel, modifiers: [.command])))
            XCTAssertEqual(completionCount, 1, "\(label): Command-Return must submit")
            XCTAssertEqual(receivedValues?[expectedID], expectedValue, "\(label): edited value must be preserved")
            XCTAssertFalse(hasFillInSuspension(), "\(label): submit must release matching suspension")
        }
    }

    func testMultilineReturnInsertsNewlineAndCommandReturnSubmits() throws {
        _ = NSApplication.shared
        var completionCount = 0
        var receivedValues: [Int: String]?
        let panel = FillInPanel.present(
            title: "Multiline",
            fields: [FillField(id: 1, name: "Notes", kind: .area, defaultValue: "First line")]
        ) { values in
            completionCount += 1
            receivedValues = values
        }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let editor = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        XCTAssertTrue(panel.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))

        XCTAssertTrue(panel.performKeyEquivalent(with: try returnEvent(for: panel)))
        XCTAssertEqual(completionCount, 0, "Plain Return inside .area must not submit")
        XCTAssertEqual(editor.string, "First line\n")

        editor.string += "Second line"
        XCTAssertTrue(panel.performKeyEquivalent(with: try returnEvent(for: panel, modifiers: [.command])))
        XCTAssertEqual(completionCount, 1, "Command-Return must submit from .area")
        XCTAssertEqual(receivedValues?[1], "First line\nSecond line")
    }

    func testPlainReturnSubmitsFromSingleLineTextField() throws {
        _ = NSApplication.shared
        var completionCount = 0
        var receivedValues: [Int: String]?
        let panel = FillInPanel.present(
            title: "Single line",
            fields: [FillField(id: 1, name: "Ticket", kind: .text, defaultValue: "DEV-42")]
        ) { values in
            completionCount += 1
            receivedValues = values
        }
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let textField = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first(where: \.isEditable))
        XCTAssertTrue(panel.makeFirstResponder(textField))

        XCTAssertTrue(panel.performKeyEquivalent(with: try returnEvent(for: panel)))
        XCTAssertEqual(completionCount, 1, "Plain Return in a single-line field must submit")
        XCTAssertEqual(receivedValues?[1], "DEV-42")
    }

    func testInitialFocusTargetsPopupAndPartAndLinksNextKeyViewAcrossAllKinds() throws {
        _ = NSApplication.shared

        // 1. First field is .popup
        let popupPanel = FillInPanel.present(
            title: "Popup first",
            fields: [
                FillField(id: 1, name: "Env", kind: .popup(options: ["Dev", "Prod"]), defaultValue: "Dev"),
                FillField(id: 2, name: "Flag", kind: .part, defaultValue: "yes"),
                FillField(id: 3, name: "Summary", kind: .text, defaultValue: ""),
                FillField(id: 4, name: "Details", kind: .area, defaultValue: "")
            ]
        ) { _ in }
        defer { popupPanel.close() }

        let popupViews = descendants(of: try XCTUnwrap(popupPanel.contentView))
        let popup = try XCTUnwrap(popupViews.compactMap { $0 as? NSPopUpButton }.first)
        let toggle = try XCTUnwrap(popupViews.compactMap { $0 as? NSSwitch }.first)
        let textField = try XCTUnwrap(popupViews.compactMap { $0 as? NSTextField }.first(where: \.isEditable))
        let textView = try XCTUnwrap(popupViews.compactMap { $0 as? NSTextView }.first)

        XCTAssertTrue(popupPanel.firstResponder === popup, "First .popup field must receive initial focus")
        XCTAssertTrue(popup.nextKeyView === toggle)
        XCTAssertTrue(toggle.nextKeyView === textField)
        XCTAssertTrue(textField.nextKeyView === textView)

        popupPanel.close()

        // 2. First field is .part
        let partPanel = FillInPanel.present(
            title: "Part first",
            fields: [
                FillField(id: 1, name: "Include disclaimer", kind: .part, defaultValue: "yes"),
                FillField(id: 2, name: "Name", kind: .text, defaultValue: "")
            ]
        ) { _ in }
        defer { partPanel.close() }

        let partViews = descendants(of: try XCTUnwrap(partPanel.contentView))
        let firstToggle = try XCTUnwrap(partViews.compactMap { $0 as? NSSwitch }.first)
        XCTAssertTrue(partPanel.firstResponder === firstToggle, "First .part field must receive initial focus")
    }

    func testFooterShowsCompactShortcutHintsConditionallyForAreaFields() throws {
        _ = NSApplication.shared

        let singleLinePanel = FillInPanel.present(
            title: "No area",
            fields: [FillField(id: 1, name: "Name", kind: .text, defaultValue: "")]
        ) { _ in }
        let singleLineCaps = descendants(of: try XCTUnwrap(singleLinePanel.contentView))
            .compactMap { $0 as? KeyCapView }
            .map(\.text)
        XCTAssertEqual(singleLineCaps, ["⌘↩", "esc"])
        XCTAssertEqual(singleLinePanel.frame.width, 460, accuracy: 0.5)
        singleLinePanel.close()

        let areaPanel = FillInPanel.present(
            title: "With area",
            fields: [FillField(id: 1, name: "Notes", kind: .area, defaultValue: "")]
        ) { _ in }
        defer { areaPanel.close() }
        let areaCaps = descendants(of: try XCTUnwrap(areaPanel.contentView))
            .compactMap { $0 as? KeyCapView }
            .map(\.text)
        XCTAssertEqual(areaCaps, ["⌘↩", "esc", "↩"])
        XCTAssertEqual(areaPanel.frame.width, 460, accuracy: 0.5)
    }

    func testReactivateFillInTargetAppWaitsUntilCapturedPIDReturnsToFront() {
        var frontmost: pid_t? = 999 // e.g., browser switched to while copying text
        var activateCalls = 0
        var pollCount = 0
        var completed = false

        EventTapEngine.reactivateFillInTargetApp(
            targetPID: 42,
            isTerminated: { false },
            frontmostPID: { frontmost },
            activate: { activateCalls += 1 },
            schedule: { _, action in
                pollCount += 1
                if pollCount == 2 {
                    frontmost = 42
                }
                action()
            },
            completion: {
                completed = true
            }
        )

        XCTAssertEqual(activateCalls, 1)
        XCTAssertEqual(pollCount, 2)
        XCTAssertTrue(completed)
        XCTAssertEqual(frontmost, 42)
    }

    private func hasFillInSuspension() -> Bool {
        EventTapEngine.shared.matchingSuspensionOwners().contains { $0.reason == "FillInPanel" }
    }

    private func returnEvent(
        for panel: NSWindow,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
