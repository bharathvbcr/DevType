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
}
