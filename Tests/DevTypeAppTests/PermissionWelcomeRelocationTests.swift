import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionWelcomeRelocationTests: XCTestCase {
    private var previousLanguageValue: Any?
    private var previousSharedLanguage: AppLanguage = .system
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        previousLanguageValue = LanguageDefaultsFixture.current()
        previousSharedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-welcome-reloc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        LocalizationManager.shared.language = previousSharedLanguage
        LanguageDefaultsFixture.restore(previousLanguageValue)
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    @discardableResult
    private func makeFakeBundle(at url: URL) throws -> URL {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try "<plist/>".write(
            to: contents.appendingPathComponent("Info.plist"),
            atomically: true,
            encoding: .utf8
        )
        return url
    }

    func testWelcomeShowsOrangeRelocatedWarningAndMoveButtonForRelocatedBundle() {
        let downloadsBundle = URL(fileURLWithPath: "/Users/tester/Downloads/DevType.app", isDirectory: true)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            bundleURLProvider: { downloadsBundle },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        let loc = LocalizationManager.shared
        XCTAssertEqual(controller.currentStepForTesting, .welcome)
        XCTAssertEqual(controller.statusLabelTextForTesting, loc.s("onboarding.welcome.relocated"))
        XCTAssertEqual(controller.statusLabelColorForTesting, DevTypeTheme.statusOrange)
        XCTAssertFalse(controller.anomalyBannerForTesting.isHidden)
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
        XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, false)
        XCTAssertEqual(
            controller.secondaryButtonForTesting?.title,
            loc.s("onboarding.welcome.moveToApplications")
        )
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, true)
    }

    func testWelcomeHidesMoveButtonForDevelopmentBundleAndNeverRelocatesIt() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let devBundle = try makeFakeBundle(at: tempRoot.appendingPathComponent("Repo/.build/DevType.app", isDirectory: true))
        let installed = try makeFakeBundle(at: systemApps.appendingPathComponent("DevType.app", isDirectory: true))

        var executorCalls = 0
        var relaunchedURLs: [URL] = []
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            relaunchURLHandler: { url in
                relaunchedURLs.append(url)
                return true
            },
            bundleURLProvider: { devBundle },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            bundleRelocator: AppBundleRelocator(
                homeDirectory: fakeHome.path,
                systemApplicationsDirectory: systemApps,
                runningBundlePathsProvider: { [] },
                isVolumeReadOnlyProvider: { _ in false },
                volumeIdentifierProvider: { _ in "VOL-MAIN" },
                trashItemProvider: { _ in nil }
            ),
            relocateExecutor: { _, _, completion in
                executorCalls += 1
                completion(.failure(.developmentBundle(path: devBundle.path)))
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        let loc = LocalizationManager.shared
        // The relocated warning still shows (TCC grants do not stick to a dev package)...
        XCTAssertEqual(controller.statusLabelTextForTesting, loc.s("onboarding.welcome.relocated"))
        // ...but the one-click move that would replace the installed app is not offered.
        XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, true)

        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(executorCalls, 0)
        XCTAssertTrue(relaunchedURLs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: devBundle.path))
    }

    func testWelcomeShowsGreenReadyAndHidesMoveButtonWhenInstalledAtPreferredPath() {
        let installedBundle = URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            bundleURLProvider: { installedBundle },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        let loc = LocalizationManager.shared
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertEqual(controller.stepIndicatorTextForTesting, loc.s("onboarding.step", 1, 3))
        XCTAssertEqual(controller.visibleProgressSegmentCountForTesting, 3)
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, true)

        controller.setStepForTesting(.welcome)
        XCTAssertEqual(controller.statusLabelTextForTesting, loc.s("onboarding.welcome.ok"))
        XCTAssertEqual(controller.statusLabelColorForTesting, DevTypeTheme.greenStatus)
        XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, true)
    }

    func testClickingMoveToApplicationsRelocatesAndRelaunchesInstalledBundle() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true))

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" }
        )

        var relaunchedURLs: [URL] = []
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            relaunchURLHandler: { url in
                relaunchedURLs.append(url)
                return true
            },
            bundleURLProvider: { source },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            bundleRelocator: relocator,
            relocateExecutor: { plan, replaceExisting, completion in
                completion(relocator.relocate(plan: plan, replaceExisting: replaceExisting))
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        controller.secondaryButtonForTesting?.performClick(nil)

        XCTAssertEqual(relaunchedURLs.count, 1)
        XCTAssertEqual(relaunchedURLs.first?.path, systemApps.appendingPathComponent("DevType.app").path)
    }

    func testDestinationConflictPromptsAndHandlesCancelWithRevealInFinder() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true))
        _ = try makeFakeBundle(at: systemApps.appendingPathComponent("DevType.app", isDirectory: true))

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" }
        )

        var confirmationPrompted = false
        var revealedURLs: [URL] = []
        var relaunchedURLs: [URL] = []

        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            relaunchURLHandler: { url in
                relaunchedURLs.append(url)
                return true
            },
            bundleURLProvider: { source },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            bundleRelocator: relocator,
            relocateExecutor: { plan, replaceExisting, completion in
                completion(relocator.relocate(plan: plan, replaceExisting: replaceExisting))
            },
            revealInFinderHandler: { url in
                revealedURLs.append(url)
            },
            replaceConfirmationPresenter: { _, _, respond in
                confirmationPrompted = true
                respond(.alertSecondButtonReturn)
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        controller.secondaryButtonForTesting?.performClick(nil)

        let loc = LocalizationManager.shared
        XCTAssertTrue(confirmationPrompted)
        XCTAssertTrue(relaunchedURLs.isEmpty)
        XCTAssertTrue(controller.statusLabelTextForTesting.contains(loc.s("onboarding.welcome.relocateCancelled")))
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(
            controller.utilityButtonForTesting?.title,
            loc.s("permission.dragCompanion.revealInFinder")
        )

        controller.utilityButtonForTesting?.performClick(nil)
        XCTAssertEqual(revealedURLs, [source])
    }

    func testRelocationFailureStaysOpenAndShowsErrorWithRevealInFinder() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true))

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isWritablePathProvider: { _ in false }
        )

        var relaunchCalled = false
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            relaunchURLHandler: { _ in
                relaunchCalled = true
                return true
            },
            bundleURLProvider: { source },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            bundleRelocator: relocator,
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        controller.secondaryButtonForTesting?.performClick(nil)

        let loc = LocalizationManager.shared
        XCTAssertFalse(relaunchCalled)
        XCTAssertTrue(
            controller.statusLabelTextForTesting.contains(
                loc.s("onboarding.welcome.relocateFailed.noWritableDestination")
            )
        )
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
    }

    func testRecoverySurfacesRelocatedBundleWarningConsistently() {
        let downloadsPath = "/Users/tester/Downloads/DevType.app"
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            bundlePathProvider: { downloadsPath }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(PermissionRecoveryWindowLayout.defaultContentSize)
        controller.applyCoordinatorStatus(
            PermissionCoordinator.Status(
                snapshot: snapshot,
                tapRunning: false,
                recommendsRelaunchForAX: false,
                lastInjectOutcome: nil
            )
        )

        XCTAssertFalse(controller.isDuplicateWarningHiddenForTesting)
        XCTAssertTrue(controller.duplicateWarningTextForTesting.contains(downloadsPath))
    }

    func testStep1ShowsInlineInstallHealthBannerWithMoveAndRevealForRelocatedBundle() {
        let downloadsBundle = URL(fileURLWithPath: "/Users/tester/Downloads/DevType.app", isDirectory: true)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            bundleURLProvider: { downloadsBundle },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        let loc = LocalizationManager.shared
        // Anomalous installs open on Welcome (#475), whose secondary / utility buttons own Move and
        // Reveal; the banner keeps only the concise notice there.
        XCTAssertEqual(controller.currentStepForTesting, .welcome)
        XCTAssertFalse(controller.anomalyBannerForTesting.isHidden)
        XCTAssertEqual(controller.anomalyLabelTextForTesting, loc.s("onboarding.anomaly.notice"))
        XCTAssertTrue(controller.anomalyMoveButtonForTesting.isHidden)
        XCTAssertTrue(controller.anomalyRevealButtonForTesting.isHidden)
        controller.primaryButtonForTesting?.performClick(nil)

        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertFalse(controller.anomalyBannerForTesting.isHidden)
        XCTAssertEqual(controller.anomalyLabelTextForTesting, loc.s("onboarding.welcome.relocated"))
        XCTAssertEqual(controller.anomalyLabelColorForTesting, DevTypeTheme.statusOrange)
        XCTAssertEqual(controller.anomalyMoveButtonForTesting.isHidden, false)
        XCTAssertEqual(
            controller.anomalyMoveButtonForTesting.title,
            loc.s("onboarding.welcome.moveToApplications")
        )
        XCTAssertEqual(controller.anomalyRevealButtonForTesting.isHidden, false)
        XCTAssertEqual(
            controller.anomalyRevealButtonForTesting.title,
            loc.s("permission.dragCompanion.revealInFinder")
        )
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
        XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.request"))
    }

    func testStep1HidesMoveButtonForDevelopmentBundleAndNeverRelocatesIt() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let devBundle = try makeFakeBundle(at: tempRoot.appendingPathComponent("Repo/.build/DevType.app", isDirectory: true))
        let installed = try makeFakeBundle(at: systemApps.appendingPathComponent("DevType.app", isDirectory: true))

        var executorCalls = 0
        var relaunchedURLs: [URL] = []
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            relaunchURLHandler: { url in
                relaunchedURLs.append(url)
                return true
            },
            bundleURLProvider: { devBundle },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            bundleRelocator: AppBundleRelocator(
                homeDirectory: fakeHome.path,
                systemApplicationsDirectory: systemApps,
                runningBundlePathsProvider: { [] },
                isVolumeReadOnlyProvider: { _ in false },
                volumeIdentifierProvider: { _ in "VOL-MAIN" },
                trashItemProvider: { _ in nil }
            ),
            relocateExecutor: { _, _, completion in
                executorCalls += 1
                completion(.failure(.developmentBundle(path: devBundle.path)))
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()
        // Anomalous installs open on Welcome (#475); Continue reaches Step 1 and its banner.
        XCTAssertEqual(controller.currentStepForTesting, .welcome)
        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)

        let loc = LocalizationManager.shared
        // The relocated warning still shows in the banner (TCC grants do not stick to a dev package)...
        XCTAssertFalse(controller.anomalyBannerForTesting.isHidden)
        XCTAssertEqual(controller.anomalyLabelTextForTesting, loc.s("onboarding.welcome.relocated"))
        // ...but the one-click move that would replace the installed app is not offered.
        XCTAssertEqual(controller.anomalyMoveButtonForTesting.isHidden, true)
        XCTAssertEqual(controller.anomalyRevealButtonForTesting.isHidden, false)

        controller.anomalyMoveButtonForTesting.performClick(nil)
        XCTAssertEqual(executorCalls, 0)
        XCTAssertTrue(relaunchedURLs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: devBundle.path))
    }

    func testStep1HidesInstallHealthBannerWhenInstalledAtPreferredPathWithoutSiblings() {
        let installedBundle = URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            bundleURLProvider: { installedBundle },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        let loc = LocalizationManager.shared
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertTrue(controller.anomalyBannerForTesting.isHidden)
        XCTAssertEqual(controller.statusLabelTextForTesting, loc.s("onboarding.im.missing"))
        XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.request"))
    }

    func testStep1ShowsInstallHealthBannerForUnpackagedAndSiblingLaunches() {
        let loc = LocalizationManager.shared
        let unpackagedURL = URL(fileURLWithPath: "/tmp/DevType", isDirectory: false)
        var revealedURLs: [URL] = []

        let unpackagedController = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            bundleURLProvider: { unpackagedURL },
            bundleInstallStateProvider: { .unpackaged },
            siblingPathsProvider: { [] },
            revealInFinderHandler: { revealedURLs.append($0) },
            onFinished: { _ in }
        )
        let unpackagedWindow = NSWindow(contentViewController: unpackagedController)
        unpackagedWindow.setContentSize(NSSize(width: 620, height: 640))
        unpackagedController.renderForTesting()
        // Anomalous installs open on Welcome (#475); Continue reaches Step 1 and its banner.
        XCTAssertEqual(unpackagedController.currentStepForTesting, .welcome)
        unpackagedController.primaryButtonForTesting?.performClick(nil)

        XCTAssertEqual(unpackagedController.currentStepForTesting, .inputMonitoring)
        XCTAssertFalse(unpackagedController.anomalyBannerForTesting.isHidden)
        XCTAssertEqual(unpackagedController.anomalyLabelTextForTesting, loc.s("onboarding.welcome.unpackaged"))
        XCTAssertEqual(unpackagedController.anomalyLabelColorForTesting, DevTypeTheme.redBright)
        XCTAssertTrue(unpackagedController.anomalyMoveButtonForTesting.isHidden)
        XCTAssertFalse(unpackagedController.anomalyRevealButtonForTesting.isHidden)
        unpackagedController.anomalyRevealButtonForTesting.performClick(nil)
        XCTAssertEqual(revealedURLs, [unpackagedURL])

        let installedURL = URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true)
        let siblingController = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            bundleURLProvider: { installedURL },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { ["/Users/tester/Downloads/DevType.app"] },
            revealInFinderHandler: { revealedURLs.append($0) },
            onFinished: { _ in }
        )
        let siblingWindow = NSWindow(contentViewController: siblingController)
        siblingWindow.setContentSize(NSSize(width: 620, height: 640))
        siblingController.renderForTesting()
        XCTAssertEqual(siblingController.currentStepForTesting, .welcome)
        let otherCopy = "/Users/tester/Downloads/DevType.app"
        let siblingNotice = loc.s(
            "onboarding.welcome.siblingsAt",
            (otherCopy as NSString).abbreviatingWithTildeInPath
        )
        XCTAssertEqual(siblingController.statusLabelTextForTesting, siblingNotice)
        XCTAssertEqual(siblingController.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(siblingController.utilityButtonForTesting?.title, loc.s("onboarding.showOtherCopy"))
        siblingController.primaryButtonForTesting?.performClick(nil)

        XCTAssertEqual(siblingController.currentStepForTesting, .inputMonitoring)
        XCTAssertFalse(siblingController.anomalyBannerForTesting.isHidden)
        XCTAssertEqual(siblingController.anomalyLabelTextForTesting, siblingNotice)
        XCTAssertEqual(siblingController.anomalyLabelColorForTesting, DevTypeTheme.statusOrange)
        XCTAssertTrue(siblingController.anomalyMoveButtonForTesting.isHidden)
        XCTAssertFalse(siblingController.anomalyRevealButtonForTesting.isHidden)
        siblingController.anomalyRevealButtonForTesting.performClick(nil)
        XCTAssertEqual(revealedURLs, [unpackagedURL, URL(fileURLWithPath: otherCopy)])
    }

    func testRelocationInFlightDisablesInputMonitoringRequests() throws {
        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)
        let source = try makeFakeBundle(at: fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true))

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" }
        )

        var pendingCompletion: ((Result<URL, AppBundleRelocator.RelocationError>) -> Void)?
        var requestedKinds: [PermissionKind] = []
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            requestPermissionHandler: { requestedKinds.append($0) },
            bundleURLProvider: { source },
            bundleInstallStateProvider: { .relocatedAppBundle },
            siblingPathsProvider: { [] },
            bundleRelocator: relocator,
            relocateExecutor: { _, _, completion in
                pendingCompletion = completion
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()
        // Anomalous installs open on Welcome (#475); Continue reaches Step 1 and its banner.
        XCTAssertEqual(controller.currentStepForTesting, .welcome)
        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)

        controller.anomalyMoveButtonForTesting.performClick(nil)
        XCTAssertTrue(controller.isRelocatingBundleForTesting)
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, false)
        XCTAssertEqual(controller.secondaryButtonForTesting?.isEnabled, false)
        XCTAssertEqual(controller.anomalyMoveButtonForTesting.isEnabled, false)
        XCTAssertEqual(controller.anomalyRevealButtonForTesting.isEnabled, false)

        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertTrue(requestedKinds.isEmpty)

        pendingCompletion?(.failure(.noWritableApplicationsDirectory))
        XCTAssertFalse(controller.isRelocatingBundleForTesting)
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
    }
}
