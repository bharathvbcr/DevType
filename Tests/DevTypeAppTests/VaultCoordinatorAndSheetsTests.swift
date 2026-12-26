import AppKit
import Carbon.HIToolbox
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

private final class DeferredBiometricAuthenticator: BiometricAuthenticating {
    let available: BiometricGate.Availability
    private var pendingCompletions: [(BiometricGate.Outcome) -> Void] = []
    private(set) var evaluateCount = 0

    init(availability: BiometricGate.Availability = .biometry("Touch ID")) {
        self.available = availability
    }

    func availability() -> BiometricGate.Availability { available }

    func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
        evaluateCount += 1
        pendingCompletions.append(completion)
    }

    func invalidate() {}

    func resolveNext(with outcome: BiometricGate.Outcome) {
        guard !pendingCompletions.isEmpty else { return }
        let completion = pendingCompletions.removeFirst()
        completion(outcome)
    }
}

private final class ProbeCountingSecretBackingStore: SecretBackingStore {
    private let lock = NSLock()
    private var _probeCount = 0
    var probeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _probeCount
    }

    func performExclusiveTransaction(_ body: () -> Void) -> Bool {
        body()
        return true
    }

    func set(_ value: String, account: String) -> OSStatus { errSecSuccess }
    func value(account: String) -> String? { nil }
    func contains(account: String) -> Bool { false }
    func delete(account: String) -> OSStatus { errSecSuccess }
    func accounts() -> Set<String> { [] }
    func accountsNeedingAuthorization() -> [String] { [] }

    func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary {
        SecretMigrationSummary(migrated: 0, needsUser: 0, failed: 0)
    }

    func probeVaultHealth() -> VaultHealthSnapshot {
        lock.lock()
        _probeCount += 1
        lock.unlock()
        return .healthy
    }
}

final class VaultCoordinatorAndSheetsTests: XCTestCase {
    private var tempDirectory: URL!
    private var defaultsSuiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let suffix = UUID().uuidString
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-coordinator-sheets-\(suffix)", isDirectory: true)
        defaultsSuiteName = "com.devtype.tests.vaultCoordinator.\(suffix)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)
        defaults?.removePersistentDomain(forName: defaultsSuiteName)
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        ToastPanel.showObserverForTesting = nil
        ToastPanel.dismiss()
        MainActor.assumeIsolated { ThemeEngine.shared.resetSimulation() }
        if let defaultsSuiteName {
            defaults?.removePersistentDomain(forName: defaultsSuiteName)
        }
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    private func makeStore(secrets: [SecretModel] = []) throws -> SnippetStore {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let store = SnippetStore(
            location: .init(
                fileURL: tempDirectory.appendingPathComponent("snippets.json"),
                expectsExistingLibrary: false
            ),
            localSupportDirectory: tempDirectory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        if !secrets.isEmpty {
            _ = store.saveGroups([
                SnippetGroup(
                    name: SnippetDocument.defaultGroupName,
                    snippets: secrets.map(\.snippetAdapter)
                )
            ])
        }
        return store
    }

    private func keyDown(
        _ chars: String,
        keyCode: Int,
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
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    private func walkKeyViewLoop(startingAt start: NSView, limit: Int = 64) -> [NSView] {
        var visited: [NSView] = [start]
        var cursor = start.nextKeyView
        while let current = cursor, visited.count < limit {
            if current === start {
                break
            }
            visited.append(current)
            cursor = current.nextKeyView
        }
        return visited
    }

    // MARK: - 1. Popover biometry toggle survives transient popover dismissal

    func testClosingProtectionPopoverDuringTouchIDStillCommitsAndBroadcastsPreferenceChange() throws {
        let testDefaults = try XCTUnwrap(defaults)
        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: testDefaults, notificationCenter: center)
        let deferredAuth = DeferredBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: deferredAuth, defaults: testDefaults)

        var preferenceNotifications = 0
        let token = center.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { _ in
            preferenceNotifications += 1
        }
        defer { center.removeObserver(token) }

        var biometryCallbackCount = 0
        let manager = SecretManagerViewController(
            store: try makeStore(secrets: [SecretModel(title: "Deploy Token")]),
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: testDefaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {},
            onBiometryPreferenceChanged: { biometryCallbackCount += 1 }
        )
        _ = manager.view

        // Open popover and trigger Touch ID downgrade.
        manager.lockStatusButtonForTesting.performClick(nil)
        let popover = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        _ = popover.view
        XCTAssertEqual(popover.toggleSwitchForTesting.state, .on)

        popover.toggleSwitchForTesting.state = .off
        popover.toggleSwitchForTesting.sendAction(
            popover.toggleSwitchForTesting.action,
            to: popover.toggleSwitchForTesting.target
        )
        XCTAssertEqual(deferredAuth.evaluateCount, 1)
        XCTAssertEqual(manager.vaultCoordinatorForTesting.state, .authorizing(.toggleBiometry))

        // Close and deallocate the transient popover BEFORE Touch ID completes.
        manager.closeProtectionPopover()
        XCTAssertNil(manager.protectionPopoverControllerForTesting)

        // Now complete Touch ID authorization.
        deferredAuth.resolveNext(with: .authorized)

        XCTAssertEqual(manager.vaultCoordinatorForTesting.state, .idle)
        XCTAssertFalse(
            SecretPreferences.requireBiometry(defaults: testDefaults, availability: .biometry("Touch ID"))
        )
        XCTAssertEqual(
            manager.lockStatusTextForTesting,
            LocalizationManager.shared.s("secrets.lockStatus.disabled")
        )
        XCTAssertEqual(biometryCallbackCount, 1)
        XCTAssertEqual(preferenceNotifications, 1)
    }

    func testClosingProtectionPopoverDuringFailedTouchIDStillPresentsToastAndVoiceOverFeedback() throws {
        let testDefaults = try XCTUnwrap(defaults)
        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: testDefaults, notificationCenter: center)
        let deferredAuth = DeferredBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: deferredAuth, defaults: testDefaults)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let a11yCoordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            announcementCoordinator: voCoordinator
        )
        var shownToasts: [(message: String, detail: String?, symbol: String, announce: Bool)] = []
        ToastPanel.showObserverForTesting = { message, detail, symbol, announce in
            shownToasts.append((message, detail, symbol, announce))
        }

        let manager = SecretManagerViewController(
            store: try makeStore(secrets: [SecretModel(title: "Deploy Token")]),
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: testDefaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            vaultAccessibilityCoordinator: a11yCoordinator,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = manager.view

        // Open popover and trigger Touch ID downgrade.
        manager.lockStatusButtonForTesting.performClick(nil)
        let popover = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        _ = popover.view
        popover.toggleSwitchForTesting.state = .off
        popover.toggleSwitchForTesting.sendAction(
            popover.toggleSwitchForTesting.action,
            to: popover.toggleSwitchForTesting.target
        )
        XCTAssertEqual(deferredAuth.evaluateCount, 1)

        // Close and deallocate the popover BEFORE Touch ID fails.
        manager.closeProtectionPopover()
        XCTAssertNil(manager.protectionPopoverControllerForTesting)

        let reason = "Biometry is locked out."
        deferredAuth.resolveNext(with: .failed(reason))

        XCTAssertEqual(manager.vaultCoordinatorForTesting.state, .idle)
        XCTAssertTrue(
            SecretPreferences.requireBiometry(defaults: testDefaults, availability: .biometry("Touch ID"))
        )
        XCTAssertEqual(shownToasts.count, 1)
        XCTAssertEqual(shownToasts.first?.message, LocalizationManager.shared.s("secret.auth.failed"))
        XCTAssertEqual(shownToasts.first?.detail, reason)
        XCTAssertEqual(shownToasts.first?.symbol, "exclamationmark.lock.fill")
        XCTAssertEqual(shownToasts.first?.announce, false)
        let failureAnnouncements = announced.filter { $0.1 == .high }
        XCTAssertEqual(failureAnnouncements.count, 1)
        XCTAssertEqual(
            failureAnnouncements.first?.0,
            SecretVaultAccessibilityCoordinator.composeMessage(
                LocalizationManager.shared.s("secret.auth.failed"),
                detail: reason
            )
        )
        XCTAssertEqual(failureAnnouncements.first?.1, .high)
    }

    func testAppDelegateToggleRequireBiometrySurfacesFailureAndStaysSilentOnCancel() throws {
        let testDefaults = try XCTUnwrap(defaults)
        let deferredAuth = DeferredBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: deferredAuth, defaults: testDefaults)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let a11yCoordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            announcementCoordinator: voCoordinator
        )
        var shownToasts: [(message: String, detail: String?, symbol: String, announce: Bool)] = []
        ToastPanel.showObserverForTesting = { message, detail, symbol, announce in
            shownToasts.append((message, detail, symbol, announce))
        }

        let delegate = AppDelegate()
        delegate.secretsSubmenu = NSMenu()
        delegate.secretVaultOperationCoordinator = SecretVaultOperationCoordinator(
            biometricGate: gate,
            defaults: testDefaults,
            accessibilityCoordinator: a11yCoordinator
        )
        delegate.rebuildSecretsMenu()
        let toggleItem = try XCTUnwrap(
            delegate.secretsSubmenu?.items.first { $0.action == #selector(AppDelegate.toggleRequireBiometry(_:)) }
        )
        XCTAssertEqual(toggleItem.state, .on)

        // Cancelled downgrade stays silent and keeps the menu item checked.
        delegate.toggleRequireBiometry(toggleItem)
        deferredAuth.resolveNext(with: .cancelled)

        let itemAfterCancel = try XCTUnwrap(
            delegate.secretsSubmenu?.items.first { $0.action == #selector(AppDelegate.toggleRequireBiometry(_:)) }
        )
        XCTAssertEqual(itemAfterCancel.state, .on)
        XCTAssertTrue(shownToasts.isEmpty)
        XCTAssertTrue(announced.filter { $0.1 == .high }.isEmpty)

        // Failed downgrade resets menu item state and presents toast + VoiceOver failure.
        let reason = "Biometry is locked out."
        delegate.toggleRequireBiometry(itemAfterCancel)
        deferredAuth.resolveNext(with: .failed(reason))

        let itemAfterFailure = try XCTUnwrap(
            delegate.secretsSubmenu?.items.first { $0.action == #selector(AppDelegate.toggleRequireBiometry(_:)) }
        )
        XCTAssertEqual(itemAfterFailure.state, .on)
        XCTAssertEqual(shownToasts.count, 1)
        XCTAssertEqual(shownToasts.first?.message, LocalizationManager.shared.s("secret.auth.failed"))
        XCTAssertEqual(shownToasts.first?.detail, reason)
        XCTAssertEqual(shownToasts.first?.announce, false)
        let failureAnnouncements = announced.filter { $0.1 == .high }
        XCTAssertEqual(failureAnnouncements.count, 1)
        XCTAssertEqual(failureAnnouncements.first?.1, .high)
    }

    func testSnippetsPreferencesRequireBiometryChangedSurfacesFailureAndStaysSilentOnCancel() throws {
        let testDefaults = try XCTUnwrap(defaults)
        let center = NotificationCenter()
        let deferredAuth = DeferredBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: deferredAuth, defaults: testDefaults)

        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                announced.append((message, priority))
            },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let a11yCoordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            announcementCoordinator: voCoordinator
        )
        let coordinator = SecretVaultOperationCoordinator(
            biometricGate: gate,
            defaults: testDefaults,
            accessibilityCoordinator: a11yCoordinator
        )
        var shownToasts: [(message: String, detail: String?, symbol: String, announce: Bool)] = []
        ToastPanel.showObserverForTesting = { message, detail, symbol, announce in
            shownToasts.append((message, detail, symbol, announce))
        }

        let pane = SnippetsPreferencesViewController(
            vaultCoordinator: coordinator,
            biometricGate: gate,
            defaults: testDefaults,
            notificationCenter: center
        )
        _ = pane.view
        XCTAssertEqual(pane.requireBiometrySwitchForTesting.state, .on)

        // Cancelled downgrade resets switch silently.
        pane.requireBiometrySwitchForTesting.state = .off
        pane.requireBiometrySwitchForTesting.sendAction(
            pane.requireBiometrySwitchForTesting.action,
            to: pane.requireBiometrySwitchForTesting.target
        )
        XCTAssertFalse(pane.requireBiometrySwitchForTesting.isEnabled)
        deferredAuth.resolveNext(with: .cancelled)

        XCTAssertEqual(pane.requireBiometrySwitchForTesting.state, .on)
        XCTAssertTrue(pane.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertTrue(shownToasts.isEmpty)
        XCTAssertTrue(announced.filter { $0.1 == .high }.isEmpty)

        // Failed downgrade resets switch and surfaces toast + VoiceOver failure.
        let reason = "Touch ID unavailable."
        pane.requireBiometrySwitchForTesting.state = .off
        pane.requireBiometrySwitchForTesting.sendAction(
            pane.requireBiometrySwitchForTesting.action,
            to: pane.requireBiometrySwitchForTesting.target
        )
        deferredAuth.resolveNext(with: .failed(reason))

        XCTAssertEqual(pane.requireBiometrySwitchForTesting.state, .on)
        XCTAssertTrue(pane.requireBiometrySwitchForTesting.isEnabled)
        XCTAssertEqual(shownToasts.count, 1)
        XCTAssertEqual(shownToasts.first?.message, LocalizationManager.shared.s("secret.auth.failed"))
        XCTAssertEqual(shownToasts.first?.detail, reason)
        XCTAssertEqual(shownToasts.first?.announce, false)
        let failureAnnouncements = announced.filter { $0.1 == .high }
        XCTAssertEqual(failureAnnouncements.count, 1)
        XCTAssertEqual(failureAnnouncements.first?.1, .high)
    }

    func testMenuPreferencesAndSecretsWindowShareOneSingleFlightBiometryCoordinator() throws {
        // Wiring: the menu (AppDelegate) and the Preferences window resolve the same instance.
        XCTAssertTrue(AppDelegate().secretVaultOperationCoordinator === SecretVaultOperationCoordinator.shared)
        let preferences = PreferencesViewController(hotkeyManager: nil)
        XCTAssertTrue(
            preferences.snippetsPaneForTesting.vaultCoordinatorForTesting === SecretVaultOperationCoordinator.shared
        )

        // Behaviour: with one coordinator behind both surfaces, a prompt started from the menu
        // disables the Preferences switch and a second request cannot start another prompt.
        let testDefaults = try XCTUnwrap(defaults)
        let deferredAuth = DeferredBiometricAuthenticator(availability: .biometry("Touch ID"))
        let gate = BiometricGate(authenticator: deferredAuth, defaults: testDefaults)
        let a11yCoordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            announcementCoordinator: VoiceOverAnnouncementCoordinator(
                coalesceInterval: 0.25,
                post: { _, _, _ in },
                schedule: { _, block in
                    block()
                    return {}
                }
            )
        )
        ToastPanel.showObserverForTesting = { _, _, _, _ in }
        let coordinator = SecretVaultOperationCoordinator(
            biometricGate: gate,
            defaults: testDefaults,
            accessibilityCoordinator: a11yCoordinator
        )

        let delegate = AppDelegate()
        delegate.secretsSubmenu = NSMenu()
        delegate.secretVaultOperationCoordinator = coordinator
        let pane = SnippetsPreferencesViewController(
            vaultCoordinator: coordinator,
            biometricGate: gate,
            defaults: testDefaults,
            notificationCenter: NotificationCenter()
        )
        _ = pane.view
        XCTAssertTrue(pane.requireBiometrySwitchForTesting.isEnabled)

        delegate.rebuildSecretsMenu()
        let toggleItem = try XCTUnwrap(
            delegate.secretsSubmenu?.items.first { $0.action == #selector(AppDelegate.toggleRequireBiometry(_:)) }
        )
        delegate.toggleRequireBiometry(toggleItem)
        XCTAssertEqual(deferredAuth.evaluateCount, 1)
        XCTAssertTrue(coordinator.isBusy)
        XCTAssertFalse(pane.requireBiometrySwitchForTesting.isEnabled)

        XCTAssertFalse(coordinator.requestRequireBiometry(false))
        XCTAssertEqual(deferredAuth.evaluateCount, 1)

        deferredAuth.resolveNext(with: .cancelled)
        XCTAssertFalse(coordinator.isBusy)
        XCTAssertTrue(pane.requireBiometrySwitchForTesting.isEnabled)
    }

    // MARK: - 2. Single-flight coordinator and automatic VaultHealthMonitor refresh

    func testCoordinatorIgnoresConcurrentOperationsAndRefreshesMonitorAfterRestoreAndReset() throws {
        let store = try makeStore(secrets: [SecretModel(title: "API Key")])
        let backing = ProbeCountingSecretBackingStore()
        let secretStore = SecretStore(backing: backing)
        let monitor = VaultHealthMonitor(store: secretStore)

        var pendingExportFinish: (() -> Void)?
        var pendingRestoreSuccess: (() -> Void)?
        var pendingRestoreFinish: (() -> Void)?
        var pendingResetSuccess: (() -> Void)?
        var pendingResetFinish: (() -> Void)?

        var exportStarts = 0
        var restoreStarts = 0
        var resetStarts = 0
        var reloadCount = 0
        var syncRefreshCount = 0

        let coordinator = SecretVaultOperationCoordinator(
            store: store,
            secretStore: secretStore,
            vaultMonitor: monitor,
            exportHandler: { _, _, _, _, _, onStateChange, onFinished in
                exportStarts += 1
                onStateChange(.running(.exportVault))
                pendingExportFinish = onFinished
            },
            restoreHandler: { _, _, _, _, onRestored, onFinished in
                restoreStarts += 1
                pendingRestoreSuccess = onRestored
                pendingRestoreFinish = onFinished
            },
            resetHandler: { _, _, _, onReset, onFinished in
                resetStarts += 1
                pendingResetSuccess = onReset
                pendingResetFinish = onFinished
            }
        )
        coordinator.onReload = { reloadCount += 1 }
        coordinator.onRefreshSyncStatus = { syncRefreshCount += 1 }

        // Start export -> concurrent restore/reset/export must be ignored.
        XCTAssertTrue(coordinator.beginExport(from: nil))
        XCTAssertEqual(coordinator.state, .running(.exportVault))
        XCTAssertFalse(coordinator.beginExport(from: nil))
        XCTAssertFalse(coordinator.beginRestore(from: nil))
        XCTAssertFalse(coordinator.beginReset(from: nil))
        XCTAssertEqual(exportStarts, 1)
        XCTAssertEqual(restoreStarts, 0)
        XCTAssertEqual(resetStarts, 0)

        pendingExportFinish?()
        XCTAssertEqual(coordinator.state, .idle)

        // Restore completion refreshes monitor, reload, and sync status.
        let restoreProbeExpectation = expectation(description: "monitor refreshed after restore")
        // The monitor notifies on every probe and this observer stays registered through the
        // reset below, so the condition holds for more than one notification.
        restoreProbeExpectation.assertForOverFulfill = false
        let restoreToken = monitor.addObserver { _ in
            if backing.probeCount >= 1 {
                restoreProbeExpectation.fulfill()
            }
        }
        defer { monitor.removeObserver(restoreToken) }

        XCTAssertTrue(coordinator.beginRestore(from: nil))
        XCTAssertEqual(coordinator.state, .running(.restoreVault))
        XCTAssertFalse(coordinator.beginReset(from: nil))
        pendingRestoreSuccess?()
        pendingRestoreFinish?()
        wait(for: [restoreProbeExpectation], timeout: 10)

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(syncRefreshCount, 1)

        // Reset completion also refreshes monitor, reload, and sync status.
        let baselineProbes = backing.probeCount
        let resetProbeExpectation = expectation(description: "monitor refreshed after reset")
        resetProbeExpectation.assertForOverFulfill = false
        let resetToken = monitor.addObserver { _ in
            if backing.probeCount > baselineProbes {
                resetProbeExpectation.fulfill()
            }
        }
        defer { monitor.removeObserver(resetToken) }

        XCTAssertTrue(coordinator.beginReset(from: nil))
        XCTAssertEqual(coordinator.state, .running(.resetVault))
        pendingResetSuccess?()
        pendingResetFinish?()
        wait(for: [resetProbeExpectation], timeout: 10)

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(reloadCount, 2)
        XCTAssertEqual(syncRefreshCount, 2)
    }

    // MARK: - 3. VaultPassphraseSheetController live validation, KeyViewLoop, VoiceOver, busy & zeroing

    func testVaultPassphraseSheetValidatesLiveMaintainsKeyLoopShowsBusyAndZeroesBuffers() throws {
        var announced: [String] = []
        var scheduled: [() -> Void] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, _, _ in announced.append(message) },
            schedule: { _, block in
                scheduled.append(block)
                return {}
            }
        )

        var submittedPassphrase: String?
        var cancelled = false
        let controller = VaultPassphraseSheetController(
            mode: .createNew(minimumLength: 8),
            announcementCoordinator: voCoordinator,
            onSubmit: { passphrase, _ in
                submittedPassphrase = passphrase
            },
            onCancel: {
                cancelled = true
            }
        )

        let panel = VaultPassphraseKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 276),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = controller
        _ = controller.view
        _ = controller.rebuildKeyViewLoop(in: panel)

        let primary = controller.passphraseFieldForTesting
        let confirm = controller.confirmPassphraseFieldForTesting
        let submit = try XCTUnwrap(controller.submitButtonForTesting)
        let cancel = try XCTUnwrap(controller.cancelButtonForTesting)

        XCTAssertTrue(panel.initialFirstResponder === primary)
        XCTAssertFalse(submit.isEnabled)
        XCTAssertTrue(primary.nextKeyView === confirm)

        // Short passphrase shows inline validation and keeps Continue disabled.
        primary.stringValue = "short"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: primary))
        scheduled.last?()
        XCTAssertFalse(submit.isEnabled)
        XCTAssertFalse(controller.validationTextForTesting.isEmpty)
        XCTAssertFalse(announced.isEmpty)
        XCTAssertFalse(announced.last?.contains("short") == true, "Announcements must never contain passphrase characters")

        // Mismatch shows inline mismatch error and keeps Continue disabled.
        primary.stringValue = "correct-horse"
        confirm.stringValue = "wrong-horse"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: confirm))
        scheduled.last?()
        XCTAssertFalse(submit.isEnabled)
        XCTAssertEqual(
            controller.validationTextForTesting,
            LocalizationManager.shared.s("secrets.vault.passphrase.mismatch")
        )

        // Matching passphrase enables Continue and connects full key view loop.
        confirm.stringValue = "correct-horse"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: confirm))
        XCTAssertTrue(submit.isEnabled)
        XCTAssertTrue(controller.validationTextForTesting.isEmpty)
        let loop = walkKeyViewLoop(startingAt: primary)
        XCTAssertEqual(loop.count, 5)
        XCTAssertTrue(loop[0] === primary)
        XCTAssertTrue(loop[1] === confirm)
        XCTAssertTrue(loop[2] === controller.revealButtonForTesting)
        XCTAssertTrue(loop[3] === cancel)
        XCTAssertTrue(loop[4] === submit)

        // Busy state disables controls and reports busy.
        controller.setBusy(true, statusMessage: "Encrypting")
        XCTAssertTrue(controller.isBusyForTesting)
        XCTAssertFalse(primary.isEnabled)
        XCTAssertFalse(submit.isEnabled)
        XCTAssertFalse(cancel.isEnabled)
        controller.setBusy(false)
        XCTAssertFalse(controller.isBusyForTesting)
        XCTAssertTrue(submit.isEnabled)

        // Submitting passes value and zeroes both text fields immediately.
        controller.submitTapped()
        XCTAssertEqual(submittedPassphrase, "correct-horse")
        XCTAssertTrue(primary.stringValue.isEmpty)
        XCTAssertTrue(confirm.stringValue.isEmpty)

        // Cancelling also zeroes any typed text.
        primary.stringValue = "temp-secret"
        confirm.stringValue = "temp-secret"
        controller.cancelTapped()
        XCTAssertTrue(cancelled)
        XCTAssertTrue(primary.stringValue.isEmpty)
        XCTAssertTrue(confirm.stringValue.isEmpty)
    }

    // MARK: - 4. VaultHealthBannerView dynamic scaling and SecretManager Tab order

    func testSecretManagerTabOrderVisitsSyncBarBeforeVaultBannerAndBannerScalesAtLargeText() throws {
        let store = try makeStore(secrets: [SecretModel(title: "Prod Key")])
        let monitor = VaultHealthMonitor(store: SecretStore(backing: InMemorySecretBackingStore()))
        let manager = SecretManagerViewController(
            store: store,
            vaultMonitor: monitor,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = manager.view

        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(
                vaultKeyACLMismatch: true,
                totalAccountsNeedingAuthorization: 1
            )
        )
        let recoverButton = try XCTUnwrap(manager.vaultBannerActionButtonForTesting)

        let loop = walkKeyViewLoop(startingAt: manager.lockStatusButtonForTesting)
        let syncDetailsIdx = try XCTUnwrap(loop.firstIndex(where: { $0 === manager.vaultSyncDetailsButtonForTesting }))
        let recoverIdx = try XCTUnwrap(loop.firstIndex(where: { $0 === recoverButton }))

        // The in-memory store reports vault sync unprovisioned, so the switch is disabled and
        // (PR #302: KeyViewLoop skips disabled controls) not a Tab stop.
        XCTAssertFalse(manager.isVaultSyncToggleEnabledForTesting)
        XCTAssertFalse(loop.contains(where: { $0 === manager.vaultSyncSwitchForTesting }))
        XCTAssertLessThan(syncDetailsIdx, recoverIdx, "Tab order must visit vaultSyncBar before Recover Vault banner")

        // Verify VaultHealthBannerView scales vertically beyond 44pt at 1.5x Dynamic Type without clipping.
        MainActor.assumeIsolated { ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5)) }
        let banner = VaultHealthBannerView(frame: NSRect(x: 0, y: 0, width: 320, height: 44))
        banner.apply(.vaultKeyACLMismatch(pendingAuthorizations: 2, quarantinedCount: 1)) {}
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        host.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            banner.topAnchor.constraint(equalTo: host.topAnchor)
        ])
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(
            banner.frame.height,
            44,
            "VaultHealthBannerView must expand vertically beyond 44pt when text wraps at 1.5x Dynamic Type"
        )
    }

    // MARK: - 5. VaultRecoveryViewController keyboard loop, table shortcuts, VoiceOver, and wrapping row

    func testVaultRecoverySheetKeyboardLoopTableShortcutsVoiceOverAndWrappingAt540pt() throws {
        var announced: [String] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.0,
            post: { message, _, _ in announced.append(message) }
        )

        let archive = QuarantinedVaultArchive(
            url: tempDirectory.appendingPathComponent("secrets.enc.unreadable"),
            fileName: "secrets.enc.unreadable",
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            byteSize: 1_024
        )
        let store = SecretStore(backing: InMemorySecretBackingStore())
        let monitor = VaultHealthMonitor(store: store)
        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(
                vaultKeyACLMismatch: true,
                quarantinedArchives: [archive],
                totalAccountsNeedingAuthorization: 1
            )
        )

        var revealedURLs: [URL] = []
        var deletePromptShown = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            deletePromptShown = true
            handler?(1) // cancel
        }

        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: store,
            announcementCoordinator: voCoordinator,
            revealInFinder: { revealedURLs.append($0) },
            copyToPasteboard: { _ in true }
        )
        let panel = VaultRecoveryKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 520),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = controller
        _ = controller.view
        _ = controller.rebuildKeyViewLoop(in: panel)

        XCTAssertTrue(panel.initialFirstResponder === controller.repairButtonForTesting)
        XCTAssertTrue(controller.keyViewLoopCoordinator.activeViews.contains(where: { $0 === controller.archiveTableForTesting }))
        XCTAssertTrue(controller.keyViewLoopCoordinator.activeViews.contains(where: { $0 === controller.doneButtonForTesting }))

        // Return reveals selected archive; Delete prompts for confirmation.
        controller.archiveTableForTesting.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        controller.archiveTableForTesting.keyDown(with: try keyDown("\r", keyCode: kVK_Return))
        XCTAssertEqual(revealedURLs, [archive.url])

        controller.archiveTableForTesting.keyDown(with: try keyDown("\u{8}", keyCode: kVK_Delete))
        XCTAssertTrue(deletePromptShown)

        // Feedback changes post VoiceOver announcements.
        controller.copyDiagnosticsTapped()
        XCTAssertTrue(
            announced.contains(LocalizationManager.shared.s("vault.recovery.diagnostics.copied"))
        )

        // At 540pt sheet width and 1.5x Dynamic Type, repair action row wraps without horizontal clipping.
        MainActor.assumeIsolated { ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5)) }
        controller.view.frame = NSRect(x: 0, y: 0, width: 540, height: 520)
        controller.view.layoutSubtreeIfNeeded()
        let repairRow = try XCTUnwrap(controller.repairActionRowForTesting)
        repairRow.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(repairRow.rowCountForTesting, 2)
        for subview in repairRow.arrangedSubviews where !subview.isHidden {
            XCTAssertLessThanOrEqual(
                subview.frame.maxX,
                repairRow.bounds.width + 0.5,
                "Wrapped action button must not clip past the 540pt sheet container"
            )
        }
    }

    // MARK: - 6. Vault sync alerts attach to view.window as sheets

    func testVaultSyncDetailsAlertAttachesToManagerWindowAsSheet() throws {
        let store = try makeStore()
        let manager = SecretManagerViewController(
            store: store,
            onCopy: { _ in },
            onRepair: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = manager
        _ = manager.view

        var presentedWindow: NSWindow?
        DevTypeAlert.presenterOverride = { _, _, _, _, alertWindow, handler in
            presentedWindow = alertWindow
            handler?(0)
        }

        manager.vaultSyncDetailsButtonForTesting.performClick(nil)
        XCTAssertTrue(presentedWindow === window, "Vault sync details alert must attach as a sheet to view.window")
    }

    // MARK: - Stale restore completion

    func testStaleRestoreDecryptCompletionLeavesANewerPassphraseSheetAlone() throws {
        let previousOverride = DevTypeAlert.presenterOverride
        var alertTitles: [String] = []
        DevTypeAlert.presenterOverride = { title, _, _, _, _, handler in
            alertTitles.append(title)
            handler?(0)
        }
        defer {
            DevTypeAlert.presenterOverride = previousOverride
            VaultPassphraseSheet.dismiss()
        }
        VaultPassphraseSheet.dismiss()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-vault-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        var finishedCount = 0
        let firstSheet = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .unlockExisting,
            onSubmit: { _, _ in },
            onCancel: { finishedCount += 1 }
        ))
        let firstWindow = try XCTUnwrap(firstSheet.view.window)

        let release = DispatchSemaphore(value: 0)
        let decryptReturned = expectation(description: "decrypt returned")
        SecretVaultFlow.decryptAndConfirmRestore(
            from: tempDir.appendingPathComponent("vault.devtypevault"),
            passphrase: "correct-horse",
            sheet: firstSheet,
            window: nil,
            store: store,
            secretStore: store.secretStore,
            loc: .shared,
            onRestored: { XCTFail("a stale completion must not restore") },
            onFinished: { finishedCount += 1 },
            decrypt: { _, _ in
                release.wait()
                defer { decryptReturned.fulfill() }
                throw SecretVaultBackup.VaultError.invalidFormat
            }
        )

        // The user closes the first sheet during the KDF, then starts another restore.
        firstWindow.close()
        XCTAssertFalse(VaultPassphraseSheet.isOpen)
        XCTAssertEqual(finishedCount, 1)
        let secondSheet = try XCTUnwrap(VaultPassphraseSheet.present(
            from: nil,
            mode: .unlockExisting,
            onSubmit: { _, _ in },
            onCancel: {}
        ))

        release.signal()
        wait(for: [decryptReturned], timeout: 5)
        // The main queue is FIFO: once this marker runs, the decrypt completion has run too.
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)

        XCTAssertTrue(VaultPassphraseSheet.isOpen, "the stale completion closed the newer sheet")
        XCTAssertTrue(VaultPassphraseSheet.isPresenting(secondSheet))
        XCTAssertEqual(finishedCount, 1, "onFinished must be reported once for the closed sheet")
        XCTAssertTrue(alertTitles.isEmpty, "no alert for a restore the user already abandoned")
    }

    // MARK: - Spinner accessibility labels, reduceMotion, and focus relocation

    func testVaultSpinnersExposeLocalizedLabelsHonorReduceMotionAndRelocateFocusWhenDisabling() throws {
        let previousReduceMotion = DevTypeAccessibility.reduceMotionOverride
        DevTypeAccessibility.reduceMotionOverride = true
        defer { DevTypeAccessibility.reduceMotionOverride = previousReduceMotion }

        // 1. VaultPassphraseSheetController spinner accessibility label & focus relocation.
        let passphraseController = VaultPassphraseSheetController(
            mode: .unlockExisting,
            onSubmit: { _, _ in },
            onCancel: {}
        )
        let passphraseWindow = VaultPassphraseKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 236),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        passphraseWindow.isReleasedWhenClosed = false
        passphraseWindow.contentViewController = passphraseController
        defer { passphraseWindow.close() }
        _ = passphraseController.view

        let expectedIdlePassphraseLabel = LocalizationManager.shared.s("secrets.vault.passphrase.busy")
        XCTAssertEqual(passphraseController.busySpinnerForTesting.accessibilityLabel(), expectedIdlePassphraseLabel)
        XCTAssertFalse(expectedIdlePassphraseLabel.isEmpty)

        XCTAssertTrue(passphraseWindow.makeFirstResponder(passphraseController.passphraseFieldForTesting))
        passphraseController.setBusy(true, statusMessage: LocalizationManager.shared.s("secrets.vault.passphrase.unlock"))
        XCTAssertEqual(
            passphraseController.busySpinnerForTesting.accessibilityLabel(),
            LocalizationManager.shared.s("secrets.vault.passphrase.unlock")
        )
        XCTAssertFalse(passphraseController.passphraseFieldForTesting.isEnabled)
        XCTAssertFalse(
            passphraseWindow.firstResponder === passphraseController.passphraseFieldForTesting
                || passphraseWindow.firstResponder === passphraseController.passphraseFieldForTesting.currentEditor(),
            "Disabling passphrase controls while busy must clear focus from disabled fields"
        )

        passphraseController.setBusy(false)
        XCTAssertEqual(passphraseController.busySpinnerForTesting.accessibilityLabel(), expectedIdlePassphraseLabel)

        // 2. SecretManagerViewController spinner accessibility label & focus relocation.
        let store = try makeStore(secrets: [SecretModel(title: "Deploy Token")])
        var finishExport: (() -> Void)?
        var exportStateChange: ((SecretVaultOperationCoordinator.State) -> Void)?
        let coordinator = SecretVaultOperationCoordinator(
            store: store,
            exportHandler: { _, _, _, _, _, onStateChange, onFinished in
                exportStateChange = onStateChange
                finishExport = onFinished
            }
        )
        let manager = SecretManagerViewController(
            store: store,
            vaultCoordinator: coordinator,
            onCopy: { _ in },
            onRepair: {}
        )
        let managerWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 470),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        managerWindow.isReleasedWhenClosed = false
        managerWindow.contentViewController = manager
        defer { managerWindow.close() }
        _ = manager.view

        let expectedIdleSpinnerLabel = SecretVaultOperationCoordinator.State.idle
            .accessibilityStatus.spinnerLabel(loc: .shared)
        XCTAssertEqual(manager.vaultOperationSpinnerForTesting.accessibilityLabel(), expectedIdleSpinnerLabel)
        XCTAssertFalse(expectedIdleSpinnerLabel.isEmpty)

        let exportButton = try XCTUnwrap(manager.exportVaultButtonForTesting)
        XCTAssertTrue(managerWindow.makeFirstResponder(exportButton))
        XCTAssertTrue(managerWindow.firstResponder === exportButton)

        XCTAssertTrue(coordinator.beginExport(from: managerWindow))
        XCTAssertFalse(exportButton.isEnabled)
        XCTAssertFalse(
            managerWindow.firstResponder === exportButton,
            "Disabling exportVaultButton must relocate focus to an eligible control"
        )
        XCTAssertEqual(
            manager.vaultOperationSpinnerForTesting.accessibilityLabel(),
            SecretVaultOperationCoordinator.State.authorizing(.exportVault)
                .accessibilityStatus.spinnerLabel(loc: .shared)
        )

        exportStateChange?(.running(.exportVault))
        XCTAssertTrue(manager.isVaultOperationSpinnerActiveForTesting)
        XCTAssertEqual(
            manager.vaultOperationSpinnerForTesting.accessibilityLabel(),
            SecretVaultOperationCoordinator.State.running(.exportVault)
                .accessibilityStatus.spinnerLabel(loc: .shared)
        )

        finishExport?()
        XCTAssertFalse(manager.isVaultOperationSpinnerActiveForTesting)
        XCTAssertEqual(manager.vaultOperationSpinnerForTesting.accessibilityLabel(), expectedIdleSpinnerLabel)
    }

    // MARK: - VaultRecoverySheet accessibility titles, row role, and spinner label

    func testVaultRecoverySheetTitlesQuarantinedRowRoleAndSpinnerLabel() throws {
        let loc = LocalizationManager.shared
        let expectedTitle = loc.s("vault.recovery.title")
        let archive = QuarantinedVaultArchive(
            url: tempDirectory.appendingPathComponent("secrets.enc.unreadable"),
            fileName: "secrets.enc.unreadable",
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            byteSize: 1_024
        )
        let store = SecretStore(backing: InMemorySecretBackingStore())
        let monitor = VaultHealthMonitor(store: store)
        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(
                vaultKeyACLMismatch: true,
                quarantinedArchives: [archive],
                totalAccountsNeedingAuthorization: 1
            )
        )

        // Sheet presentation branch exposes window title, accessibilityTitle, and accessibilityLabel.
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        // The test owns this window; AppKit's default release-on-close would release it a second
        // time and crash the test process when the autorelease pool drains.
        host.isReleasedWhenClosed = false
        let sheetResult = VaultRecoverySheet.present(from: host, monitor: monitor, store: store, loc: loc)
        XCTAssertNil(sheetResult)
        let sheet = try XCTUnwrap(host.attachedSheet)
        defer {
            host.endSheet(sheet)
            sheet.close()
            host.close()
        }
        XCTAssertEqual(sheet.title, expectedTitle)
        XCTAssertEqual(sheet.accessibilityTitle(), expectedTitle)
        XCTAssertEqual(sheet.accessibilityLabel(), expectedTitle)

        // Standalone window branch also exposes window title, accessibilityTitle, and accessibilityLabel.
        let standaloneController = try XCTUnwrap(
            VaultRecoverySheet.present(from: nil, monitor: monitor, store: store, loc: loc)
        )
        let standaloneWindow = try XCTUnwrap(standaloneController.window)
        defer { standaloneWindow.close() }
        XCTAssertEqual(standaloneWindow.title, expectedTitle)
        XCTAssertEqual(standaloneWindow.accessibilityTitle(), expectedTitle)
        XCTAssertEqual(standaloneWindow.accessibilityLabel(), expectedTitle)

        // QuarantinedArchiveRowView uses .row role and hides child labels from VoiceOver.
        let controller = try XCTUnwrap(sheet.contentViewController as? VaultRecoveryViewController)
        let rowView = try XCTUnwrap(
            controller.tableView(controller.archiveTableForTesting, viewFor: nil, row: 0)
        )
        XCTAssertTrue(rowView.isAccessibilityElement())
        XCTAssertEqual(rowView.accessibilityRole(), .row)
        XCTAssertTrue(rowView.accessibilityLabel()?.contains(archive.fileName) ?? false)

        func allDescendants(of view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { allDescendants(of: $0) }
        }
        for child in allDescendants(of: rowView).dropFirst() {
            XCTAssertFalse(
                child.isAccessibilityElement(),
                "QuarantinedArchiveRowView descendant \(Swift.type(of: child)) must be hidden from accessibility"
            )
        }

        // repairSpinner exposes localized running label.
        let spinner = try XCTUnwrap(
            allDescendants(of: controller.view).compactMap { $0 as? NSProgressIndicator }.first
        )
        XCTAssertEqual(spinner.accessibilityLabel(), loc.s("prefs.advanced.secretRepair.running"))
    }
}
