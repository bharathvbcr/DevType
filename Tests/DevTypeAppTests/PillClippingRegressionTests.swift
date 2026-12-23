import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Nothing in the snippet editor or on the Snippets page may be cut off without a way to see it.
///
/// Pill rows in both places were single lines in a sideways scroller whose bar hides itself, so
/// the last pills were sliced by the edge. `SnippetEditorPanelSizingTests` missed it because it
/// skips everything inside a clip view. These tests measure what is on screen instead.
@MainActor
final class PillClippingRegressionTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var guideWasDismissed = false
    private var previousInspectorPreference: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        previousInspectorPreference = UserDefaults.standard.object(forKey: SnippetInspectorLayoutPolicy.defaultsKey)
        SnippetInspectorLayoutPolicy.savePersistedVisibility(true)
        ThemeEngine.shared.resetSimulation()
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 2_560, height: 1_600)
    }

    override func tearDown() {
        WindowContentSizeLock.visibleFrameOverride = nil
        ThemeEngine.shared.resetSimulation()
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        SnippetManagerViewController.libraryOverride = nil
        // Setting nil removes the key.
        UserDefaults.standard.set(previousInspectorPreference, forKey: SnippetInspectorLayoutPolicy.defaultsKey)
        if let previousLanguage { LocalizationManager.shared.language = previousLanguage }
        super.tearDown()
    }

    // MARK: - Helpers

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func visible<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        descendants(of: root).compactMap { $0 as? T }.filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func makeEditor(guide: Bool, groups: [SnippetGroup] = [SnippetGroup(name: "General")]) -> (NSPanel, SnippetEditorController) {
        SnippetEditorGuideView.isDismissed = !guide
        let size = NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight)
        let panel = EditorKeyablePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        let controller = SnippetEditorController(
            existing: nil,
            groups: groups,
            currentGroupID: groups.first?.id,
            loc: .shared,
            announcement: { _ in },
            persist: { _, _ in .refused(.failed("test host never persists")) },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(size)
        panel.layoutIfNeeded()
        return (panel, controller)
    }

    /// Every edge of `view` is on screen horizontally, and it has the width its content needs.
    private func assertWholeWidth(_ view: NSView, _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(
            view.frame.width + 0.5, view.intrinsicContentSize.width,
            "\(context) is squeezed to \(view.frame.width)", file: file, line: line
        )
        guard let root = view.window?.contentView ?? view.superview else { return }
        var ancestor = view.superview
        while let current = ancestor {
            let frame = view.convert(view.bounds, to: current)
            XCTAssertGreaterThanOrEqual(frame.minX, current.bounds.minX - 0.5, "\(context) is cut off on the left", file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, current.bounds.maxX + 0.5, "\(context) is cut off on the right", file: file, line: line)
            if current === root { break }
            ancestor = current.superview
        }
    }

    /// Every item of a wrapping row lies inside it, so nothing below can cover a wrapped line.
    private func assertContainsItsItems(_ row: AdaptiveFlowRow, _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        for item in row.arrangedViews where !item.isHidden {
            XCTAssertTrue(
                row.bounds.insetBy(dx: -0.5, dy: -0.5).contains(item.frame),
                "\(context): \(item.frame) leaves its row \(row.bounds)", file: file, line: line
            )
        }
    }

    private func assertFullTextHeight(_ label: NSTextField, _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        let needed = label.cell?.cellSize(forBounds: NSRect(
            x: 0, y: 0, width: label.frame.width, height: .greatestFiniteMagnitude
        )).height ?? 0
        XCTAssertGreaterThanOrEqual(
            label.frame.height + 1, needed,
            "\(context): “\(label.stringValue.prefix(40))” is \(label.frame.height) tall and needs \(needed)",
            file: file, line: line
        )
    }

    /// Runs every `draw(_:)`, on screen or not.
    private func render(_ view: NSView) throws {
        for case let chip as NSButton in descendants(of: view) where !chip.isHiddenOrHasHiddenAncestor {
            let rep = try XCTUnwrap(chip.bitmapImageRepForCachingDisplay(in: chip.bounds))
            chip.cacheDisplay(in: chip.bounds, to: rep)
        }
    }

    private func forEachLanguageAndScale(_ body: (String) throws -> Void) rethrows {
        for language in AppLanguage.concreteCases {
            for scale in [1.0, 1.5] as [CGFloat] {
                LocalizationManager.shared.language = language
                ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: scale))
                try body("\(language) at \(scale)×")
            }
        }
    }

    // MARK: - Snippet editor

    func testEveryEditorPillIsWholeInEveryLanguageAndTextSize() throws {
        try forEachLanguageAndScale { context in
            let (panel, controller) = makeEditor(guide: true)
            defer { panel.close() }
            controller.applyTagSuggestion(.init(
                tags: ["signature", "email-closing"],
                groupName: "General"
            ))
            panel.layoutIfNeeded()

            let root = try XCTUnwrap(panel.contentView)
            let chips: [NSButton] = visible(ToggleChip.self, in: root) + visible(ActionChip.self, in: root)
            XCTAssertEqual(chips.count, 10, context)
            for chip in chips { assertWholeWidth(chip, "\(context): chip “\(chip.title)”") }
            try assertContainsItsItems(XCTUnwrap(controller.chipsRow), "\(context): options")
            try render(root)
            for chip in visible(ToggleChip.self, in: root) {
                XCTAssertFalse(chip.isTitleTruncated, "\(context): chip “\(chip.title)” is shortened")
            }
            for chip in visible(ActionChip.self, in: root) {
                XCTAssertFalse(chip.isTitleTruncated, "\(context): chip “\(chip.title)” is shortened")
            }
            for pill in visible(ComposerPillButton.self, in: root) {
                assertWholeWidth(pill, "\(context): pill “\(pill.title)”")
            }
            let guide = try XCTUnwrap(controller.guideView)
            for starter in guide.starterButtons {
                assertWholeWidth(starter, "\(context): example “\(starter.title)”")
                let frame = starter.convert(starter.bounds, to: guide)
                XCTAssertTrue(guide.bounds.contains(frame), "\(context): example “\(starter.title)” \(frame) leaves the guide \(guide.bounds)")
            }
            assertWholeWidth(controller.tagTokenField, "\(context): tag field")
        }
    }

    /// The state every new user opens: tips showing, nothing typed. All of it fits without
    /// scrolling, and the space the tips give back goes to the replacement editor.
    func testTheOpeningStateFitsAndTheComposerTakesTheSpareHeight() throws {
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let (panel, controller) = makeEditor(guide: true)
            defer { panel.close() }
            let scroll = try XCTUnwrap(controller.sheetScroll)
            XCTAssertFalse(
                scroll.isVerticalScrollingNeeded,
                "\(language): form \(scroll.bodyView.frame.height) in \(scroll.scrollView.contentView.bounds.height)"
            )
            let withTips = controller.editorContainer.frame.height
            controller.dismissGuide()
            panel.layoutIfNeeded()
            XCTAssertGreaterThan(controller.editorContainer.frame.height, withTips + 60, "\(language)")
        }
    }

    /// A 768-point-high screen with a menu bar and a Dock leaves less than the editor's full height.
    func testASmallScreenShrinksTheEditorAndKeepsItsButtonsOnScreen() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_024, height: 684)
        let (panel, controller) = makeEditor(guide: true)
        defer { panel.close() }
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, 652, accuracy: 0.5)
        let root = try XCTUnwrap(panel.contentView)
        for candidate in [controller.cancelButton, controller.saveButton] {
            let button = try XCTUnwrap(candidate)
            let frame = button.convert(button.bounds, to: root)
            XCTAssertTrue(root.bounds.contains(frame), "\(button.title) at \(frame) is outside \(root.bounds)")
        }
    }

    func testAValidationErrorDoesNotFlattenTheFormsCaptions() throws {
        try forEachLanguageAndScale { context in
            let (panel, controller) = makeEditor(guide: true)
            defer { panel.close() }
            controller.triggerField.stringValue = ":ai"
            controller.triggerDidChange()
            let custom = try XCTUnwrap(AITransformKind.allCases.firstIndex(of: .custom))
            controller.aiTransformPopup.selectItem(at: custom + 1)
            controller.replacementView.string = "   "
            controller.saveTapped()
            panel.layoutIfNeeded()

            XCTAssertEqual(controller.bodyErrorStrip?.isHidden, false, context)
            let root = try XCTUnwrap(panel.contentView)
            let loc = LocalizationManager.shared
            for key in ["editor.name", "editor.trigger", "editor.behavior", "editor.delimiterMode", "editor.caseMode"] {
                let caption = try XCTUnwrap(
                    visible(NSTextField.self, in: root).first { !$0.isEditable && $0.stringValue == loc.s(key) },
                    "\(context): \(key)"
                )
                assertFullTextHeight(caption, context)
            }
            let save = try XCTUnwrap(controller.saveButton)
            XCTAssertTrue(root.bounds.contains(save.convert(save.bounds, to: root)), "\(context): Save left the panel")
        }
    }

    func testTheTriggerPillKeepsItsTextBesideALongReplacement() throws {
        let longText = String(repeating: "Thanks for reaching out. ", count: 12)
        for greeting in ["Hello,", "Hello {{fillin:Name}},"] {
            let (panel, controller) = makeEditor(guide: false)
            defer { panel.close() }
            controller.replacementView.string = "\(greeting)\n\n\(longText)"
            controller.refreshPreview()
            panel.layoutIfNeeded()
            // Typed one letter at a time, with a layout after each, as it happens in the app.
            for count in 1..."signature".count {
                controller.triggerField.stringValue = String("signature".prefix(count))
                controller.triggerDidChange()
                panel.layoutIfNeeded()
            }

            let labels = visible(NSTextField.self, in: controller.stage)
            let trigger = try XCTUnwrap(labels.first { $0.stringValue == "signature" }, greeting)
            XCTAssertGreaterThanOrEqual(
                trigger.frame.width + 0.5, trigger.intrinsicContentSize.width,
                "\(greeting): the trigger pill is squeezed"
            )
            let preview = try XCTUnwrap(labels.first { $0.stringValue.hasPrefix("Hello") }, greeting)
            // At equal priority Auto Layout picks which one to squeeze, and it is not always the same.
            XCTAssertGreaterThan(
                trigger.contentCompressionResistancePriority(for: .horizontal),
                preview.contentCompressionResistancePriority(for: .horizontal),
                "the preview must give way before the trigger does"
            )
            XCTAssertFalse(preview.stringValue.contains("\n"), "the preview strip is one line tall")
            for label in labels {
                XCTAssertTrue(
                    controller.stage.bounds.contains(label.convert(label.bounds, to: controller.stage)),
                    "\(greeting): “\(label.stringValue.prefix(20))” leaves the strip"
                )
            }
        }
    }

    func testAConflictSentenceWrapsInsteadOfRunningOffThePanel() {
        let taken = SnippetGroup(name: "General", snippets: [
            SnippetModel(title: "A", triggerKeyword: ";sign-off", replacementText: "a"),
            SnippetModel(title: "B", triggerKeyword: ";signature", replacementText: "b")
        ])
        let (panel, controller) = makeEditor(guide: false, groups: [taken])
        defer { panel.close() }
        controller.triggerField.stringValue = ";sig"
        controller.triggerDidChange()
        panel.layoutIfNeeded()

        let rule = controller.triggerRuleLabel
        XCTAssertFalse(rule.usesSingleLineMode, "single-line mode draws one clipped line whatever the height")
        XCTAssertGreaterThan(rule.attributedStringValue.size().width, rule.frame.width, "the fixture must need two lines")
        assertFullTextHeight(rule, "conflict")
    }

    // MARK: - Snippets page

    private func makeLibrary() throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-pills-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "DevType.PillClipping.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let group = SnippetGroup(name: "Engineering", snippets: [
            SnippetModel(
                title: "Email sign-off",
                triggerKeyword: ";signature-long-form",
                triggerAliases: [";so", ";bye"],
                replacementText: "Best regards, and thanks for the help",
                tags: ["correspondence", "customer-success", "weekly", "extra"]
            )
        ])
        let file = dir.appendingPathComponent("snippets.json")
        try JSONEncoder().encode(SnippetDocument(groups: [group])).write(to: file)
        return SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
    }

    func testEverySnippetsPagePillIsWholeAtEachWidthLanguageAndTextSize() throws {
        SnippetManagerViewController.libraryOverride = try makeLibrary()
        var inspectedWidths: Set<CGFloat> = []
        try forEachLanguageAndScale { context in
            for width in [700, 1_000, 1_280] as [CGFloat] {
                let controller = SnippetManagerViewController()
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: width, height: 560),
                    styleMask: [.titled, .resizable],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = controller.view
                window.setContentSize(NSSize(width: width, height: 560))
                window.layoutIfNeeded()
                controller.tableView.layoutSubtreeIfNeeded()
                controller.groupOutline.layoutSubtreeIfNeeded()

                let place = "\(context), \(Int(width))pt"
                XCTAssertEqual(controller.filterChipButtons.count, SnippetFilterChip.allCases.count)
                XCTAssertGreaterThan(
                    controller.scrollView.frame.height, 150,
                    "\(place): the filter rows leave the list \(controller.scrollView.frame.height)pt"
                )
                for chip in controller.filterChipButtons.values {
                    assertWholeWidth(chip, "\(place): filter “\(chip.title)”")
                }
                let filters = try XCTUnwrap(visible(AdaptiveFlowRow.self, in: controller.view).first {
                    $0.identifier?.rawValue == "manager.filterChips"
                })
                assertContainsItsItems(filters, "\(place): filters")

                let row = try XCTUnwrap(controller.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
                row.layoutSubtreeIfNeeded()
                for pill in visible(PillBadgeView.self, in: row) where pill.text.hasPrefix("#") || pill.text.hasPrefix("+") {
                    let text = try XCTUnwrap(pill.subviews.compactMap { $0 as? NSTextField }.first)
                    XCTAssertGreaterThan(text.frame.width, 8, "\(place): pill “\(pill.text)” is an empty circle")
                    let frame = pill.convert(pill.bounds, to: row)
                    XCTAssertTrue(row.bounds.contains(frame), "\(place): pill “\(pill.text)” leaves its row")
                }

                // The inspector beside the list, showing a snippet rather than its empty state.
                controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                window.layoutIfNeeded()
                let inspector = controller.inspectorController
                if inspector.view.window === window, !inspector.view.isHiddenOrHasHiddenAncestor {
                    inspectedWidths.insert(width)
                    XCTAssertFalse(inspector.titleField.isHiddenOrHasHiddenAncestor, "\(place): no snippet is shown")
                    assertContainsItsItems(inspector.actionRow, "\(place): inspector actions")
                    for button in inspector.actionRow.arrangedViews where !button.isHidden {
                        assertWholeWidth(button, "\(place): inspector action")
                    }
                    for pill in visible(PillBadgeView.self, in: inspector.view) {
                        let text = try XCTUnwrap(pill.subviews.compactMap { $0 as? NSTextField }.first)
                        XCTAssertGreaterThan(text.frame.width, 8, "\(place): inspector pill “\(pill.text)” is an empty circle")
                        let frame = pill.convert(pill.bounds, to: inspector.view)
                        XCTAssertTrue(inspector.view.bounds.contains(frame), "\(place): inspector pill “\(pill.text)” is cut off")
                    }
                }

                for index in 0..<controller.groupOutline.numberOfRows {
                    guard let cell = controller.groupOutline.view(atColumn: 0, row: index, makeIfNecessary: true) as? GroupRowView else { continue }
                    cell.layoutSubtreeIfNeeded()
                    let counts = visible(NSTextField.self, in: cell).filter { Int($0.stringValue) != nil }
                    for count in counts {
                        XCTAssertGreaterThanOrEqual(
                            count.frame.width + 0.5, count.intrinsicContentSize.width,
                            "\(place): a sidebar count is squeezed to \(count.frame.width)"
                        )
                    }
                }
            }
        }
        XCTAssertTrue(inspectedWidths.isSuperset(of: [1_000, 1_280]), "the inspector was never on screen: \(inspectedWidths)")
    }
}
