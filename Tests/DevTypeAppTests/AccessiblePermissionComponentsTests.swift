import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Unit tests covering `ThemedDisclosureButton`, `AccessibleStepProgressBar`,
/// `AutoWrappingLabel`, decorative icon suppression, `AdaptiveButtonBar` adoption, and
/// high-priority VoiceOver announcements across permission onboarding and recovery flows.
@MainActor
final class AccessiblePermissionComponentsTests: XCTestCase {
    private var previousLanguage: AppLanguage = .en

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeRecordingCoordinator(
        onPost: @escaping (String, NSAccessibilityPriorityLevel, Bool) -> Void
    ) -> VoiceOverAnnouncementCoordinator {
        VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: onPost,
            schedule: { _, block in
                block()
                return {}
            }
        )
    }

    private func makeRecoveryController(
        snapshot: PermissionSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        ),
        recommendsRelaunch: Bool = false,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        relaunchHandler: (() -> Bool)? = nil
    ) -> PermissionRecoveryController {
        let status = PermissionCoordinator.Status(
            snapshot: snapshot,
            tapRunning: false,
            recommendsRelaunchForAX: recommendsRelaunch
        )
        return PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
            refreshCoordinatorStatus: { _ in status },
            latestCoordinatorStatusProvider: { status },
            engineStateProvider: {
                PermissionRecoveryController.EngineState(
                    isEnabled: true,
                    isSecureInputActive: false,
                    hasAttemptedTapStart: false
                )
            },
            announcementCoordinator: announcementCoordinator,
            relaunchHandler: relaunchHandler
        )
    }

    private func makeOnboardingController(
        snapshot: PermissionSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        ),
        installState: BundleInstallState = .relocatedAppBundle
    ) -> PermissionOnboardingController {
        PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
            bundleInstallStateProvider: { installState },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
    }

    // MARK: - Requirement 1: ThemedDisclosureButton

    func testThemedDisclosureButtonSynchronizesTitleSymbolTargetAndAccessibilityExpanded() {
        let target = NSView()
        var callbackStates: [Bool] = []
        let button = ThemedDisclosureButton(
            collapsedTitle: { "Show more" },
            expandedTitle: { "Show less" },
            collapsedSymbol: "chevron.right",
            expandedSymbol: "chevron.down",
            targetView: target,
            isExpanded: false,
            onExpandedChanged: { callbackStates.append($0) }
        )

        XCTAssertFalse(button.isExpanded)
        XCTAssertTrue(target.isHidden)
        XCTAssertEqual(button.title, "Show more")
        XCTAssertEqual(button.symbol, "chevron.right")
        XCTAssertFalse(button.isAccessibilityExpanded())

        button.performClick(nil)

        XCTAssertTrue(button.isExpanded)
        XCTAssertFalse(target.isHidden)
        XCTAssertEqual(button.title, "Show less")
        XCTAssertEqual(button.symbol, "chevron.down")
        XCTAssertTrue(button.isAccessibilityExpanded())
        XCTAssertEqual(callbackStates, [true])

        button.performClick(nil)

        XCTAssertFalse(button.isExpanded)
        XCTAssertTrue(target.isHidden)
        XCTAssertEqual(button.title, "Show more")
        XCTAssertEqual(button.symbol, "chevron.right")
        XCTAssertFalse(button.isAccessibilityExpanded())
        XCTAssertEqual(callbackStates, [true, false])
    }

    func testThemedDisclosureButtonSynchronizesAccessibilityExpandedInRecoveryController() throws {
        let controller = makeRecoveryController(recommendsRelaunch: true)
        _ = controller.view

        let toggle = try XCTUnwrap(controller.extendedGuidanceToggleForTesting)
        XCTAssertFalse(toggle.isHidden)
        XCTAssertTrue(controller.isExtendedGuidanceHiddenForTesting)
        XCTAssertFalse(toggle.isAccessibilityExpanded())
        XCTAssertEqual(toggle.title, LocalizationManager.shared.s("recovery.more"))

        toggle.performClick(nil)

        XCTAssertFalse(controller.isExtendedGuidanceHiddenForTesting)
        XCTAssertTrue(toggle.isAccessibilityExpanded())
        XCTAssertEqual(toggle.title, LocalizationManager.shared.s("recovery.less"))

        toggle.performClick(nil)

        XCTAssertTrue(controller.isExtendedGuidanceHiddenForTesting)
        XCTAssertFalse(toggle.isAccessibilityExpanded())
        XCTAssertEqual(toggle.title, LocalizationManager.shared.s("recovery.more"))
    }

    func testThemedDisclosureButtonSynchronizesAccessibilityExpandedInOnboardingController() {
        let controller = makeOnboardingController()
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        let toggle = controller.troubleshootingToggleButtonForTesting
        XCTAssertFalse(controller.isTroubleshootingExpandedForTesting)
        XCTAssertTrue(controller.troubleshootingBlockForTesting.isHidden)
        XCTAssertFalse(toggle.isAccessibilityExpanded())

        toggle.performClick(nil)

        XCTAssertTrue(controller.isTroubleshootingExpandedForTesting)
        XCTAssertFalse(controller.troubleshootingBlockForTesting.isHidden)
        XCTAssertTrue(toggle.isAccessibilityExpanded())

        toggle.performClick(nil)

        XCTAssertFalse(controller.isTroubleshootingExpandedForTesting)
        XCTAssertTrue(controller.troubleshootingBlockForTesting.isHidden)
        XCTAssertFalse(toggle.isAccessibilityExpanded())
    }

    // MARK: - Requirement 2: AccessibleStepProgressBar

    func testAccessibleStepProgressBarHidesSegmentsFromVoiceOverAndDifferentiatesBorders() {
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(textScale: 1.0, increaseContrast: false, differentiateWithoutColor: false)
        )
        let bar = AccessibleStepProgressBar(maxSteps: 4)
        bar.update(activeStepCount: 4, currentStepIndex: 1)

        XCTAssertFalse(bar.isAccessibilityElement())
        XCTAssertEqual(bar.visibleSegmentCount, 4)
        for subview in bar.subviews {
            XCTAssertFalse(subview.isAccessibilityElement())
        }
        for segment in bar.segmentsForTesting {
            XCTAssertFalse(segment.isAccessibilityElement())
        }

        // Completed segments (0, 1) have solid fill with no border; remaining (2, 3) have a distinct border.
        XCTAssertEqual(bar.segmentsForTesting[0].layer?.borderWidth ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(bar.segmentsForTesting[1].layer?.borderWidth ?? -1, 0, accuracy: 0.01)
        XCTAssertGreaterThan(bar.segmentsForTesting[2].layer?.borderWidth ?? 0, 0)
        XCTAssertGreaterThan(bar.segmentsForTesting[3].layer?.borderWidth ?? 0, 0)

        // Differentiate Without Color switches remaining segments to a hollow bordered track.
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(textScale: 1.0, increaseContrast: false, differentiateWithoutColor: true)
        )
        XCTAssertEqual(bar.segmentsForTesting[0].layer?.borderWidth ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(bar.segmentsForTesting[2].layer?.borderWidth ?? 0, 1.0, accuracy: 0.01)
        XCTAssertEqual(bar.segmentsForTesting[2].layer?.backgroundColor?.alpha ?? 1, 0, accuracy: 0.01)
        XCTAssertNotNil(bar.segmentsForTesting[2].layer?.borderColor)

        // Increase Contrast thickens the remaining segment border to 1.5pt.
        ThemeEngine.shared.applySimulatedSnapshot(
            ThemeSnapshot(textScale: 1.0, increaseContrast: true, differentiateWithoutColor: false)
        )
        XCTAssertEqual(bar.segmentsForTesting[0].layer?.borderWidth ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(bar.segmentsForTesting[2].layer?.borderWidth ?? 0, 1.5, accuracy: 0.01)
        XCTAssertEqual(bar.segmentsForTesting[2].layer?.backgroundColor?.alpha ?? 1, 0, accuracy: 0.01)
    }

    func testOnboardingUsesAccessibleStepProgressBarWithHiddenSegments() throws {
        let controller = makeOnboardingController(installState: .relocatedAppBundle)
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        let progressBar = try XCTUnwrap(controller.stepProgressBarForTesting)
        XCTAssertFalse(progressBar.isAccessibilityElement())
        XCTAssertEqual(progressBar.visibleSegmentCount, 4)
        for segment in progressBar.segmentsForTesting {
            XCTAssertFalse(segment.isAccessibilityElement())
        }
    }

    // MARK: - Requirement 3: AutoWrappingLabel

    func testAutoWrappingLabelMatchesRenderedBoundsWithoutLayoutLoopsAtMinimumSizeAndLargeScale() {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let controller = makeRecoveryController(recommendsRelaunch: true)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(PermissionRecoveryWindowLayout.minimumContentSize)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let labels: [AutoWrappingLabel] = [
            controller.summaryLabelForTesting,
            controller.livePreflightLabelForTesting,
            controller.guidanceLabelForTesting
        ]

        for label in labels {
            XCTAssertGreaterThan(label.bounds.width, 0)
            XCTAssertEqual(label.preferredMaxLayoutWidth, label.bounds.width, accuracy: 0.5)
            let countBeforeExtraPass = label.layoutInvalidationCountForTesting
            XCTAssertLessThanOrEqual(countBeforeExtraPass, 3)

            // Repeated layout at the same width must not re-invalidate intrinsic content size.
            label.needsLayout = true
            label.layoutSubtreeIfNeeded()
            XCTAssertEqual(label.layoutInvalidationCountForTesting, countBeforeExtraPass)
        }
    }

    // MARK: - Requirement 4: Hidden Decorative Icons in Onboarding

    func testOnboardingHidesDecorativeLimitedModeAndSandboxCheckIconsFromVoiceOver() throws {
        let controller = makeOnboardingController()
        _ = controller.view

        let limitedIcon = controller.limitedModeIconForTesting
        XCTAssertFalse(limitedIcon.isAccessibilityElement())
        XCTAssertEqual(limitedIcon.cell?.isAccessibilityElement(), false)

        let checkIcon = try XCTUnwrap(controller.sandboxCheckIconForTesting)
        XCTAssertFalse(checkIcon.isAccessibilityElement())
        XCTAssertEqual(checkIcon.cell?.isAccessibilityElement(), false)
    }

    // MARK: - Requirement 5: Announcements and AdaptiveButtonBar in Recovery

    func testRecoveryAnnouncesStillMissingSettleAndRelaunchFailureAtHighPriority() throws {
        var announced: [(String, NSAccessibilityPriorityLevel, Bool)] = []
        let coordinator = makeRecordingCoordinator { message, priority, allowDuringVoiceCapture in
            announced.append((message, priority, allowDuringVoiceCapture))
        }
        let missingSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let controller = makeRecoveryController(
            snapshot: missingSnapshot,
            announcementCoordinator: coordinator,
            relaunchHandler: { false }
        )
        _ = controller.view

        let stillMissingHint = LocalizationManager.shared.s("recovery.stillMissing")
        controller.handleRequestSettleOutcomeForTesting(
            .stillMissing(.accessibility, missingSnapshot),
            logLabel: "Accessibility",
            stillMissingHint: stillMissingHint
        )

        XCTAssertEqual(announced.last?.0, stillMissingHint)
        XCTAssertEqual(announced.last?.1, .high)

        let relaunchButton = try XCTUnwrap(controller.relaunchButtonForTesting)
        relaunchButton.performClick(nil)

        let relaunchFailed = LocalizationManager.shared.s("recovery.relaunchFailed")
        XCTAssertEqual(controller.guidanceTextForTesting, relaunchFailed)
        XCTAssertEqual(announced.last?.0, relaunchFailed)
        XCTAssertEqual(announced.last?.1, .high)
    }

    func testRecoveryActionRowWrapsViaAdaptiveButtonBar() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let controller = makeRecoveryController(recommendsRelaunch: true)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(PermissionRecoveryWindowLayout.minimumContentSize)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let actionRow = try XCTUnwrap(controller.actionRowForTesting)
        XCTAssertEqual(actionRow.arrangedButtons.count, 3)
        XCTAssertTrue(actionRow.isWrapped)
        XCTAssertGreaterThan(actionRow.rowCountForTesting, 1)
    }
}
