import AppKit
import XCTest
import ExpanderEngine
import SourceTreeTestSupport
@testable import DevTypeAppCore

@MainActor
final class OnboardingSandboxHomeChecklistTests: XCTestCase {
    private final class MarkedTextStubView: NSTextView {
        var simulatedHasMarkedText = false

        override func hasMarkedText() -> Bool {
            simulatedHasMarkedText
        }
    }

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
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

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
            launchAISandbox: { input, _, onComplete, _ in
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

        XCTAssertTrue(AISandboxSheet.isOpen)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertEqual(sheet.editorTextView.string, loc.s("home.try.aiSample"))

        let transformBtn = try XCTUnwrap(
            descendants(of: sheet.view).compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
            }
        )
        transformBtn.performClick(nil)

        XCTAssertEqual(capturedInputs, [loc.s("home.try.aiSample")])
        XCTAssertEqual(sheet.editorTextView.string, "DevType keeps your snippets local.")
        XCTAssertTrue(checklistStore.isAITransformCompleted)

        let updatedLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(updatedLabels.contains(loc.s("home.checklist.progress", 1, 5)))
        AISandboxSheet.dismiss()

        // When listening is active and scratchField has user text, opening the sandbox
        // pre-seeds the sheet editor with scratchField without modifying scratchField.
        let scratchField = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        scratchField.stringValue = "Draft paragraph from scratchpad"

        let shortcutLauncher = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeShortcutPillButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
            }
        )
        shortcutLauncher.performClick(nil)

        XCTAssertTrue(AISandboxSheet.isOpen)
        let seededSheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertEqual(seededSheet.editorTextView.string, "Draft paragraph from scratchpad")
        seededSheet.tryTransformTapped()
        XCTAssertEqual(capturedInputs.count, 2)
        XCTAssertEqual(capturedInputs.last, "Draft paragraph from scratchpad")
        XCTAssertEqual(scratchField.stringValue, "Draft paragraph from scratchpad")
        AISandboxSheet.dismiss()
    }

    /// All three Home AI entry points open the dedicated always-editable `AISandboxSheet`
    /// even when keyboard listening is inactive (Limited Mode, Accessibility-only, paused),
    /// without calling `openPermissionRecovery` or touching the disabled `scratchField`.
    func testHomeAISandboxOpensAcrossAllTriggersWhenListeningIsInactive() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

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

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            aiAvailabilityProvider: { .available },
            launchAISandbox: { input, _, onComplete, _ in
                capturedInputs.append(input)
                onComplete("transformed: \(input)")
            },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            openPermissionRecovery: { openRecoveryCalls += 1 }
        )
        let loc = LocalizationManager.shared
        let views = descendants(of: controller.view)
        let scratchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertFalse(scratchField.isEnabled)

        let aiRow = try XCTUnwrap(
            views.compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        XCTAssertTrue(
            (aiRow.accessibilityLabel() ?? "").contains(loc.s("home.checklist.action.tryNow")),
            "the AI checklist row always offers Try Now when incomplete, even with listening off"
        )

        // 1. Getting Started AI row opens AISandboxSheet in Accessibility-only mode.
        aiRow.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertEqual(openRecoveryCalls, 0)
        let firstSheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        XCTAssertTrue(firstSheet.editorTextView.isEditable)
        XCTAssertEqual(firstSheet.editorTextView.string, loc.s("home.try.aiSample"))
        firstSheet.editorTextView.string = "Custom Limited Mode draft"
        firstSheet.updateActionStates()
        firstSheet.tryTransformTapped()
        XCTAssertEqual(capturedInputs, ["Custom Limited Mode draft"])
        XCTAssertEqual(firstSheet.editorTextView.string, "transformed: Custom Limited Mode draft")
        XCTAssertTrue(checklistStore.isAITransformCompleted)
        XCTAssertEqual(scratchField.stringValue, "")
        XCTAssertFalse(scratchField.isEnabled)
        AISandboxSheet.dismiss()

        // 2. Try AI on text button opens AISandboxSheet in Limited Mode (no permissions).
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        controller.refresh()
        let tryAIButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.try.aiAction")
            }
        )
        tryAIButton.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertEqual(openRecoveryCalls, 0)
        AISandboxSheet.dismiss()

        // 3. Active Shortcuts AI launcher opens AISandboxSheet when paused.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        engine.isEnabled = false
        tapRunning = false
        controller.refresh()
        let launcher = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeShortcutPillButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.hotkeys.ai.launcher")
            }
        )
        launcher.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertEqual(openRecoveryCalls, 0)
        AISandboxSheet.dismiss()
    }

    func testAISandboxSheetControlsWhitespaceGatingResetCopyCancelAndElevatedPanelLevel() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let suiteName = "com.devtype.tests.aiSandboxSheet.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())

        var copiedValues: [String] = []
        var capturedAboveWindow: NSWindow?
        var shouldCancelNextTransform = true

        AISandboxSheet.present(
            from: nil,
            initialText: "Initial text",
            readinessText: "Apple Intelligence ready on this Mac",
            checklistStore: checklistStore,
            clipboardWriter: { value in
                copiedValues.append(value)
                return true
            },
            launchTransform: { input, aboveWindow, onComplete, onCancel in
                capturedAboveWindow = aboveWindow
                if shouldCancelNextTransform {
                    onCancel()
                } else {
                    onComplete("Edited: \(input)")
                }
            }
        )

        XCTAssertTrue(AISandboxSheet.isOpen)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        let sheetViews = descendants(of: sheet.view)

        let transformBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.transform")
            }
        )
        let copyBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.copy")
            }
        )
        let resetBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.reset")
            }
        )
        let doneBtn = try XCTUnwrap(
            sheetViews.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.aiSandbox.done")
            }
        )

        // Whitespace-only text disables Try AI Transform and Copy.
        sheet.editorTextView.string = "   \n\t  "
        sheet.updateActionStates()
        XCTAssertFalse(transformBtn.isEnabled)
        XCTAssertFalse(copyBtn.isEnabled)

        // Reset Sample restores home.try.aiSample and re-enables actions.
        resetBtn.performClick(nil)
        XCTAssertEqual(sheet.editorTextView.string, LocalizationManager.shared.s("home.try.aiSample"))
        XCTAssertTrue(transformBtn.isEnabled)
        XCTAssertTrue(copyBtn.isEnabled)

        // Canceling a transform keeps the sheet open and does not mark the milestone complete.
        transformBtn.performClick(nil)
        XCTAssertTrue(AISandboxSheet.isOpen)
        XCTAssertNotNil(capturedAboveWindow)
        XCTAssertFalse(checklistStore.isAITransformCompleted)

        // Elevated floating panel level sits strictly above the modal sheet window level.
        let elevated = FloatingPanelChrome.elevatedLevel(above: capturedAboveWindow)
        XCTAssertGreaterThan(elevated.rawValue, NSWindow.Level.modalPanel.rawValue)
        XCTAssertGreaterThan(elevated.rawValue, (capturedAboveWindow?.level.rawValue ?? 0))

        // Completing a transform updates the editor, marks the milestone, and Copy copies the result.
        shouldCancelNextTransform = false
        transformBtn.performClick(nil)
        XCTAssertTrue(checklistStore.isAITransformCompleted)
        XCTAssertTrue(sheet.editorTextView.string.hasPrefix("Edited: "))

        copyBtn.performClick(nil)
        XCTAssertEqual(copiedValues, [sheet.editorTextView.string])

        // Done dismisses the sheet.
        doneBtn.performClick(nil)
        XCTAssertFalse(AISandboxSheet.isOpen)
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

    func testHomeVaultMilestoneRequiresBiometryWhenAvailableAndRoutesSetupOpener() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-vault-biometry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let libraryURL = tempDir.appendingPathComponent("snippets.json")
        let secret = SecretModel(title: "API Key")
        try JSONEncoder().encode(
            SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [])], secrets: [secret])
        ).write(to: libraryURL)
        let store = SnippetStore(fileURL: libraryURL)

        let suiteName = "com.devtype.tests.homeChecklist.vaultBiometry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var requireBiometry = false
        var quickOpenCount = 0
        var setupOpenCount = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            openSecretManager: { quickOpenCount += 1 },
            openSecretManagerForSetup: { setupOpenCount += 1 },
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in requireBiometry }
        )
        _ = controller.view

        XCTAssertFalse(
            checklistStore.isSecretVaultConfigured,
            "Saving a secret while Touch ID protection is off must not complete the vault milestone"
        )

        let views = descendants(of: controller.view)
        let quickVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.quickActions.openVault")
            }
        )
        quickVaultButton.performClick(nil)
        XCTAssertEqual(quickOpenCount, 1)
        XCTAssertEqual(setupOpenCount, 0)

        let setUpVaultButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.secretVault")
            }
        )
        setUpVaultButton.performClick(nil)
        XCTAssertEqual(quickOpenCount, 1)
        XCTAssertEqual(setupOpenCount, 1)

        requireBiometry = true
        controller.refresh()
        XCTAssertTrue(
            checklistStore.isSecretVaultConfigured,
            "Enabling Touch ID protection with an existing secret must complete the vault milestone"
        )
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

    func testOnboardingSandboxConsumesReturnWithoutFinishingAndAllowsEscapeAndIME() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-onboarding-return-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let suiteName = "com.devtype.tests.onboardingSandboxReturn.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var finishedCount = 0
        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter()),
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
            },
            isTapRunningProvider: { true },
            onFinished: { _ in finishedCount += 1 }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let sandboxField = controller.sandboxFieldForTesting
        XCTAssertTrue(sandboxField.delegate === controller)
        XCTAssertEqual(controller.primaryButtonForTesting?.keyEquivalent, "\r")

        let editor = MarkedTextStubView()
        editor.simulatedHasMarkedText = false

        // Return in sandboxField is consumed so Finish is not activated while verifying expansions.
        XCTAssertTrue(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Escape and standard editing commands pass through.
        XCTAssertFalse(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.cancelOperation(_:))
            )
        )
        XCTAssertFalse(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.deleteBackward(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Active IME composition lets Return confirm the candidate text.
        editor.simulatedHasMarkedText = true
        XCTAssertFalse(
            controller.control(
                sandboxField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)

        // Unrelated text fields are ignored by the onboarding sandbox delegate guard.
        editor.simulatedHasMarkedText = false
        let otherField = NSTextField()
        XCTAssertFalse(
            controller.control(
                otherField,
                textView: editor,
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )
        )
        XCTAssertEqual(finishedCount, 0)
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

    func testExpansionLabConfirmedSuccessPersistsChecklistAndUpdatesDoneSandboxBadge() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-lab-checklist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let setupSuite = "com.devtype.tests.labChecklist.inSetup.\(UUID().uuidString)"
        let setupDefaults = try XCTUnwrap(UserDefaults(suiteName: setupSuite))
        defer { setupDefaults.removePersistentDomain(forName: setupSuite) }
        let setupChecklist = OnboardingChecklistStore(defaults: setupDefaults, notificationCenter: .default)

        let controller = PermissionOnboardingController(
            store: store,
            checklistStore: setupChecklist,
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
            },
            isTapRunningProvider: { false },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)

        XCTAssertTrue(controller.sandboxVerifiedBadgeForTesting.isHidden)
        XCTAssertFalse(controller.sandboxInactiveBadgeForTesting.isHidden)

        // Unverified or mismatched outcomes must not mark the checklist complete.
        XCTAssertFalse(
            TestExpansionLab.evaluateInjectionResult(
                actual: "hello",
                expected: "hello",
                outcome: .postedUnverified,
                checklistStore: setupChecklist,
                inSetup: true
            )
        )
        XCTAssertFalse(setupChecklist.isLiveExpansionCompleted)
        XCTAssertTrue(controller.sandboxVerifiedBadgeForTesting.isHidden)

        // Confirmed success from Step 4 records inSetup: true and switches the sandbox badge to verified.
        XCTAssertTrue(
            TestExpansionLab.evaluateInjectionResult(
                actual: "hello",
                expected: "hello",
                outcome: .degradedAXOnly,
                checklistStore: setupChecklist,
                inSetup: true
            )
        )
        XCTAssertTrue(setupChecklist.isLiveExpansionCompleted)
        XCTAssertTrue(setupChecklist.isLiveExpansionCompletedInSetup)
        XCTAssertFalse(controller.sandboxVerifiedBadgeForTesting.isHidden)
        XCTAssertTrue(controller.sandboxInactiveBadgeForTesting.isHidden)

        // Non-onboarding callers record inSetup: false.
        let standaloneSuite = "com.devtype.tests.labChecklist.standalone.\(UUID().uuidString)"
        let standaloneDefaults = try XCTUnwrap(UserDefaults(suiteName: standaloneSuite))
        defer { standaloneDefaults.removePersistentDomain(forName: standaloneSuite) }
        let standaloneChecklist = OnboardingChecklistStore(
            defaults: standaloneDefaults,
            notificationCenter: NotificationCenter()
        )
        XCTAssertTrue(
            TestExpansionLab.evaluateInjectionResult(
                actual: "hello",
                expected: "hello",
                outcome: .succeeded,
                checklistStore: standaloneChecklist,
                inSetup: false
            )
        )
        XCTAssertTrue(standaloneChecklist.isLiveExpansionCompleted)
        XCTAssertFalse(standaloneChecklist.isLiveExpansionCompletedInSetup)

        // Source contract: onboarding passes inSetup: true while TestExpansionLab defaults to false.
        let onboardingSource = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboardingSource.contains("checklistStore: checklistStore"))
        XCTAssertTrue(onboardingSource.contains("inSetup: true"))
    }

    func testHomeAISandboxCancelledRunEndsTheTransformSession() throws {
        _ = NSApplication.shared
        AISandboxSheet.dismiss()
        defer { AISandboxSheet.dismiss() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-ai-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.aiCancel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter())
        var cancelledInputs: [String] = []
        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: try makeListeningEngine(),
            resumeTap: {},
            aiAvailabilityProvider: { .available },
            launchAISandbox: { input, _, _, onCancel in
                cancelledInputs.append(input)
                onCancel()
            },
            permissionSnapshotProvider: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            isTapRunningProvider: { true },
            openPermissionRecovery: {}
        )

        let tryAIButton = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.aiTransform")
            }
        )
        tryAIButton.performClick(nil)
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        sheet.tryTransformTapped()

        XCTAssertEqual(cancelledInputs.count, 1)
        XCTAssertFalse(
            sheet.hasActiveTransformSessionForTesting,
            "a cancelled injected run must end the sheet's transform session"
        )
        XCTAssertFalse(checklistStore.isAITransformCompleted)
    }

    func testHomeRefreshesVisibleStatusChecklistAndScratchpadOnLiveStatusNotification() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-live-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeLiveStatus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)
        let engine = try makeListeningEngine()
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        var tapRunning = false
        var requireBiometry = false

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in requireBiometry },
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            openPermissionRecovery: {},
            notificationCenter: liveStatusCenter
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.orderFront(nil)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)

        let loc = LocalizationManager.shared
        let initialViews = descendants(of: controller.view)
        let initialLabels = initialViews.compactMap { $0 as? NSTextField }.map(\.stringValue)
        let scratchField = try XCTUnwrap(
            initialViews.compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertTrue(initialLabels.contains(loc.s("home.status.needsPermissions")))
        XCTAssertTrue(initialLabels.contains(loc.s("home.checklist.vault.status.biometryDisabled", "Touch ID")))
        XCTAssertFalse(scratchField.isEnabled)

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        tapRunning = true
        requireBiometry = true
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()

        let updatedLabels = descendants(of: controller.view).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(updatedLabels.contains(loc.s("home.status.active")))
        XCTAssertTrue(updatedLabels.contains(loc.s("home.checklist.vault.status.biometryEnabled", "Touch ID")))
        XCTAssertTrue(scratchField.isEnabled)
    }

    func testHomeCoalescesRapidLiveStatusNotificationsAndPreservesScratchpadFocusAndText() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-coalesce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeCoalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)
        let engine = try makeListeningEngine()

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: engine,
            resumeTap: {},
            permissionSnapshotProvider: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            isTapRunningProvider: { true },
            openPermissionRecovery: {},
            notificationCenter: liveStatusCenter
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)

        let scratchField = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertTrue(scratchField.isEnabled)
        scratchField.stringValue = "draft text"
        XCTAssertTrue(window.makeFirstResponder(scratchField))

        let beforeRefreshCount = controller.refreshCount
        for _ in 0..<5 {
            liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        }
        drainMainQueue()

        XCTAssertEqual(
            controller.refreshCount,
            beforeRefreshCount + 1,
            "rapid live-status notifications must coalesce into a single refresh"
        )
        XCTAssertEqual(scratchField.stringValue, "draft text")
        let keepsFocus = window.firstResponder === scratchField ||
            (scratchField.currentEditor() != nil && window.firstResponder === scratchField.currentEditor())
        XCTAssertTrue(keepsFocus, "passive refresh must preserve scratchField focus")
    }

    func testHomeSkipsLiveStatusRefreshWhenDetachedOrHidden() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-hidden-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeHidden.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            notificationCenter: liveStatusCenter
        )
        _ = controller.view

        let detachedBefore = controller.refreshCount
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, detachedBefore, "detached Home must skip live-status refreshes")

        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.orderFront(nil)
        defer { window.close() }
        controller.view.isHidden = true

        let hiddenBefore = controller.refreshCount
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, hiddenBefore, "hidden Home must skip live-status refreshes")
    }

    func testHomeCatchesUpOnALiveStatusChangeMissedWhileHiddenOrOrderedOut() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-catchup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeCatchUp.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let liveStatusCenter = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: liveStatusCenter)
        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            notificationCenter: liveStatusCenter
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 640, height: 680))
        window.orderFront(nil)
        defer { window.close() }
        drainMainQueue()

        // The live-status gate skips a change while the window is ordered out; showing the
        // window again goes through viewWillAppear, which refreshes.
        window.orderOut(nil)
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        let orderedOut = controller.refreshCount
        window.orderFront(nil)
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, orderedOut + 1, "re-showing the window must catch Home up")

        // Same for a hidden Home (another Preferences tab showing) that is revealed again.
        controller.view.isHidden = true
        liveStatusCenter.post(name: .devTypeLiveStatusChanged, object: nil)
        drainMainQueue()
        let hidden = controller.refreshCount
        controller.view.isHidden = false
        drainMainQueue()
        XCTAssertEqual(controller.refreshCount, hidden + 1, "revealing Home must catch it up")
    }

    func testStartupRoutingRespectsPersistedPermissionPostureAcrossLaunches() throws {
        let suite = "com.devtype.tests.startup.postureRouting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let noneGranted = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let bothGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)

        // 1. Deferred Limited Mode: never opens Recovery automatically, even after version change
        //    and with onboardingDismissedThisLaunch == false and blocksDefaultEventTap == true.
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        for versionChanged in [false, true] {
            XCTAssertEqual(
                AppDelegate.resolveStartupPermissionPresentation(
                    snapshot: noneGranted,
                    onboardingDone: ProcessIdentity.isOnboardingCompleted(defaults: defaults),
                    onboardingDeferred: ProcessIdentity.isOnboardingDeferred(defaults: defaults),
                    posture: ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
                    identityChanged: false,
                    launchedAfterVersionChange: versionChanged,
                    isOnboardingVisible: false,
                    onboardingPresentationInFlight: false,
                    onboardingDismissedThisLaunch: false,
                    isPermissionRecoveryVisible: false
                ),
                .none,
                "Deferred Limited Mode must suppress automatic recovery (versionChanged=\(versionChanged))"
            )
        }

        // 2. Accessibility-only completion: skips Recovery while AX remains granted,
        //    even when Input Monitoring is denied or version changed.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-ax",
            path: "/Applications/DevType.app",
            inputMonitoringGranted: false,
            defaults: defaults
        )
        for versionChanged in [false, true] {
            XCTAssertEqual(
                AppDelegate.resolveStartupPermissionPresentation(
                    snapshot: axOnly,
                    onboardingDone: ProcessIdentity.isOnboardingCompleted(defaults: defaults),
                    onboardingDeferred: ProcessIdentity.isOnboardingDeferred(defaults: defaults),
                    posture: ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
                    identityChanged: false,
                    launchedAfterVersionChange: versionChanged,
                    isOnboardingVisible: false,
                    onboardingPresentationInFlight: false,
                    onboardingDismissedThisLaunch: false,
                    isPermissionRecoveryVisible: false
                ),
                .none,
                "AX-only completion must not open recovery while AX stays granted (versionChanged=\(versionChanged))"
            )
        }
        // Binary identity change with AX still granted refreshes identity quietly.
        XCTAssertEqual(
            AppDelegate.resolveStartupPermissionPresentation(
                snapshot: axOnly,
                onboardingDone: true,
                onboardingDeferred: false,
                posture: ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
                identityChanged: true,
                launchedAfterVersionChange: false,
                isOnboardingVisible: false,
                onboardingPresentationInFlight: false,
                onboardingDismissedThisLaunch: false,
                isPermissionRecoveryVisible: false
            ),
            .refreshOnboardingIdentity
        )
        // Revoking Accessibility opens Recovery.
        XCTAssertEqual(
            AppDelegate.resolveStartupPermissionPresentation(
                snapshot: noneGranted,
                onboardingDone: true,
                onboardingDeferred: false,
                posture: ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
                identityChanged: false,
                launchedAfterVersionChange: false,
                isOnboardingVisible: false,
                onboardingPresentationInFlight: false,
                onboardingDismissedThisLaunch: false,
                isPermissionRecoveryVisible: false
            ),
            .recovery
        )

        // 3. Upgrading AX-only -> full after Input Monitoring grant makes later IM revocation open Recovery.
        XCTAssertTrue(
            ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: true, defaults: defaults)
        )
        XCTAssertEqual(
            AppDelegate.resolveStartupPermissionPresentation(
                snapshot: bothGranted,
                onboardingDone: true,
                onboardingDeferred: false,
                posture: ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
                identityChanged: false,
                launchedAfterVersionChange: false,
                isOnboardingVisible: false,
                onboardingPresentationInFlight: false,
                onboardingDismissedThisLaunch: false,
                isPermissionRecoveryVisible: false
            ),
            .none
        )
        XCTAssertEqual(
            AppDelegate.resolveStartupPermissionPresentation(
                snapshot: axOnly,
                onboardingDone: true,
                onboardingDeferred: false,
                posture: ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
                identityChanged: false,
                launchedAfterVersionChange: false,
                isOnboardingVisible: false,
                onboardingPresentationInFlight: false,
                onboardingDismissedThisLaunch: false,
                isPermissionRecoveryVisible: false
            ),
            .recovery
        )
        XCTAssertEqual(
            AppDelegate.resolveStartupPermissionPresentation(
                snapshot: listenOnly,
                onboardingDone: true,
                onboardingDeferred: false,
                posture: ProcessIdentity.onboardingPermissionPosture(defaults: defaults),
                identityChanged: false,
                launchedAfterVersionChange: false,
                isOnboardingVisible: false,
                onboardingPresentationInFlight: false,
                onboardingDismissedThisLaunch: false,
                isPermissionRecoveryVisible: false
            ),
            .recovery
        )

        // 4. Legacy completed install without posture key defaults to .full so revocation still recovers.
        let legacySuite = "com.devtype.tests.startup.legacyPosture.\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }

        legacyDefaults.set(true, forKey: ProcessIdentity.onboardingCompletedDefaultsKey)
        XCTAssertEqual(
            AppDelegate.resolveStartupPermissionPresentation(
                snapshot: axOnly,
                onboardingDone: ProcessIdentity.isOnboardingCompleted(defaults: legacyDefaults),
                onboardingDeferred: ProcessIdentity.isOnboardingDeferred(defaults: legacyDefaults),
                posture: ProcessIdentity.onboardingPermissionPosture(defaults: legacyDefaults),
                identityChanged: false,
                launchedAfterVersionChange: false,
                isOnboardingVisible: false,
                onboardingPresentationInFlight: false,
                onboardingDismissedThisLaunch: false,
                isPermissionRecoveryVisible: false
            ),
            .recovery
        )
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }
}
