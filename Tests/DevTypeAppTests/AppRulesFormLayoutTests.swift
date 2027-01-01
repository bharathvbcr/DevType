import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

/// The App Rules form reads as one column of labels and one column of controls.
@MainActor
final class AppRulesFormLayoutTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        DevTypeAccessibility.textScaleOverride = nil
        ThemeEngine.shared.resetSimulation()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    private func withEditor(
        width: CGFloat,
        textScale: CGFloat,
        _ body: (AppRulesEditorView) throws -> Void
    ) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeAppRulesForm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        DevTypeAccessibility.textScaleOverride = textScale
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: textScale))

        let editor = AppRulesEditorView(
            ruleStore: AppRuleStore(
                fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName),
                selfBundleIdentifierProvider: { "com.devtype.DevType" }
            ),
            timingStore: InjectTimingStore(fileURL: dir.appendingPathComponent("inject-timing.json")),
            excludedSelfBundleID: { "com.devtype.DevType" },
            announcement: { _ in },
            feedbackSound: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 900),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        content.addSubview(editor)
        NSLayoutConstraint.activate([
            editor.topAnchor.constraint(equalTo: content.topAnchor),
            editor.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])
        content.layoutSubtreeIfNeeded()
        try body(editor)
    }

    /// Every control that opens a setting row, in reading order.
    private func leadingControls(of editor: AppRulesEditorView) -> [(name: String, view: NSView)] {
        [
            ("expansion scope", editor.filterModePopup),
            ("global backend", editor.globalBackendPopup),
            ("global paste shortcut", editor.globalShortcutRecorder),
            ("global post-paste actions", editor.globalPostPasteActionsPopup),
            ("global formatting", editor.globalForcePlainTextPopup),
            ("app expansion", editor.appStatusPopup),
            ("app trigger mode", editor.appTriggerModePopup),
            ("app delimiters", editor.appDelimiterSetPopup),
            ("app backend", editor.appBackendPopup),
            ("app paste shortcut", editor.appShortcutRecorder),
            ("app post-paste actions", editor.appPostPasteActionsPopup),
            ("app settle delay", editor.appSettleDelayField),
            ("app keystroke delay", editor.appKeystrokeDelayField),
            ("app backspace delay", editor.appBackspaceDelayField),
            ("app formatting", editor.appForcePlainTextPopup),
            ("app AI policy", editor.appAIEgressPolicyPopup)
        ]
    }

    private func visualMinX(of view: NSView, in container: NSView) -> CGFloat {
        view.convert(view.alignmentRect(forFrame: view.bounds), to: container).minX
    }

    func testEveryControlStartsInOneColumnBesideItsOwnLabel() throws {
        for language in [AppLanguage.en, .ko, .ja] {
            LocalizationManager.shared.language = language
            try withEditor(width: 690, textScale: 1.0) { editor in
                // Show the conditional delimiter row too.
                let withDelimiter = try XCTUnwrap(
                    editor.appTriggerModePopup.itemArray.indices.first { index in
                        editor.appTriggerModePopup.selectItem(at: index)
                        editor.appTriggerModeChanged()
                        return editor.appDelimiterRowForTesting?.isHidden == false
                    },
                    "\(language): no trigger mode shows the delimiter row"
                )
                editor.appTriggerModePopup.selectItem(at: withDelimiter)
                editor.window?.contentView?.layoutSubtreeIfNeeded()

                let controls = leadingControls(of: editor)
                let column = visualMinX(of: controls[0].view, in: editor)
                for (name, control) in controls {
                    XCTAssertEqual(
                        visualMinX(of: control, in: editor), column, accuracy: 1,
                        "\(language): \(name) is out of the control column"
                    )
                    let row = try XCTUnwrap(control.superview as? AdaptiveFlowRow, "\(language): \(name)")
                    let label = try XCTUnwrap(
                        row.arrangedViews.first as? NSTextField,
                        "\(language): \(name) has no label"
                    )
                    XCTAssertFalse(label.stringValue.isEmpty, "\(language): \(name) has an empty label")
                    XCTAssertFalse(label.isEditable, "\(language): \(name) starts with a field, not a label")
                    XCTAssertGreaterThanOrEqual(
                        label.frame.width + 0.5, label.intrinsicContentSize.width,
                        "\(language): \(name) label is truncated"
                    )
                }
            }
        }
    }

    func testColumnFollowsTextScaleAndRowsStayInsideANarrowCard() throws {
        for (width, scale) in [(CGFloat(690), CGFloat(1.5)), (320, 1.0), (320, 1.5)] {
            try withEditor(width: width, textScale: scale) { editor in
                for row in editor.flowRowsForTesting where !row.isHidden {
                    for view in row.arrangedViews where !view.isHidden {
                        XCTAssertLessThanOrEqual(
                            view.frame.maxX, row.bounds.width + 1,
                            "\(width) pt ×\(scale): \(type(of: view)) runs past the card"
                        )
                    }
                }
            }
        }
    }

    /// Rows partition themselves for the width they are given, so the first frame anyone sees must
    /// already have every row exactly as tall as what it shows: no overlap, and no gap left by a
    /// partition made for another width.
    func testFirstFrameHasNoOverlapsOrGapsAtAnyPaneWidth() throws {
        let pane = GeneralPreferencesViewController()
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFront(nil)
        let form = try XCTUnwrap(pane.appRulesEditor.subviews.first as? NSStackView)
        for width in [CGFloat(760), 560, 900] {
            window.setContentSize(NSSize(width: width, height: 1_300))
            window.displayIfNeeded()
            XCTAssertEqual(misplacedRows(in: form), [], "\(width) pt")
        }
    }

    private func misplacedRows(in form: NSStackView) -> [String] {
        let rows = form.arrangedSubviews.filter { !$0.isHidden }
        var problems: [String] = []
        for (upper, lower) in zip(rows, rows.dropFirst()) {
            let gap = upper.alignmentRect(forFrame: upper.frame).minY - lower.alignmentRect(forFrame: lower.frame).maxY
            if abs(gap - form.spacing) > 1 { problems.append("gap \(gap)") }
        }
        for case let row as AdaptiveFlowRow in rows {
            let shown = row.arrangedViews.filter { !$0.isHidden }.map(\.frame)
            let used = shown.reduce(shown[0]) { $0.union($1) }.height
            if row.frame.height > used + 6 { problems.append("row \(row.frame.height) for \(used)") }
        }
        return problems
    }
}
