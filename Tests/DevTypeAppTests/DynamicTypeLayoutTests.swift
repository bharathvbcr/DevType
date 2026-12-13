import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Verifies intrinsic Auto Layout sizing and live `ThemeEngine` height/font propagation at 1.5x
/// Dynamic Type across DevType's native macOS surfaces without regressing 1.0x geometry.
@MainActor
final class DynamicTypeLayoutTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
    }

    override func tearDown() {
        InlineSearchPanel.close()
        AIActionPanel.close()
        AIPreviewPanel.close()
        MacroPalettePanel.dismiss()
        GroupEditorSheet.dismiss()
        SnippetAppScopeSheet.dismiss()
        SnippetConflictResolverSheet.dismiss()
        ToastPanel.dismiss()
        ThemeEngine.shared.resetSimulation()
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeHostWindow(size: NSSize = NSSize(width: 960, height: 640)) -> NSWindow {
        NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func assertNoClippedControls(
        in root: NSView,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for view in descendants(of: root) where !view.isHiddenOrHasHiddenAncestor {
            if let capsule = view as? CapsuleButton {
                let intrinsic = capsule.intrinsicContentSize.height
                if intrinsic > 0 {
                    XCTAssertGreaterThanOrEqual(
                        capsule.frame.height + 0.5,
                        intrinsic,
                        "\(context): CapsuleButton '\(capsule.title)' clipped (\(capsule.frame.height) < \(intrinsic))",
                        file: file,
                        line: line
                    )
                }
            } else if let pill = view as? PillBadgeView {
                let fitting = pill.fittingSize.height
                if fitting > 0 {
                    XCTAssertGreaterThanOrEqual(
                        pill.frame.height + 0.5,
                        fitting,
                        "\(context): PillBadgeView clipped (\(pill.frame.height) < \(fitting))",
                        file: file,
                        line: line
                    )
                }
            } else if let navRow = view as? SidebarNavRow {
                let intrinsic = navRow.intrinsicContentSize.height
                XCTAssertGreaterThanOrEqual(
                    navRow.frame.height + 0.5,
                    intrinsic,
                    "\(context): SidebarNavRow '\(navRow.title)' clipped (\(navRow.frame.height) < \(intrinsic))",
                    file: file,
                    line: line
                )
            } else if let field = view as? NSTextField, field.isEditable {
                let intrinsic = field.intrinsicContentSize.height
                if intrinsic > 0 {
                    XCTAssertGreaterThanOrEqual(
                        field.frame.height + 0.5,
                        intrinsic,
                        "\(context): editable NSTextField clipped (\(field.frame.height) < \(intrinsic))",
                        file: file,
                        line: line
                    )
                }
            }
        }
    }

    private func makeTempStore(groups: [SnippetGroup]) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-dt-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        let store = SnippetStore(fileURL: dir.appendingPathComponent("snippets.json"))
        _ = store.saveGroups(groups)
        return store
    }

    // MARK: - Surface 1: Snippet Manager & MarqueeLabel

    func testSnippetManagerBarsAndFilterStripScaleAtOnePointFiveWithoutClipping() {
        let controller = SnippetManagerViewController()
        let window = makeHostWindow(size: NSSize(width: 960, height: 680))
        window.contentViewController = controller
        settle(window)

        let filterOverflow = descendants(of: controller.view).first {
            $0.identifier?.rawValue == "manager.filterOverflow"
        }
        XCTAssertNotNil(filterOverflow)
        let baseFilterHeight = filterOverflow?.frame.height ?? 0
        XCTAssertEqual(baseFilterHeight, 42, accuracy: 0.5)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        settle(window)

        XCTAssertEqual(filterOverflow?.frame.height ?? 0, 55, accuracy: 0.5)
        assertNoClippedControls(in: controller.view, context: "SnippetManagerViewController@1.5x")
    }

    func testMarqueeLabelStyleInitializerScalesLiveFromOneToOnePointFive() {
        let marquee = MarqueeLabel(style: .caption2, color: DevTypeTheme.textSecondary)
        marquee.text = "Preview text that scales with Dynamic Type"
        let baseHeight = marquee.intrinsicContentSize.height

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        XCTAssertGreaterThan(marquee.intrinsicContentSize.height, baseHeight)
    }

    // MARK: - Surface 2: Preferences SidebarNavRow

    func testSidebarNavRowScalesLiveFromOneToOnePointFiveAndNeverClips() {
        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = makeHostWindow(size: NSSize(width: 820, height: 640))
        window.contentViewController = controller
        settle(window)

        let rows = descendants(of: controller.view).compactMap { $0 as? SidebarNavRow }
        XCTAssertFalse(rows.isEmpty)
        let baseHeight = rows[0].intrinsicContentSize.height
        XCTAssertEqual(baseHeight, 30, accuracy: 0.5)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        settle(window)

        XCTAssertGreaterThan(rows[0].intrinsicContentSize.height, baseHeight)
        assertNoClippedControls(in: controller.view, context: "PreferencesViewController@1.5x")
    }

    // MARK: - Surface 3: Inline Search Panel

    func testInlineSearchPanelSearchFieldAndPlaceholderScaleLiveAtOnePointFive() throws {
        let store = try makeTempStore(groups: [
            SnippetGroup(name: "General", snippets: [
                SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello")
            ])
        ])
        InlineSearchPanel.open(store: store, mode: .insert) { _, _, _ in }
        let deadline = Date(timeIntervalSinceNow: 2.0)
        while !InlineSearchPanel.isOpen, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        XCTAssertTrue(InlineSearchPanel.isOpen)

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && $0.contentView is AdaptivePanelContainer
            }
        )
        settle(panel)
        let content = try XCTUnwrap(panel.contentView)
        let searchField = try XCTUnwrap(
            descendants(of: content).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        let basePlaceholderSize = (
            searchField.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )?.pointSize ?? 0

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        settle(panel)

        let scaledPlaceholderSize = (
            searchField.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )?.pointSize ?? 0
        XCTAssertGreaterThan(scaledPlaceholderSize, basePlaceholderSize)
        assertNoClippedControls(in: content, context: "InlineSearchPanel@1.5x")
    }

    // MARK: - Surface 4: AI Action Panel

    func testAIActionPanelFieldsAndPreviewBoxDoNotClipAtOnePointFive() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        AIActionPanel.present(
            input: "Sample selected text for AI transform",
            source: .selection,
            onPick: { _, _ in }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && $0.contentView is GlassContainerView
            }
        )
        settle(panel)
        let content = try XCTUnwrap(panel.contentView)
        assertNoClippedControls(in: content, context: "AIActionPanel@1.5x")
    }

    // MARK: - Surface 4: Macro Palette Panel

    func testMacroPaletteSearchFieldAndPlaceholderScaleLiveAtOnePointFive() throws {
        let host = makeHostWindow(size: NSSize(width: 720, height: 540))
        host.orderFront(nil)
        XCTAssertTrue(MacroPalettePanel.present(from: host, onInsert: { _ in }))

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                String(describing: type(of: $0)).contains("MacroPaletteKeyablePanel")
            }
        )
        settle(panel)
        let content = try XCTUnwrap(panel.contentView)
        let searchField = try XCTUnwrap(
            descendants(of: content).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        let basePlaceholderSize = (
            searchField.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )?.pointSize ?? 0

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        settle(panel)

        let scaledPlaceholderSize = (
            searchField.placeholderAttributedString?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )?.pointSize ?? 0
        XCTAssertGreaterThan(scaledPlaceholderSize, basePlaceholderSize)
        assertNoClippedControls(in: content, context: "MacroPalettePanel@1.5x")
    }

    // MARK: - Surface 5: AI Preview Panel

    func testAIPreviewPlainResultAndSplitHeadersScaleLiveWithoutReopening() throws {
        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .removeMarkdown,
            sourceApp: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView
            }
        )
        settle(panel)
        let content = try XCTUnwrap(panel.contentView)
        let textView = try XCTUnwrap(
            descendants(of: content).compactMap { $0 as? NSTextView }.first
        )
        let originalHeaderText = LocalizationManager.shared.s("ai.preview.diff.original")
        let originalHeader = try XCTUnwrap(
            descendants(of: content).compactMap { $0 as? NSTextField }
                .first { $0.stringValue == originalHeaderText }
        )

        let baseResultFont = (
            textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )?.pointSize ?? 0
        let baseHeaderFont = originalHeader.font?.pointSize ?? 0

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        settle(panel)

        let scaledResultFont = (
            textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )?.pointSize ?? 0
        let scaledHeaderFont = originalHeader.font?.pointSize ?? 0

        XCTAssertGreaterThan(scaledResultFont, baseResultFont)
        XCTAssertGreaterThan(scaledHeaderFont, baseHeaderFont)
        assertNoClippedControls(in: content, context: "AIPreviewPanel@1.5x")
    }

    // MARK: - Surface 6: Group Editor Sheet

    func testGroupEditorSymbolFieldDoesNotClipAtOnePointFive() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        let host = makeHostWindow(size: NSSize(width: 720, height: 640))
        host.orderFront(nil)
        GroupEditorSheet.present(
            from: host,
            existing: nil,
            validate: { _ in nil },
            completion: { _ in }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                String(describing: type(of: $0)).contains("GroupEditorKeyablePanel")
            }
        )
        settle(panel)
        let content = try XCTUnwrap(panel.contentView)
        assertNoClippedControls(in: content, context: "GroupEditorSheet@1.5x")
    }

    // MARK: - Surface 7: Snippet App Scope Sheet

    func testAppScopeSheetScalesScrollAndBundleFieldAtOnePointFive() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        let host = makeHostWindow(size: NSSize(width: 720, height: 640))
        host.orderFront(nil)
        SnippetAppScopeSheet.present(
            from: host,
            scope: .unscoped,
            completion: { _ in }
        )
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                String(describing: type(of: $0)).contains("AppScopeKeyablePanel")
            }
        )
        settle(panel)
        let content = try XCTUnwrap(panel.contentView)
        assertNoClippedControls(in: content, context: "SnippetAppScopeSheet@1.5x")
    }

    // MARK: - Surface 8: Conflict Resolver Sheet

    func testConflictResolverLayoutFitsStackedButtonsAndRenameFieldAtOnePointFive() throws {
        let oneX = ThemeSnapshot(textScale: 1.0)
        let oneFiveX = ThemeSnapshot(textScale: 1.5)

        XCTAssertEqual(
            ConflictResolverLayout.rowHeight(snippetCount: 2, hasExpandedInlineRename: false, for: oneX),
            ConflictResolverLayout.rowHeight(snippetCount: 2, hasExpandedInlineRename: false)
        )
        XCTAssertGreaterThanOrEqual(
            ConflictResolverLayout.snippetRowHeight(for: oneFiveX),
            oneFiveX.controlHeight * 2 + 12
        )

        let dupA = SnippetModel(title: "Alpha", triggerKeyword: ":dup", replacementText: "first")
        let dupB = SnippetModel(title: "Beta", triggerKeyword: ":dup", replacementText: "second")
        let store = try makeTempStore(groups: [SnippetGroup(name: "General", snippets: [dupA, dupB])])

        ThemeEngine.shared.applySimulatedSnapshot(oneFiveX)
        let controller = SnippetConflictResolverSheet(store: store)
        let window = makeHostWindow(size: NSSize(width: 720, height: 640))
        window.contentViewController = controller
        settle(window)

        let table = try XCTUnwrap(descendants(of: controller.view).compactMap { $0 as? NSTableView }.first)
        XCTAssertGreaterThan(table.numberOfRows, 0)
        let rowHeight = controller.tableView(table, heightOfRow: 0)
        XCTAssertEqual(
            rowHeight,
            ConflictResolverLayout.rowHeight(snippetCount: 2, hasExpandedInlineRename: false, for: oneFiveX),
            accuracy: 0.5
        )
        assertNoClippedControls(in: controller.view, context: "SnippetConflictResolverSheet@1.5x")
    }

    // MARK: - Surface 9: Toast Panel

    func testToastPanelExpandsBeyondSixtyFourPointsAtOnePointFiveForTwoLineDetail() {
        let title = "Snippet copied to clipboard"
        let detail = "This is a longer two-line confirmation detail message that wraps cleanly at 1.5x Dynamic Type."

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let baseContent = ToastPanel.makeContent(message: title, detail: "Short detail", symbol: "checkmark.circle.fill")
        XCTAssertEqual(baseContent.frame.height, ToastPanel.minimumPanelHeight, accuracy: 0.5)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        let scaledContent = ToastPanel.makeContent(message: title, detail: detail, symbol: "checkmark.circle.fill")
        XCTAssertGreaterThan(scaledContent.frame.height, ToastPanel.minimumPanelHeight)

        for label in descendants(of: scaledContent).compactMap({ $0 as? NSTextField }) {
            XCTAssertGreaterThanOrEqual(
                label.frame.height + 0.5,
                label.fittingSize.height,
                "ToastPanel label clipped at 1.5x (\(label.frame.height) < \(label.fittingSize.height))"
            )
        }
    }
}
