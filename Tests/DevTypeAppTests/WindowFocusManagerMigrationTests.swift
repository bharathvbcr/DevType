import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class PendingBiometricAuthenticator: BiometricAuthenticating {
    let available: BiometricGate.Availability
    private var pendingCompletions: [(BiometricGate.Outcome) -> Void] = []

    init(availability: BiometricGate.Availability = .biometry("Touch ID")) {
        self.available = availability
    }

    func availability() -> BiometricGate.Availability { available }

    func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
        pendingCompletions.append(completion)
    }

    func invalidate() {}

    func resolveNext(with outcome: BiometricGate.Outcome) {
        guard !pendingCompletions.isEmpty else { return }
        pendingCompletions.removeFirst()(outcome)
    }
}

@MainActor
final class WindowFocusManagerMigrationTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var defaultsSuites: [String] = []
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        AIPreviewPanel.close()
        ToastPanel.dismiss()
        DevTypeAccessibility.announcementObserverForTesting = nil
    }

    override func tearDown() {
        DevTypeAccessibility.announcementObserverForTesting = nil
        AIPreviewPanel.close()
        ToastPanel.dismiss()
        LocalizationManager.shared.language = previousLanguage
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "WindowFocusManagerMigrationTests.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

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

    private func makeSecretStore(secrets: [SecretModel]) throws -> SnippetStore {
        // `SnippetStore` has no `saveSecrets`; seed the library document with the secrets and
        // back the store with an in-memory `SecretStore`, as `KeyViewFocusRepairTests` does.
        let dir = try makeTempDir(prefix: "secret-focus-store")
        let file = dir.appendingPathComponent("snippets.json")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [])], secrets: secrets)
        ).write(to: file)
        let defaults = try makeDefaults()
        return SnippetStore(
            location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
    }

    private func flushMainQueue() {
        let expectation = expectation(description: "Flush main queue runloop turn")
        DispatchQueue.main.async {
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 10)
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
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

    // MARK: - Requirement 1: Detached & Window Self-Focus Repair

    func testWindowFocusManagerRepairsDetachedResponderAndWindowSelfFocusAfterControlLeavesLoop() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let primary = NSButton(title: "Primary", target: nil, action: nil)
        let transient = NSButton(title: "Transient", target: nil, action: nil)
        let trailing = NSButton(title: "Trailing", target: nil, action: nil)
        for view in [primary, transient, trailing] {
            view.frame = NSRect(x: 16, y: 16, width: 100, height: 24)
            root.addSubview(view)
        }

        let window = makeWindow(contentView: root)
        defer { window.close() }

        var repairedTargets: [NSView] = []
        let manager = WindowFocusManager()
        manager.onFocusRepaired = { repairedTargets.append($0) }
        manager.attach(to: window, rootView: root, preferredInitialFirstResponder: { primary })

        // Initial attach must not falsely trigger repair while nothing left the loop.
        XCTAssertTrue(repairedTargets.isEmpty)

        // Removing the focused button from the hierarchy leaves either a detached responder or
        // window self-focus; rebuildNow must rescue focus to primary.
        XCTAssertTrue(window.makeFirstResponder(transient))
        transient.removeFromSuperview()
        manager.rebuildNow()

        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === primary,
            "Detached responder or window self-focus after removal must rescue to preferred control"
        )
        XCTAssertTrue(repairedTargets.last === primary)

        // Simulating window self-focus when an active control disables must also rescue focus.
        XCTAssertTrue(window.makeFirstResponder(window))
        trailing.isEnabled = false
        flushMainQueue()

        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === primary,
            "Window self-focus after an active control leaves the loop must rescue to preferred control"
        )

        window.close()
        XCTAssertFalse(manager.isAttached)
        XCTAssertEqual(manager.totalObserverCount, 0)
    }

    // MARK: - Requirement 2: VaultRecoverySheet & SecretProtectionPopoverController

    /// Repair is offered only while the probe reports something to authorize, so the store has to
    /// keep saying so.
    private final class UnauthorizedKeyBacking: SecretBackingStore {
        func set(_ value: String, account: String) -> OSStatus { errSecSuccess }
        func value(account: String) -> String? { nil }
        func contains(account: String) -> Bool { false }
        func delete(account: String) -> OSStatus { errSecSuccess }
        func accounts() -> Set<String> { [] }
        func probeVaultHealth() -> VaultHealthSnapshot {
            VaultHealthSnapshot(vaultKeyACLMismatch: true, totalAccountsNeedingAuthorization: 1)
        }
    }

    func testVaultRecoverySheetReactsToRepairButtonDisableRescuesFocusAndDetachesObservers() throws {
        let store = SecretStore(backing: UnauthorizedKeyBacking())
        let probeQueue = DispatchQueue(label: "devtype.tests.vaultRecoveryProbe")
        let monitor = VaultHealthMonitor(store: store, probeQueue: probeQueue)
        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(
                vaultKeyACLMismatch: true,
                totalAccountsNeedingAuthorization: 1
            )
        )

        let controller = VaultRecoveryViewController(monitor: monitor, store: store)
        let panel = VaultRecoveryKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 520),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.contentViewController = controller
        _ = controller.view
        controller.viewDidAppear()
        // `viewDidAppear` probes vault health off-main; its result re-enables the action buttons,
        // so let it land before mutating them.
        probeQueue.sync {}
        flushMainQueue()

        XCTAssertTrue(controller.focusManagerForTesting.isAttached)
        XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)

        let repairButton = try XCTUnwrap(controller.repairButtonForTesting)
        XCTAssertTrue(panel.makeFirstResponder(repairButton))

        // Direct KVO mutation (without manual rebuildKeyViewLoop) rescues focus off repairButton.
        let rebuildsBefore = controller.focusManagerForTesting.rebuildCountForTesting
        repairButton.isEnabled = false
        flushMainQueue()

        XCTAssertGreaterThan(controller.focusManagerForTesting.rebuildCountForTesting, rebuildsBefore)
        XCTAssertFalse(controller.activeKeyViews.contains(where: { $0 === repairButton }))
        let rescued = AccessiblePanelController.resolvedFocusedView(in: panel)
        XCTAssertNotNil(rescued)
        XCTAssertFalse(rescued === repairButton)

        // Closing the sheet detaches all KVO observers.
        controller.viewWillDisappear()
        panel.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }

    func testSecretProtectionPopoverControllerRescuesFocusWhenBiometrySwitchDisablesAndDetachesOnClose() throws {
        let defaults = try makeDefaults()
        let auth = PendingBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: auth, defaults: defaults)
        let store = try makeSecretStore(secrets: [SecretModel(title: "API Key")])
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let coordinator = SecretVaultOperationCoordinator(
            store: store,
            secretStore: secretStore,
            biometricGate: gate,
            defaults: defaults,
            vaultMonitor: VaultHealthMonitor(store: secretStore)
        )

        let controller = SecretProtectionPopoverController(
            coordinator: coordinator,
            biometricGate: gate,
            defaults: defaults,
            onOpenPreferences: {},
            onDismiss: { _ in }
        )
        let window = makeWindow(contentView: controller.view)
        controller.viewDidAppear()

        XCTAssertTrue(controller.focusManagerForTesting.isAttached)
        XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)

        let biometrySwitch = controller.toggleSwitchForTesting
        XCTAssertTrue(biometrySwitch.isEnabled)
        XCTAssertTrue(window.makeFirstResponder(biometrySwitch))

        // Toggling biometry disables requireBiometrySwitch while Touch ID is pending; focus must
        // move to an eligible control in the popover.
        biometrySwitch.state = biometrySwitch.state == .on ? .off : .on
        biometrySwitch.sendAction(biometrySwitch.action, to: biometrySwitch.target)
        flushMainQueue()

        XCTAssertFalse(biometrySwitch.isEnabled)
        XCTAssertFalse(controller.activeKeyViews.contains(where: { $0 === biometrySwitch }))
        let focused = AccessiblePanelController.resolvedFocusedView(in: window)
        XCTAssertNotNil(focused)
        XCTAssertFalse(focused === biometrySwitch)
        XCTAssertTrue(controller.activeKeyViews.contains(where: { $0 === focused }))

        // Dismissing the popover detaches all KVO observers.
        controller.viewWillDisappear()
        window.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }

    // MARK: - Requirement 3: SecretManagerViewController

    func testSecretManagerSelectionChangeRebuildsToolbarLoopViaKVOAndExcludesTableCells() throws {
        let secrets = [SecretModel(title: "Alpha Secret"), SecretModel(title: "Beta Secret")]
        let store = try makeSecretStore(secrets: secrets)
        let monitor = VaultHealthMonitor(store: SecretStore(backing: InMemorySecretBackingStore()))
        let controller = SecretManagerViewController(
            store: store,
            vaultMonitor: monitor,
            onCopy: { _ in },
            onRepair: {}
        )
        let window = makeWindow(contentView: controller.view)
        defer { window.close() }

        XCTAssertTrue(controller.focusManagerForTesting.isAttached)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === controller.tableViewForTesting)
        XCTAssertGreaterThan(controller.focusManagerForTesting.totalObserverCount, 0)

        // Neither secret has a stored value. The window finds that out off-main, and the result
        // rebuilds the loop once, so let it land before counting rebuilds.
        let expectedIDs = Set(secrets.map(\.id))
        let deadline = Date().addingTimeInterval(10)
        while controller.missingValueIDsForTesting != expectedIDs, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(controller.missingValueIDsForTesting, expectedIDs)
        flushMainQueue()

        // Deselect all rows: Edit / Delete / Copy buttons disable and leave the loop via KVO.
        controller.tableViewForTesting.deselectAll(nil)
        controller.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        flushMainQueue()

        for button in controller.selectionButtonsForTesting {
            XCTAssertFalse(button.isEnabled)
            XCTAssertFalse(controller.focusManagerForTesting.activeViews.contains(where: { $0 === button }))
        }

        // Selecting a row enables toolbar buttons via refreshActions() and coalesces into 1 KVO rebuild.
        let rebuildsBeforeSelect = controller.focusManagerForTesting.rebuildCountForTesting
        controller.tableViewForTesting.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        flushMainQueue()

        XCTAssertEqual(
            controller.focusManagerForTesting.rebuildCountForTesting,
            rebuildsBeforeSelect + 1,
            "Selection-driven toolbar isEnabled updates must coalesce into one reactive rebuild"
        )
        for button in controller.selectionButtonsForTesting {
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(controller.focusManagerForTesting.activeViews.contains(where: { $0 === button }))
        }
        let loop = walkClosedKeyViewLoop(startingAt: controller.tableViewForTesting)
        for button in controller.selectionButtonsForTesting {
            XCTAssertTrue(loop.contains(where: { $0 === button }))
        }

        // Transient table row/cell views must remain excluded from KVO observation.
        let rebuildsBeforeCellMutation = controller.focusManagerForTesting.rebuildCountForTesting
        let rowView = NSTableRowView(frame: NSRect(x: 0, y: 0, width: 200, height: 28))
        let cellView = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 200, height: 28))
        rowView.addSubview(cellView)
        controller.tableViewForTesting.addSubview(rowView)
        controller.focusManagerForTesting.syncObservers()
        rowView.isHidden = true
        cellView.isHidden = true
        flushMainQueue()

        XCTAssertEqual(
            controller.focusManagerForTesting.rebuildCountForTesting,
            rebuildsBeforeCellMutation,
            "Transient table row and cell views must not trigger KVO rebuilds"
        )

        window.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }

    // MARK: - Requirement 4: AIPreviewPanel & ActivityStatusHUDPanel

    func testAIPreviewPanelRescuesFocusWhenActionDisablesPreservesHandoffAndDetachesOnClose() throws {
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, completion in
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? FormKeyablePanel }
                .first { $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView }
        )
        let focusManager = try XCTUnwrap(AIPreviewPanel.activeFocusManagerForTesting)
        XCTAssertTrue(focusManager.isAttached)
        XCTAssertGreaterThan(focusManager.totalObserverCount, 0)

        // Complete initial generation: async focus handoff moves focus to the result text view.
        try XCTUnwrap(deliverCompletion)(.success("Updated output text"))
        flushMainQueue()
        XCTAssertTrue(panel.firstResponder is NSTextView)

        // Focus Retry and trigger a new loading cycle: Retry disables and focus must be rescued
        // off the disabled button to an eligible control in the panel.
        let retryButton = try XCTUnwrap(
            descendants(of: try XCTUnwrap(panel.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("retryTapped") }
        )
        XCTAssertTrue(retryButton.isEnabled)
        XCTAssertTrue(panel.makeFirstResponder(retryButton))

        retryButton.performClick(nil)
        flushMainQueue()

        XCTAssertFalse(retryButton.isEnabled)
        let focusedDuringReload = AccessiblePanelController.resolvedFocusedView(in: panel)
        XCTAssertNotNil(focusedDuringReload)
        XCTAssertFalse(focusedDuringReload === retryButton)
        XCTAssertTrue(focusManager.activeViews.contains(where: { $0 === focusedDuringReload }))

        // Closing the preview panel detaches all KVO observers cleanly.
        AIPreviewPanel.close()
        XCTAssertFalse(focusManager.isAttached)
        XCTAssertEqual(focusManager.totalObserverCount, 0)
    }

    func testActivityStatusHUDPanelMovesFocusToRemainingCancelButtonUntilEmptyAndDetachesOnHide() throws {
        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(operationCenter: center)
        defer { panel.close() }

        let firstID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Task One",
                showsInFloatingHUD: true,
                singleFlight: false,
                onCancel: {}
            )
        )
        let secondID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Task Two",
                showsInFloatingHUD: true,
                singleFlight: false,
                onCancel: {}
            )
        )

        XCTAssertTrue(panel.focusManagerForTesting.isAttached)
        XCTAssertGreaterThan(panel.focusManagerForTesting.totalObserverCount, 0)
        XCTAssertEqual(panel.focusableCancelButtonsForTesting.count, 2)

        XCTAssertTrue(panel.focusForKeyboardInteraction())
        XCTAssertTrue(panel.canBecomeKey)

        let firstCancel = panel.focusableCancelButtonsForTesting[0]
        let secondCancel = panel.focusableCancelButtonsForTesting[1]
        XCTAssertTrue(panel.makeFirstResponder(firstCancel))

        // Cancelling the first of two tasks removes its Cancel button; focus must move to the
        // remaining Cancel button without prematurely releasing explicit key focus.
        center.cancel(id: firstID)
        flushMainQueue()

        XCTAssertEqual(panel.focusableCancelButtonsForTesting.count, 1)
        XCTAssertTrue(panel.canBecomeKey, "Explicit HUD focus must stay active while a Cancel button remains")
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: panel) === secondCancel,
            "Removing a focused Cancel button must rescue focus to the remaining Cancel button"
        )

        // Finishing the final task releases explicit focus and detaches all KVO observers.
        center.finish(id: secondID)
        flushMainQueue()

        XCTAssertTrue(panel.focusableCancelButtonsForTesting.isEmpty)
        XCTAssertFalse(panel.canBecomeKey, "Explicit HUD focus must release once no active operations remain")
        XCTAssertFalse(panel.focusManagerForTesting.isAttached)
        XCTAssertEqual(panel.focusManagerForTesting.totalObserverCount, 0)
    }

    // MARK: - Requirement 5: CrashReporterWindowController.performExport

    func testCrashReporterPerformExportRescuesFocusUpdatesRevealButtonAndAnnouncesOutcomes() throws {
        let reportsDir = try makeTempDir(prefix: "crash-export-focus")
        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: nil,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main"
        )

        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.0,
            post: { message, priority, _ in
                announcements.append((message, priority))
            }
        )

        var pendingCompletion: ((Result<CrashBundleExportResult, Error>) -> Void)?
        let controller = CrashReporterWindowController(
            incident: incident,
            diagnosticReportsDirectory: reportsDir,
            loadPreviewImmediately: false,
            announcementCoordinator: voCoordinator,
            exportRunner: { _, _, _, _, completion in
                pendingCompletion = completion
            }
        )
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        let identityCheckbox = try XCTUnwrap(controller.includeIdentityCheckbox)
        let exportButton = try XCTUnwrap(controller.exportButton)
        let revealButton = try XCTUnwrap(controller.revealButton)

        XCTAssertFalse(revealButton.isEnabled)
        XCTAssertFalse(controller.activeKeyViews.contains(where: { $0 === revealButton }))
        XCTAssertTrue(window.makeFirstResponder(exportButton))

        // Start export: exportButton disables via setControlEnabled, rescuing focus to identityCheckbox
        // and announcing the exporting status immediately.
        let destinationURL = reportsDir.appendingPathComponent("DevType-Crash.zip")
        controller.performExport(to: destinationURL)

        XCTAssertFalse(exportButton.isEnabled)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === identityCheckbox,
            "Disabling focused exportButton during performExport must rescue focus"
        )
        XCTAssertEqual(announcements.last?.0, LocalizationManager.shared.s("crash.status.exporting"))

        // Complete export successfully: exportButton and revealButton enable and join the Tab loop,
        // and the exported status is announced immediately.
        let exportedResult = CrashBundleExportResult(
            destinationURL: destinationURL,
            entryNames: ["summary.txt"],
            ipsIncluded: false,
            totalBytes: 512
        )
        try XCTUnwrap(pendingCompletion)(.success(exportedResult))

        XCTAssertTrue(exportButton.isEnabled)
        XCTAssertTrue(revealButton.isEnabled)
        XCTAssertTrue(controller.activeKeyViews.contains(where: { $0 === revealButton }))
        let loopAfterSuccess = walkClosedKeyViewLoop(startingAt: identityCheckbox)
        XCTAssertTrue(loopAfterSuccess.contains(where: { $0 === revealButton }))
        XCTAssertEqual(
            announcements.last?.0,
            LocalizationManager.shared.s("crash.status.exported", destinationURL.lastPathComponent)
        )

        // Trigger a failed export: announces failure with high priority.
        controller.performExport(to: destinationURL)
        try XCTUnwrap(pendingCompletion)(.failure(NSError(domain: "CrashExportTest", code: 1)))

        XCTAssertTrue(exportButton.isEnabled)
        XCTAssertEqual(announcements.last?.0, LocalizationManager.shared.s("crash.status.exportFailed"))
        XCTAssertEqual(announcements.last?.1, .high)

        window.close()
        XCTAssertFalse(controller.focusManagerForTesting.isAttached)
        XCTAssertEqual(controller.focusManagerForTesting.totalObserverCount, 0)
    }
}
