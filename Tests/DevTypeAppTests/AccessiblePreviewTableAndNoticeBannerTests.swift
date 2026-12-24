import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AccessiblePreviewTableAndNoticeBannerTests: XCTestCase {
    private var savedLanguage: AppLanguage = .en
    private var savedTextScaleOverride: CGFloat?
    private var savedIncreaseContrastOverride: Bool?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LocalizationManager.shared.language
        savedTextScaleOverride = DevTypeAccessibility.textScaleOverride
        savedIncreaseContrastOverride = DevTypeAccessibility.increaseContrastOverride
        LocalizationManager.shared.language = .en
        DevTypeAccessibility.textScaleOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))
    }

    override func tearDown() {
        BulkFindReplaceSheet.dismiss()
        DevTypeFocusRing.keyWindowOverride = nil
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeAccessibility.textScaleOverride = savedTextScaleOverride
        DevTypeAccessibility.increaseContrastOverride = savedIncreaseContrastOverride
        ThemeEngine.shared.resetSimulation()
        LocalizationManager.shared.language = savedLanguage
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeSynchronousCoordinator(
        recorded: @escaping (String, NSAccessibilityPriorityLevel) -> Void
    ) -> VoiceOverAnnouncementCoordinator {
        VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: { message, priority, _ in
                recorded(message, priority)
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
    }

    private func makeHostWindow(
        size: NSSize = NSSize(width: 480, height: 320),
        contentView: NSView
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        contentView.frame = NSRect(origin: .zero, size: size)
        window.contentView = contentView
        window.layoutIfNeeded()
        return window
    }

    private func waitForCondition(
        timeout: TimeInterval = 5,
        _ predicate: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - ThemeReactiveTableWellView

    func testThemeReactiveTableWellScalesBorderWithIncreaseContrast() {
        let tableView = NSTableView()
        let well = ThemeReactiveTableWellView(tableView: tableView)

        XCTAssertEqual(well.layer?.borderWidth ?? 0, 1.0, accuracy: 0.01)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: true))
        XCTAssertEqual(well.layer?.borderWidth ?? 0, 1.5, accuracy: 0.01)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: false))
        XCTAssertEqual(well.layer?.borderWidth ?? 0, 1.0, accuracy: 0.01)
    }

    func testThemeReactiveTableWellTracksHostedTableFirstResponderForFocusRing() {
        DevTypeFocusRing.keyWindowOverride = true
        let tableView = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col"))
        tableView.addTableColumn(column)

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView

        let well = ThemeReactiveTableWellView(tableView: tableView)
        well.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: well.topAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 2),
            scrollView.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -2),
            scrollView.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -2)
        ])

        let otherField = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        container.addSubview(otherField)
        container.addSubview(well)
        NSLayoutConstraint.activate([
            well.topAnchor.constraint(equalTo: container.topAnchor, constant: 32),
            well.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            well.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            well.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
        ])

        let window = makeHostWindow(size: NSSize(width: 320, height: 240), contentView: container)
        defer { window.close() }

        XCTAssertFalse(well.isShowingFocusRing)

        XCTAssertTrue(window.makeFirstResponder(tableView))
        XCTAssertTrue(well.isShowingFocusRing)

        XCTAssertTrue(window.makeFirstResponder(otherField))
        XCTAssertFalse(well.isShowingFocusRing)
    }

    // MARK: - AccessibleFooterNoticeStack

    func testAccessibleFooterNoticeStackWrapsUnlimitedLinesAt15xWithoutClippingInScaffold() throws {
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let stack = AccessibleFooterNoticeStack()
        let errorLabel = stack.makeNoticeLabel(color: DevTypeTheme.redBright)
        let warningLabel = stack.makeNoticeLabel(color: DevTypeTheme.statusOrange)

        XCTAssertEqual(errorLabel.maximumNumberOfLines, 0)
        XCTAssertEqual(warningLabel.maximumNumberOfLines, 0)

        // The sheet locks to 540pt scaled by 1.5, so three repeats still fit on two lines.
        let longError = String(
            repeating: "Invalid regular expression syntax near unmatched capture group. ",
            count: 4
        )
        let longWarning = String(
            repeating: "Rich text replacements cannot be undone with Command-Z after applying. ",
            count: 3
        )
        stack.setNotice(longError, on: errorLabel, color: DevTypeTheme.redBright)
        stack.setNotice(longWarning, on: warningLabel, color: DevTypeTheme.statusOrange)

        let cancelButton = CapsuleButton(title: "Cancel", style: .secondary)
        let primaryButton = CapsuleButton(title: "Apply", style: .primary)
        let panelSize = BulkFindReplaceSheet.panelSize
        let scaffold = FormModalSheetScaffold(
            panelSize: panelSize,
            title: "Bulk Find & Replace",
            subtitle: "Replace across snippets",
            footerAccessoryView: stack,
            cancelButton: cancelButton,
            primaryButton: primaryButton
        )

        let panel = FormKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = scaffold.glassView
        panel.dtLockContentSize(panelSize)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        XCTAssertGreaterThan(stack.bounds.width, 0)
        XCTAssertEqual(errorLabel.preferredMaxLayoutWidth, stack.bounds.width, accuracy: 1.0)
        XCTAssertEqual(warningLabel.preferredMaxLayoutWidth, stack.bounds.width, accuracy: 1.0)
        XCTAssertGreaterThan(
            errorLabel.frame.height,
            40,
            "Unlimited wrapping at 1.5x textScale must expand beyond a 2-line cap"
        )
        XCTAssertGreaterThan(
            warningLabel.frame.height,
            40,
            "Unlimited wrapping at 1.5x textScale must expand beyond a 2-line cap"
        )

        let rootBounds = try XCTUnwrap(panel.contentView).bounds
        let cancelInRoot = cancelButton.convert(cancelButton.bounds, to: panel.contentView)
        let primaryInRoot = primaryButton.convert(primaryButton.bounds, to: panel.contentView)
        XCTAssertTrue(rootBounds.contains(cancelInRoot), "Cancel button must stay inside panel bounds")
        XCTAssertTrue(rootBounds.contains(primaryInRoot), "Primary button must stay inside panel bounds")
    }

    func testAccessibleFooterNoticeStackCoalescesDeduplicatesAndAnnouncesAsyncDeltas() {
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        var pendingBlocks: [() -> Void] = []
        var cancelledCount = 0

        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                var cancelled = false
                pendingBlocks.append {
                    if !cancelled { block() }
                }
                return {
                    cancelled = true
                    cancelledCount += 1
                }
            }
        )

        let stack = AccessibleFooterNoticeStack(announcementCoordinator: coordinator)

        // Rapid edits coalesce into a single announcement.
        stack.publishAnnouncements(
            notices: [.init("Regex error A", priority: .high)],
            summary: "Invalid regex",
            announceSummary: true
        )
        stack.publishAnnouncements(
            notices: [.init("Regex error B", priority: .high)],
            summary: "Invalid regex",
            announceSummary: true
        )
        XCTAssertEqual(cancelledCount, 1)
        for block in pendingBlocks { block() }
        pendingBlocks.removeAll()

        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced.first?.0, "Invalid regex. Regex error B")
        XCTAssertEqual(announced.first?.1, .high)

        // Repeating the same error during typing is suppressed.
        let duplicate = stack.publishAnnouncements(
            notices: [.init("Regex error B", priority: .high)],
            summary: "Invalid regex",
            announceSummary: true
        )
        XCTAssertNil(duplicate)
        for block in pendingBlocks { block() }
        pendingBlocks.removeAll()
        XCTAssertEqual(announced.count, 1)

        // Async delta (announceSummary == false) speaks only newly added notices.
        stack.publishAnnouncements(
            notices: [
                .init("Regex error B", priority: .high),
                .init("Rich text warning", priority: .high)
            ],
            summary: "Invalid regex",
            announceSummary: false
        )
        for block in pendingBlocks { block() }
        pendingBlocks.removeAll()
        XCTAssertEqual(announced.count, 2)
        XCTAssertEqual(announced.last?.0, "Rich text warning")
        XCTAssertEqual(announced.last?.1, .high)
    }

    // MARK: - Badge-Aware Row Accessibility Helper

    func testBadgeAwareRowAccessibilityAppendsVisibleBadgesAndIgnoresHiddenOnes() {
        let rowView = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 42))
        let visibleBadge = PillBadgeView(text: "RTFD", tint: DevTypeTheme.statusBlue)
        let hiddenBadge = PillBadgeView(text: "Hidden", tint: DevTypeTheme.statusOrange)
        hiddenBadge.isHidden = true
        let duplicateBadge = PillBadgeView(text: "RTFD", tint: DevTypeTheme.statusBlue)

        rowView.addSubview(visibleBadge)
        rowView.addSubview(hiddenBadge)
        rowView.addSubview(duplicateBadge)

        rowView.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(role: .row, label: "Signature: 1 match"),
            visibleBadges: [visibleBadge, hiddenBadge, duplicateBadge]
        )

        XCTAssertTrue(rowView.isAccessibilityElement())
        XCTAssertEqual(rowView.accessibilityRole(), .row)
        XCTAssertEqual(rowView.accessibilityLabel(), "Signature: 1 match, RTFD")
        XCTAssertFalse(visibleBadge.isAccessibilityElement())
        XCTAssertFalse(hiddenBadge.isAccessibilityElement())
    }

    // MARK: - BulkFindReplaceController End-to-End Accessibility

    func testBulkFindReplacePreviewCellsAnnounceRTFDBadgeAcrossAllRowStates() throws {
        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "Hello oldcorp"
        )
        let matchedRTFD = SnippetModel(
            title: "Matched Rich",
            triggerKeyword: ";mr",
            replacementText: "Hello oldcorp",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "matched.rtfd"
        )
        let unchangedRTFD = SnippetModel(
            title: "Unchanged Rich",
            triggerKeyword: ";ur",
            replacementText: "Unrelated text",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "unchanged.rtfd"
        )
        let loadingRTFD = SnippetModel(
            title: "Loading Rich",
            triggerKeyword: ";lr",
            replacementText: "oldcorp",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "loading.rtfd"
        )
        let evictedRTFD = SnippetModel(
            title: "Evicted Rich",
            triggerKeyword: ";er",
            replacementText: "oldcorp",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "evicted.rtfd"
        )
        let unreadableRTFD = SnippetModel(
            title: "Unreadable Rich",
            triggerKeyword: ";br",
            replacementText: "oldcorp",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "unreadable.rtfd"
        )

        let loadingGate = DispatchSemaphore(value: 0)
        defer { loadingGate.signal() }

        let access = BulkFindReplaceRTFDAccess(
            isPackageEvicted: { $0 == "evicted.rtfd" },
            loadAttributedString: { path in
                switch path {
                case "matched.rtfd":
                    return NSAttributedString(string: "Hello oldcorp")
                case "unchanged.rtfd":
                    return NSAttributedString(string: "No hit here")
                case "loading.rtfd":
                    _ = loadingGate.wait(timeout: .now() + 10)
                    return nil
                default:
                    return nil
                }
            },
            prefetchPackages: { _ in },
            saveAttributedString: { _ in "saved.rtfd" },
            deletePackage: { _ in true }
        )

        // First verify the loadingRTFD state synchronously before the background scan finishes.
        let loadingController = BulkFindReplaceController(
            scopeInput: BulkFindReplaceScopeInput(
                selectedSnippets: [loadingRTFD],
                currentGroupSnippets: [loadingRTFD],
                allSnippets: [loadingRTFD],
                currentGroupName: "Work",
                defaultScope: .selectedSnippets
            ),
            rtfdAccess: access,
            loc: .shared
        ) { _ in }
        _ = loadingController.view
        let rtfdBadgeText = LocalizationManager.shared.s("manager.bulk.findReplace.badge.rtfd")
        let loadingCell = try XCTUnwrap(
            loadingController.tableView(loadingController.previewTableView, viewFor: nil, row: 0)
        )
        XCTAssertTrue(
            (loadingCell.accessibilityLabel() ?? "").contains(rtfdBadgeText),
            "Loading RTFD row must include localized RTFD badge in VoiceOver label"
        )

        // Verify matched, unchanged, evicted, unreadable, and non-RTFD rows after scan completes.
        let fastAccess = BulkFindReplaceRTFDAccess(
            isPackageEvicted: { $0 == "evicted.rtfd" },
            loadAttributedString: { path in
                switch path {
                case "matched.rtfd":
                    return NSAttributedString(string: "Hello oldcorp")
                case "unchanged.rtfd":
                    return NSAttributedString(string: "No hit here")
                default:
                    return nil
                }
            },
            prefetchPackages: { _ in },
            saveAttributedString: { _ in "saved.rtfd" },
            deletePackage: { _ in true }
        )
        let snippets = [plain, matchedRTFD, unchangedRTFD, evictedRTFD, unreadableRTFD]
        let controller = BulkFindReplaceController(
            scopeInput: BulkFindReplaceScopeInput(
                selectedSnippets: snippets,
                currentGroupSnippets: snippets,
                allSnippets: snippets,
                currentGroupName: "Work",
                defaultScope: .selectedSnippets
            ),
            rtfdAccess: fastAccess,
            loc: .shared
        ) { _ in }
        _ = controller.view
        controller.findField.stringValue = "oldcorp"
        controller.replaceField.stringValue = "newcorp"
        controller.refreshPreview(announce: false)

        XCTAssertTrue(waitForCondition {
            controller.currentPlan.loadingRTFDCount == 0
        })

        for (index, row) in controller.currentPlan.rows.enumerated() {
            let cell = try XCTUnwrap(
                controller.tableView(controller.previewTableView, viewFor: nil, row: index)
            )
            let label = try XCTUnwrap(cell.accessibilityLabel())
            if row.isRTFD {
                XCTAssertTrue(
                    label.contains(rtfdBadgeText),
                    "RTFD row \(row.title) (\(row.state)) must announce '\(rtfdBadgeText)' in '\(label)'"
                )
            } else {
                XCTAssertFalse(
                    label.contains(rtfdBadgeText),
                    "Non-RTFD row \(row.title) must not announce '\(rtfdBadgeText)' in '\(label)'"
                )
            }
        }
    }

    func testBulkFindReplaceControllerUsesRoundedSelectionWellFocusRingAndPreservesKeyViewLoop() {
        DevTypeFocusRing.keyWindowOverride = true

        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "Hello oldcorp"
        )
        let controller = BulkFindReplaceController(
            scopeInput: BulkFindReplaceScopeInput(
                selectedSnippets: [plain],
                currentGroupSnippets: [plain],
                allSnippets: [plain],
                currentGroupName: "Work",
                defaultScope: .selectedSnippets
            ),
            loc: .shared
        ) { _ in }

        let panel = FormKeyablePanel(
            contentRect: NSRect(origin: .zero, size: BulkFindReplaceSheet.panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        panel.dtLockContentSize(BulkFindReplaceSheet.panelSize)
        controller.rebuildKeyViewLoop(in: panel)

        XCTAssertEqual(controller.previewTableView.selectionHighlightStyle, .regular)
        let rowView = controller.tableView(controller.previewTableView, rowViewForRow: 0)
        XCTAssertTrue(rowView is RoundedSelectionRowView)

        // Increase Contrast scales previewWellView border width.
        XCTAssertEqual(controller.previewWellView.layer?.borderWidth ?? 0, 1.0, accuracy: 0.01)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: true))
        XCTAssertEqual(controller.previewWellView.layer?.borderWidth ?? 0, 1.5, accuracy: 0.01)

        // Focusing previewTableView activates the table well focus ring.
        XCTAssertTrue(panel.makeFirstResponder(controller.findField))
        XCTAssertFalse(controller.previewWellView.isShowingFocusRing)

        XCTAssertTrue(panel.makeFirstResponder(controller.previewTableView))
        XCTAssertTrue(controller.previewWellView.isShowingFocusRing)

        // Existing keyViewLoopSections order is preserved.
        let sections = controller.keyViewLoopSections
        XCTAssertEqual(sections.count, 5)
        XCTAssertTrue(sections[0].first === controller.scopeControl)
        XCTAssertTrue(sections[1][0] === controller.findField)
        XCTAssertTrue(sections[1][1] === controller.replaceField)
        XCTAssertTrue(sections[2][0] === controller.caseSensitiveCheckbox)
        XCTAssertTrue(sections[2][1] === controller.regexCheckbox)
        XCTAssertTrue(sections[3].first === controller.previewTableView)
        XCTAssertTrue(sections[4][0] === controller.cancelButton)
        XCTAssertTrue(sections[4][1] === controller.applyButton)
    }

    func testBulkFindReplaceControllerAnnouncesRegexErrorsAndAsyncRTFDScanDeltas() {
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let coordinator = makeSynchronousCoordinator { message, priority in
            announced.append((message, priority))
        }

        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "Visit oldcorp.com"
        )
        let matchedRTFD = SnippetModel(
            title: "Rich",
            triggerKeyword: ";r",
            replacementText: "Visit oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "rich.rtfd"
        )
        let evictedRTFD = SnippetModel(
            title: "Cloud Rich",
            triggerKeyword: ";c",
            replacementText: "Visit oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "cloud.rtfd"
        )

        let access = BulkFindReplaceRTFDAccess(
            isPackageEvicted: { $0 == "cloud.rtfd" },
            loadAttributedString: { path in
                guard path == "rich.rtfd" else { return nil }
                return NSAttributedString(string: "Visit oldcorp.com")
            },
            prefetchPackages: { _ in },
            saveAttributedString: { _ in "saved.rtfd" },
            deletePackage: { _ in true }
        )

        let controller = BulkFindReplaceController(
            scopeInput: BulkFindReplaceScopeInput(
                selectedSnippets: [plain],
                currentGroupSnippets: [plain, matchedRTFD, evictedRTFD],
                allSnippets: [plain, matchedRTFD, evictedRTFD],
                currentGroupName: "Work",
                defaultScope: .selectedSnippets
            ),
            rtfdAccess: access,
            loc: .shared,
            announcementCoordinator: coordinator
        ) { _ in }
        _ = controller.view

        // Trigger an invalid regex error -> announced at .high priority with regex error detail.
        controller.regexCheckbox.state = .on
        controller.findField.stringValue = "([unclosed"
        controller.refreshPreview(announce: true)

        XCTAssertFalse(controller.footerNoticeLabel.isHidden)
        XCTAssertEqual(announced.last?.1, .high)
        XCTAssertTrue(
            (announced.last?.0 ?? "").contains(controller.footerNoticeLabel.stringValue),
            "Regex error must be announced via VoiceOverAnnouncementCoordinator"
        )

        // Fix query to literal match and switch to Current Group -> async scan finds matched + evicted RTFD.
        announced.removeAll()
        controller.regexCheckbox.state = .off
        controller.findField.stringValue = "oldcorp.com"
        controller.replaceField.stringValue = "newcorp.com"
        controller.scopeControl.selectedSegment = BulkFindReplaceScope.currentGroup.rawValue
        controller.scopeControl.sendAction(controller.scopeControl.action, to: controller.scopeControl.target)

        let expectedUndoWarning = LocalizationManager.shared.s("manager.bulk.findReplace.rtfdUndoWarning")
        let expectedEvictedNotice = LocalizationManager.shared.p(
            "manager.bulk.findReplace.evictedNotice",
            count: 1,
            1
        )

        XCTAssertTrue(waitForCondition {
            announced.contains { message, priority in
                priority == .high
                    && message.contains(expectedUndoWarning)
                    && message.contains(expectedEvictedNotice)
            }
        }, "Async RTFD scan deltas must announce both newly matched RTFD undo warning and evicted notice; got: \(announced)")
    }
}
