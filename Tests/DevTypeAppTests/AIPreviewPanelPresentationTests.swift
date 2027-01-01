import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// What the AI preview panel is allowed to look like, measured on the real panel.
///
/// Everything here runs the local `removeMarkdown` transform, which answers synchronously
/// with no model in the loop, so these cases hold on every machine and in CI. The
/// model-driven behaviour lives in `AIPreviewSupersessionTests`.
@MainActor
final class AIPreviewPanelPresentationTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        DevTypeAccessibility.prefersKeyboardOperablePanelsOverride = false
        AIPreviewPanel.close()
    }

    override func tearDown() {
        AIPreviewPanel.close()
        InlineRewriteBarPanel.close()
        WindowContentSizeLock.visibleFrameOverride = nil
        DevTypeAccessibility.reduceMotionOverride = nil
        DevTypeAccessibility.prefersKeyboardOperablePanelsOverride = nil
        ThemeEngine.shared.resetSimulation()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    // MARK: - Fixtures

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func openPanel() throws -> NSPanel {
        try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? NSPanel }
                .first { $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView }
        )
    }

    private func present(_ input: String, kind: AITransformKind = .removeMarkdown) throws -> NSPanel {
        AIPreviewPanel.present(
            input: input,
            kind: kind,
            sourceApp: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") }
        )
        let panel = try openPanel()
        panel.contentView?.layoutSubtreeIfNeeded()
        return panel
    }

    private func button(action selector: String, in panel: NSPanel) throws -> NSButton {
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        return try XCTUnwrap(views.compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString(selector) })
    }

    private func pillTexts(in panel: NSPanel) throws -> [String] {
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        return views.compactMap { $0 as? PillBadgeView }
            .filter { !$0.isHidden }
            .flatMap { descendants(of: $0).compactMap { ($0 as? NSTextField)?.stringValue } }
            .filter { !$0.isEmpty }
    }

    // MARK: - Declared size

    /// `panelSize` is the number `positionNearTop` centres on and the number the error
    /// label sizes its wrap width from, so a panel that lays out wider than it declares
    /// makes both of them wrong. The header used to push it to 652pt against a declared
    /// 560, in every shipped language.
    func testPanelNeverExceedsItsDeclaredSizeInAnyLanguage() throws {
        for language in AppLanguage.allCases where language != .system {
            LocalizationManager.shared.language = language
            for kind in AITransformKind.builtInPalette {
                let panel = try present("# Heading\n\n**bold** body", kind: kind)
                let content = try XCTUnwrap(panel.contentView)
                XCTAssertLessThanOrEqual(
                    content.frame.width,
                    AIPreviewPanel.panelSize.width,
                    "\(language.rawValue)/\(kind.rawValue): content is wider than the declared panel"
                )
                XCTAssertLessThanOrEqual(
                    content.frame.height,
                    AIPreviewPanel.panelSize.height,
                    "\(language.rawValue)/\(kind.rawValue): content is taller than the declared panel"
                )
                AIPreviewPanel.close()
            }
        }
    }

    /// The panel is placed by `FloatingPanelChrome.positionNearTop`, which centres it using
    /// the size it has *before* layout. A panel that then grows is left off-centre by half
    /// of whatever it grew — 46pt, in the shipped build.
    func testPanelIsHorizontallyCentredOnTheScreenItOpensOn() throws {
        let panel = try present("# Heading\n\nbody")
        let screen = try XCTUnwrap(
            NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
                ?? NSScreen.main
        )
        XCTAssertEqual(
            panel.frame.midX,
            screen.visibleFrame.midX,
            accuracy: 1,
            "The preview must be centred on the width it actually has"
        )
    }

    /// Every action stays inside the panel — the failure this guards is a footer that
    /// leaves the frame once the header stops being allowed to widen it.
    func testEveryActionStaysInsideThePanel() throws {
        let panel = try present("# Heading\n\n**bold** body")
        let content = try XCTUnwrap(panel.contentView)
        let buttons = descendants(of: content).compactMap { $0 as? NSButton }
            .filter { !$0.isHidden && !($0 is NSPopUpButton) }
        XCTAssertGreaterThanOrEqual(buttons.count, 5)
        for button in buttons {
            let frame = button.convert(button.bounds, to: content)
            XCTAssertTrue(
                content.bounds.contains(frame),
                "\(button.title) at \(frame) escapes the panel \(content.bounds)"
            )
        }
    }

    // MARK: - What a result is

    /// `AITransformFlow.runDirect` refuses to inject a blank answer and `generateRaw`
    /// refuses to return one, but the preview runs `AILocalTransform` itself — ahead of
    /// both — so a whitespace-only selection arrived as a `.success` with Replace live,
    /// offering to overwrite the selection with nothing.
    func testWhitespaceOnlyResultIsReportedAsAFailureRatherThanOfferedForReplace() throws {
        let panel = try present("   \n\t  \n ")
        let content = try XCTUnwrap(panel.contentView)

        for selector in ["replaceTapped", "replaceAndCopyTapped", "copyTapped"] {
            XCTAssertFalse(
                try button(action: selector, in: panel).isEnabled,
                "\(selector) must not be offered for a blank result"
            )
        }
        let errorLabels = descendants(of: content).compactMap { $0 as? NSTextField }
            .filter { !$0.isHidden && $0.stringValue == LocalizationManager.shared.s("ai.error.decoding") }
        XCTAssertEqual(errorLabels.count, 1, "A blank answer has to say it failed")
    }

    /// A real result enables the three actions that consume it and stops the spinner.
    func testCompletedLocalTransformShowsItsTextAndEnablesTheActions() throws {
        let panel = try present("# Heading\n\nSome **bold** body text.")
        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let spinner = try XCTUnwrap(views.compactMap { $0 as? NSProgressIndicator }.first)

        XCTAssertEqual(textView.string, "Heading\n\nSome bold body text.")
        XCTAssertFalse(textView.enclosingScrollView?.isHidden ?? true)
        XCTAssertTrue(spinner.isHidden)
        for selector in ["replaceTapped", "replaceAndCopyTapped", "copyTapped", "retryTapped"] {
            XCTAssertTrue(try button(action: selector, in: panel).isEnabled, selector)
        }
    }

    // MARK: - The result is actually drawn

    /// The union of the laid-out text, in the text view's own coordinates.
    ///
    /// Reads TextKit 2 first and only falls back to `layoutManager`: touching
    /// `layoutManager` on a TextKit 2 view forces a permanent downgrade to TextKit 1, so
    /// asking in the wrong order would measure a different text system than the one the
    /// panel actually draws with.
    private func laidOutTextRect(_ textView: NSTextView) -> NSRect {
        if let layout = textView.textLayoutManager {
            layout.ensureLayout(for: layout.documentRange)
            var union = NSRect.null
            layout.enumerateTextLayoutFragments(
                from: layout.documentRange.location,
                options: [.ensuresLayout]
            ) { fragment in
                union = union.union(fragment.layoutFragmentFrame)
                return true
            }
            return union.isNull ? .zero : union
        }
        guard let manager = textView.layoutManager, let container = textView.textContainer else {
            return .zero
        }
        manager.ensureLayout(for: container)
        return manager.usedRect(for: container)
    }

    /// A result the user cannot see is not a preview.
    ///
    /// `textView.string` and `enclosingScrollView.isHidden` were the only things asserted
    /// about the result, and both stay correct when the text is never drawn: the panel
    /// builds its text view with a bare `NSTextView()`, whose frame and text container are
    /// zero-sized, and hands it straight to `scrollView.documentView` without the six
    /// document-view sizing properties every other text view in this app sets
    /// (`AlertPresenter`, `TestExpansionLab`, `PermissionDiagnosticsController`,
    /// `SnippetEditorSheet`). The string reaches the text storage, VoiceOver reads it and
    /// Replace inserts it — nothing lays it out, so the panel renders an empty box.
    func testCompletedResultIsLaidOutAndNotJustStored() throws {
        let panel = try present("""
        # Heading

        Some **bold** body text that runs on for long enough to wrap onto more than one \
        line inside the preview's text area.
        """)
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let scrollView = try XCTUnwrap(textView.enclosingScrollView)
        panel.contentView?.layoutSubtreeIfNeeded()

        let viewport = scrollView.contentView.bounds.width
        XCTAssertGreaterThan(viewport, 0, "precondition: the scroll view must have a viewport")

        XCTAssertEqual(
            textView.frame.width,
            viewport,
            accuracy: 1,
            "The document view must fill its viewport, not keep its zero init frame"
        )

        let drawn = laidOutTextRect(textView)
        XCTAssertGreaterThan(
            drawn.width,
            0,
            "The result is stored but never laid out — text view frame \(textView.frame), "
                + "container \(String(describing: textView.textContainer?.size))"
        )
        XCTAssertGreaterThan(drawn.height, 0, "The result has no drawn height: \(drawn)")
        XCTAssertTrue(
            drawn.intersects(textView.bounds),
            "The text lays out at \(drawn), outside the text view's own bounds \(textView.bounds)"
        )
    }

    /// The result text view must be *configured* to fill its viewport, not merely happen to.
    ///
    /// A document view is not sized by its scroll view; it fills the viewport only if it is
    /// told to. The panel builds its text view with a bare `NSTextView()` — a zero frame —
    /// and assigns it as `documentView` without any of the document-view sizing that
    /// `AlertPresenter`, `TestExpansionLab`, `PermissionDiagnosticsController` and
    /// `SnippetEditorSheet` all set, so its width is whatever AppKit gave it at birth and
    /// nothing ever corrects it. In this process that is the viewport width and the text
    /// draws; on the shipped 1.2.0 build it is zero, and the panel's accessibility tree
    /// reads `AXScrollArea [632x277]` wrapping `AXTextArea [0x277]` carrying the full
    /// result — present, announced to VoiceOver, insertable by Replace, and drawn nowhere.
    ///
    /// Asserting the geometry at one instant cannot tell those two apart, so assert the
    /// contract that makes the width correct at *every* instant.
    func testResultTextViewIsConfiguredToFillItsViewport() throws {
        let panel = try present("# Heading\n\nbody text long enough to need a real width")
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        panel.contentView?.layoutSubtreeIfNeeded()

        XCTAssertTrue(
            textView.autoresizingMask.contains(.width),
            "The document view must follow its viewport's width; mask is \(textView.autoresizingMask)"
        )
        XCTAssertTrue(textView.isVerticallyResizable, "must grow downwards as the answer arrives")
        XCTAssertFalse(textView.isHorizontallyResizable, "the preview wraps, it does not scroll sideways")
        XCTAssertEqual(
            textView.maxSize.width,
            CGFloat.greatestFiniteMagnitude,
            "A maxSize captured from the viewport at birth caps the width forever: \(textView.maxSize)"
        )
        // `minSize` is deliberately not asserted: AppKit overwrites it with the clip view's
        // size when the document view is installed, so its value reports what the scroll
        // view did, not what the panel asked for. `maxSize` above is the one that binds.
        XCTAssertLessThanOrEqual(
            textView.minSize.width,
            AIPreviewPanel.panelSize.width,
            "minSize must never demand more width than the panel has"
        )
        XCTAssertEqual(
            textView.textContainer?.widthTracksTextView,
            true,
            "the text container has to follow the text view, or the glyphs wrap to the old width"
        )
    }

    /// The result text view must track the width of its viewport.
    ///
    /// This is the defect behind "the preview shows no text". Measured on the shipped
    /// 1.2.0 build, the panel's accessibility tree reads:
    ///
    ///     AXScrollArea [632x277]
    ///       AXTextArea  [0x277]  VALUE(134)="we were talking about the api design…"
    ///
    /// — the full result is in the text view and the text view is zero points wide, so
    /// there is nowhere for it to draw. The panel builds it with a bare `NSTextView()`
    /// (a zero frame) and assigns it as `documentView` without the document-view sizing
    /// every other text view in this app sets, so nothing ever ties its width to the clip
    /// view's. Whether the initial layout happens to give it a width depends on when the
    /// scroll view is first tiled; the panel animates its frame in from a smaller size,
    /// so the width it is given at birth is not the width it must end up with.
    func testResultTextViewTracksItsViewportWidth() throws {
        let panel = try present("# Heading\n\nbody text long enough to need a real width")
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let scrollView = try XCTUnwrap(textView.enclosingScrollView)
        panel.contentView?.layoutSubtreeIfNeeded()

        // `FloatingPanelChrome.animateIn` starts the panel 24pt narrower than its final
        // size and grows it, so the viewport width genuinely changes after the text view
        // is installed. Drive the same change directly.
        for width in [AIPreviewPanel.panelSize.width - 90, AIPreviewPanel.panelSize.width] {
            panel.setContentSize(NSSize(width: width, height: AIPreviewPanel.panelSize.height))
            panel.contentView?.layoutSubtreeIfNeeded()
            scrollView.layoutSubtreeIfNeeded()

            XCTAssertEqual(
                textView.frame.width,
                scrollView.contentView.bounds.width,
                accuracy: 1,
                "At panel width \(width) the document view is \(textView.frame.width)pt wide "
                    + "inside a \(scrollView.contentView.bounds.width)pt viewport — text cannot draw"
            )
            XCTAssertGreaterThan(
                laidOutTextRect(textView).width,
                0,
                "Nothing is laid out at panel width \(width): frame \(textView.frame)"
            )
        }
    }

    /// The same guarantee while the answer is still streaming: partials go down the
    /// `applyPartial` path, which is a different assignment from the completion's.
    func testStreamingPartialIsLaidOutTheSameWayAFinalResultIs() throws {
        let panel = try present("# Heading\n\n**bold** body")
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        panel.contentView?.layoutSubtreeIfNeeded()

        textView.string = "a streamed partial answer arriving one chunk at a time"
        panel.contentView?.layoutSubtreeIfNeeded()

        let drawn = laidOutTextRect(textView)
        XCTAssertGreaterThan(drawn.width, 0, "A partial must lay out too: frame \(textView.frame)")
        XCTAssertGreaterThan(drawn.height, 0, "A partial must lay out too: \(drawn)")
    }

    // MARK: - Delta pills

    /// The pills report a change. `%d` signs a loss and not a gain, so a result that grew
    /// read "8 chars" — indistinguishable from a result that *is* 8 characters long.
    ///
    /// Only a lengthening transform exercises the gain, and every transform that lengthens
    /// text needs the model, so the rule is checked directly as well as through the panel.
    func testDeltaPillLabelsCarryASignInBothDirections() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        XCTAssertEqual(AIPreviewDelta.label(8, key: "ai.preview.delta.chars", loc: loc), "+8 chars")
        XCTAssertEqual(AIPreviewDelta.label(1, key: "ai.preview.delta.words", loc: loc), "+1 words")
        XCTAssertEqual(AIPreviewDelta.label(0, key: "ai.preview.delta.chars", loc: loc), "0 chars")
        XCTAssertEqual(AIPreviewDelta.label(-6, key: "ai.preview.delta.chars", loc: loc), "-6 chars")

        // The sign goes in front of the number in every shipped table, so prefixing holds.
        for language in AppLanguage.allCases where language != .system {
            LocalizationManager.shared.language = language
            let gained = AIPreviewDelta.label(3, key: "ai.preview.delta.words", loc: loc)
            let lost = AIPreviewDelta.label(-3, key: "ai.preview.delta.words", loc: loc)
            XCTAssertTrue(gained.hasPrefix("+3"), "\(language.rawValue): \(gained)")
            XCTAssertTrue(lost.hasPrefix("-3"), "\(language.rawValue): \(lost)")
        }
    }

    func testDeltaPillsRenderAgainstTheSelectionTheTransformWasGiven() throws {
        LocalizationManager.shared.language = .en

        // The route badge shares the header with the two delta pills.
        let route = LocalizationManager.shared.s("ai.route.local")
        let shorter = try present("# Heading\n\n**bold**")
        let shorterPills = try pillTexts(in: shorter)
        XCTAssertEqual(shorterPills.filter { $0 == route }.count, 1, "\(shorterPills)")
        let shortened = shorterPills.filter { $0 != route }
        XCTAssertEqual(shortened.count, 2, "\(shorterPills)")
        XCTAssertTrue(
            shortened.allSatisfy { $0.hasPrefix("-") },
            "A shortened result must read as a loss: \(shortened)"
        )
        AIPreviewPanel.close()

        // No Markdown to remove: the transform is the identity, so both deltas are zero.
        let same = try present("plain body text")
        XCTAssertEqual(try pillTexts(in: same).sorted(), ["0 chars", "0 words", route].sorted())
    }

    func testDeltaWordCountIgnoresRunsOfWhitespaceAndNewlines() {
        XCTAssertEqual(AIPreviewDelta.words(in: ""), 0)
        XCTAssertEqual(AIPreviewDelta.words(in: "   \n\t "), 0)
        XCTAssertEqual(AIPreviewDelta.words(in: "one"), 1)
        XCTAssertEqual(AIPreviewDelta.words(in: "  one   two \n\n three\t"), 3)
    }

    // MARK: - Reopening

    /// Presenting again replaces the panel rather than stacking a second one.
    func testPresentingTwiceLeavesExactlyOnePreviewPanel() throws {
        _ = try present("# One\n\nbody one")
        _ = try present("# Two\n\nbody two")

        let panels = NSApp.windows
            .compactMap { $0 as? NSPanel }
            .filter { $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView }
        XCTAssertEqual(panels.count, 1)

        let textView = try XCTUnwrap(
            descendants(of: try XCTUnwrap(panels[0].contentView))
                .compactMap { $0 as? NSTextView }.first
        )
        XCTAssertEqual(textView.string, "Two\n\nbody two")
    }

    // MARK: - Accessible Diff Modes

    func testDiffToolbarAndSideBySidePanesRespectBoundsAndAccessibilityAcrossLanguages() throws {
        for language in AppLanguage.allCases where language != .system {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            let input = "# Heading\n\n**bold** body"
            let panel = try present(input, kind: .removeMarkdown)
            let content = try XCTUnwrap(panel.contentView)

            let diffControl = try XCTUnwrap(
                descendants(of: content).compactMap { $0 as? NSSegmentedControl }.first
            )
            XCTAssertTrue(
                diffControl.isHiddenOrHasHiddenAncestor,
                "\(language.rawValue): diff toolbar must stay hidden in normal preview mode"
            )

            let diffButton = try button(action: "diffTapped", in: panel)
            XCTAssertTrue(diffButton.isEnabled)
            diffButton.performClick(nil)
            content.layoutSubtreeIfNeeded()

            XCTAssertFalse(
                diffControl.isHiddenOrHasHiddenAncestor,
                "\(language.rawValue): diff toolbar must appear when diff mode is active"
            )
            XCTAssertEqual(diffControl.segmentCount, 2)
            XCTAssertEqual(diffControl.label(forSegment: 0), loc.s("ai.preview.mode.unified"))
            XCTAssertEqual(diffControl.label(forSegment: 1), loc.s("ai.preview.mode.split"))
            XCTAssertLessThanOrEqual(content.frame.width, AIPreviewPanel.panelSize.width)
            XCTAssertLessThanOrEqual(content.frame.height, AIPreviewPanel.panelSize.height)

            let unifiedControlFrame = diffControl.convert(diffControl.bounds, to: content)
            XCTAssertTrue(
                content.bounds.contains(unifiedControlFrame),
                "\(language.rawValue): diff mode control escapes panel in unified mode"
            )

            // Switch to Side by Side mode
            diffControl.selectedSegment = 1
            diffControl.sendAction(diffControl.action, to: diffControl.target)
            content.layoutSubtreeIfNeeded()

            XCTAssertLessThanOrEqual(content.frame.width, AIPreviewPanel.panelSize.width)
            XCTAssertLessThanOrEqual(content.frame.height, AIPreviewPanel.panelSize.height)

            let visibleButtons = descendants(of: content).compactMap { $0 as? NSButton }
                .filter { !$0.isHiddenOrHasHiddenAncestor && !($0 is NSPopUpButton) }
            for btn in visibleButtons {
                let frame = btn.convert(btn.bounds, to: content)
                XCTAssertTrue(
                    content.bounds.contains(frame),
                    "\(language.rawValue): \(btn.title) escapes panel in Side by Side mode"
                )
            }

            let splitTable = try XCTUnwrap(
                visibleSplitDiffTable(in: content),
                "\(language.rawValue): Side by Side mode must display AIPreviewSplitDiffTableView"
            )
            XCTAssertEqual(
                splitTable.tableView.tableColumns.count,
                2,
                "\(language.rawValue): Side by Side table must render Original and Transformed columns"
            )
            XCTAssertEqual(
                splitTable.tableView.tableColumns.map(\.title),
                [loc.s("ai.preview.diff.original"), loc.s("ai.preview.diff.transformed")],
                "\(language.rawValue): Side by Side columns must carry localized titles"
            )
            XCTAssertGreaterThan(
                splitTable.tableView.numberOfRows,
                0,
                "\(language.rawValue): Side by Side table must render aligned hunk rows"
            )
            XCTAssertEqual(
                splitTable.tableView.accessibilityLabel(),
                loc.s("ai.preview.diff.splitAccessibilityLabel")
            )
            let firstRow = try XCTUnwrap(splitTable.tableView(splitTable.tableView, rowViewForRow: 0))
            XCTAssertEqual(firstRow.accessibilityRole(), .row)
            XCTAssertEqual(
                firstRow.accessibilityLabel(),
                AIPreviewWordDiff.accessibilityDescription(for: splitTable.hunks[0], loc: loc),
                "\(language.rawValue): Side by Side row must expose localized VoiceOver hunk description"
            )

            // Toggle diff off -> back to single normal preview with no diff chrome
            diffButton.performClick(nil)
            content.layoutSubtreeIfNeeded()
            XCTAssertTrue(
                diffControl.isHiddenOrHasHiddenAncestor,
                "\(language.rawValue): diff toolbar must hide when exiting diff mode"
            )
            AIPreviewPanel.close()
        }
    }

    private func diffFixture() throws -> (
        panel: NSPanel,
        content: NSView,
        diffButton: NSButton,
        modeControl: NSSegmentedControl,
        copied: () -> [String]
    ) {
        var copies: [String] = []
        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .removeMarkdown,
            sourceApp: nil,
            clipboardWriter: { text in copies.append(text); return true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") }
        )
        let panel = try openPanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let modeControl = try XCTUnwrap(
            descendants(of: content).compactMap { $0 as? NSSegmentedControl }.first
        )
        return (panel, content, try button(action: "diffTapped", in: panel), modeControl, { copies })
    }

    private func visibleTextViews(in content: NSView) -> [NSTextView] {
        descendants(of: content).compactMap { $0 as? NSTextView }.filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func selectMode(_ segment: Int, on control: NSSegmentedControl, in content: NSView) {
        control.selectedSegment = segment
        control.sendAction(control.action, to: control.target)
        content.layoutSubtreeIfNeeded()
    }

    private func visibleDiffList(in content: NSView) -> AIPreviewDiffListView? {
        descendants(of: content)
            .compactMap { $0 as? AIPreviewDiffListView }
            .first { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func visibleSplitDiffTable(in content: NSView) -> AIPreviewSplitDiffTableView? {
        descendants(of: content)
            .compactMap { $0 as? AIPreviewSplitDiffTableView }
            .first { !$0.isHiddenOrHasHiddenAncestor }
    }

    /// Unified diff mode presents the structured change-hunk table labeled as the diff view,
    /// while leaving diff mode restores the plain result text view labeled "Transformed text".
    func testResultViewAccessibilityLabelFollowsDiffMode() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let fixture = try diffFixture()
        let resultView = try XCTUnwrap(visibleTextViews(in: fixture.content).first)
        XCTAssertEqual(resultView.accessibilityLabel(), loc.s("ai.preview.result"))
        XCTAssertNil(visibleDiffList(in: fixture.content))

        fixture.diffButton.performClick(nil)
        fixture.content.layoutSubtreeIfNeeded()
        let diffList = try XCTUnwrap(visibleDiffList(in: fixture.content))
        XCTAssertEqual(diffList.tableView.accessibilityLabel(), loc.s("ai.preview.diff.accessibilityLabel"))
        XCTAssertGreaterThan(diffList.tableView.numberOfRows, 0)

        selectMode(1, on: fixture.modeControl, in: fixture.content)
        XCTAssertNil(visibleDiffList(in: fixture.content))
        selectMode(0, on: fixture.modeControl, in: fixture.content)
        let unifiedAgain = try XCTUnwrap(visibleDiffList(in: fixture.content))
        XCTAssertEqual(unifiedAgain.tableView.accessibilityLabel(), loc.s("ai.preview.diff.accessibilityLabel"))

        fixture.diffButton.performClick(nil)
        fixture.content.layoutSubtreeIfNeeded()
        XCTAssertNil(visibleDiffList(in: fixture.content))
        XCTAssertEqual(resultView.accessibilityLabel(), loc.s("ai.preview.result"))
    }

    /// Switching diff modes hides the pane that may hold focus; focus must land on the
    /// pane that is now on screen, never stay parked in a hidden view.
    func testSwitchingDiffModesMovesFocusToAVisiblePane() throws {
        LocalizationManager.shared.language = .en
        let fixture = try diffFixture()
        fixture.diffButton.performClick(nil)
        fixture.content.layoutSubtreeIfNeeded()
        let diffList = try XCTUnwrap(visibleDiffList(in: fixture.content))
        fixture.panel.makeFirstResponder(diffList.tableView)

        selectMode(1, on: fixture.modeControl, in: fixture.content)
        let splitDiff = try XCTUnwrap(visibleSplitDiffTable(in: fixture.content))
        let splitResponder = try XCTUnwrap(fixture.panel.firstResponder as? NSTableView)
        XCTAssertFalse(splitResponder.isHiddenOrHasHiddenAncestor, "focus left in the hidden unified view")
        XCTAssertTrue(splitResponder === splitDiff.tableView)

        selectMode(0, on: fixture.modeControl, in: fixture.content)
        let unifiedResponder = try XCTUnwrap(fixture.panel.firstResponder as? NSTableView)
        XCTAssertTrue(unifiedResponder === diffList.tableView, "focus left in a hidden side-by-side pane")
    }

    /// In side-by-side hunk-table mode ⌘C copies the full transformed result (matching Unified Diff).
    func testCommandCInSideBySideModeCopiesFullTransformedResult() throws {
        LocalizationManager.shared.language = .en
        let fixture = try diffFixture()
        fixture.diffButton.performClick(nil)
        fixture.content.layoutSubtreeIfNeeded()
        selectMode(1, on: fixture.modeControl, in: fixture.content)

        let splitDiff = try XCTUnwrap(visibleSplitDiffTable(in: fixture.content))
        XCTAssertTrue(fixture.panel.makeFirstResponder(splitDiff.tableView))

        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: fixture.panel.windowNumber, context: nil, characters: "c",
            charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
        ))
        NSApp.sendEvent(event)
        XCTAssertEqual(
            fixture.copied(),
            ["Heading\n\nbold body"],
            "⌘C in Side by Side hunk-table mode must copy the full transformed result"
        )
    }

    /// Split Diff hunk table announces each hunk via VoiceOver when selection changes.
    func testSplitDiffTableAnnouncesHunkOnSelection() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        var announcements: [String] = []

        // A model-backed kind: .removeMarkdown runs AILocalTransform and never calls the runner,
        // which would leave the result identical to the input and the diff unavailable.
        AIPreviewPanel.present(
            input: "The quick brown fox jumps over the lazy dog",
            kind: .rewrite,
            sourceApp: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            generationRunner: { _, _, _, _, _, _, completion in
                completion(.success("The fast red fox leaps over the sleepy dog"))
                return AITransformDiscardHandle.unattached()
            },
            onAnnouncement: { message, _ in announcements.append(message) }
        )
        let panel = try openPanel()
        let content = try XCTUnwrap(panel.contentView)
        let diffButton = try button(action: "diffTapped", in: panel)
        let deadline = Date().addingTimeInterval(10)
        while !diffButton.isEnabled && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        diffButton.performClick(nil)
        content.layoutSubtreeIfNeeded()

        let modeControl = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSSegmentedControl }.first)
        selectMode(1, on: modeControl, in: content)

        let splitDiff = try XCTUnwrap(visibleSplitDiffTable(in: content))
        XCTAssertGreaterThanOrEqual(splitDiff.hunks.count, 2)
        announcements.removeAll()
        XCTAssertTrue(splitDiff.moveSelection(delta: 1))
        let expected = AIPreviewWordDiff.accessibilityDescription(for: splitDiff.hunks[1], loc: loc)
        XCTAssertTrue(
            announcements.contains(expected),
            "Moving selection in Split Diff must announce hunk description: expected \(expected), got \(announcements)"
        )
    }

    /// `AIPreviewPanel` uses `WindowContentSizeLock` to scale live up to 1.5× text scale, and
    /// `FloatingPanelChrome.animateIn` animates origin/opacity without mutating frame size.
    func testPreviewPanelScalesWithWindowContentSizeLockAndAnimateInPreservesFrameSize() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        DevTypeAccessibility.reduceMotionOverride = false
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let panel = try present("# Heading\n\n**bold** body")
        let content = try XCTUnwrap(panel.contentView)
        XCTAssertEqual(content.frame.size.width, AIPreviewPanel.panelSize.width, accuracy: 1)
        XCTAssertEqual(content.frame.size.height, AIPreviewPanel.panelSize.height, accuracy: 1)

        let expectedSizeBeforeAnimate = panel.frame.size
        FloatingPanelChrome.animateIn(panel)
        XCTAssertEqual(panel.frame.size.width, expectedSizeBeforeAnimate.width, accuracy: 0.5)
        XCTAssertEqual(panel.frame.size.height, expectedSizeBeforeAnimate.height, accuracy: 0.5)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale))
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            content.frame.size.width,
            ceil(AIPreviewPanel.panelSize.width * ThemeSnapshot.maximumTextScale),
            accuracy: 1,
            "AIPreviewPanel width must scale live to 1.5x through WindowContentSizeLock"
        )
        XCTAssertEqual(
            content.frame.size.height,
            ceil(AIPreviewPanel.panelSize.height * ThemeSnapshot.maximumTextScale),
            accuracy: 1,
            "AIPreviewPanel height must scale live to 1.5x through WindowContentSizeLock"
        )
    }

    /// In plain mode ⌘C must also require first-responder focus on the result text view: a
    /// stale selection left behind after focus moves to another control must not block copying
    /// the whole result.
    func testCommandCInPlainModeReadsOnlyFocusedTextViewSelection() throws {
        LocalizationManager.shared.language = .en
        let fixture = try diffFixture()
        let resultView = try XCTUnwrap(visibleTextViews(in: fixture.content).first)
        let cancelButton = try button(action: "cancelTapped", in: fixture.panel)

        func commandC() throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: fixture.panel.windowNumber, context: nil, characters: "c",
                charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8
            ))
            NSApp.sendEvent(event)
        }

        XCTAssertTrue(fixture.panel.makeFirstResponder(resultView))
        resultView.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertTrue(fixture.panel.makeFirstResponder(cancelButton))
        XCTAssertGreaterThan(
            resultView.selectedRange().length,
            0,
            "precondition: an unfocused selection remains in the plain text view"
        )
        try commandC()
        XCTAssertEqual(
            fixture.copied(),
            ["Heading\n\nbold body"],
            "an unfocused selection in plain mode must not block ⌘C from copying the whole result"
        )

        XCTAssertTrue(fixture.panel.makeFirstResponder(resultView))
        resultView.setSelectedRange(NSRange(location: 0, length: 4))
        try commandC()
        XCTAssertEqual(
            fixture.copied().count,
            1,
            "a selection in the focused plain text view goes to the text system's copy"
        )
    }

    // MARK: - Header menu synchronization

    /// Ported from #296: closing the panel must drop a still-pending availability probe.
    func testPreviewPanelDropsStaleAsyncAvailabilityProbeAfterClose() throws {
        LocalizationManager.shared.language = .en
        let probeGate = PreviewStaleProbeGate()

        AIPreviewPanel.present(
            input: "**bold**",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            availabilityProbe: { await probeGate.wait() }
        )

        let panel = try openPanel()
        let (_, kindPopup) = try popups(in: panel)
        let initialCount = kindPopup.itemArray.count
        XCTAssertFalse(kindPopup.isEnabled)

        AIPreviewPanel.close()
        Task { await probeGate.resolve(with: .available) }
        let settleDeadline = Date().addingTimeInterval(0.15)
        while Date() < settleDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        XCTAssertFalse(AIPreviewPanel.isOpen)
        XCTAssertEqual(
            kindPopup.itemArray.count,
            initialCount,
            "A closed preview panel must drop a stale async availability probe result"
        )
    }

    private func popups(in panel: NSPanel) throws -> (tone: NSPopUpButton, kind: NSPopUpButton) {
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let popups = views.compactMap { $0 as? NSPopUpButton }
        let tone = try XCTUnwrap(popups.first { $0.action == NSSelectorFromString("toneChanged") })
        let kind = try XCTUnwrap(popups.first { $0.action == NSSelectorFromString("kindChanged") })
        return (tone, kind)
    }

    /// `.custom` is absent from `AITransformKind.builtInPalette`, so the kind menu must prepend
    /// and select it rather than falling back to Proofread, and switching away and back must keep
    /// the user's authored instructions intact.
    func testCustomTransformSelectsCustomInKindMenuAndPreservesAuthoredInstructions() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        var recordedCalls: [(kind: AITransformKind, instructions: String?)] = []

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .custom,
            sourceApp: nil,
            customInstructions: "Translate into haiku",
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            generationRunner: { kind, _, instructions, _, _, _, _ in
                recordedCalls.append((kind, instructions))
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openPanel()
        let (tonePopup, kindPopup) = try popups(in: panel)

        XCTAssertTrue(kindPopup.isEnabled)
        XCTAssertTrue(tonePopup.isEnabled)
        XCTAssertEqual(kindPopup.selectedItem?.representedObject as? String, AITransformKind.custom.rawValue)
        XCTAssertEqual(kindPopup.selectedItem?.title, loc.s(AITransformKind.custom.localizationKey))
        XCTAssertEqual(recordedCalls.count, 1)
        XCTAssertEqual(recordedCalls.last?.kind, .custom)
        XCTAssertEqual(recordedCalls.last?.instructions, "Translate into haiku")

        // Switch to a built-in kind — authored instructions must not leak into built-in prompts.
        let rewriteIndex = try XCTUnwrap(
            kindPopup.itemArray.firstIndex { $0.representedObject as? String == AITransformKind.rewrite.rawValue }
        )
        kindPopup.selectItem(at: rewriteIndex)
        _ = kindPopup.target?.perform(kindPopup.action, with: kindPopup)
        XCTAssertEqual(recordedCalls.count, 2)
        XCTAssertEqual(recordedCalls.last?.kind, .rewrite)
        XCTAssertNil(
            recordedCalls.last?.instructions,
            "Built-in kinds must not inherit authored .custom instructions"
        )

        // Refining a built-in kind with a tone preset must apply only the tone instruction.
        let formalToneInstruction = "Maintain a formal, authoritative, and professional tone."
        tonePopup.selectItem(at: 1)
        _ = tonePopup.target?.perform(tonePopup.action, with: tonePopup)
        XCTAssertEqual(recordedCalls.count, 3)
        XCTAssertEqual(recordedCalls.last?.kind, .rewrite)
        XCTAssertEqual(recordedCalls.last?.instructions, formalToneInstruction)

        // Switching back to Custom merges authored instructions with the active tone, and clearing
        // the tone restores authored instructions alone.
        let customIndex = try XCTUnwrap(
            kindPopup.itemArray.firstIndex { $0.representedObject as? String == AITransformKind.custom.rawValue }
        )
        kindPopup.selectItem(at: customIndex)
        _ = kindPopup.target?.perform(kindPopup.action, with: kindPopup)
        XCTAssertEqual(recordedCalls.count, 4)
        XCTAssertEqual(recordedCalls.last?.kind, .custom)
        XCTAssertEqual(
            recordedCalls.last?.instructions,
            AIActionSelection.merged(["Translate into haiku", formalToneInstruction])
        )

        tonePopup.selectItem(at: 0)
        _ = tonePopup.target?.perform(tonePopup.action, with: tonePopup)
        XCTAssertEqual(recordedCalls.count, 5)
        XCTAssertEqual(recordedCalls.last?.kind, .custom)
        XCTAssertEqual(recordedCalls.last?.instructions, "Translate into haiku")
    }

    /// When a preview opened with authored `.custom` instructions switches to another kind and
    /// an async availability promotion rebuilds `kindPopup`, `.custom` must remain at index 0 so
    /// the user can still return to their authored prompt.
    func testCustomTransformRetainsCustomInKindMenuWhenAvailabilityPromotes() async throws {
        LocalizationManager.shared.language = .en
        let expectedAllKinds = AITransformKind.palette(modelAvailable: true)
        let probeGate = PreviewStaleProbeGate()
        var recordedCalls: [(kind: AITransformKind, instructions: String?)] = []

        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .custom,
            sourceApp: nil,
            customInstructions: "Translate into haiku",
            modelAvailable: false,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            generationRunner: { kind, _, instructions, _, _, _, _ in
                recordedCalls.append((kind, instructions))
                return AITransformDiscardHandle.unattached()
            },
            availabilityProbe: { await probeGate.wait() }
        )

        let panel = try openPanel()
        let (_, kindPopup) = try popups(in: panel)
        XCTAssertEqual(kindPopup.selectedItem?.representedObject as? String, AITransformKind.custom.rawValue)

        let localIndex = try XCTUnwrap(
            kindPopup.itemArray.firstIndex { $0.representedObject as? String == AITransformKind.removeMarkdown.rawValue }
        )
        kindPopup.selectItem(at: localIndex)
        _ = kindPopup.target?.perform(kindPopup.action, with: kindPopup)
        XCTAssertEqual(kindPopup.selectedItem?.representedObject as? String, AITransformKind.removeMarkdown.rawValue)

        await probeGate.resolve(with: .available)
        let expectedMenuCount = expectedAllKinds.count + 1
        let deadline = Date().addingTimeInterval(10)
        while kindPopup.itemArray.count != expectedMenuCount, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let rebuiltKinds = kindPopup.itemArray.compactMap { $0.representedObject as? String }
        XCTAssertEqual(
            rebuiltKinds.first,
            AITransformKind.custom.rawValue,
            "Rebuilding kindPopup after availability promotion must retain .custom at index 0"
        )
        XCTAssertEqual(rebuiltKinds.count, expectedMenuCount)
        XCTAssertEqual(kindPopup.selectedItem?.representedObject as? String, AITransformKind.removeMarkdown.rawValue)

        kindPopup.selectItem(at: 0)
        _ = kindPopup.target?.perform(kindPopup.action, with: kindPopup)
        XCTAssertEqual(recordedCalls.last?.kind, .custom)
        XCTAssertEqual(recordedCalls.last?.instructions, "Translate into haiku")
    }

    /// When the on-device model is unavailable, `kindPopup` must list only local transforms and
    /// disable itself when only one transform is available.
    func testOfflinePreviewRestrictsKindMenuToLocalKindsAndDisablesSingleItemMenu() throws {
        LocalizationManager.shared.language = .en
        let expectedLocalKinds = AITransformKind.palette(modelAvailable: false)

        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") }
        )

        let panel = try openPanel()
        let (tonePopup, kindPopup) = try popups(in: panel)
        let menuKinds = kindPopup.itemArray.compactMap { $0.representedObject as? String }

        XCTAssertEqual(menuKinds, expectedLocalKinds.map(\.rawValue))
        XCTAssertEqual(kindPopup.selectedItem?.representedObject as? String, AITransformKind.removeMarkdown.rawValue)
        XCTAssertEqual(kindPopup.isEnabled, expectedLocalKinds.count > 1)
        XCTAssertFalse(tonePopup.isEnabled)
    }

    /// Local transforms ignore tone presets, so `tonePopup` must be disabled for `.removeMarkdown`,
    /// toggle with `kindChanged`, and never re-run `AILocalTransform.run` on tone events.
    func testLocalTransformDisablesToneMenuAndIgnoresToneEvents() throws {
        LocalizationManager.shared.language = .en
        var announcements: [String] = []

        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            onAnnouncement: { message, _ in announcements.append(message) }
        )

        let panel = try openPanel()
        let (tonePopup, _) = try popups(in: panel)
        XCTAssertFalse(tonePopup.isEnabled)

        let countBeforeToneEvent = announcements.count
        tonePopup.selectItem(at: 1)
        _ = tonePopup.target?.perform(tonePopup.action, with: tonePopup)
        XCTAssertEqual(
            announcements.count,
            countBeforeToneEvent,
            "Tone events must not re-run a local transform"
        )
        AIPreviewPanel.close()

        // Switching from a model-backed kind to `.removeMarkdown` and back toggles tone availability.
        var modelRuns = 0
        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .rewrite,
            sourceApp: nil,
            modelAvailable: true,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            generationRunner: { _, _, _, _, _, _, _ in
                modelRuns += 1
                return AITransformDiscardHandle.unattached()
            }
        )

        let modelPanel = try openPanel()
        let (modelTonePopup, modelKindPopup) = try popups(in: modelPanel)
        XCTAssertTrue(modelTonePopup.isEnabled)
        XCTAssertEqual(modelRuns, 1)

        let localIndex = try XCTUnwrap(
            modelKindPopup.itemArray.firstIndex { $0.representedObject as? String == AITransformKind.removeMarkdown.rawValue }
        )
        modelKindPopup.selectItem(at: localIndex)
        _ = modelKindPopup.target?.perform(modelKindPopup.action, with: modelKindPopup)
        XCTAssertFalse(modelTonePopup.isEnabled)

        let rewriteIndex = try XCTUnwrap(
            modelKindPopup.itemArray.firstIndex { $0.representedObject as? String == AITransformKind.rewrite.rawValue }
        )
        modelKindPopup.selectItem(at: rewriteIndex)
        _ = modelKindPopup.target?.perform(modelKindPopup.action, with: modelKindPopup)
        XCTAssertTrue(modelTonePopup.isEnabled)
        XCTAssertEqual(modelRuns, 2)
    }

    /// Integration (#165 + #228): `resolvePromptAndRun` is the coordinator every picker
    /// now runs through, so it must forward the caller's model availability to the preview
    /// rather than letting the panel fall back to a synchronous probe of its own.
    func testPromptCoordinatorForwardsModelAvailabilityToPreviewMenus() throws {
        LocalizationManager.shared.language = .en
        let expectedLocalKinds = AITransformKind.palette(modelAvailable: false)

        func runPrompt(input: String) {
            AITransformFlow.resolvePromptAndRun(
                input: input,
                picked: AIActionSelection(kind: .removeMarkdown),
                sourceApp: nil,
                forcePreview: true,
                replacing: nil,
                modelAvailable: false,
                nestedSnippetLookup: { _ in nil },
                clipboardText: nil,
                onInject: { _, _, _ in XCTFail("Presenting a preview must never replace on its own") }
            )
        }
        func assertLocalOnlyMenus() throws {
            let panel = try openPanel()
            let (tonePopup, kindPopup) = try popups(in: panel)
            let menuKinds = kindPopup.itemArray.compactMap { $0.representedObject as? String }
            XCTAssertEqual(menuKinds, expectedLocalKinds.map(\.rawValue))
            XCTAssertFalse(tonePopup.isEnabled)
        }

        // A passage too long for the compact bar opens the full panel directly.
        runPrompt(input: "# Heading\n\n**bold** body\n\nmore\n\ntext")
        XCTAssertFalse(InlineRewriteBarPanel.isOpen)
        try assertLocalOnlyMenus()
        AIPreviewPanel.close()

        // A short one opens the compact bar, whose Expand must carry the same availability.
        runPrompt(input: "# Heading\n\n**bold** body")
        XCTAssertTrue(InlineRewriteBarPanel.isOpen)
        runMainLoop(for: 0.1)
        InlineRewriteBarPanel.triggerExpandForTesting()
        try assertLocalOnlyMenus()
    }

    /// When `AIPreviewPanel` opens before warm-up completes (cold cache), an async availability
    /// probe resolving `.available` must expand `kindPopup` to include model-backed kinds while
    /// keeping the current kind selected.
    func testPreviewPanelRefreshesKindMenuWhenAsyncAvailabilityProbeSucceeds() async throws {
        LocalizationManager.shared.language = .en
        let expectedLocalKinds = AITransformKind.palette(modelAvailable: false)
        let expectedAllKinds = AITransformKind.palette(modelAvailable: true)

        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .removeMarkdown,
            sourceApp: nil,
            modelAvailable: false,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            availabilityProbe: {
                try? await Task.sleep(nanoseconds: 20_000_000)
                return .available
            }
        )

        let panel = try openPanel()
        let (_, kindPopup) = try popups(in: panel)
        XCTAssertEqual(
            kindPopup.itemArray.compactMap { $0.representedObject as? String },
            expectedLocalKinds.map(\.rawValue)
        )

        let deadline = Date().addingTimeInterval(10)
        while kindPopup.itemArray.count != expectedAllKinds.count, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(
            kindPopup.itemArray.compactMap { $0.representedObject as? String },
            expectedAllKinds.map(\.rawValue),
            "kindPopup must refresh to include model-backed kinds once live availability resolves"
        )
        XCTAssertEqual(kindPopup.selectedItem?.representedObject as? String, AITransformKind.removeMarkdown.rawValue)
        XCTAssertTrue(kindPopup.isEnabled)
    }

    /// When `AIPreviewPanel` starts with `modelAvailable == false` (cold cache) and a
    /// model-backed transform succeeds, `kindPopup` must refresh to offer all model-backed kinds.
    func testPreviewPanelRefreshesKindMenuWhenModelBackedTransformSucceeds() async throws {
        LocalizationManager.shared.language = .en
        let expectedAllKinds = AITransformKind.palette(modelAvailable: true)
        var capturedCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Teh quick brown fox",
            kind: .proofread,
            sourceApp: nil,
            modelAvailable: false,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            generationRunner: { _, _, _, _, _, _, completion in
                capturedCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openPanel()
        let (_, kindPopup) = try popups(in: panel)
        let initialKinds = kindPopup.itemArray.compactMap { $0.representedObject as? String }
        XCTAssertFalse(
            initialKinds.contains(AITransformKind.rewrite.rawValue),
            "Precondition: model-backed siblings start hidden when modelAvailable is false"
        )

        capturedCompletion?(.success("The quick brown fox"))

        let deadline = Date().addingTimeInterval(10)
        while kindPopup.itemArray.count != expectedAllKinds.count, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(
            kindPopup.itemArray.compactMap { $0.representedObject as? String },
            expectedAllKinds.map(\.rawValue),
            "Successful model-backed transform must unlock all model-backed kinds in kindPopup"
        )
        XCTAssertEqual(kindPopup.selectedItem?.representedObject as? String, AITransformKind.proofread.rawValue)
        XCTAssertTrue(kindPopup.isEnabled)
    }

    // MARK: - Compact caret-anchored mode & in-place expansion

    func testShortSingleLineRewriteOpensCompactAndExpandsInPlaceWithoutRestartingGeneration() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        var runnerInvocations = 0
        var capturedPartial: (@Sendable (String?) -> Void)?
        var capturedCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "make this short sentence clearer",
            kind: .rewrite,
            sourceApp: nil,
            modelAvailable: true,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, onPartial, _, completion in
                runnerInvocations += 1
                capturedPartial = onPartial
                capturedCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openPanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)
        XCTAssertEqual(
            content.frame.width,
            AIPreviewPanel.compactFittingPolicy.baseWidth,
            accuracy: 1,
            "Short single-line rewrites must open in compact layout mode"
        )
        XCTAssertLessThanOrEqual(content.frame.height, AIPreviewPanel.compactFittingPolicy.maxHeight + 1)
        XCTAssertEqual(runnerInvocations, 1)

        // Stream a partial, then expand in place: generation must NOT restart.
        capturedPartial?("Make this sentence clearer.")
        runMainLoop(for: 0.05)

        AIPreviewPanel.setLayoutModeForTesting(.expanded)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .expanded)
        XCTAssertEqual(runnerInvocations, 1, "Expanding must preserve the active stream without restarting")
        XCTAssertEqual(content.frame.width, AIPreviewPanel.panelSize.width, accuracy: 1)
        XCTAssertEqual(content.frame.height, AIPreviewPanel.panelSize.height, accuracy: 1)

        capturedCompletion?(.success("Make this short sentence clearer."))
        runMainLoop(for: 0.05)

        let views = descendants(of: content)
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        XCTAssertEqual(textView.string, "Make this short sentence clearer.")
        XCTAssertTrue(try button(action: "replaceTapped", in: panel).isEnabled)
    }

    func testCompactPreviewUsesCaretAnchorAndPreservesKeyViewLoop() throws {
        let caretRect = CGRect(x: 240, y: 200, width: 2, height: 18)
        AIPreviewPanel.present(
            input: "**bold** phrase",
            kind: .removeMarkdown,
            sourceApp: nil,
            caretBounds: caretRect,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in }
        )

        let panel = try openPanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)
        let focusManager = try XCTUnwrap(AIPreviewPanel.activeFocusManagerForTesting)
        XCTAssertFalse(
            focusManager.activeViews.isEmpty,
            "Compact mode must maintain an active WindowFocusManager key-view loop"
        )
        XCTAssertTrue(try button(action: "toggleLayoutModeTapped", in: panel).isEnabled)
    }

    func testCompactHeaderReleasesPopupsTrailingConstraintAndUsesFullHeaderWidth() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        LocalizationManager.shared.language = .en

        let panel = try present("short **bold** phrase", kind: .removeMarkdown)
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)
        XCTAssertEqual(
            AIPreviewPanel.isCompactHeaderTrailingConstraintActiveForTesting,
            true,
            "Compact mode must pin headerText trailing to root instead of hidden popupsStack"
        )

        let (tonePopup, _) = try popups(in: panel)
        let popupsStack = try XCTUnwrap(tonePopup.superview)
        let root = try XCTUnwrap(popupsStack.superview)
        let headerText = try XCTUnwrap(
            root.subviews.compactMap { $0 as? NSStackView }.first { $0.orientation == .vertical }
        )

        XCTAssertTrue(popupsStack.isHidden)
        let headerFrame = headerText.convert(headerText.bounds, to: content)
        let popupsFrame = popupsStack.convert(popupsStack.bounds, to: content)
        XCTAssertGreaterThan(
            headerFrame.maxX,
            popupsFrame.minX,
            "Compact headerText must be able to occupy horizontal space freed by hiding popupsStack"
        )
        XCTAssertLessThanOrEqual(
            headerFrame.maxX,
            content.bounds.width - 18 + 1,
            "Compact headerText must stay within the right panel margin"
        )

        AIPreviewPanel.setLayoutModeForTesting(.expanded)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .expanded)
        XCTAssertEqual(
            AIPreviewPanel.isCompactHeaderTrailingConstraintActiveForTesting,
            false,
            "Expanded mode must re-pin headerText trailing to popupsStack"
        )
        XCTAssertFalse(popupsStack.isHidden)
        let expandedHeaderFrame = headerText.convert(headerText.bounds, to: content)
        let expandedPopupsFrame = popupsStack.convert(popupsStack.bounds, to: content)
        XCTAssertLessThanOrEqual(
            expandedHeaderFrame.maxX,
            expandedPopupsFrame.minX - 8 + 1,
            "Expanded headerText must not overlap visible popupsStack"
        )
    }

    func testCompactHeightAccommodatesDiffSpeechBarAndErrorLabelUnderScaledText() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        LocalizationManager.shared.language = .en
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: ThemeSnapshot.maximumTextScale))

        let speechController = VoiceSpeechController(
            coordinator: .shared,
            hudProvider: { nil },
            isEnabledProvider: { true }
        )
        var capturedPartial: (@Sendable (String?) -> Void)?
        var capturedCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "The quick brown fox jumps over the lazy dog",
            kind: .rewrite,
            sourceApp: nil,
            modelAvailable: true,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            generationRunner: { _, _, _, _, onPartial, _, completion in
                capturedPartial = onPartial
                capturedCompletion = completion
                return AITransformDiscardHandle.unattached()
            },
            speechController: speechController
        )

        let panel = try openPanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)

        capturedPartial?("The fast red fox leaps over the sleepy dog")
        runMainLoop(for: 0.05)
        capturedCompletion?(.failure(.exceededContextWindowSize))
        runMainLoop(for: 0.05)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)
        let speechBar = try XCTUnwrap(AIPreviewPanel.activeSpeechControlBar)
        XCTAssertFalse(speechBar.isHidden, "Read Aloud bar must be visible for partialFailure with result text")

        let expectedError = AITransformFlow.localizedError(.exceededContextWindowSize, loc: LocalizationManager.shared)
        let visibleErrors = descendants(of: content).compactMap { $0 as? NSTextField }
            .filter { !$0.isHidden && $0.stringValue == expectedError }
        XCTAssertEqual(visibleErrors.count, 1, "partialFailure errorLabel must be visible in compact mode")

        let heightBeforeDiff = content.frame.height
        let diffButton = try button(action: "diffTapped", in: panel)
        XCTAssertTrue(diffButton.isEnabled)
        diffButton.performClick(nil)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)
        let diffList = try XCTUnwrap(visibleDiffList(in: content))
        XCTAssertGreaterThan(
            content.frame.height,
            heightBeforeDiff,
            "Enabling Diff in compact mode must recalculate and increase panel height"
        )
        let scaledMaxHeight = ceil(AIPreviewPanel.compactFittingPolicy.maxHeight * ThemeSnapshot.maximumTextScale)
        XCTAssertLessThanOrEqual(
            content.frame.height,
            scaledMaxHeight + 1,
            "Compact height must stay within scaled compactFittingPolicy.maxHeight"
        )
        XCTAssertGreaterThanOrEqual(
            diffList.frame.height,
            44,
            "Compact diff viewport must remain readable when Diff, Read Aloud, and errorLabel are all visible at 1.5x"
        )

        // Compact height must still clamp to visibleFrame on smaller displays.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_280, height: 420)
        diffButton.performClick(nil)
        diffButton.performClick(nil)
        content.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(
            content.frame.height,
            420 - AIPreviewPanel.compactFittingPolicy.screenInset + 1,
            "Compact height must clamp against visibleFrame on small displays"
        )
    }

    func testAutoExpandAnnouncesExpandedToVoiceOverOnceDuringStreaming() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        var announcements: [String] = []
        var capturedPartial: (@Sendable (String?) -> Void)?

        AIPreviewPanel.present(
            input: "make this short sentence clearer",
            kind: .rewrite,
            sourceApp: nil,
            modelAvailable: true,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in XCTFail("Presenting a preview must never replace on its own") },
            generationRunner: { _, _, _, _, onPartial, _, _ in
                capturedPartial = onPartial
                return AITransformDiscardHandle.unattached()
            },
            onAnnouncement: { message, _ in announcements.append(message) }
        )

        _ = try openPanel()
        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)

        capturedPartial?("Make this sentence clearer.")
        runMainLoop(for: 0.05)
        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)
        XCTAssertFalse(
            announcements.contains(loc.s("ai.preview.announce.expanded")),
            "Short compact partials must not announce expansion"
        )

        capturedPartial?("First line of rewritten text.\nSecond line triggers automatic expansion.")
        runMainLoop(for: 0.05)
        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .expanded)
        XCTAssertEqual(
            announcements.filter { $0 == loc.s("ai.preview.announce.expanded") }.count,
            1,
            "Automatic compact-to-expanded transition must announce expansion to VoiceOver"
        )

        capturedPartial?("First line of rewritten text.\nSecond line triggers automatic expansion.\nThird streamed line.")
        runMainLoop(for: 0.05)
        XCTAssertEqual(
            announcements.filter { $0 == loc.s("ai.preview.announce.expanded") }.count,
            1,
            "Subsequent streamed chunks must not repeat the expansion announcement"
        )
    }
}

private actor PreviewStaleProbeGate {
    private var resolved: AIModelAvailability?
    private var waiters: [CheckedContinuation<AIModelAvailability, Never>] = []

    func wait() async -> AIModelAvailability {
        if let resolved {
            return resolved
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func resolve(with availability: AIModelAvailability) {
        resolved = availability
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(returning: availability)
        }
    }
}
