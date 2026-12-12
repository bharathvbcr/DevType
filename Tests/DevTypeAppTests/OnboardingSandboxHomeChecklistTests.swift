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
        XCTAssertTrue(labels.contains(loc.s("home.checklist.progress", 1, 3)))

        let dismissButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first {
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
