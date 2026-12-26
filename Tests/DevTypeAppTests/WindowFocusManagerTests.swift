import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class WindowFocusManagerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
    }

    // MARK: - Helpers

    private func makeWindow(contentView: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = contentView
        return window
    }

    private func flushMainQueue() {
        let expectation = expectation(description: "Flush main queue runloop turn")
        DispatchQueue.main.async {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 10)
    }

    private func walkClosedKeyViewLoop(startingAt start: NSView, limit: Int = 64) -> [NSView] {
        var visited: [NSView] = [start]
        var current = start.nextKeyView
        while let next = current, next !== start, visited.count < limit {
            visited.append(next)
            current = next.nextKeyView
        }
        XCTAssertTrue(
            current === start,
            "Expected key-view loop starting at \(type(of: start)) to close back on itself"
        )
        return visited
    }

    // MARK: - Core Coalescing, Exclusion & Lifecycle

    func testCoalescesRapidHiddenAndEnabledMutationsIntoSingleRebuildPerRunloopTurn() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let first = NSButton(title: "First", target: nil, action: nil)
        let second = NSButton(title: "Second", target: nil, action: nil)
        let third = NSButton(title: "Third", target: nil, action: nil)
        root.addSubview(first)
        root.addSubview(second)
        root.addSubview(third)

        let window = makeWindow(contentView: root)
        let manager = WindowFocusManager()
        manager.attach(to: window, rootView: root, preferredInitialFirstResponder: { first })

        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === first)
        XCTAssertEqual(manager.activeViews.count, 3)
        let initialRebuildCount = manager.rebuildCountForTesting

        // Trigger multiple KVO mutations in a single turn.
        second.isHidden = true
        third.isEnabled = false
        second.isHidden = false
        third.isEnabled = true
        second.isEnabled = false

        flushMainQueue()

        XCTAssertEqual(
            manager.rebuildCountForTesting,
            initialRebuildCount + 1,
            "Rapid KVO burst in one runloop turn must coalesce into a single rebuild"
        )
        XCTAssertEqual(manager.activeViews.count, 2)
        XCTAssertFalse(manager.activeViews.contains(where: { $0 === second }))

        let loop = walkClosedKeyViewLoop(startingAt: first)
        XCTAssertEqual(loop.count, 2)
        XCTAssertTrue(loop.contains(where: { $0 === first }))
        XCTAssertTrue(loop.contains(where: { $0 === third }))

        window.close()
        XCTAssertFalse(manager.isAttached)
        XCTAssertEqual(manager.totalObserverCount, 0)
    }

    // MARK: - Giving focus back

    private struct FocusFixture {
        let window: NSWindow
        let manager: WindowFocusManager
        let preferred: NSButton
        let request: NSButton
        let next: NSButton
    }

    private func makeFocusFixture() -> FocusFixture {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let buttons = ["Preferred", "Request", "Next"].enumerated().map { index, title -> NSButton in
            let button = NSButton(title: title, target: nil, action: nil)
            button.frame = NSRect(x: 16, y: 150 - CGFloat(index) * 40, width: 120, height: 24)
            root.addSubview(button)
            return button
        }
        let window = makeWindow(contentView: root)
        let manager = WindowFocusManager()
        manager.attach(to: window, rootView: root, preferredInitialFirstResponder: { buttons[0] })
        return FocusFixture(
            window: window,
            manager: manager,
            preferred: buttons[0],
            request: buttons[1],
            next: buttons[2]
        )
    }

    private func switchOffUnderFocus(_ fixture: FocusFixture) {
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.request))
        fixture.request.isEnabled = false
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.preferred)
    }

    func testFocusReturnsToAControlThatWasOnlySwitchedOffForAMoment() {
        let fixture = makeFocusFixture()
        defer { fixture.window.close() }
        switchOffUnderFocus(fixture)

        fixture.manager.rebuildNow()
        XCTAssertTrue(fixture.window.firstResponder === fixture.preferred, "Nothing to return to yet")

        fixture.request.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.request)
        XCTAssertNil(fixture.manager.parkedFocus)
    }

    func testFocusReturnsWhenOtherControlsAreSetToTheValueTheyAlreadyHave() {
        let fixture = makeFocusFixture()
        defer { fixture.window.close() }
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.request))
        fixture.request.isEnabled = false
        fixture.request.isEnabled = false
        fixture.next.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.preferred)

        fixture.request.isEnabled = true
        fixture.next.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.request)
    }

    func testFocusStaysOnAControlSwitchedOffAndOnInTheSameTurn() {
        let fixture = makeFocusFixture()
        defer { fixture.window.close() }
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.request))
        fixture.request.isEnabled = false
        fixture.request.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.request)
        XCTAssertNil(fixture.manager.parkedFocus)
    }

    func testFocusGoesToTheNextControlWhenTheOriginalIsGone() {
        let fixture = makeFocusFixture()
        defer { fixture.window.close() }
        switchOffUnderFocus(fixture)

        fixture.request.isHidden = true
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.next)
    }

    func testFocusSurvivesLosingItsStandIn() {
        let fixture = makeFocusFixture()
        defer { fixture.window.close() }
        switchOffUnderFocus(fixture)

        fixture.preferred.isEnabled = false
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.next)
        fixture.request.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.request)
    }

    func testFocusIsNeverTakenFromAUserWhoActedMeanwhile() {
        let moved = makeFocusFixture()
        defer { moved.window.close() }
        switchOffUnderFocus(moved)
        XCTAssertTrue(moved.window.makeFirstResponder(moved.next))
        moved.request.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(moved.window.firstResponder === moved.next)

        // A key press that leaves focus alone still counts: arrow keys in a list enable toolbar
        // buttons, and focus must not jump to one of them.
        let typed = makeFocusFixture()
        defer { typed.window.close() }
        switchOffUnderFocus(typed)
        typed.manager.parkedFocus?.noteUserInput()
        typed.request.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(typed.window.firstResponder === typed.preferred)
    }

    func testFocusWaitsForASheetToClose() {
        let fixture = makeFocusFixture()
        defer { fixture.window.close() }
        switchOffUnderFocus(fixture)

        let sheet = makeWindow(contentView: NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)))
        fixture.window.orderFrontRegardless()
        fixture.window.beginSheet(sheet)
        fixture.request.isEnabled = true
        flushMainQueue()
        XCTAssertTrue(fixture.window.firstResponder === fixture.preferred)

        fixture.window.endSheet(sheet)
        let deadline = Date().addingTimeInterval(5)
        while fixture.window.firstResponder !== fixture.request, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(fixture.window.firstResponder === fixture.request)
    }

    /// Setup's Done step: "Request Input Monitoring" is off while macOS asks, and the preferred
    /// control is Finish, where Space would close Setup.
    func testInlinePermissionRequestGetsFocusBackAfterTheRequest() {
        let bar = PermissionActionBar()
        let finish = NSButton(title: "Finish", target: nil, action: nil)
        finish.keyEquivalent = "\r"
        let stack = NSStackView(views: [bar, finish])
        stack.orientation = .vertical
        bar.configure(for: .inputMonitoring)
        let window = makeWindow(contentView: stack)
        defer { window.close() }
        let manager = WindowFocusManager()
        manager.attach(to: window, preferredInitialFirstResponder: { finish })

        XCTAssertTrue(window.makeFirstResponder(bar.requestButton))
        bar.configure(for: .inputMonitoring, isRequestInFlight: true)
        flushMainQueue()
        XCTAssertTrue(window.firstResponder === bar.openSettingsButton)
        bar.configure(for: .inputMonitoring, isRequestInFlight: false)
        flushMainQueue()
        XCTAssertTrue(window.firstResponder === bar.requestButton)
    }

    func testExcludesTransientTableCellViewsAndNonEditableLabelsFromKVO() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let label = NSTextField(labelWithString: "Status")
        let button = NSButton(title: "Action", target: nil, action: nil)

        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let rowView = NSTableRowView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        let cellView = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        let cellButton = NSButton(title: "Inline", target: nil, action: nil)
        cellView.addSubview(cellButton)
        rowView.addSubview(cellView)
        table.addSubview(rowView)

        root.addSubview(label)
        root.addSubview(button)
        root.addSubview(table)

        let window = makeWindow(contentView: root)
        let manager = WindowFocusManager()
        manager.attach(to: window, rootView: root)

        let rebuildCountBefore = manager.rebuildCountForTesting

        // Mutating non-editable labels and transient table cell views must not trigger rebuilds.
        label.isHidden = true
        label.isHidden = false
        rowView.isHidden = true
        cellView.isHidden = true
        cellButton.isEnabled = false

        flushMainQueue()

        XCTAssertEqual(
            manager.rebuildCountForTesting,
            rebuildCountBefore,
            "Transient table cells and non-editable labels must not be KVO-observed"
        )

        // Mutating the top-level button still triggers a reactive rebuild.
        button.isEnabled = false
        flushMainQueue()
        XCTAssertEqual(manager.rebuildCountForTesting, rebuildCountBefore + 1)

        window.close()
        XCTAssertEqual(manager.totalObserverCount, 0)
    }

    func testDetachesObserversWhenViewIsRemovedOrHostWindowCloses() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let first = NSButton(title: "First", target: nil, action: nil)
        let transient = NSButton(title: "Transient", target: nil, action: nil)
        root.addSubview(first)
        root.addSubview(transient)

        let window = makeWindow(contentView: root)
        let manager = WindowFocusManager()
        manager.attach(to: window, rootView: root)

        let observerCountWithBoth = manager.totalObserverCount
        XCTAssertGreaterThan(observerCountWithBoth, 0)

        transient.removeFromSuperview()
        manager.rebuildNow()

        XCTAssertLessThan(
            manager.totalObserverCount,
            observerCountWithBoth,
            "Removing a control from the hierarchy must detach its KVO observers"
        )

        let rebuildsAfterRemoval = manager.rebuildCountForTesting
        transient.isEnabled = false
        transient.isHidden = true
        flushMainQueue()
        XCTAssertEqual(
            manager.rebuildCountForTesting,
            rebuildsAfterRemoval,
            "Detached view must not trigger rebuilds after removal"
        )

        window.close()
        XCTAssertFalse(manager.isAttached)
        XCTAssertEqual(manager.totalObserverCount, 0)
    }

    func testWindowDeallocationLeavesZeroDanglingObservers() {
        let manager = WindowFocusManager()
        weak var weakWindow: NSWindow?
        weak var weakButton: NSButton?

        autoreleasepool {
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 150))
            let button = NSButton(title: "OK", target: nil, action: nil)
            root.addSubview(button)
            let window = makeWindow(contentView: root)
            weakWindow = window
            weakButton = button

            manager.attach(to: window, rootView: root)
            XCTAssertGreaterThan(manager.totalObserverCount, 0)

            window.close()
        }

        XCTAssertFalse(manager.isAttached)
        XCTAssertEqual(manager.totalObserverCount, 0)
        XCTAssertNil(weakWindow)
        XCTAssertNil(weakButton)
    }

    /// Custom-drawn controls override `isEnabled` to redraw; the override must stay `dynamic` or a
    /// Swift call site bypasses the KVO-wrapped setter and the focus manager never rebuilds.
    func testCustomDrawnControlsPublishEnabledChangesToKeyValueObservers() {
        let capsule = CapsuleButton(title: "Remove")
        let glass = GlassIconButton(symbol: "xmark", accessibilityLabel: "Close", target: nil, action: nil)
        var capsuleChanges = 0
        var glassChanges = 0
        let capsuleObservation = capsule.observe(\.isEnabled) { _, _ in capsuleChanges += 1 }
        let glassObservation = glass.observe(\.isEnabled) { _, _ in glassChanges += 1 }
        defer {
            capsuleObservation.invalidate()
            glassObservation.invalidate()
        }

        capsule.isEnabled = false
        capsule.isEnabled = true
        glass.isEnabled = false

        XCTAssertEqual(capsuleChanges, 2)
        XCTAssertEqual(glassChanges, 1)
    }

    // MARK: - Surface Integrations

    func testActivityCenterInitialFirstResponderIsTableViewAndDetachesOnClose() {
        let vc = ActivityCenterViewController()
        let window = makeWindow(contentView: vc.view)

        XCTAssertTrue(vc.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(
            window.initialFirstResponder === vc.tableViewForTesting,
            "ActivityCenterViewController should default initialFirstResponder to tableView"
        )
        XCTAssertTrue(vc.focusManagerForTesting.activeViews.contains(where: { $0 === vc.tableViewForTesting }))

        window.close()
        XCTAssertFalse(vc.focusManagerForTesting.isAttached)
        XCTAssertEqual(vc.focusManagerForTesting.totalObserverCount, 0)
    }

    func testPermissionOnboardingAttachesFocusManagerAndLeavesTheDragCompanionInItsOwnFloatingPanel() {
        let snapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        let onboarding = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            dragCompanion: companion,
            onFinished: { _ in }
        )
        let window = makeWindow(contentView: onboarding.view)
        defer { window.close() }

        XCTAssertTrue(onboarding.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertGreaterThan(onboarding.focusManagerForTesting.activeViews.count, 1)

        // The drag companion stays a floating non-activating panel beside System Settings (an
        // inline drawer would sit behind System Settings). Its controls form the panel's own
        // closed loop, and the onboarding window's loop must not reach into it.
        onboarding.dragCompanionForTesting.show(for: .accessibility)
        defer { onboarding.dragCompanionForTesting.dismiss() }
        flushMainQueue()

        XCTAssertTrue(onboarding.dragCompanionForTesting === companion)
        let companionPanel = companion.panelForTesting
        XCTAssertNotNil(companionPanel)
        XCTAssertFalse(companionPanel === window)
        let companionControls: [NSView?] = [
            companion.draggableViewForTesting,
            companion.revealButtonForTesting,
            companion.copyPathButtonForTesting,
            companion.closeButtonForTesting
        ]
        let companionLoop = companion.keyViewLoopForTesting
        let active = onboarding.focusManagerForTesting.activeViews
        for case let control? in companionControls {
            XCTAssertTrue(companionLoop.contains(where: { $0 === control }))
            XCTAssertFalse(active.contains(where: { $0 === control }))
        }

        if let first = active.first {
            _ = walkClosedKeyViewLoop(startingAt: first)
        }

        window.close()
        XCTAssertFalse(onboarding.focusManagerForTesting.isAttached)
        XCTAssertEqual(onboarding.focusManagerForTesting.totalObserverCount, 0)
    }

    func testPermissionRecoveryAndDiagnosticsAttachFocusManagerAndUpdateAcrossTabs() {
        let recovery = PermissionRecoveryController()
        let window = makeWindow(contentView: recovery.view)
        defer { window.close() }

        XCTAssertTrue(recovery.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === recovery.tabControlForTesting)

        // Switch to Diagnostics tab and verify the loop updates reactively via KVO.
        recovery.tabControlForTesting?.selectedSegment = 1
        recovery.tabControlForTesting?.sendAction(
            recovery.tabControlForTesting?.action,
            to: recovery.tabControlForTesting?.target
        )
        flushMainQueue()

        if let filterField = recovery.diagnosticsForTesting.logFilterFieldForTesting {
            XCTAssertTrue(
                recovery.focusManagerForTesting.activeViews.contains(where: { $0 === filterField }),
                "Switching to Diagnostics tab should include logFilterField in the closed key-view loop"
            )
        } else {
            XCTFail("Expected diagnostics logFilterField to exist")
        }

        window.close()
        XCTAssertFalse(recovery.focusManagerForTesting.isAttached)
        XCTAssertEqual(recovery.focusManagerForTesting.totalObserverCount, 0)
    }

    func testStandalonePermissionDiagnosticsAttachesFocusManagerAndDetachesOnClose() {
        let diagnostics = PermissionDiagnosticsController()
        let window = makeWindow(contentView: diagnostics.view)

        XCTAssertTrue(diagnostics.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        if let filterField = diagnostics.logFilterFieldForTesting {
            XCTAssertTrue(diagnostics.focusManagerForTesting.activeViews.contains(where: { $0 === filterField }))
            _ = walkClosedKeyViewLoop(startingAt: filterField)
        } else {
            XCTFail("Expected logFilterField to be initialized")
        }

        window.close()
        XCTAssertFalse(diagnostics.focusManagerForTesting.isAttached)
        XCTAssertEqual(diagnostics.focusManagerForTesting.totalObserverCount, 0)
    }

    func testMacroPalettePanelBuildsClosedKeyViewLoopWithSearchFieldInitialFirstResponder() {
        let host = makeWindow(contentView: NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480)))
        defer {
            MacroPalettePanel.dismiss()
            host.close()
        }

        let presented = MacroPalettePanel.present(from: host) { _ in }
        XCTAssertTrue(presented)

        guard let sheet = host.attachedSheet else {
            return XCTFail("Expected MacroPalettePanel to present as an attached sheet")
        }
        XCTAssertFalse(sheet.autorecalculatesKeyViewLoop)
        // The palette's search field is a ThemedTextField (an editable NSTextField), not an
        // NSSearchField; identify it by its accessibility label.
        let initialField = sheet.initialFirstResponder as? NSTextField
        XCTAssertTrue(
            initialField?.isEditable == true
                && initialField?.accessibilityLabel() == LocalizationManager.shared.s("ax.macroPalette.search"),
            "MacroPalettePanel should set initialFirstResponder to its search field"
        )
        if let searchField = sheet.initialFirstResponder as? NSView {
            let loop = walkClosedKeyViewLoop(startingAt: searchField)
            XCTAssertTrue(loop.contains(where: { $0 is NSTableView }))
        }
    }

    func testPreferencesFocusManagerUpdatesReactivelyOnAppListSelectionChange() {
        // `AppRuleStore.shared` lives under a process-local scratch root while tests run.
        let bundleID = "com.example.focus-manager-rule"
        AppRuleStore.shared.setRule(AppRule(enabled: false), for: bundleID)
        defer { AppRuleStore.shared.removeRule(for: bundleID) }

        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = makeWindow(contentView: controller.view)
        defer { window.close() }

        controller.select(.general)
        XCTAssertTrue(controller.focusManager.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)

        // Muted apps live in the General pane's app-rules editor (1f23c7a49); verify KVO tracks
        // removeRuleButton.isEnabled as the table selection changes.
        func findAppRulesEditor(in view: NSView) -> AppRulesEditorView? {
            if let editor = view as? AppRulesEditorView { return editor }
            for subview in view.subviews {
                if let match = findAppRulesEditor(in: subview) { return match }
            }
            return nil
        }

        guard let editor = findAppRulesEditor(in: controller.view) else {
            return XCTFail("Expected General pane to contain an AppRulesEditorView")
        }

        editor.reload()
        editor.rulesTableView.deselectAll(nil)
        flushMainQueue()
        XCTAssertFalse(editor.removeRuleButton.isEnabled)
        XCTAssertFalse(controller.focusManager.activeViews.contains(where: { $0 === editor.removeRuleButton }))

        editor.rulesTableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        flushMainQueue()
        XCTAssertTrue(editor.removeRuleButton.isEnabled)
        XCTAssertTrue(
            controller.focusManager.activeViews.contains(where: { $0 === editor.removeRuleButton }),
            "Enabling removeRuleButton via table selection should reactively add it to the Preferences key-view loop"
        )

        window.close()
        XCTAssertFalse(controller.focusManager.isAttached)
        XCTAssertEqual(controller.focusManager.totalObserverCount, 0)
    }

    // MARK: - Unified Snippet Manager, Hotkeys, Home & Stats Focus Coverage

    private func makeIsolatedSnippetStore(snippets: [SnippetModel]) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowFocusManagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "WindowFocusManagerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: dir
        )
        let groups = snippets.isEmpty ? [] : [SnippetGroup(name: "General", snippets: snippets)]
        let document = SnippetDocument(groups: groups, secrets: [])
        let outcome = store.saveGroups(document.transactionGroups)
        XCTAssertTrue(outcome.didSave)
        return store
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testSnippetManagerFocusManagerIncludesSplitAddButtonSegmentsAndClearsHiddenModeLinksOnBulkToggle() throws {
        let store = try makeIsolatedSnippetStore(snippets: [
            SnippetModel(title: "Alpha", triggerKeyword: ";a", replacementText: "alpha"),
            SnippetModel(title: "Beta", triggerKeyword: ";b", replacementText: "beta")
        ])
        SnippetManagerViewController.libraryOverride = store
        defer { SnippetManagerViewController.libraryOverride = nil }

        let controller = SnippetManagerViewController()
        let window = makeWindow(contentView: controller.view)
        defer { window.close() }

        XCTAssertTrue(controller.focusManager.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === controller.tableView)

        let addButton = try XCTUnwrap(controller.keyLoopAddSnippetButton)
        let editButton = try XCTUnwrap(controller.keyLoopEditSnippetButton)
        let deleteButton = try XCTUnwrap(controller.keyLoopDeleteSnippetButton)
        let statsButton = try XCTUnwrap(controller.keyLoopStatsButton)
        let utilityButton = try XCTUnwrap(controller.keyLoopUtilityOverflowButton)
        let bulkOverflow = try XCTUnwrap(controller.bulkOverflowButton)
        let bulkSelectAll = try XCTUnwrap(controller.keyLoopBulkSelectAllButton)
        let bulkDelete = try XCTUnwrap(controller.keyLoopBulkDeleteButton)

        // Standard mode: walking nextKeyView from tableView visits primaryButton then disclosureButton.
        XCTAssertTrue(controller.bulkBar.isHidden)
        let standardLoop = walkClosedKeyViewLoop(startingAt: controller.tableView)
        XCTAssertGreaterThan(standardLoop.count, 3)
        XCTAssertTrue(
            standardLoop[1] === addButton.primaryButton,
            "Expected tableView.nextKeyView to be addButton.primaryButton"
        )
        XCTAssertTrue(
            standardLoop[2] === addButton.disclosureButton,
            "Expected addButton.primaryButton.nextKeyView to be addButton.disclosureButton"
        )
        XCTAssertFalse(
            standardLoop.contains(where: { $0 === addButton }),
            "Non-focusable SplitCapsuleButton container must not be in the key-view loop"
        )
        for standardControl in [statsButton, utilityButton] {
            XCTAssertTrue(standardLoop.contains(where: { $0 === standardControl }))
        }
        // PR #302: Edit/Delete act on exactly one selected row, so they are disabled (and out of
        // the loop) without one, and join the loop once a single row is selected.
        XCTAssertNotEqual(controller.tableView.selectedRowIndexes.count, 1)
        for selectionControl in [editButton, deleteButton] {
            XCTAssertFalse(selectionControl.isEnabled)
            XCTAssertFalse(standardLoop.contains(where: { $0 === selectionControl }))
        }
        controller.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.updateBulkBar()
        XCTAssertTrue(controller.bulkBar.isHidden)
        let singleSelectionLoop = walkClosedKeyViewLoop(startingAt: controller.tableView)
        for selectionControl in [editButton, deleteButton] {
            XCTAssertTrue(selectionControl.isEnabled)
            XCTAssertTrue(singleSelectionLoop.contains(where: { $0 === selectionControl }))
        }
        for bulkControl in [bulkOverflow, bulkSelectAll, bulkDelete] {
            XCTAssertFalse(standardLoop.contains(where: { $0 === bulkControl }))
            XCTAssertNil(bulkControl.nextKeyView, "Hidden bulk buttons must have nil nextKeyView")
        }

        // Enter bulk mode: hidden standard buttons leave the loop and clear stale nextKeyView links.
        controller.tableView.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        controller.updateBulkBar()
        XCTAssertFalse(controller.bulkBar.isHidden)

        let bulkLoop = walkClosedKeyViewLoop(startingAt: controller.tableView)
        for bulkControl in [bulkOverflow, bulkSelectAll, bulkDelete] {
            XCTAssertTrue(bulkLoop.contains(where: { $0 === bulkControl }))
        }
        let standardControls: [NSView] = [
            addButton.primaryButton,
            addButton.disclosureButton,
            editButton,
            deleteButton,
            statsButton,
            utilityButton
        ]
        for standardControl in standardControls {
            XCTAssertFalse(bulkLoop.contains(where: { $0 === standardControl }))
            XCTAssertNil(standardControl.nextKeyView, "Hidden standard buttons must have nil nextKeyView")
        }

        // Return to standard mode: bulk buttons leave the loop with nil nextKeyView.
        controller.tableView.deselectAll(nil)
        controller.updateBulkBar()
        XCTAssertTrue(controller.bulkBar.isHidden)

        let restoredLoop = walkClosedKeyViewLoop(startingAt: controller.tableView)
        XCTAssertTrue(restoredLoop[1] === addButton.primaryButton)
        XCTAssertTrue(restoredLoop[2] === addButton.disclosureButton)
        for bulkControl in [bulkOverflow, bulkSelectAll, bulkDelete] {
            XCTAssertFalse(restoredLoop.contains(where: { $0 === bulkControl }))
            XCTAssertNil(bulkControl.nextKeyView)
        }

        window.close()
        XCTAssertFalse(controller.focusManager.isAttached)
        XCTAssertEqual(controller.focusManager.totalObserverCount, 0)
    }

    func testHotkeysPreferencesPreservesSidebarReturnAcrossReloadAndMacroKindToggle() throws {
        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = makeWindow(contentView: controller.view)
        defer { window.close() }

        controller.select(.hotkeys)
        XCTAssertTrue(controller.focusManager.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)

        let hotkeys = try XCTUnwrap(
            controller.children.compactMap { $0 as? HotkeysPreferencesViewController }.first
        )
        let firstNavRow = try XCTUnwrap(controller.navRows.first)

        // Calling reload() must not install a competing local loop that severs sidebar return.
        hotkeys.reload()
        flushMainQueue()

        let initialLoop = walkClosedKeyViewLoop(startingAt: firstNavRow, limit: 128)
        for row in controller.navRows {
            XCTAssertTrue(initialLoop.contains(where: { $0 === row }))
        }
        XCTAssertTrue(initialLoop.contains(where: { $0 === hotkeys.macroKindPopup }))
        XCTAssertTrue(initialLoop.contains(where: { $0 === hotkeys.macroArgumentField }))
        XCTAssertFalse(initialLoop.contains(where: { $0 === hotkeys.macroAITargetPopup }))
        XCTAssertNil(hotkeys.macroAITargetPopup.nextKeyView)

        // Toggle macroKindPopup to aiTransform and verify the single closed loop updates via KVO.
        let aiItem = try XCTUnwrap(
            hotkeys.macroKindPopup.itemArray.first {
                ($0.representedObject as? String) == HotkeyMacroAction.Kind.aiTransform.rawValue
            }
        )
        hotkeys.macroKindPopup.select(aiItem)
        hotkeys.macroKindPopup.sendAction(hotkeys.macroKindPopup.action, to: hotkeys.macroKindPopup.target)
        flushMainQueue()

        let aiLoop = walkClosedKeyViewLoop(startingAt: firstNavRow, limit: 128)
        for row in controller.navRows {
            XCTAssertTrue(aiLoop.contains(where: { $0 === row }))
        }
        XCTAssertTrue(aiLoop.contains(where: { $0 === hotkeys.macroAITargetPopup }))
        XCTAssertFalse(aiLoop.contains(where: { $0 === hotkeys.macroArgumentField }))
        XCTAssertNil(hotkeys.macroArgumentField.nextKeyView)

        // Toggle macroKindPopup back to insertText and verify macroArgumentField returns.
        let insertItem = try XCTUnwrap(
            hotkeys.macroKindPopup.itemArray.first {
                ($0.representedObject as? String) == HotkeyMacroAction.Kind.insertText.rawValue
            }
        )
        hotkeys.macroKindPopup.select(insertItem)
        hotkeys.macroKindPopup.sendAction(hotkeys.macroKindPopup.action, to: hotkeys.macroKindPopup.target)
        flushMainQueue()

        let insertLoop = walkClosedKeyViewLoop(startingAt: firstNavRow, limit: 128)
        for row in controller.navRows {
            XCTAssertTrue(insertLoop.contains(where: { $0 === row }))
        }
        XCTAssertTrue(insertLoop.contains(where: { $0 === hotkeys.macroArgumentField }))
        XCTAssertFalse(insertLoop.contains(where: { $0 === hotkeys.macroAITargetPopup }))
        XCTAssertNil(hotkeys.macroAITargetPopup.nextKeyView)

        window.close()
        XCTAssertFalse(controller.focusManager.isAttached)
        XCTAssertEqual(controller.focusManager.totalObserverCount, 0)
    }

    func testHomeAndStatsDynamicButtonRebuildsCoalesceAndJoinPreferencesFocusLoop() throws {
        let previousDismissed = UserDefaults.standard.object(
            forKey: OnboardingChecklistStore.dismissedDefaultsKey
        )
        UserDefaults.standard.set(false, forKey: OnboardingChecklistStore.dismissedDefaultsKey)
        defer {
            if let previousDismissed {
                UserDefaults.standard.set(
                    previousDismissed,
                    forKey: OnboardingChecklistStore.dismissedDefaultsKey
                )
            } else {
                UserDefaults.standard.removeObject(
                    forKey: OnboardingChecklistStore.dismissedDefaultsKey
                )
            }
        }

        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = makeWindow(contentView: controller.view)
        defer { window.close() }

        controller.select(.home)
        flushMainQueue()

        let homeVC = try XCTUnwrap(
            controller.children.compactMap { $0 as? HomeViewController }.first
        )
        let firstNavRow = try XCTUnwrap(controller.navRows.first)
        homeVC.refresh()
        flushMainQueue()
        let oldChecklistButtons = descendants(of: homeVC.view)
            .compactMap { $0 as? HomeChecklistRowButton }
        XCTAssertEqual(oldChecklistButtons.count, OnboardingChecklistStore.totalMilestoneCount)

        // An unchanged refresh, which every activation causes, leaves the rows and the focus alone.
        let focusedRow = try XCTUnwrap(oldChecklistButtons.last)
        XCTAssertTrue(window.makeFirstResponder(focusedRow))
        homeVC.refresh()
        flushMainQueue()
        let keptIDs = descendants(of: homeVC.view).compactMap { $0 as? HomeChecklistRowButton }
            .map(ObjectIdentifier.init)
        XCTAssertEqual(keptIDs, oldChecklistButtons.map(ObjectIdentifier.init))
        XCTAssertTrue(window.firstResponder === focusedRow)

        // Another language changes every row, so this refresh has to rebuild them.
        LocalizationManager.shared.language = .ja
        defer { LocalizationManager.shared.language = .en }
        flushMainQueue()
        let homeRebuildsBefore = controller.focusManager.rebuildCountForTesting
        homeVC.refresh()
        flushMainQueue()

        XCTAssertEqual(
            controller.focusManager.rebuildCountForTesting,
            homeRebuildsBefore + 1,
            "Home refresh dynamic stack rebuilds must coalesce into one focusManager rebuild"
        )

        let newChecklistButtons = descendants(of: homeVC.view)
            .compactMap { $0 as? HomeChecklistRowButton }
        XCTAssertEqual(newChecklistButtons.count, OnboardingChecklistStore.totalMilestoneCount)
        let oldIDs = Set(oldChecklistButtons.map(ObjectIdentifier.init))
        for button in newChecklistButtons {
            XCTAssertFalse(oldIDs.contains(ObjectIdentifier(button)))
        }

        let refocused = try XCTUnwrap(window.firstResponder as? HomeChecklistRowButton)
        XCTAssertEqual(refocused.identifier, focusedRow.identifier)
        XCTAssertFalse(refocused === focusedRow)

        let homeLoop = walkClosedKeyViewLoop(startingAt: firstNavRow, limit: 128)
        for button in newChecklistButtons {
            XCTAssertTrue(
                homeLoop.contains(where: { $0 === button }),
                "Newly rebuilt HomeChecklistRowButton must join the active Preferences loop"
            )
        }

        // Verify KVO observer was attached to the newly created checklist button.
        let targetChecklistButton = try XCTUnwrap(newChecklistButtons.first)
        let rebuildsBeforeDisable = controller.focusManager.rebuildCountForTesting
        targetChecklistButton.isEnabled = false
        flushMainQueue()
        XCTAssertEqual(controller.focusManager.rebuildCountForTesting, rebuildsBeforeDisable + 1)
        XCTAssertFalse(
            controller.focusManager.activeViews.contains(where: { $0 === targetChecklistButton })
        )

        // Switch to Stats tab and verify StatsViewController.refresh() schedules a coalesced rebuild.
        controller.select(.stats)
        flushMainQueue()

        let statsPane = try XCTUnwrap(
            controller.children.compactMap { $0 as? StatsPreferencesViewController }.first
        )
        let statsVC = try XCTUnwrap(
            statsPane.children.compactMap { $0 as? StatsViewController }.first
        )

        let statsRebuildsBefore = controller.focusManager.rebuildCountForTesting
        statsVC.refresh()
        flushMainQueue()

        XCTAssertEqual(
            controller.focusManager.rebuildCountForTesting,
            statsRebuildsBefore + 1,
            "Stats refresh dynamic insight rebuild must schedule a single coalesced focusManager rebuild"
        )

        let statsLoop = walkClosedKeyViewLoop(startingAt: firstNavRow, limit: 128)
        for row in controller.navRows {
            XCTAssertTrue(statsLoop.contains(where: { $0 === row }))
        }
        let visibleStatsButtons = descendants(of: statsVC.view)
            .compactMap { $0 as? CapsuleButton }
            .filter { !$0.isHiddenOrHasHiddenAncestor && $0.isEnabled }
        for button in visibleStatsButtons {
            XCTAssertTrue(
                statsLoop.contains(where: { $0 === button }),
                "Rebuilt Stats CapsuleButton must join the active Preferences loop"
            )
        }

        window.close()
        XCTAssertFalse(controller.focusManager.isAttached)
        XCTAssertEqual(controller.focusManager.totalObserverCount, 0)
    }

    func testStatsViewControllerDynamicInsightButtonsJoinFocusLoopAndAttachKVO() throws {
        let store = try makeIsolatedSnippetStore(snippets: [
            SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "one"),
            SnippetModel(title: "Two", triggerKeyword: ";2", replacementText: "two"),
            SnippetModel(title: "Three", triggerKeyword: ";3", replacementText: "three"),
            SnippetModel(title: "Four", triggerKeyword: ";4", replacementText: "four")
        ])
        let statsVC = StatsViewController(store: store)
        let window = makeWindow(contentView: statsVC.view)
        defer { window.close() }

        let manager = WindowFocusManager()
        statsVC.onViewHierarchyDidChange = { [weak manager] in
            manager?.scheduleRebuild()
        }
        manager.attach(to: window, rootView: statsVC.view)

        let oldButtons = descendants(of: statsVC.view).compactMap { $0 as? CapsuleButton }
        let oldIDs = Set(oldButtons.map(ObjectIdentifier.init))

        let rebuildsBefore = manager.rebuildCountForTesting
        statsVC.refresh()
        flushMainQueue()

        XCTAssertEqual(manager.rebuildCountForTesting, rebuildsBefore + 1)

        let newInsightButtons = descendants(of: statsVC.view)
            .compactMap { $0 as? CapsuleButton }
            .filter { !oldIDs.contains(ObjectIdentifier($0)) }
        XCTAssertFalse(
            newInsightButtons.isEmpty,
            "Expected StatsViewController with 4 unused snippets to rebuild an insight CapsuleButton"
        )

        let firstActive = try XCTUnwrap(manager.activeViews.first)
        let loop = walkClosedKeyViewLoop(startingAt: firstActive, limit: 64)
        for button in newInsightButtons {
            XCTAssertTrue(loop.contains(where: { $0 === button }))
        }

        let insightButton = try XCTUnwrap(newInsightButtons.first)
        let rebuildsBeforeDisable = manager.rebuildCountForTesting
        insightButton.isEnabled = false
        flushMainQueue()
        XCTAssertEqual(manager.rebuildCountForTesting, rebuildsBeforeDisable + 1)
        XCTAssertFalse(manager.activeViews.contains(where: { $0 === insightButton }))

        window.close()
        XCTAssertFalse(manager.isAttached)
        XCTAssertEqual(manager.totalObserverCount, 0)
    }
}
