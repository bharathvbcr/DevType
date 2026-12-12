import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class DraggableAppBundleViewTests: XCTestCase {
    private var previousLanguageValue: Any?
    private var previousSharedLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        previousLanguageValue = LanguageDefaultsFixture.current()
        previousSharedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        DevTypeAccessibility.increaseContrastOverride = nil
        LocalizationManager.shared.language = previousSharedLanguage
        LanguageDefaultsFixture.restore(previousLanguageValue)
        super.tearDown()
    }

    func testPackagedBundleCreatesFileURLDraggingItemWithCopyOperation() {
        _ = NSApplication.shared
        let expectedURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let view = DraggableAppBundleView(
            target: .accessibility,
            bundleURLProvider: { expectedURL },
            isPackagedProvider: { true },
            iconProvider: { NSImage(size: NSSize(width: 64, height: 64)) },
            revealHandler: { _ in }
        )

        XCTAssertTrue(view.isDragEnabled)
        XCTAssertEqual(view.sourceOperationMask(for: .outsideApplication), .copy)

        let items = view.makeDraggingItems()
        XCTAssertEqual(items.count, 1)
        let draggedURL = items.first?.item as? URL
        XCTAssertEqual(draggedURL, expectedURL)
        XCTAssertEqual(
            view.titleTextForTesting,
            LocalizationManager.shared.s("permission.drag.title.accessibility")
        )
        XCTAssertEqual(
            view.subtitleTextForTesting,
            LocalizationManager.shared.s("permission.drag.subtitle.accessibility")
        )
    }

    func testUnpackagedBuildDisablesDraggingAndShowsApplicationsGuidance() {
        _ = NSApplication.shared
        let expectedURL = URL(fileURLWithPath: "/tmp/DevType")
        var revealedURLs: [URL] = []
        let view = DraggableAppBundleView(
            target: .inputMonitoring,
            bundleURLProvider: { expectedURL },
            isPackagedProvider: { false },
            iconProvider: { NSImage(size: NSSize(width: 64, height: 64)) },
            revealHandler: { revealedURLs.append($0) }
        )

        XCTAssertFalse(view.isDragEnabled)
        XCTAssertEqual(view.sourceOperationMask(for: .outsideApplication), [])
        XCTAssertTrue(view.makeDraggingItems().isEmpty)
        XCTAssertEqual(
            view.titleTextForTesting,
            LocalizationManager.shared.s("permission.drag.unpackaged.title")
        )
        XCTAssertEqual(
            view.subtitleTextForTesting,
            LocalizationManager.shared.s("permission.drag.unpackaged.subtitle")
        )

        // Reveal in Finder stays available for keyboard and VoiceOver navigation.
        view.revealButtonForTesting.performClick(nil)
        XCTAssertEqual(revealedURLs, [expectedURL])
    }

    func testRevealInFinderButtonInvokesHandlerWithBundleURL() {
        _ = NSApplication.shared
        let expectedURL = URL(fileURLWithPath: "/Applications/DevType.app")
        var revealedURLs: [URL] = []
        let view = DraggableAppBundleView(
            target: .general,
            bundleURLProvider: { expectedURL },
            isPackagedProvider: { true },
            iconProvider: { NSImage(size: NSSize(width: 64, height: 64)) },
            revealHandler: { revealedURLs.append($0) }
        )

        view.revealButtonForTesting.performClick(nil)
        XCTAssertEqual(revealedURLs, [expectedURL])
        XCTAssertEqual(view.revealButtonForTesting.keyEquivalent, "")
    }

    func testRefreshLocalizationUpdatesLabelsAndAccessibilityAcrossAllLanguages() {
        _ = NSApplication.shared
        let view = DraggableAppBundleView(
            target: .accessibility,
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            isPackagedProvider: { true },
            iconProvider: { NSImage(size: NSSize(width: 64, height: 64)) },
            revealHandler: { _ in }
        )

        var seenTitles = Set<String>()
        var seenRevealTitles = Set<String>()
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            view.refreshLocalization()
            let loc = LocalizationManager.shared
            XCTAssertEqual(view.titleTextForTesting, loc.s("permission.drag.title.accessibility"))
            XCTAssertEqual(view.subtitleTextForTesting, loc.s("permission.drag.subtitle.accessibility"))
            XCTAssertEqual(view.revealButtonForTesting.title, loc.s("permission.drag.revealInFinder"))
            XCTAssertEqual(view.revealButtonForTesting.accessibilityLabel(), loc.s("permission.drag.revealInFinder"))
            XCTAssertEqual(view.iconTileForTesting.accessibilityLabel(), loc.s("permission.drag.ax.iconLabel"))
            seenTitles.insert(view.titleTextForTesting)
            seenRevealTitles.insert(view.revealButtonForTesting.title)
        }
        XCTAssertEqual(seenTitles.count, AppLanguage.concreteCases.count)
        XCTAssertEqual(seenRevealTitles.count, AppLanguage.concreteCases.count)
    }

    func testOnboardingDraggableCardVisibilityMatchesStepAndPermissions() {
        let missingAll = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let allGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

        XCTAssertNil(PermissionOnboardingController.draggableCardTarget(for: .welcome, snapshot: missingAll))
        XCTAssertNil(PermissionOnboardingController.draggableCardTarget(for: .verify, snapshot: missingAll))
        XCTAssertNil(PermissionOnboardingController.draggableCardTarget(for: .done, snapshot: missingAll))

        XCTAssertEqual(
            PermissionOnboardingController.draggableCardTarget(for: .inputMonitoring, snapshot: missingAll),
            .inputMonitoring
        )
        XCTAssertEqual(
            PermissionOnboardingController.draggableCardTarget(for: .inputMonitoring, snapshot: axOnly),
            .inputMonitoring
        )
        XCTAssertNil(
            PermissionOnboardingController.draggableCardTarget(for: .inputMonitoring, snapshot: listenOnly)
        )
        XCTAssertNil(
            PermissionOnboardingController.draggableCardTarget(for: .inputMonitoring, snapshot: allGranted)
        )

        XCTAssertEqual(
            PermissionOnboardingController.draggableCardTarget(for: .accessibilityAndPost, snapshot: missingAll),
            .accessibility
        )
        XCTAssertEqual(
            PermissionOnboardingController.draggableCardTarget(for: .accessibilityAndPost, snapshot: listenOnly),
            .accessibility
        )
        XCTAssertNil(
            PermissionOnboardingController.draggableCardTarget(for: .accessibilityAndPost, snapshot: axOnly)
        )
        XCTAssertNil(
            PermissionOnboardingController.draggableCardTarget(for: .accessibilityAndPost, snapshot: allGranted)
        )
    }

    func testRecoveryDraggableCardVisibilityHidesWhenBothAccessibilityAndInputMonitoringGranted() {
        let missingBoth = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let missingAXOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let missingListenOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let axAndListenGrantedNoPost = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        let allGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

        XCTAssertEqual(PermissionRecoveryController.draggableCardTarget(for: missingBoth), .general)
        XCTAssertEqual(PermissionRecoveryController.draggableCardTarget(for: missingAXOnly), .accessibility)
        XCTAssertEqual(PermissionRecoveryController.draggableCardTarget(for: missingListenOnly), .inputMonitoring)
        XCTAssertNil(PermissionRecoveryController.draggableCardTarget(for: axAndListenGrantedNoPost))
        XCTAssertNil(PermissionRecoveryController.draggableCardTarget(for: allGranted))
    }

    func testOnboardingControllerEmbedsDraggableCardAndRefreshesLocalization() {
        _ = NSApplication.shared
        let controller = PermissionOnboardingController(onFinished: { _ in })
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertTrue(controller.dragAppCardForTesting.isDescendant(of: controller.view))

        for nonPermissionStep in [PermissionOnboardingController.Step.welcome, .verify, .done] {
            controller.setStepForTesting(nonPermissionStep)
            XCTAssertTrue(
                controller.dragAppCardForTesting.isHidden,
                "Draggable card must be hidden on \(nonPermissionStep)"
            )
        }

        controller.setStepForTesting(.accessibilityAndPost)
        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.dragAppCardForTesting.revealButtonForTesting.title,
            LocalizationManager.shared.s("permission.drag.revealInFinder")
        )
    }

    func testRecoveryControllerEmbedsDraggableCardAndRefreshesLocalization() {
        _ = NSApplication.shared
        let controller = PermissionRecoveryController()
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        PermissionRecoveryWindowLayout.apply(to: window)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        XCTAssertTrue(controller.dragAppCardForTesting.isDescendant(of: controller.view))

        LocalizationManager.shared.language = .ko
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.dragAppCardForTesting.revealButtonForTesting.title,
            LocalizationManager.shared.s("permission.drag.revealInFinder")
        )
    }

    func testIncreaseContrastUpdatesBorderWidth() {
        _ = NSApplication.shared
        DevTypeAccessibility.increaseContrastOverride = false
        let view = DraggableAppBundleView(
            target: .accessibility,
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            isPackagedProvider: { true },
            iconProvider: { NSImage(size: NSSize(width: 64, height: 64)) },
            revealHandler: { _ in }
        )
        XCTAssertEqual(view.layer?.borderWidth, 1.0)

        DevTypeAccessibility.increaseContrastOverride = true
        view.applyThemeColors()
        XCTAssertEqual(view.layer?.borderWidth, 1.5)
    }
}
