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

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            aiAvailabilityProvider: { .unavailable(.unsupportedOS) },
            biometricAvailabilityProvider: { .biometry("Touch ID") },
            requireBiometryProvider: { _ in true },
            launchAISandbox: { input, onComplete in
                capturedInputs.append(input)
                onComplete("DevType keeps your snippets local.")
            }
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
}
