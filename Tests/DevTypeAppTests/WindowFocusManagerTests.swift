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
        wait(for: [expectation], timeout: 2.0)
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
        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = makeWindow(contentView: controller.view)
        defer { window.close() }

        controller.select(.general)
        XCTAssertTrue(controller.focusManager.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)

        // Find the AppListEditorView in the General pane and verify KVO tracks removeButton.isEnabled.
        func findAppListEditor(in view: NSView) -> AppListEditorView? {
            if let editor = view as? AppListEditorView { return editor }
            for subview in view.subviews {
                if let match = findAppListEditor(in: subview) { return match }
            }
            return nil
        }

        guard let editor = findAppListEditor(in: controller.view) else {
            return XCTFail("Expected General pane to contain an AppListEditorView")
        }

        editor.setItems(["com.apple.Safari"])
        editor.tableView.deselectAll(nil)
        flushMainQueue()
        XCTAssertFalse(editor.removeButton.isEnabled)
        XCTAssertFalse(controller.focusManager.activeViews.contains(where: { $0 === editor.removeButton }))

        editor.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        flushMainQueue()
        XCTAssertTrue(editor.removeButton.isEnabled)
        XCTAssertTrue(
            controller.focusManager.activeViews.contains(where: { $0 === editor.removeButton }),
            "Enabling removeButton via table selection should reactively add it to the Preferences key-view loop"
        )

        window.close()
        XCTAssertFalse(controller.focusManager.isAttached)
        XCTAssertEqual(controller.focusManager.totalObserverCount, 0)
    }
}
