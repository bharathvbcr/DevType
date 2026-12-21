import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class OnboardingReadinessCoordinatorTests: XCTestCase {
    private func makeChecklistStore(
        center: NotificationCenter = NotificationCenter()
    ) throws -> (OnboardingChecklistStore, UserDefaults, String) {
        let suite = "OnboardingReadinessCoordinatorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (OnboardingChecklistStore(defaults: defaults, notificationCenter: center), defaults, suite)
    }

    func testAIReadinessTransitionsAndDerivedProperties() throws {
        let center = NotificationCenter()
        let (checklistStore, defaults, suite) = try makeChecklistStore(center: center)
        defer { defaults.removePersistentDomain(forName: suite) }

        var aiEnabled = false
        var aiAvailability: AIModelAvailability = .available

        let coordinator = OnboardingReadinessCoordinator(
            checklistStore: checklistStore,
            store: nil,
            biometricGate: nil,
            notificationCenter: center,
            aiEnabledProvider: { aiEnabled },
            aiAvailabilityProvider: { aiAvailability },
            biometricAvailabilityProvider: { .unavailable },
            requireBiometryProvider: { _ in false },
            secretCountProvider: { 0 }
        )

        let loc = LocalizationManager.shared

        // 1. Disabled AI overrides model availability.
        XCTAssertEqual(coordinator.snapshot.ai, .disabled)
        XCTAssertEqual(coordinator.snapshot.ai.launchAction, .openPreferences)
        XCTAssertFalse(coordinator.snapshot.ai.canRunTransforms)
        XCTAssertTrue(coordinator.snapshot.ai.showsPreferencesAction)
        XCTAssertTrue(coordinator.snapshot.ai.isShortcutMuted)
        XCTAssertEqual(coordinator.snapshot.ai.statusSymbolName, "exclamationmark.triangle.fill")
        XCTAssertEqual(coordinator.snapshot.ai.statusText(loc: loc), loc.s("home.checklist.ai.status.disabled"))

        // 2. Enabled AI on macOS < 26 is local-only: warning icon + preferences visible + transforms allowed.
        aiEnabled = true
        aiAvailability = .unavailable(.unsupportedOS)
        let macOS14Snapshot = coordinator.refresh()
        XCTAssertEqual(macOS14Snapshot.ai, .localOnly(.unsupportedOS))
        XCTAssertEqual(macOS14Snapshot.ai.launchAction, .openSandbox)
        XCTAssertTrue(macOS14Snapshot.ai.canRunTransforms)
        XCTAssertTrue(macOS14Snapshot.ai.showsPreferencesAction)
        XCTAssertFalse(macOS14Snapshot.ai.isShortcutMuted)
        XCTAssertEqual(macOS14Snapshot.ai.statusSymbolName, "exclamationmark.triangle.fill")
        XCTAssertEqual(macOS14Snapshot.ai.statusText(loc: loc), loc.s("home.checklist.ai.status.requiresMacOS26"))

        // 3. Enabled AI with Apple Intelligence disabled in System Settings is also local-only.
        aiAvailability = .unavailable(.appleIntelligenceNotEnabled)
        let degradedSnapshot = coordinator.refresh()
        XCTAssertEqual(degradedSnapshot.ai, .localOnly(.appleIntelligenceNotEnabled))
        XCTAssertEqual(degradedSnapshot.ai.launchAction, .openSandbox)
        XCTAssertTrue(degradedSnapshot.ai.canRunTransforms)
        XCTAssertTrue(degradedSnapshot.ai.showsPreferencesAction)
        XCTAssertEqual(degradedSnapshot.ai.statusSymbolName, "exclamationmark.triangle.fill")

        // 4. Enabled and available AI is ready.
        aiAvailability = .available
        let readySnapshot = coordinator.refresh()
        XCTAssertEqual(readySnapshot.ai, .ready)
        XCTAssertEqual(readySnapshot.ai.launchAction, .openSandbox)
        XCTAssertTrue(readySnapshot.ai.canRunTransforms)
        XCTAssertFalse(readySnapshot.ai.showsPreferencesAction)
        XCTAssertFalse(readySnapshot.ai.isShortcutMuted)
        XCTAssertEqual(readySnapshot.ai.statusSymbolName, "checkmark.seal")
        XCTAssertEqual(readySnapshot.ai.statusText(loc: loc), loc.s("home.checklist.ai.status.ready"))
    }

    func testVaultReadinessAndInitialFocusTargets() throws {
        let center = NotificationCenter()
        let (checklistStore, defaults, suite) = try makeChecklistStore(center: center)
        defer { defaults.removePersistentDomain(forName: suite) }

        var biometricAvailability: BiometricGate.Availability = .biometry("Touch ID")
        var requireBiometry = false
        var secretCount = 0

        let coordinator = OnboardingReadinessCoordinator(
            checklistStore: checklistStore,
            store: nil,
            biometricGate: nil,
            notificationCenter: center,
            aiEnabledProvider: { true },
            aiAvailabilityProvider: { .available },
            biometricAvailabilityProvider: { biometricAvailability },
            requireBiometryProvider: { _ in requireBiometry },
            secretCountProvider: { secretCount }
        )

        // Unconfigured, zero secrets, Touch ID off -> focus enableProtection.
        XCTAssertFalse(coordinator.snapshot.vault.isConfigured)
        XCTAssertTrue(coordinator.snapshot.vault.shouldShowSetupBanner)
        XCTAssertEqual(coordinator.snapshot.vault.initialFocusTarget, .enableProtection)

        // Unconfigured, zero secrets, Touch ID on -> focus addSecret.
        requireBiometry = true
        var snapshot = coordinator.refresh()
        XCTAssertFalse(snapshot.vault.isConfigured)
        XCTAssertTrue(snapshot.vault.shouldShowSetupBanner)
        XCTAssertEqual(snapshot.vault.initialFocusTarget, .addSecret)

        // Unconfigured, zero secrets, biometry unavailable -> focus addSecret.
        biometricAvailability = .unavailable
        requireBiometry = false
        snapshot = coordinator.refresh()
        XCTAssertFalse(snapshot.vault.isConfigured)
        XCTAssertTrue(snapshot.vault.shouldShowSetupBanner)
        XCTAssertEqual(snapshot.vault.initialFocusTarget, .addSecret)

        // Unconfigured, has secrets, Touch ID off -> banner stays visible, focus goes to table.
        biometricAvailability = .biometry("Touch ID")
        requireBiometry = false
        secretCount = 1
        snapshot = coordinator.refresh()
        XCTAssertFalse(snapshot.vault.isConfigured)
        XCTAssertTrue(snapshot.vault.shouldShowSetupBanner)
        XCTAssertEqual(snapshot.vault.initialFocusTarget, .secretsTable)

        // Turning on Touch ID with a saved secret reconciles the milestone and hides the banner.
        requireBiometry = true
        snapshot = coordinator.refresh()
        XCTAssertTrue(checklistStore.isSecretVaultConfigured)
        XCTAssertTrue(snapshot.vault.isConfigured)
        XCTAssertFalse(snapshot.vault.shouldShowSetupBanner)
        XCTAssertEqual(snapshot.vault.initialFocusTarget, .secretsTable)
    }

    func testChecklistPresentationTransitions() throws {
        let center = NotificationCenter()
        let (checklistStore, defaults, suite) = try makeChecklistStore(center: center)
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = OnboardingReadinessCoordinator(
            checklistStore: checklistStore,
            store: nil,
            biometricGate: nil,
            notificationCenter: center,
            aiEnabledProvider: { true },
            aiAvailabilityProvider: { .available },
            biometricAvailabilityProvider: { .unavailable },
            requireBiometryProvider: { _ in false },
            secretCountProvider: { 0 }
        )

        XCTAssertEqual(coordinator.snapshot.checklist.presentation, .inProgress)
        XCTAssertEqual(coordinator.snapshot.checklist.completedCount, 0)

        checklistStore.markLiveExpansionCompleted()
        checklistStore.markCustomSnippetCreated()
        checklistStore.markSearchPaletteOpened()
        checklistStore.markAITransformCompleted()
        XCTAssertEqual(coordinator.snapshot.checklist.presentation, .inProgress)
        XCTAssertEqual(coordinator.snapshot.checklist.completedCount, 4)

        checklistStore.markSecretVaultConfigured()
        XCTAssertEqual(coordinator.snapshot.checklist.presentation, .completedSummary)
        XCTAssertEqual(coordinator.snapshot.checklist.completedCount, 5)

        checklistStore.dismiss()
        XCTAssertEqual(coordinator.snapshot.checklist.presentation, .hidden)

        checklistStore.reset()
        XCTAssertEqual(coordinator.snapshot.checklist.presentation, .inProgress)
        XCTAssertEqual(coordinator.snapshot.checklist.completedCount, 0)
    }

    func testReconciliationAndReEntrantObserverDoNotLoop() throws {
        let center = NotificationCenter()
        let (checklistStore, defaults, suite) = try makeChecklistStore(center: center)
        defer { defaults.removePersistentDomain(forName: suite) }

        var requireBiometry = false
        let secretCount = 1

        let coordinator = OnboardingReadinessCoordinator(
            checklistStore: checklistStore,
            store: nil,
            biometricGate: nil,
            notificationCenter: center,
            aiEnabledProvider: { true },
            aiAvailabilityProvider: { .available },
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in requireBiometry },
            secretCountProvider: { secretCount }
        )

        var notifications: [OnboardingReadinessSnapshot] = []
        let token = coordinator.addObserver { snapshot in
            notifications.append(snapshot)
            // Attempt re-entrant refresh from inside observer callback.
            _ = coordinator.refresh()
        }
        defer { coordinator.removeObserver(token) }

        requireBiometry = true
        center.post(name: .devTypePreferencesChanged, object: nil)

        XCTAssertTrue(checklistStore.isSecretVaultConfigured)
        XCTAssertEqual(
            notifications.count,
            1,
            "Reconciling vault configuration and re-entering refresh must emit exactly one snapshot update"
        )
        XCTAssertTrue(notifications.first?.vault.isConfigured == true)
        XCTAssertFalse(notifications.first?.vault.shouldShowSetupBanner == true)

        // Repeating the notification with no state change must not emit duplicate notifications.
        center.post(name: .devTypePreferencesChanged, object: nil)
        XCTAssertEqual(notifications.count, 1)
    }
}
