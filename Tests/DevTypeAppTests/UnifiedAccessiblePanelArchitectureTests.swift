import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class UnifiedAccessiblePanelArchitectureTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        WindowContentSizeLock.visibleFrameOverride = nil
        FillInDraftStore.shared.clearAll()
    }

    override func tearDown() {
        WindowContentSizeLock.visibleFrameOverride = nil
        FillInDraftStore.shared.clearAll()
        if let window = ActivityCenterViewController.activeWindow {
            window.close()
        }
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private final class RecordedAnnouncements {
        struct Entry: Equatable {
            let message: String
            let priority: NSAccessibilityPriorityLevel
            let allowDuringVoiceCapture: Bool
        }

        var entries: [Entry] = []
        var pendingBlocks: [() -> Void] = []

        func makeCoordinator(coalesceInterval: TimeInterval = 0.25) -> VoiceOverAnnouncementCoordinator {
            VoiceOverAnnouncementCoordinator(
                coalesceInterval: coalesceInterval,
                post: { [weak self] message, priority, allowDuringVoiceCapture in
                    self?.entries.append(
                        Entry(
                            message: message,
                            priority: priority,
                            allowDuringVoiceCapture: allowDuringVoiceCapture
                        )
                    )
                },
                schedule: { [weak self] _, block in
                    var cancelled = false
                    self?.pendingBlocks.append {
                        guard !cancelled else { return }
                        block()
                    }
                    return { cancelled = true }
                }
            )
        }

        func flushPending() {
            let blocks = pendingBlocks
            pendingBlocks.removeAll()
            for block in blocks {
                block()
            }
        }
    }

    private final class SampleAccessiblePanelController: AccessiblePanelController {
        let primaryButton = NSButton(title: "Primary", target: nil, action: nil)
        let secondaryButton = NSButton(title: "Secondary", target: nil, action: nil)
        let textField = NSTextField(string: "Hello")
        private(set) var rescuedTargets: [NSView] = []

        override var keyViewLoopSections: [[NSView]] {
            [[textField, primaryButton, secondaryButton]]
        }

        override var preferredInitialFocusView: NSView? {
            textField
        }

        override func loadView() {
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            for subview in [textField, primaryButton, secondaryButton] {
                subview.frame = NSRect(x: 16, y: 16, width: 120, height: 24)
                root.addSubview(subview)
            }
            view = root
        }

        override func didRescueFocus(to view: NSView) {
            rescuedTargets.append(view)
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnifiedAccessiblePanelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeKeyEvent(
        keyCode: Int,
        characters: String = "",
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = [view]
        for subview in view.subviews {
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }

    // MARK: - AccessiblePanelController

    func testAccessiblePanelControllerFocusesInitialControlOnAppear() {
        let controller = SampleAccessiblePanelController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.viewDidAppear()

        let focused = AccessiblePanelController.resolvedFocusedView(in: window)
        XCTAssertTrue(focused === controller.textField)
        XCTAssertEqual(controller.activeKeyViews.count, 3)
    }

    func testAccessiblePanelControllerRescuesFocusWhenFocusedControlDisablesOrHides() {
        let controller = SampleAccessiblePanelController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.viewDidAppear()

        XCTAssertTrue(window.makeFirstResponder(controller.primaryButton))
        controller.setControlEnabled(controller.primaryButton, isEnabled: false)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === controller.textField,
            "Disabling the focused control should rescue focus to preferredInitialFocusView"
        )
        XCTAssertTrue(controller.rescuedTargets.last === controller.textField)

        // Hide the preferred initial control while it holds focus; focus should rescue to secondaryButton.
        controller.setViewVisibility(controller.textField, isHidden: true)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === controller.secondaryButton,
            "Hiding the focused control should rescue focus to the next eligible control"
        )
        XCTAssertTrue(controller.rescuedTargets.last === controller.secondaryButton)
    }

    /// The panel's loop is owned by `WindowFocusManager`, so a control hidden directly (not through
    /// `setViewVisibility`) still leaves the loop and gives up focus on the next runloop turn.
    func testAccessiblePanelControllerLoopIsOwnedByWindowFocusManagerAndReactsToDirectHiding() {
        let controller = SampleAccessiblePanelController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        controller.viewDidAppear()

        XCTAssertTrue(controller.focusManager.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === controller.textField)
        XCTAssertEqual(controller.activeKeyViews.count, 3)

        XCTAssertTrue(window.makeFirstResponder(controller.primaryButton))
        controller.primaryButton.isHidden = true
        let deadline = Date().addingTimeInterval(2)
        while AccessiblePanelController.resolvedFocusedView(in: window) === controller.primaryButton,
              Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(AccessiblePanelController.resolvedFocusedView(in: window) === controller.textField)
        XCTAssertTrue(controller.rescuedTargets.last === controller.textField)
        XCTAssertFalse(controller.activeKeyViews.contains { $0 === controller.primaryButton })

        window.close()
        XCTAssertFalse(controller.focusManager.isAttached)
        XCTAssertEqual(controller.focusManager.totalObserverCount, 0)
    }

    func testAccessiblePanelControllerRoutesCoalescedAndImmediateAnnouncements() {
        let recorder = RecordedAnnouncements()
        let controller = SampleAccessiblePanelController(
            announcementCoordinator: recorder.makeCoordinator()
        )

        controller.announceCoalesced("First")
        controller.announceCoalesced("Second")
        XCTAssertTrue(recorder.entries.isEmpty)

        recorder.flushPending()
        XCTAssertEqual(recorder.entries.map(\.message), ["Second"])

        controller.announceImmediate("Urgent error", priority: .high, deduplicate: false)
        XCTAssertEqual(recorder.entries.count, 2)
        XCTAssertEqual(recorder.entries.last?.message, "Urgent error")
        XCTAssertEqual(recorder.entries.last?.priority, .high)
    }

    // MARK: - Content-fitting WindowContentSizeLock (folded in from DynamicPanelSizingEngine)

    func testDynamicPanelSizingEngineComputesBoundsAcrossTextScalesAndCompactDisplay() {
        let policy = WindowContentSizeLock.FittingPolicy(
            baseWidth: 580,
            minHeight: 360,
            maxHeight: 440
        )
        let spaciousFrame = NSRect(x: 0, y: 0, width: 1_600, height: 1_000)

        let scale10 = WindowContentSizeLock.computeFittingBounds(
            fittingSize: NSSize(width: 580, height: 420),
            policy: policy,
            textScale: 1.0,
            visibleFrame: spaciousFrame
        )
        XCTAssertEqual(scale10.size, NSSize(width: 580, height: 420))
        XCTAssertFalse(scale10.isHeightClamped)
        XCTAssertFalse(scale10.isWidthClamped)

        let scale15 = WindowContentSizeLock.computeFittingBounds(
            fittingSize: NSSize(width: 870, height: 600),
            policy: policy,
            textScale: 1.5,
            visibleFrame: spaciousFrame
        )
        XCTAssertEqual(scale15.size.width, 870)
        XCTAssertEqual(scale15.size.height, 600)
        XCTAssertFalse(scale15.isHeightClamped)

        let scale20Overflow = WindowContentSizeLock.computeFittingBounds(
            fittingSize: NSSize(width: 1_160, height: 1_100),
            policy: policy,
            textScale: 2.0,
            visibleFrame: spaciousFrame
        )
        XCTAssertEqual(scale20Overflow.size.width, 1_160)
        XCTAssertEqual(scale20Overflow.size.height, 880)
        XCTAssertTrue(scale20Overflow.isHeightClamped)

        let compactFrame = NSRect(x: 0, y: 0, width: 520, height: 340)
        let compactBounds = WindowContentSizeLock.computeFittingBounds(
            fittingSize: NSSize(width: 580, height: 440),
            policy: policy,
            textScale: 1.0,
            visibleFrame: compactFrame
        )
        XCTAssertEqual(compactBounds.size.width, 488)
        XCTAssertEqual(compactBounds.size.height, 308)
        XCTAssertTrue(compactBounds.isWidthClamped)
        XCTAssertTrue(compactBounds.isHeightClamped)
    }

    func testDynamicPanelSizingEngineClampsThemedSheetScrollContainerOnCompactScreen() throws {
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 640, height: 360)

        let container = ThemedSheetScrollContainer()
        let tallContent = NSView()
        tallContent.translatesAutoresizingMaskIntoConstraints = false
        container.bodyView.addSubview(tallContent)
        NSLayoutConstraint.activate([
            tallContent.topAnchor.constraint(equalTo: container.bodyView.topAnchor),
            tallContent.leadingAnchor.constraint(equalTo: container.bodyView.leadingAnchor),
            tallContent.trailingAnchor.constraint(equalTo: container.bodyView.trailingAnchor),
            tallContent.bottomAnchor.constraint(equalTo: container.bodyView.bottomAnchor),
            tallContent.heightAnchor.constraint(equalToConstant: 700)
        ])

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = container
        let policy = WindowContentSizeLock.FittingPolicy(
            baseWidth: 480,
            minHeight: 240,
            maxHeight: 540
        )
        let lock = try XCTUnwrap(
            window.dtLockContentSize(fitting: policy, scrollContainer: container)
        )
        let bounds = try XCTUnwrap(lock.lastFittedBounds)
        XCTAssertTrue(bounds.isHeightClamped)
        XCTAssertLessThanOrEqual(bounds.size.height, 328)
        XCTAssertTrue(container.scrollView.hasVerticalScroller)
    }

    // MARK: - AccessibleActionRowView

    func testAccessibleActionRowViewCollapsesSubviewsAndExposesCustomActions() throws {
        let row = AccessibleActionRowView(frame: NSRect(x: 0, y: 0, width: 320, height: 48))
        let label = NSTextField(labelWithString: "Row Title")
        let button = NSButton(title: "Inspect", target: nil, action: nil)
        row.addSubview(label)
        row.addSubview(button)

        var invoked = false
        row.configureAccessibility(
            label: "Row Title",
            value: "Row Details",
            help: "Row Help",
            actions: [
                AccessibleActionRowView.RowAction(title: "Inspect") {
                    invoked = true
                }
            ]
        )

        XCTAssertTrue(row.isAccessibilityElement())
        XCTAssertEqual(row.accessibilityRole(), .row)
        XCTAssertEqual(row.accessibilityLabel(), "Row Title")
        XCTAssertEqual(row.accessibilityValue() as? String, "Row Details")
        XCTAssertFalse(label.isAccessibilityElement())
        XCTAssertFalse(button.isAccessibilityElement())

        let actions = try XCTUnwrap(row.accessibilityCustomActions())
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions[0].name, "Inspect")
        XCTAssertTrue(actions[0].handler?() ?? false)
        XCTAssertTrue(invoked)

        // Reuse with no actions clears stale custom actions.
        row.configureAccessibility(label: "Plain Row", actions: [])
        XCTAssertNil(row.accessibilityCustomActions())
    }

    // MARK: - MacroPaletteController

    func testMacroPaletteControllerAnnouncesFilterAndSelectionAndHidesScrollViewWhenEmpty() {
        let recorder = RecordedAnnouncements()
        let controller = MacroPaletteController(
            loc: .shared,
            announcementCoordinator: recorder.makeCoordinator(),
            onPick: { _ in },
            onCancel: {}
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: MacroPalettePanel.panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = controller.view
        controller.viewDidAppear()

        // Filter to a non-matching query: scrollView hides and coalesced announcement queues.
        controller.searchField.stringValue = "zzzz-no-such-macro-token"
        NotificationCenter.default.post(
            name: NSControl.textDidChangeNotification,
            object: controller.searchField
        )
        XCTAssertTrue(controller.scrollView.isHidden)
        XCTAssertFalse(controller.emptyState.isHidden)
        XCTAssertTrue(recorder.entries.isEmpty)

        recorder.flushPending()
        // Integration: main's empty-state announcement carries the hint (KeyboardVoiceOverErgonomicsTests).
        XCTAssertEqual(
            recorder.entries.last?.message,
            "\(LocalizationManager.shared.s("macro.palette.empty")). \(LocalizationManager.shared.s("macro.palette.emptyHint"))"
        )

        // Clear filter: scrollView returns, coalesced match count announces, and selection moves announce immediately.
        controller.searchField.stringValue = ""
        NotificationCenter.default.post(
            name: NSControl.textDidChangeNotification,
            object: controller.searchField
        )
        XCTAssertFalse(controller.scrollView.isHidden)
        XCTAssertTrue(controller.emptyState.isHidden)
        recorder.flushPending()
        XCTAssertFalse(recorder.entries.isEmpty)

        let countBeforeMove = recorder.entries.count
        controller.moveSelection(by: 1)
        XCTAssertEqual(recorder.entries.count, countBeforeMove + 1)
    }

    func testMacroPaletteFooterConstrainsTrailingSeparationFromCountLabel() throws {
        let controller = MacroPaletteController(
            loc: .shared,
            onPick: { _ in },
            onCancel: {}
        )
        _ = controller.view
        let footerStack = try XCTUnwrap(controller.footerStack)
        let hasSeparationConstraint = controller.sheetScrollContainer.footerView.constraints.contains { constraint in
            (constraint.firstItem === footerStack && constraint.secondItem === controller.countLabel)
                || (constraint.firstItem === controller.countLabel && constraint.secondItem === footerStack)
        }
        XCTAssertTrue(
            hasSeparationConstraint,
            "Footer hints stack must constrain trailing separation against countLabel"
        )
    }

    // MARK: - FillInFormController

    func testFillInFormControllerFocusObservableControlsTrackActiveFieldAcrossAllFieldKinds() throws {
        let fields = [
            FillField(id: 1, name: "Name", kind: .text, defaultValue: "Ada"),
            FillField(id: 2, name: "Notes", kind: .area, defaultValue: "Hello"),
            FillField(id: 3, name: "Role", kind: .popup(options: ["Dev", "PM"]), defaultValue: "Dev"),
            FillField(id: 4, name: "Include footer", kind: .part, defaultValue: "yes")
        ]
        let controller = FillInFormController(
            title: "All Kinds",
            fields: fields,
            restoredDraft: nil,
            loc: .shared,
            preview: { values in
                FillInPreview(text: values[1] ?? "")
            },
            onSubmit: { _ in },
            onCancel: {},
            onClearDraft: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: FillInPanel.splitPaneWidth, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = controller.view

        let views = descendants(of: controller.view)
        let textField = try XCTUnwrap(views.compactMap { $0 as? GlassTextField }.first)
        let textView = try XCTUnwrap(views.compactMap { $0 as? FocusObservableTextView }.first)
        let popup = try XCTUnwrap(views.compactMap { $0 as? FocusObservablePopUpButton }.first)
        let toggle = try XCTUnwrap(views.compactMap { $0 as? FocusObservableSwitch }.first)

        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertEqual(controller.activeFieldID, 2)

        XCTAssertTrue(window.makeFirstResponder(popup))
        XCTAssertEqual(controller.activeFieldID, 3)

        XCTAssertTrue(window.makeFirstResponder(toggle))
        XCTAssertEqual(controller.activeFieldID, 4)

        XCTAssertTrue(window.makeFirstResponder(textField))
        XCTAssertEqual(controller.activeFieldID, 1)
    }

    func testFillInFormControllerStylesAndAnnouncesPreviewErrorsSemantically() throws {
        let recorder = RecordedAnnouncements()
        let fields = [
            FillField(id: 1, name: "Input", kind: .text, defaultValue: "ok")
        ]
        let controller = FillInFormController(
            title: "Preview Error",
            fields: fields,
            restoredDraft: nil,
            loc: .shared,
            announcementCoordinator: recorder.makeCoordinator(),
            preview: { _ in
                FillInPreview(text: "", failure: .sizeLimit)
            },
            onSubmit: { _ in },
            onCancel: {},
            onClearDraft: {}
        )
        _ = controller.view

        let previewBox = try XCTUnwrap(
            descendants(of: controller.view)
                .compactMap { $0 as? ThemedSurfaceView }
                .first { $0.identifier?.rawValue == "fillin.previewBox" }
        )
        // The icon sits in the preview header row beside the "Preview" caption (the PR's own layout),
        // not inside the box; the box carries the failure through its border colour.
        _ = previewBox
        let errorIcon = try XCTUnwrap(
            descendants(of: controller.view)
                .compactMap { $0 as? NSImageView }
                .first { $0.identifier?.rawValue == "fillin.previewErrorIcon" }
        )
        XCTAssertFalse(errorIcon.isHidden)
        XCTAssertFalse(errorIcon.isDescendant(of: previewBox))

        // Integration: main announces the failure message itself (KeyboardVoiceOverErgonomicsTests).
        let expectedAnnouncement = MacroRenderFailure.sizeLimit.message
        XCTAssertEqual(recorder.entries.last?.message, expectedAnnouncement)
        XCTAssertEqual(recorder.entries.last?.priority, .high)
    }

    func testFillInFormControllerClearDraftRescuesFocusAndAnnouncesWithoutFixedBannerHeight() throws {
        let recorder = RecordedAnnouncements()
        let fields = [
            FillField(id: 1, name: "Name", kind: .text, defaultValue: "Default")
        ]
        var cleared = false
        let controller = FillInFormController(
            title: "Restored Draft",
            fields: fields,
            restoredDraft: [1: "Saved"],
            loc: .shared,
            announcementCoordinator: recorder.makeCoordinator(),
            preview: nil,
            onSubmit: { _ in },
            onCancel: {},
            onClearDraft: { cleared = true }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: FillInPanel.singlePaneWidth, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = controller.view
        controller.rebuildKeyViewLoop(in: window)

        let views = descendants(of: controller.view)
        let clearButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first { $0.action == Selector(("clearDraftTapped")) }
        )
        let banner = try XCTUnwrap(clearButton.superview)
        let hasFixed30Height = banner.constraints.contains { constraint in
            constraint.firstAttribute == .height
                && constraint.relation == .equal
                && abs(constraint.constant - 30) < 0.01
        }
        XCTAssertFalse(hasFixed30Height, "Draft banner must not use a fixed 30pt height constraint")

        XCTAssertTrue(window.makeFirstResponder(clearButton))
        _ = clearButton.target?.perform(clearButton.action, with: clearButton)

        XCTAssertTrue(cleared)
        XCTAssertTrue(banner.isHidden)
        let focused = AccessiblePanelController.resolvedFocusedView(in: window)
        XCTAssertTrue(focused === controller.firstFocusableControl)
        XCTAssertEqual(
            recorder.entries.last?.message,
            LocalizationManager.shared.s("ax.announce.fillin.draftCleared")
        )
    }

    // MARK: - ActivityCenterViewController & ActivityTableView & ActivityEventRowView

    func testActivityTableViewIgnoresChordedModifierKeys() throws {
        let tableView = ActivityTableView()
        var activated = 0
        var deleted = 0
        var escaped = 0
        tableView.onReturn = { activated += 1 }
        tableView.onDelete = { deleted += 1 }
        tableView.onEscape = { escaped += 1 }

        // Command-modified shortcuts must NOT fire unmodified table actions.
        tableView.keyDown(with: try makeKeyEvent(keyCode: kVK_Return, characters: "\r", modifiers: [.command]))
        tableView.keyDown(with: try makeKeyEvent(keyCode: kVK_Delete, modifiers: [.command]))
        tableView.keyDown(with: try makeKeyEvent(keyCode: kVK_Escape, modifiers: [.command]))
        XCTAssertEqual(activated, 0)
        XCTAssertEqual(deleted, 0)
        XCTAssertEqual(escaped, 0)

        // Unmodified keys fire their handlers.
        tableView.keyDown(with: try makeKeyEvent(keyCode: kVK_Return, characters: "\r"))
        tableView.keyDown(with: try makeKeyEvent(keyCode: kVK_Delete))
        tableView.keyDown(with: try makeKeyEvent(keyCode: kVK_Escape))
        XCTAssertEqual(activated, 1)
        XCTAssertEqual(deleted, 1)
        XCTAssertEqual(escaped, 1)
    }

    func testActivityCenterPreservesSelectionByIDAcrossReload() throws {
        let dir = try makeTempDir()
        let store = ActivityHistoryStore(fileURL: dir.appendingPathComponent("activity.json"))
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        _ = store.recordBatch([
            ActivityHistoryStore.ActivityEvent(id: id1, category: .general, title: "First", details: "D1"),
            ActivityHistoryStore.ActivityEvent(id: id2, category: .general, title: "Second", details: "D2")
        ])

        let vc = ActivityCenterViewController(store: store)
        _ = vc.view
        vc.reload()

        let tableView = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? ActivityTableView }.first)
        let initialEvents = store.recentEvents()
        let targetIndex = try XCTUnwrap(initialEvents.firstIndex { $0.id == id1 })
        tableView.selectRowIndexes(IndexSet(integer: targetIndex), byExtendingSelection: false)

        // Prepend a newer event; id1 shifts to a different row index and should remain selected.
        _ = store.recordBatch([
            ActivityHistoryStore.ActivityEvent(id: id3, category: .ai, title: "Third", details: "D3")
        ])
        vc.reload()

        let updatedEvents = store.recentEvents()
        let expectedIndex = try XCTUnwrap(updatedEvents.firstIndex { $0.id == id1 })
        XCTAssertEqual(tableView.selectedRow, expectedIndex)
    }

    func testActivityCenterHandlesRemovePersistenceFailureWithAlertAndAnnouncement() throws {
        let dir = try makeTempDir()
        let storeFile = dir.appendingPathComponent("activity.json")
        let store = ActivityHistoryStore(fileURL: storeFile)
        let event = ActivityHistoryStore.ActivityEvent(
            category: .general,
            title: "Will Fail Delete",
            details: "Details"
        )
        _ = store.recordBatch([event])

        let recorder = RecordedAnnouncements()
        var warnedTitles: [String] = []
        var warnedMessages: [String] = []
        let vc = ActivityCenterViewController(
            store: store,
            announcementCoordinator: recorder.makeCoordinator(),
            warnPresenter: { title, message, _ in
                warnedTitles.append(title)
                warnedMessages.append(message)
            }
        )
        _ = vc.view
        vc.reload()

        // Make the store path unwritable by replacing the file with a directory so save fails deterministically.
        try FileManager.default.removeItem(at: storeFile)
        try FileManager.default.createDirectory(at: storeFile, withIntermediateDirectories: true)

        let tableView = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? ActivityTableView }.first)
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableView.onDelete()

        XCTAssertEqual(warnedTitles, [LocalizationManager.shared.s("activity.remove.failed.title")])
        XCTAssertEqual(warnedMessages, [LocalizationManager.shared.s("activity.remove.failed.message")])
        XCTAssertEqual(recorder.entries.last?.message, LocalizationManager.shared.s("activity.remove.failed.message"))
        XCTAssertEqual(recorder.entries.last?.priority, .high)
    }

    func testActivityEventRowViewInheritsAccessibleActionRowViewAndExposesCustomAction() throws {
        var triggeredAction: ActivityHistoryStore.EventAction?
        let event = ActivityHistoryStore.ActivityEvent(
            category: .secureInput,
            title: "Secure Input Active",
            details: "Password field blocked expansion",
            action: .openPermissionRecovery
        )
        let rowView = ActivityEventRowView(
            event: event,
            localization: .shared,
            onAction: { selectedEvent in
                triggeredAction = selectedEvent.action
            }
        )

        XCTAssertTrue(rowView is AccessibleActionRowView)
        XCTAssertTrue(rowView.isAccessibilityElement())
        XCTAssertEqual(rowView.accessibilityRole(), .row)

        let customActions = try XCTUnwrap(rowView.accessibilityCustomActions())
        XCTAssertEqual(customActions.count, 1)
        XCTAssertEqual(
            customActions[0].name,
            LocalizationManager.shared.s("activity.action.permissions")
        )
        XCTAssertTrue(customActions[0].handler?() ?? false)
        XCTAssertEqual(triggeredAction, .openPermissionRecovery)
    }

    func testActivityCenterShowFocusesTableView() throws {
        ActivityCenterViewController.show()
        let window = try XCTUnwrap(ActivityCenterViewController.activeWindow)
        let vc = try XCTUnwrap(window.contentViewController as? ActivityCenterViewController)
        let tableView = try XCTUnwrap(descendants(of: vc.view).compactMap { $0 as? ActivityTableView }.first)
        let focused = AccessiblePanelController.resolvedFocusedView(in: window)
        XCTAssertTrue(focused === tableView)
    }
}