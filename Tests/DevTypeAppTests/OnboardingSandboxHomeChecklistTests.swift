import AppKit
import XCTest
import ExpanderEngine
import SourceTreeTestSupport
@testable import DevTypeAppCore

@MainActor
final class OnboardingSandboxHomeChecklistTests: XCTestCase {
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testHomeChecklistShowsSetupCompletionAndPermanentDismissal() throws {
        _ = NSApplication.shared
        let suiteName = "com.devtype.tests.homeChecklist.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        checklistStore.markLiveExpansionCompleted(inSetup: true)

        let controller = HomeViewController(
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let views = descendants(of: controller.view)
        let loc = LocalizationManager.shared

        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("home.checklist.title")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.completedInSetup")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.progress", 1, OnboardingChecklistStore.totalMilestoneCount)))
        let buttonTitles = views.compactMap { $0 as? NSButton }.map(\.title)
        XCTAssertTrue(buttonTitles.contains(loc.s("home.checklist.action.tryAI")))
        XCTAssertTrue(buttonTitles.contains(loc.s("home.checklist.action.setupVault")))

        checklistStore.markAITransformCompleted(inSetup: true)
        checklistStore.markSecretVaultConfigured(inSetup: true)
        controller.refresh()

        let updatedViews = descendants(of: controller.view)
        let updatedLabels = updatedViews.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(updatedLabels.contains(loc.s("home.checklist.progress", 3, OnboardingChecklistStore.totalMilestoneCount)))
        let completedInSetupCount = updatedLabels.filter { $0 == loc.s("home.checklist.completedInSetup") }.count
        XCTAssertEqual(completedInSetupCount, 3)
        let updatedButtonTitles = updatedViews.compactMap { $0 as? NSButton }.map(\.title)
        XCTAssertFalse(updatedButtonTitles.contains(loc.s("home.checklist.action.tryAI")))
        XCTAssertFalse(updatedButtonTitles.contains(loc.s("home.checklist.action.setupVault")))

        let dismissButton = try XCTUnwrap(
            updatedViews.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("dismissChecklistTapped")
            }
        )
        dismissButton.performClick(nil)

        XCTAssertTrue(checklistStore.isDismissed)
        XCTAssertFalse(checklistStore.shouldShowChecklist)

        let recreated = HomeViewController(
            checklistStore: OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter()),
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let dismissAfterReload = descendants(of: recreated.view)
            .compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString("dismissChecklistTapped") }
        let card = dismissAfterReload?.superview?.superview?.superview
        XCTAssertEqual(card?.isHidden, true)
    }

    func testHomeScratchpadRendersDynamicStarterTriggerChipsFromStore() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-chips-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let expectedTriggers = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
            .map(\.triggerKeyword)
        XCTAssertFalse(expectedTriggers.isEmpty)

        let controller = HomeViewController(
            store: store,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let chips = descendants(of: controller.view).compactMap { $0 as? StarterTriggerChipButton }
        XCTAssertEqual(chips.map(\.snippet.triggerKeyword), expectedTriggers)
    }

    func testOnboardingFinishRoutesToHomeAfterEndSetupActivation() throws {
        let windowsSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        let onboardingSource = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")

        let endRange = try XCTUnwrap(windowsSource.range(of: "PermissionRequester.shared.endSetupActivation()"))
        let openHomeRange = try XCTUnwrap(windowsSource.range(of: "self?.openPreferences(nil, tab: .home)"))
        XCTAssertLessThan(
            endRange.lowerBound,
            openHomeRange.lowerBound,
            "Home must open after endSetupActivation() restores .accessory activation policy"
        )
        XCTAssertTrue(onboardingSource.contains("StarterTriggers.select(from: store.loadSnippets()"))
        XCTAssertTrue(onboardingSource.contains("ProcessIdentity.canFinishOnboarding("))
        XCTAssertTrue(onboardingSource.contains("AITransformFlow.presentForSandbox("))
        XCTAssertTrue(onboardingSource.contains("SecretPreferences.requestRequireBiometry("))
        XCTAssertTrue(onboardingSource.contains("SecretEditorSheet.present("))

        let aiFlowSource = try SourceTree.text("Sources/DevTypeAppCore/AITransformFlow.swift")
        let sandboxRange = try XCTUnwrap(aiFlowSource.range(of: "static func presentForSandbox("))
        let hotkeyGenRange = try XCTUnwrap(aiFlowSource.range(of: "private static var hotkeyReadGeneration"))
        let sandboxBody = String(aiFlowSource[sandboxRange.lowerBound..<hotkeyGenRange.lowerBound])
        XCTAssertFalse(
            sandboxBody.contains("SourceAppDelivery.entryUnavailability"),
            "Sandbox AI flow must bypass the own-process SourceAppDelivery guard"
        )
        XCTAssertTrue(sandboxBody.contains("AIActionPanel.present("))
    }

    func testHomeScratchpadDisablesTypingAndRoutesRecoveryWhenInactiveAndRestoresWhenActive() throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let pausedKey = ProcessIdentity.userPausedDefaultsKey
        let previousPausedValue = defaults.object(forKey: pausedKey)
        defer {
            if let previousPausedValue {
                defaults.set(previousPausedValue, forKey: pausedKey)
            } else {
                defaults.removeObject(forKey: pausedKey)
            }
        }

        let suiteName = "com.devtype.tests.homeScratchpadGating.\(UUID().uuidString)"
        let checklistDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { checklistDefaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-gating-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let expectedTriggers = StarterTriggers.select(from: store.loadSnippets(), limit: 4)
            .map(\.triggerKeyword)
        XCTAssertFalse(expectedTriggers.isEmpty)

        let engine = EventTapEngine()
        engine.isEnabled = true

        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var resumeTapCalls = 0
        var openRecoveryCalls = 0

        let checklistStore = OnboardingChecklistStore(
            defaults: checklistDefaults,
            notificationCenter: NotificationCenter()
        )
        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: { resumeTapCalls += 1 },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            openPermissionRecovery: { openRecoveryCalls += 1 }
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)

        let chips = views.compactMap { $0 as? StarterTriggerChipButton }
        XCTAssertEqual(chips.map(\.snippet.triggerKeyword), expectedTriggers)
        XCTAssertTrue(chips.allSatisfy { !$0.isEnabled })

        let scratchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertFalse(scratchField.isEnabled)
        XCTAssertEqual(scratchField.placeholderString, loc.s("home.try.placeholder.inactive"))

        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("home.try.hint.inactive")))

        let recoveryButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("scratchpadRecoveryTapped")
            }
        )
        XCTAssertFalse(recoveryButton.isHidden)
        XCTAssertEqual(recoveryButton.title, loc.s("home.try.action.enableListening"))

        // Missing permissions routes inline recovery and checklist CTA to Permission Recovery.
        recoveryButton.performClick(nil)
        XCTAssertEqual(openRecoveryCalls, 1)
        XCTAssertEqual(resumeTapCalls, 0)

        let checklistAction = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("focusScratchpadMilestoneTapped")
            }
        )
        checklistAction.performClick(nil)
        XCTAssertEqual(openRecoveryCalls, 2)
        XCTAssertEqual(resumeTapCalls, 0)

        // Paused with permissions granted routes inline recovery to resumeTap().
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        engine.isEnabled = false
        tapRunning = false
        controller.refresh()

        XCTAssertFalse(scratchField.isEnabled)
        XCTAssertFalse(recoveryButton.isHidden)
        recoveryButton.performClick(nil)
        XCTAssertTrue(engine.isEnabled)
        XCTAssertEqual(resumeTapCalls, 1)
        XCTAssertEqual(openRecoveryCalls, 2)

        // Active live listening restores scratchpad and starter chips.
        tapRunning = true
        engine.isEnabled = true
        controller.refresh()

        let activeChips = descendants(of: controller.view).compactMap { $0 as? StarterTriggerChipButton }
        XCTAssertEqual(activeChips.map(\.snippet.triggerKeyword), expectedTriggers)
        XCTAssertTrue(activeChips.allSatisfy(\.isEnabled))
        XCTAssertTrue(scratchField.isEnabled)
        XCTAssertTrue(recoveryButton.isHidden)
        let activeLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(activeLabels.contains(loc.s("home.try.hint.dynamic")))
    }

    func testOnboardingDoneSandboxGatesOnKeyboardListeningAndRestoresWhenActive() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-onboarding-gating-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let suiteName = "com.devtype.tests.onboardingSandboxGating.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var testExpansionCalls = 0
        var openedSettingsKinds: [PermissionKind] = []

        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter()),
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            runTestExpansionHandler: { _ in testExpansionCalls += 1 },
            openSettingsHandler: { openedSettingsKinds.append($0) },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let loc = LocalizationManager.shared
        let initialChipCount = controller.sandboxChipsForTesting.count
        XCTAssertGreaterThan(initialChipCount, 0)
        XCTAssertFalse(controller.sandboxFieldForTesting.isEnabled)
        XCTAssertTrue(controller.sandboxChipsForTesting.allSatisfy { !$0.isEnabled })
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.inactiveHint"))
        XCTAssertEqual(
            controller.sandboxFieldForTesting.placeholderString,
            loc.s("onboarding.sandbox.inactivePlaceholder")
        )
        XCTAssertFalse(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertFalse(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertFalse(controller.sandboxOpenSettingsButtonForTesting.isHidden)

        controller.sandboxTestExpansionButtonForTesting.performClick(nil)
        controller.sandboxOpenSettingsButtonForTesting.performClick(nil)
        XCTAssertEqual(testExpansionCalls, 1)
        XCTAssertEqual(openedSettingsKinds, [.inputMonitoring])

        // Input Monitoring granted while tap is still stopped hides Open Settings but stays gated.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        controller.renderForTesting()
        XCTAssertFalse(controller.sandboxFieldForTesting.isEnabled)
        XCTAssertTrue(controller.sandboxOpenSettingsButtonForTesting.isHidden)
        XCTAssertFalse(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertEqual(controller.sandboxChipsForTesting.count, initialChipCount)

        // Live refresh turning listening active restores typing without duplicating starter chips.
        tapRunning = true
        controller.renderForTesting()
        XCTAssertTrue(controller.sandboxFieldForTesting.isEnabled)
        XCTAssertEqual(controller.sandboxChipsForTesting.count, initialChipCount)
        XCTAssertTrue(controller.sandboxChipsForTesting.allSatisfy(\.isEnabled))
        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.hint"))
    }

    func testDeferredOnboardingRoutesToHomeAfterEndSetupActivationAndSkipsWizardOnRelaunch() throws {
        let windowsSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        let startupSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Startup.swift")
        let onboardingSource = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")

        XCTAssertTrue(windowsSource.contains("onDeferred:"))
        XCTAssertTrue(onboardingSource.contains("ProcessIdentity.markOnboardingDeferred("))
        XCTAssertTrue(startupSource.contains("ProcessIdentity.isOnboardingDeferred()"))
        XCTAssertTrue(startupSource.contains("ProcessIdentity.promoteDeferredOnboardingIfReady("))
    }
}