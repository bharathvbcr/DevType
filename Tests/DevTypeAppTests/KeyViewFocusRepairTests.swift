import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class KeyViewFocusRepairTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        AIPreviewPanel.close()
        VaultRecoverySheet.dismiss()
        ToastPanel.dismiss()
    }

    override func tearDown() {
        AIPreviewPanel.close()
        VaultRecoverySheet.dismiss()
        ToastPanel.dismiss()
        DevTypeAlert.presenterOverride = nil
        LocalizationManager.shared.language = previousLanguage
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private final class StubAuthenticator: BiometricAuthenticating {
        var currentAvailability: BiometricGate.Availability
        var outcome: BiometricGate.Outcome = .authorized

        init(availability: BiometricGate.Availability = .biometry("Touch ID")) {
            self.currentAvailability = availability
        }

        func availability() -> BiometricGate.Availability {
            currentAvailability
        }

        func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
            completion(outcome)
        }

        func invalidate() {}
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "KeyViewFocusRepairTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    private func makeWindow(contentView: NSView? = nil) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        if let contentView {
            window.contentView = contentView
        }
        return window
    }

    private func makeStore(secrets: [SecretModel] = []) throws -> SnippetStore {
        let directory = try makeTempDir(prefix: "secret-store")
        let file = directory.appendingPathComponent("library.json")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [])], secrets: secrets)
        ).write(to: file)
        let defaults = try makeDefaults()
        return SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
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

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func openFormKeyablePanel() throws -> FormKeyablePanel {
        try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? FormKeyablePanel }
                .first { $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView }
        )
    }

    private func button(action selector: String, in panel: NSPanel) throws -> NSButton {
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        return try XCTUnwrap(
            views.compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString(selector) }
        )
    }

    private func spin(_ interval: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(interval))
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    // MARK: - KeyViewLoopCoordinator Focus Rescue

    func testKeyViewLoopCoordinatorRescuesDisabledHiddenDetachedAndDepartedResponders() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        let preferred = NSButton(title: "Preferred", target: nil, action: nil)
        let middle = NSButton(title: "Middle", target: nil, action: nil)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 32))
        let nested = NSButton(title: "Nested", target: nil, action: nil)
        container.addSubview(nested)
        let removable = NSButton(title: "Removable", target: nil, action: nil)
        for view in [preferred, middle, container, removable] {
            root.addSubview(view)
        }

        let window = makeWindow(contentView: root)
        defer { window.close() }

        var repairedTargets: [NSView] = []
        let coordinator = KeyViewLoopCoordinator()
        coordinator.onFocusRepaired = { repairedTargets.append($0) }

        // Initial apply should not unexpectedly hijack window.firstResponder when previousLoop is empty.
        coordinator.update(
            sections: [[preferred, middle, nested, removable]],
            in: window,
            preferredInitialFirstResponder: preferred
        )
        XCTAssertTrue(window.initialFirstResponder === preferred)
        XCTAssertTrue(repairedTargets.isEmpty)

        // 1. Disabling the focused control rescues to preferredInitialFirstResponder when eligible.
        XCTAssertTrue(window.makeFirstResponder(middle))
        middle.isEnabled = false
        coordinator.apply(to: window, preferredInitialFirstResponder: preferred)
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === preferred)
        XCTAssertTrue(repairedTargets.last === preferred)

        // 2. Disabling preferredInitialFirstResponder while focused rescues to active.first.
        preferred.isEnabled = false
        coordinator.apply(to: window, preferredInitialFirstResponder: preferred)
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === nested)
        XCTAssertTrue(repairedTargets.last === nested)

        // 3. Hiding an ancestor container while its child is focused rescues to remaining eligible view.
        container.isHidden = true
        coordinator.apply(to: window, preferredInitialFirstResponder: preferred)
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === removable)
        XCTAssertTrue(repairedTargets.last === removable)

        // 4. Detaching a focused control from the window rescues focus to an eligible view.
        preferred.isEnabled = true
        coordinator.apply(to: window, preferredInitialFirstResponder: preferred)
        // Valid focus on removable must not be stolen when preferred re-enables.
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === removable)

        removable.removeFromSuperview()
        coordinator.update(
            sections: [[preferred, middle, nested]],
            in: window,
            preferredInitialFirstResponder: preferred
        )
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === preferred)
        XCTAssertTrue(repairedTargets.last === preferred)

        // 5. Window self-focus after a previously active control leaves the loop rescues focus.
        middle.isEnabled = true
        coordinator.update(
            sections: [[preferred, middle]],
            in: window,
            preferredInitialFirstResponder: preferred
        )
        XCTAssertTrue(window.makeFirstResponder(window))
        middle.isEnabled = false
        coordinator.apply(to: window, preferredInitialFirstResponder: preferred)
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === preferred)
    }

    func testFocusRescueLeavesControlsLiveInAnotherWindowAlone() {
        let hostRoot = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        let hostButton = NSButton(title: "Host", target: nil, action: nil)
        hostRoot.addSubview(hostButton)
        let host = makeWindow(contentView: hostRoot)
        defer { host.close() }

        let popoverRoot = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        let popoverField = NSTextField(string: "Title")
        popoverRoot.addSubview(popoverField)
        let popover = makeWindow(contentView: popoverRoot)
        defer { popover.close() }

        // A control that is live and eligible in another window (an inspector popover's field)
        // belongs to that window; rescuing the host's focus would end its editing session.
        XCTAssertFalse(KeyViewLoopCoordinator.focusNeedsRescue(popoverField, in: host))

        // Detached controls and ineligible controls in the window itself still need rescue.
        let detached = NSButton(title: "Detached", target: nil, action: nil)
        XCTAssertTrue(KeyViewLoopCoordinator.focusNeedsRescue(detached, in: host))
        hostButton.isEnabled = false
        XCTAssertTrue(KeyViewLoopCoordinator.focusNeedsRescue(hostButton, in: host))
        hostButton.isEnabled = true
        XCTAssertFalse(KeyViewLoopCoordinator.focusNeedsRescue(hostButton, in: host))
    }

    func testKeyViewLoopCoordinatorUnwrapsSharedFieldEditorOnFocusRescue() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
        let textField = NSTextField(frame: NSRect(x: 16, y: 80, width: 200, height: 24))
        let fallbackButton = NSButton(title: "Done", target: nil, action: nil)
        fallbackButton.frame = NSRect(x: 16, y: 20, width: 90, height: 28)
        root.addSubview(textField)
        root.addSubview(fallbackButton)

        let window = makeWindow(contentView: root)
        defer { window.close() }

        let coordinator = KeyViewLoopCoordinator()
        coordinator.update(
            sections: [[textField, fallbackButton]],
            in: window,
            preferredInitialFirstResponder: textField
        )

        XCTAssertTrue(window.makeFirstResponder(textField))
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === textField)

        // Eligible text field with active field editor must keep focus on rebuild.
        coordinator.apply(to: window, preferredInitialFirstResponder: textField)
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === textField)

        // Disabling the text field while its field editor is firstResponder rescues focus to fallbackButton.
        textField.isEnabled = false
        coordinator.apply(to: window, preferredInitialFirstResponder: textField)
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === fallbackButton)
    }

    // MARK: - FloatingPanelAccessibilityCoordinator Rescue & Handoff

    func testFloatingPanelCoordinatorRescuesDisabledAndDetachedRespondersWhilePreservingHandoff() {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
        let tonePopup = NSPopUpButton(frame: NSRect(x: 10, y: 180, width: 100, height: 26), pullsDown: false)
        tonePopup.addItem(withTitle: "Default")
        let resultView = NSTextView(frame: NSRect(x: 10, y: 50, width: 380, height: 110))
        resultView.isEditable = false
        resultView.isSelectable = true
        let retryButton = NSButton(title: "Retry", target: nil, action: nil)
        let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        for view in [tonePopup, resultView, retryButton, cancelButton] {
            root.addSubview(view)
        }
        panel.contentView = root

        let coordinator = FloatingPanelAccessibilityCoordinator()
        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [retryButton, cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        coordinator.applyInitialFocus(in: panel)
        XCTAssertTrue(panel.firstResponder === resultView)

        // Move focus to retryButton, then enter a loading state where resultView is hidden and retryButton disables.
        XCTAssertTrue(panel.makeFirstResponder(retryButton))
        resultView.isHidden = true
        retryButton.isEnabled = false
        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [retryButton, cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        XCTAssertTrue(
            panel.firstResponder === tonePopup,
            "Disabling retryButton while loading must rescue focus to tonePopup"
        )

        // When resultView reappears without manual navigation, async handoff still lands on resultView.
        resultView.isHidden = false
        retryButton.isEnabled = true
        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [retryButton, cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        XCTAssertTrue(
            panel.firstResponder === resultView,
            "Async handoff from rescued fallback must still focus preferred resultView"
        )

        // Detaching a focused button rescues focus without stranding firstResponder.
        XCTAssertTrue(panel.makeFirstResponder(retryButton))
        retryButton.removeFromSuperview()
        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        XCTAssertTrue(panel.firstResponder === resultView)
    }

    // MARK: - Surface 1: VaultRecoverySheet

    func testVaultRecoverySheetRescuesFocusWhenRepairButtonDisables() throws {
        let store = SecretStore(backing: InMemorySecretBackingStore())
        let monitor = VaultHealthMonitor(store: store)
        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(
                masterKeyACLMismatch: true,
                quarantinedArchives: [],
                totalAccountsNeedingAuthorization: 1
            )
        )

        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: store,
            revealInFinder: { _ in },
            copyToPasteboard: { _ in true }
        )
        let panel = VaultRecoveryKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 520),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.contentViewController = controller
        defer { panel.close() }

        _ = controller.view
        controller.viewDidAppear()

        let repairButton = try XCTUnwrap(controller.repairButtonForTesting)
        XCTAssertTrue(panel.firstResponder === repairButton)

        // Simulate interactive repair disabling repairButton and rebuilding the loop.
        repairButton.isEnabled = false
        _ = controller.rebuildKeyViewLoop(in: panel)

        let focused = try XCTUnwrap(KeyViewLoopCoordinator.resolvedFocusedView(in: panel))
        XCTAssertFalse(focused === repairButton, "Disabled repairButton must not retain focus")
        XCTAssertTrue(
            KeyViewLoopCoordinator.isEligible(focused),
            "Focus must rescue to an eligible control in VaultRecoverySheet"
        )
        XCTAssertTrue(
            controller.keyViewLoopCoordinator.activeViews.contains(where: { $0 === focused })
        )
    }

    // MARK: - Surface 2: SecretProtectionPopoverController

    func testSecretProtectionPopoverRescuesFocusWhenBiometrySwitchDisables() throws {
        let store = try makeStore()
        let defaults = try makeDefaults()
        let stubAuth = StubAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: stubAuth, defaults: defaults)
        var pendingCompletion: ((SecretPreferences.BiometryChangeResult) -> Void)?
        let coordinator = SecretVaultOperationCoordinator(
            store: store,
            biometricGate: gate,
            defaults: defaults,
            biometryRequester: { _, _, _, completion in
                pendingCompletion = completion
            }
        )

        let controller = SecretProtectionPopoverController(
            coordinator: coordinator,
            biometricGate: gate,
            defaults: defaults,
            onOpenPreferences: {},
            onDismiss: { _ in }
        )
        let window = makeWindow()
        window.contentViewController = controller
        defer { window.close() }

        _ = controller.view
        controller.viewDidAppear()

        let toggle = controller.toggleSwitchForTesting
        XCTAssertTrue(toggle.isEnabled)
        XCTAssertTrue(window.makeFirstResponder(toggle))

        // Trigger the switch action to disable requireBiometrySwitch during async verification.
        toggle.state = toggle.state == .on ? .off : .on
        let action = try XCTUnwrap(toggle.action)
        XCTAssertTrue(toggle.sendAction(action, to: toggle.target))
        XCTAssertFalse(toggle.isEnabled)

        let focused = try XCTUnwrap(KeyViewLoopCoordinator.resolvedFocusedView(in: window))
        XCTAssertFalse(focused === toggle, "Disabled requireBiometrySwitch must not retain focus")
        XCTAssertTrue(
            KeyViewLoopCoordinator.isEligible(focused),
            "Focus must rescue to an eligible popover control"
        )
        XCTAssertTrue(
            controller.keyViewLoopCoordinator.activeViews.contains(where: { $0 === focused })
        )

        pendingCompletion?(SecretPreferences.BiometryChangeResult(inForce: true, outcome: .authorized))
    }

    // MARK: - Surface 3: AIPreviewPanel

    func testAIPreviewPanelRescuesFocusWhenActionButtonDisablesInLoadingAndStreamingStates() throws {
        var deliverPartial: (@Sendable (String?) -> Void)?
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, onPartial, _, completion in
                deliverPartial = onPartial
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openFormKeyablePanel()
        try XCTUnwrap(deliverCompletion)(.success("First generated result"))
        spin(0.05)

        let retryButton = try button(action: "retryTapped", in: panel)
        XCTAssertTrue(retryButton.isEnabled)
        XCTAssertTrue(panel.makeFirstResponder(retryButton))

        // Trigger retry -> transitions to .loading and disables action buttons.
        retryButton.performClick(nil)
        spin(0.05)

        XCTAssertFalse(retryButton.isEnabled)
        let focusedInLoading = try XCTUnwrap(KeyViewLoopCoordinator.resolvedFocusedView(in: panel))
        XCTAssertFalse(focusedInLoading === retryButton)
        XCTAssertTrue(
            KeyViewLoopCoordinator.isEligible(focusedInLoading),
            "Transitioning AIPreviewPanel into .loading must rescue focus to an eligible control"
        )

        // Deliver a streaming chunk -> .streaming keeps action buttons disabled and focus eligible.
        try XCTUnwrap(deliverPartial)("Streaming partial result")
        spin(0.05)
        XCTAssertFalse(retryButton.isEnabled)
        let focusedInStreaming = try XCTUnwrap(KeyViewLoopCoordinator.resolvedFocusedView(in: panel))
        XCTAssertFalse(focusedInStreaming === retryButton)
        XCTAssertTrue(
            KeyViewLoopCoordinator.isEligible(focusedInStreaming),
            "Transitioning AIPreviewPanel into .streaming must keep focus on an eligible control"
        )
    }

    // MARK: - Surface 4: ActivityStatusHUDPanel

    func testActivityStatusHUDPanelMovesFocusToRemainingCancelButtonAndReleasesOnlyWhenEmpty() throws {
        let center = AsyncOperationCenter()
        let coordinator = ExpansionFeedbackCoordinator()
        let panel = ActivityStatusHUDPanel(
            operationCenter: center,
            feedbackCoordinator: coordinator,
            frontmostApplicationProvider: { nil },
            appActivator: { _ in }
        )
        defer { panel.orderOut(nil) }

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
        defer {
            center.finish(id: firstID)
            center.finish(id: secondID)
        }

        XCTAssertTrue(coordinator.focusActivityHUDForKeyboardInteraction(panel))
        let initialButtons = panel.focusableCancelButtonsForTesting
        XCTAssertEqual(initialButtons.count, 2)
        XCTAssertTrue(panel.makeFirstResponder(initialButtons[0]))

        // Removing the focused Cancel button while another remains must move focus to the remaining Cancel button.
        center.finish(id: firstID)
        let remainingButtons = panel.focusableCancelButtonsForTesting
        XCTAssertEqual(remainingButtons.count, 1)
        XCTAssertTrue(
            panel.canBecomeKey,
            "HUD must retain opt-in key eligibility while another Cancel button remains"
        )
        XCTAssertTrue(
            KeyViewLoopCoordinator.resolvedFocusedView(in: panel) === remainingButtons[0],
            "Removing a focused Cancel button must rescue focus to a remaining Cancel button"
        )

        // Removing the last Cancel button releases opt-in focus.
        center.finish(id: secondID)
        XCTAssertTrue(panel.focusableCancelButtonsForTesting.isEmpty)
        XCTAssertFalse(panel.canBecomeKey)
    }

    // MARK: - Surface 5: SecretManagerViewController

    func testSecretManagerSelectionChangesRebuildLoopAndRescueFocusFromDisabledToolbarButtons() throws {
        let secret = SecretModel(title: "API Key")
        let store = try makeStore(secrets: [secret])
        let manager = SecretManagerViewController(
            store: store,
            onCopy: { _ in },
            onRepair: {}
        )
        let window = makeWindow()
        window.contentViewController = manager
        defer { window.close() }

        _ = manager.view
        let table = manager.tableViewForTesting
        let selectionButtons = manager.selectionButtonsForTesting
        XCTAssertFalse(selectionButtons.isEmpty)

        // With no row selected, selection buttons are disabled and excluded from the closed loop.
        table.deselectAll(nil)
        manager.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
        // The selection buttons' `isEnabled` changes reach the loop through the manager's
        // `WindowFocusManager` coalesced KVO rebuild (#433), on the next main-queue turn.
        spin(0.05)
        let unselectedLoop = walkClosedKeyViewLoop(startingAt: table)
        for btn in selectionButtons {
            XCTAssertFalse(btn.isEnabled)
            XCTAssertFalse(unselectedLoop.contains(where: { $0 === btn }))
        }

        // Selecting a row enables toolbar buttons and adds them to the closed Tab loop.
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        manager.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
        // The selection buttons' `isEnabled` changes reach the loop through the manager's
        // `WindowFocusManager` coalesced KVO rebuild (#433), on the next main-queue turn.
        spin(0.05)
        let selectedLoop = walkClosedKeyViewLoop(startingAt: table)
        for btn in selectionButtons {
            XCTAssertTrue(btn.isEnabled)
            XCTAssertTrue(
                selectedLoop.contains(where: { $0 === btn }),
                "Enabled selection toolbar button must be reachable via Tab after selection change"
            )
        }

        // Clearing selection while a toolbar button holds focus rescues focus to an eligible control.
        let focusedButton = selectionButtons[0]
        XCTAssertTrue(window.makeFirstResponder(focusedButton))
        table.deselectAll(nil)
        manager.tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: table))
        // The selection buttons' `isEnabled` changes reach the loop through the manager's
        // `WindowFocusManager` coalesced KVO rebuild (#433), on the next main-queue turn.
        spin(0.05)

        XCTAssertFalse(focusedButton.isEnabled)
        let rescued = try XCTUnwrap(KeyViewLoopCoordinator.resolvedFocusedView(in: window))
        XCTAssertFalse(rescued === focusedButton)
        XCTAssertTrue(KeyViewLoopCoordinator.isEligible(rescued))
        XCTAssertTrue(rescued === table)
    }

    // MARK: - Surface 6: CrashReporterWindowController

    func testCrashReporterPerformExportRescuesFocusAddsRevealButtonAndPostsVoiceOverAnnouncements() throws {
        let reportsDir = try makeTempDir(prefix: "crash-export-focus")
        let exportDir = try makeTempDir(prefix: "crash-export-out")
        let destinationURL = exportDir.appendingPathComponent("crash-bundle.zip")

        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.0,
            post: { message, priority, _ in
                announcements.append((message, priority))
            }
        )

        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: nil,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main"
        )
        let controller = CrashReporterWindowController(
            incident: incident,
            diagnosticReportsDirectory: reportsDir,
            loadPreviewImmediately: false,
            announcementCoordinator: voCoordinator
        )
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        let identityCheckbox = try XCTUnwrap(controller.includeIdentityCheckbox)
        let exportButton = try XCTUnwrap(controller.exportButton)
        let revealButton = try XCTUnwrap(controller.revealButton)

        XCTAssertFalse(revealButton.isEnabled)
        XCTAssertFalse(controller.activeKeyViews.contains(where: { $0 === revealButton }))
        XCTAssertTrue(window.makeFirstResponder(exportButton))

        // Start export while exportButton holds focus -> focus must rescue immediately and announce exporting.
        controller.performExport(to: destinationURL)

        XCTAssertFalse(exportButton.isEnabled)
        XCTAssertTrue(
            AccessiblePanelController.resolvedFocusedView(in: window) === identityCheckbox,
            "Disabling exportButton during performExport must rescue focus to preferredInitialFocusView"
        )
        let exportingText = LocalizationManager.shared.s("crash.status.exporting")
        XCTAssertTrue(
            announcements.contains(where: { $0.0 == exportingText }),
            "performExport must post an immediate VoiceOver announcement when exporting starts"
        )

        // Wait for async export completion -> revealButton becomes enabled, enters Tab loop, and announces exported.
        let exportedText = LocalizationManager.shared.s("crash.status.exported", destinationURL.lastPathComponent)
        XCTAssertTrue(
            waitUntil {
                revealButton.isEnabled && announcements.contains(where: { $0.0 == exportedText })
            },
            "Expected crash bundle export to complete, enable revealButton, and announce exported status"
        )

        XCTAssertTrue(revealButton.isEnabled)
        XCTAssertTrue(exportButton.isEnabled)
        let loop = walkClosedKeyViewLoop(startingAt: identityCheckbox)
        XCTAssertTrue(
            loop.contains(where: { $0 === revealButton }),
            "revealButton must enter the closed Tab loop after a successful export"
        )
        XCTAssertTrue(announcements.contains(where: { $0.0 == exportedText }))

        // Export to a non-existent parent directory -> must announce exportFailed with .high priority.
        let badURL = exportDir
            .appendingPathComponent("nonexistent-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("crash-bundle.zip")
        let failedText = LocalizationManager.shared.s("crash.status.exportFailed")
        controller.performExport(to: badURL)

        XCTAssertTrue(
            waitUntil {
                announcements.contains(where: { $0.0 == failedText && $0.1 == .high })
            },
            "Expected failed crash bundle export to post a high-priority VoiceOver announcement"
        )
        XCTAssertTrue(announcements.contains(where: { $0.0 == failedText && $0.1 == .high }))
    }
}
