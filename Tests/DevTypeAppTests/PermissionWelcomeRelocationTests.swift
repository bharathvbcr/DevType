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

    func testWelcomeShowsOrangeRelocatedWarningAndMoveButtonForRelocatedBundle() throws {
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
}
