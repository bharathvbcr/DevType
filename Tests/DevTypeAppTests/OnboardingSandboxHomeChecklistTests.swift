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

    /// An enabled engine for Home constructions that need live listening. `isEnabled` writes
    /// the user-paused default, so the previous value is restored when the test ends.
    private func makeListeningEngine() throws -> EventTapEngine {
        let defaults = UserDefaults.standard
        let pausedKey = ProcessIdentity.userPausedDefaultsKey
        let previousPausedValue = defaults.object(forKey: pausedKey)
        addTeardownBlock {
            if let previousPausedValue {
                defaults.set(previousPausedValue, forKey: pausedKey)
            } else {
                defaults.removeObject(forKey: pausedKey)
            }
        }
        let engine = EventTapEngine()
        engine.isEnabled = true
        return engine
    }

    func testHomeChecklistShowsSetupCompletionAndPermanentDismissal() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-checklist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        checklistStore.markLiveExpansionCompleted(inSetup: true)

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {}
        )
        let views = descendants(of: controller.view)
        let loc = LocalizationManager.shared

        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("home.checklist.title")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.completedInSetup")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.progress", 1, 5)))

        let checklistRows = views.compactMap { $0 as? HomeChecklistRowButton }
        XCTAssertEqual(checklistRows.count, OnboardingChecklistStore.totalMilestoneCount)
        for row in checklistRows {
            let nestedButtons = descendants(of: row).compactMap { $0 as? NSButton }.filter { $0 !== row }
            XCTAssertTrue(nestedButtons.isEmpty, "Checklist row must expose a single unified button control")
        }

        let dismissButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.action == NSSelectorFromString("dismissChecklistTapped")
            }
        )
        dismissButton.performClick(nil)

        XCTAssertTrue(checklistStore.isDismissed)
        XCTAssertFalse(checklistStore.shouldShowChecklist)

        let recreated = HomeViewController(
            store: store,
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
    }

    func testHomeChecklistShowsAIReadinessForMacOS14AndRunsSandboxTransform() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.ai.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var capturedInputs: [String] = []
        let engine = try makeListeningEngine()

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            aiAvailabilityProvider: { .unavailable(.unsupportedOS) },
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in true },
            launchAISandbox: { input, onComplete in
                capturedInputs.append(input)
                onComplete("DevType keeps your snippets local.")
            },
            permissionSnapshotProvider: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            isTapRunningProvider: { true },
            openPermissionRecovery: {}
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)

        XCTAssertTrue(labels.contains(loc.s("home.checklist.ai.status.requiresMacOS26")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.vault.status.biometryEnabled", "Touch ID")))

        let tryAIButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        tryAIButton.performClick(nil)

        XCTAssertEqual(capturedInputs, [loc.s("home.try.aiSample")])
        XCTAssertTrue(checklistStore.isAITransformCompleted)

        let updatedLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(updatedLabels.contains("DevType keeps your snippets local."))
        XCTAssertTrue(updatedLabels.contains(loc.s("home.checklist.progress", 1, 5)))

        let shortcutLauncher = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeShortcutPillButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
            }
        )
        shortcutLauncher.performClick(nil)
        XCTAssertEqual(capturedInputs.count, 2)
        XCTAssertEqual(capturedInputs.last, "DevType keeps your snippets local.")
    }

    /// The Home AI sandbox runs locally without macOS keyboard-listening permissions, so all
    /// three Home AI triggers must open the sandbox while listening is inactive (including when
    /// paused), keep the scratchpad disabled and empty, display results in the inline strip,
    /// and seamlessly switch back to `scratchField` once live listening becomes active.
    func testHomeAISandboxRunsWhenListeningInactiveAndTransitionsToScratchpadWhenActive() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.aiGate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        let engine = try makeListeningEngine()
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var capturedInputs: [String] = []
        var openRecoveryCalls = 0
        var resumeTapCalls = 0
        var copiedTexts: [String] = []

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: { resumeTapCalls += 1 },
            aiAvailabilityProvider: { .available },
            launchAISandbox: { input, onComplete in
                capturedInputs.append(input)
                onComplete("transformed #\(capturedInputs.count)")
            },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            openPermissionRecovery: { openRecoveryCalls += 1 },
            copyToClipboard: { copiedTexts.append($0) }
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let scratchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertFalse(scratchField.isEnabled)
        let chips = views.compactMap { $0 as? StarterTriggerChipButton }
        XCTAssertTrue(chips.allSatisfy { !$0.isEnabled })

        let resultStrip = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiResult.strip") }
        )
        let resultLabel = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiResult.text")
            }
        )
        XCTAssertTrue(resultStrip.isHidden)
        XCTAssertFalse(resultLabel.isEditable)

        // 1. Getting Started AI row shows Try Now even while listening is inactive.
        let aiRow = try XCTUnwrap(
            views.compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        XCTAssertTrue(
            (aiRow.accessibilityLabel() ?? "").contains(loc.s("home.checklist.action.tryNow")),
            "with listening off the AI row still offers Try Now"
        )
        XCTAssertFalse((aiRow.accessibilityLabel() ?? "").contains(loc.s("home.try.action.enableListening")))

        aiRow.performClick(nil)
        XCTAssertEqual(capturedInputs, [loc.s("home.try.aiSample")])
        XCTAssertEqual(scratchField.stringValue, "")
        XCTAssertFalse(scratchField.isEnabled)
        XCTAssertTrue(checklistStore.isAITransformCompleted)
        XCTAssertEqual(openRecoveryCalls, 0)
        XCTAssertEqual(resumeTapCalls, 0)
        XCTAssertFalse(resultStrip.isHidden)
        XCTAssertEqual(resultLabel.stringValue, "transformed #1")

        let progressLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(progressLabels.contains(loc.s("home.checklist.progress", 1, 5)))

        // 2. Paused user clicking Try AI on text and Active Shortcuts AI launcher reuses buffer
        // without unpausing the engine or opening Permission Recovery.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        engine.isEnabled = false
        tapRunning = false
        controller.refresh()

        let tryAIBtn = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiAction")
            }
        )
        tryAIBtn.performClick(nil)
        XCTAssertEqual(capturedInputs, [loc.s("home.try.aiSample"), "transformed #1"])
        XCTAssertFalse(engine.isEnabled)
        XCTAssertEqual(openRecoveryCalls, 0)
        XCTAssertEqual(resumeTapCalls, 0)
        XCTAssertEqual(scratchField.stringValue, "")
        XCTAssertEqual(resultLabel.stringValue, "transformed #2")

        let launcher = try XCTUnwrap(
            views.compactMap { $0 as? HomeShortcutPillButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
            }
        )
        launcher.performClick(nil)
        XCTAssertEqual(capturedInputs.last, "transformed #2")
        XCTAssertFalse(engine.isEnabled)
        XCTAssertEqual(openRecoveryCalls, 0)
        XCTAssertEqual(resumeTapCalls, 0)
        XCTAssertEqual(resultLabel.stringValue, "transformed #3")

        // 3. Copy and Clear actions on the inline result strip.
        let copyBtn = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiResult.copy")
            }
        )
        copyBtn.performClick(nil)
        XCTAssertEqual(copiedTexts, ["transformed #3"])

        let clearResultBtn = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiResult.clear")
            }
        )
        clearResultBtn.performClick(nil)
        XCTAssertTrue(resultStrip.isHidden)
        XCTAssertEqual(resultLabel.stringValue, "")

        // Next inactive click re-seeds with the built-in sample after clearing.
        tryAIBtn.performClick(nil)
        XCTAssertEqual(capturedInputs.last, loc.s("home.try.aiSample"))
        XCTAssertFalse(resultStrip.isHidden)
        XCTAssertEqual(resultLabel.stringValue, "transformed #4")

        // 4. Transitioning to active listening enables scratchField, hides the inline strip,
        // and routes future AI results directly into scratchField.
        engine.isEnabled = true
        tapRunning = true
        controller.refresh()
        XCTAssertTrue(scratchField.isEnabled)
        XCTAssertTrue(resultStrip.isHidden)

        let liveAIRow = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        liveAIRow.performClick(nil)
        XCTAssertEqual(capturedInputs.last, loc.s("home.try.aiSample"))
        XCTAssertEqual(scratchField.stringValue, "transformed #5")
        XCTAssertTrue(resultStrip.isHidden)
        XCTAssertEqual(openRecoveryCalls, 0)
    }

    func testHomeQuickActionAndVaultChecklistOpenSecretManager() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.vault.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var openVaultCount = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            openSecretManager: { openVaultCount += 1 },
            aiAvailabilityProvider: { .available },
            biometricAvailabilityProvider: { .passwordOnly },
            requireBiometryProvider: { _ in true }
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)

        XCTAssertTrue(labels.contains(loc.s("home.checklist.ai.status.ready")))
        XCTAssertTrue(labels.contains(loc.s("home.checklist.vault.status.passwordEnabled")))

        let quickVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.quickActions.openVault")
            }
        )
        quickVaultButton.performClick(nil)
        XCTAssertEqual(openVaultCount, 1)

        let setUpVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.secretVault")
            }
        )
        setUpVaultButton.performClick(nil)
        XCTAssertEqual(openVaultCount, 2)
    }

    func testAITransformFlowRunMarksChecklistCompleteOnLocalTransform() throws {
        let suiteName = "com.devtype.tests.aiFlowChecklist.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        defer {
            AIPreferences.resetOutputMode(for: .removeMarkdown)
            AIUndoStore.clear()
        }

        var output: String?
        AITransformFlow.run(
            input: "**hello**",
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: nil,
            checklistStore: checklistStore,
            onInject: { text, _, _ in output = text }
        )

        XCTAssertEqual(output, "hello")
        XCTAssertTrue(checklistStore.isAITransformCompleted)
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
