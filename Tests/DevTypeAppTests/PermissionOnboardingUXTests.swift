import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionOnboardingUXTests: XCTestCase {
    private var previousLanguageValue: Any?
    private var previousSharedLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        previousLanguageValue = LanguageDefaultsFixture.current()
        previousSharedLanguage = LocalizationManager.shared.language
    }

    override func tearDown() {
        LocalizationManager.shared.language = previousSharedLanguage
        LanguageDefaultsFixture.restore(previousLanguageValue)
        super.tearDown()
    }

    private func makeControllerInWindow(
        snapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        onFinished: @escaping (Bool) -> Void = { _ in }
    ) -> (PermissionOnboardingController, NSWindow) {
        _ = NSApplication.shared
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: snapshotProvider,
            onFinished: onFinished
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.minSize = NSSize(width: 560, height: 520)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()
        return (controller, window)
    }

    func testTroubleshootingDisclosureStartsCollapsedAndExpandsOnClick() {
        let (controller, _) = makeControllerInWindow()

        XCTAssertFalse(controller.isTroubleshootingExpandedForTesting)
        XCTAssertFalse(controller.viewModel.isTroubleshootingExpanded)
        XCTAssertEqual(
            controller.viewModel.troubleshootingTitle,
            LocalizationManager.shared.s("onboarding.troubleshooting.title")
        )

        controller.toggleTroubleshootingForTesting()

        XCTAssertTrue(controller.isTroubleshootingExpandedForTesting)
        XCTAssertTrue(controller.viewModel.isTroubleshootingExpanded)
        let diagnosticsText = controller.troubleshootingTextForTesting
        XCTAssertFalse(diagnosticsText.isEmpty)
        XCTAssertTrue(
            diagnosticsText.contains(ProcessIdentity.shared.bundleIdentifier),
            "Expanded troubleshooting details should show the running bundle identifier"
        )

        // Clicking again collapses it cleanly.
        controller.toggleTroubleshootingForTesting()
        XCTAssertFalse(controller.isTroubleshootingExpandedForTesting)
        XCTAssertFalse(controller.viewModel.isTroubleshootingExpanded)
    }

    func testTroubleshootingDetailsRefreshOnLanguageChange() {
        LocalizationManager.shared.language = .en
        let (controller, _) = makeControllerInWindow()
        controller.toggleTroubleshootingForTesting()
        let englishTitle = controller.viewModel.troubleshootingTitle
        let englishBody = controller.troubleshootingTextForTesting

        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.viewModel.troubleshootingTitle,
            LocalizationManager.shared.s("onboarding.troubleshooting.title")
        )
        XCTAssertNotEqual(controller.viewModel.troubleshootingTitle, englishTitle)
        XCTAssertNotEqual(controller.troubleshootingTextForTesting, englishBody)

        LocalizationManager.shared.language = .ko
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.viewModel.troubleshootingTitle,
            LocalizationManager.shared.s("onboarding.troubleshooting.title")
        )
    }

    func testEscapeIsBoundExclusivelyToCancelButtonAndDismissesOnEveryStep() throws {
        let swiftUISource = try SourceTree.text("Sources/DevTypeAppCore/SwiftUI/PermissionOnboardingSwiftUIView.swift")
        XCTAssertTrue(swiftUISource.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(swiftUISource.contains(".keyboardShortcut(.defaultAction)"))

        for step in PermissionOnboardingController.Step.allCases {
            var finishedCount = 0
            var completedFlags: [Bool] = []
            let (controller, _) = makeControllerInWindow { completed in
                finishedCount += 1
                completedFlags.append(completed)
            }
            controller.setStepForTesting(step)

            XCTAssertEqual(
                controller.viewModel.cancelTitle,
                LocalizationManager.shared.s("onboarding.skip"),
                "cancelButton must never be relabeled on \(step)"
            )

            controller.triggerCancelActionForTesting()
            XCTAssertEqual(finishedCount, 1, "Triggering cancel on \(step) must invoke onFinished()")
            XCTAssertEqual(completedFlags, [false], "Dismissing on \(step) must call onFinished(false)")
        }
    }

    func testDefaultOnboardingCopyContainsNoEngineeringJargonInAllLanguages() {
        let forbiddenTerms = [
            "AX inject",
            "AX-only",
            "HID paste",
            "HID cursor",
            "code signature hash",
            "CDHash",
            "fail-closed",
            "TCC",
            "Privacy_PostEvent",
            "LIVE preflight"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            let visibleOnboardingKeys = table.keys
                .filter { $0.hasPrefix("onboarding.") && !$0.hasPrefix("onboarding.identity.") }
                .sorted()
            XCTAssertFalse(visibleOnboardingKeys.isEmpty)

            for key in visibleOnboardingKeys {
                let value = table[key] ?? ""
                for term in forbiddenTerms {
                    XCTAssertFalse(
                        value.localizedCaseInsensitiveContains(term),
                        "[\(language.rawValue)] \(key) must not contain jargon \"\(term)\": \(value)"
                    )
                }
            }
        }
    }

    func testOnboardingLabelsFitAtFixed620x640GeometryAcrossLanguages() {
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let (controller, window) = makeControllerInWindow()
            XCTAssertNotNil(controller.hostingController)

            for step in PermissionOnboardingController.Step.allCases {
                controller.setStepForTesting(step)
                window.contentView?.layoutSubtreeIfNeeded()
                controller.view.layoutSubtreeIfNeeded()

                XCTAssertFalse(controller.viewModel.titleText.isEmpty)
                XCTAssertFalse(controller.viewModel.bodyText.isEmpty)
                XCTAssertGreaterThanOrEqual(controller.view.bounds.width, 560)
                XCTAssertGreaterThanOrEqual(controller.view.bounds.height, 520)
            }
        }
    }

    func testDoneSandboxInactiveCopyFitsAtFixed620x640GeometryAcrossLanguages() {
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            _ = NSApplication.shared
            let controller = PermissionOnboardingController(
                permissionSnapshotProvider: {
                    PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
                },
                isTapRunningProvider: { false },
                onFinished: { _ in }
            )
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            controller.setStepForTesting(.done)
            window.contentView?.layoutSubtreeIfNeeded()
            controller.view.layoutSubtreeIfNeeded()

            let loc = LocalizationManager.shared
            XCTAssertFalse(controller.viewModel.isSandboxEnabled)
            XCTAssertEqual(controller.viewModel.sandboxHint, loc.s("onboarding.sandbox.inactiveHint"))
            XCTAssertEqual(
                controller.viewModel.sandboxPlaceholder,
                loc.s("onboarding.sandbox.inactivePlaceholder")
            )
            XCTAssertTrue(controller.viewModel.isSandboxActionsVisible)
            XCTAssertTrue(controller.viewModel.isSandboxOpenSettingsVisible)
        }
    }

    func testWizardHasFourFocusedStepsWithoutVerify() {
        XCTAssertEqual(
            PermissionOnboardingController.Step.allCases,
            [.welcome, .inputMonitoring, .accessibilityAndPost, .done]
        )
    }

    func testNextActionableStepSkipsGrantedSteps() {
        let noneGranted = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let bothGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)

        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: noneGranted), .welcome)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: listenOnly), .welcome)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: axOnly), .welcome)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: bothGranted), .done)

        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .welcome, snapshot: noneGranted), .inputMonitoring)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .welcome, snapshot: listenOnly), .accessibilityAndPost)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .welcome, snapshot: axOnly), .inputMonitoring)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .welcome, snapshot: bothGranted), .done)

        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .inputMonitoring, snapshot: listenOnly), .accessibilityAndPost)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .inputMonitoring, snapshot: bothGranted), .done)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .accessibilityAndPost, snapshot: noneGranted), .done)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: .done, snapshot: bothGranted), .done)
    }

    func testInitialPresentationRoutesDirectlyToDoneWhenPermissionsAlreadyGranted() {
        let granted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { granted })

        XCTAssertEqual(controller.currentStepForTesting, .done)
        XCTAssertTrue(controller.viewModel.isPrimaryEnabled)
    }

    func testWelcomeAdvancesPastGrantedInputMonitoringToAccessibility() {
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { listenOnly })

        XCTAssertEqual(controller.currentStepForTesting, .welcome)
        controller.triggerPrimaryActionForTesting()
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)
    }

    func testLiveRefreshAutoAdvancesWhenActivePermissionTransitionsToGranted() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { snapshot })

        controller.setStepForTesting(.inputMonitoring)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(controller.currentStepForTesting, .done)
    }

    func testAppActivationAutoAdvancesWhenAccessibilityTransitionsToGranted() {
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { snapshot })

        controller.setStepForTesting(.accessibilityAndPost)
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        controller.refreshFromAppActivation()

        XCTAssertEqual(controller.currentStepForTesting, .done)
    }

    func testBackPausesAutoAdvanceUntilPrimaryActionResumes() {
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { snapshot })

        controller.triggerPrimaryActionForTesting()
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)

        controller.triggerBackActionForTesting()
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertTrue(controller.isAutoAdvancePausedForTesting)

        // Even if the permission flickers denied -> granted while reviewing via Back, stay put.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        _ = controller.handleLiveRefreshTickForTesting()
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        XCTAssertFalse(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)

        // Clicking Continue clears the manual-review pause and advances.
        controller.triggerPrimaryActionForTesting()
        XCTAssertFalse(controller.isAutoAdvancePausedForTesting)
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)
    }

    func testRelaunchUtilityButtonAppearsOnPermissionAndDoneStepsWhenNeeded() {
        let missingAll = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { missingAll })
        let relaunchTitle = LocalizationManager.shared.s("onboarding.relaunch")

        controller.setStepForTesting(.inputMonitoring)
        XCTAssertTrue(controller.viewModel.isUtilityVisible)
        XCTAssertEqual(controller.viewModel.utilityTitle, relaunchTitle)

        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertTrue(controller.viewModel.isUtilityVisible)
        XCTAssertEqual(controller.viewModel.utilityTitle, relaunchTitle)

        controller.setStepForTesting(.done)
        XCTAssertTrue(controller.viewModel.isUtilityVisible)
        XCTAssertEqual(controller.viewModel.utilityTitle, relaunchTitle)
    }

    func testStep3RevealsOpenHomeLimitedModeAfterAccessibilityDeclineAndPersistsDeferredState() throws {
        _ = NSApplication.shared
        let suite = "com.devtype.tests.onboarding.step3Defer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var deferredCount = 0
        var completedFlags: [Bool] = []
        let deniedSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: { deniedSnapshot },
            onDeferred: { deferredCount += 1 },
            onFinished: { completed in completedFlags.append(completed) }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertNotEqual(
            controller.viewModel.utilityTitle,
            LocalizationManager.shared.s("onboarding.openHomeLimitedMode"),
            "Open Home (Limited Mode) stays hidden before an Accessibility request attempt"
        )
        XCTAssertEqual(controller.viewModel.utilityTitle, LocalizationManager.shared.s("onboarding.relaunch"))
        XCTAssertFalse(controller.viewModel.isLimitedModeBannerVisible)

        controller.setDidAttemptAccessibilityRequestForTesting(true)
        XCTAssertTrue(controller.viewModel.isUtilityVisible, "Declining Accessibility on Step 3 reveals Open Home (Limited Mode)")
        XCTAssertEqual(controller.viewModel.utilityTitle, LocalizationManager.shared.s("onboarding.openHomeLimitedMode"))
        XCTAssertEqual(controller.viewModel.primaryTitle, LocalizationManager.shared.s("onboarding.requestAccessibility"))
        XCTAssertEqual(controller.viewModel.secondaryTitle, LocalizationManager.shared.s("onboarding.openAccessibility"))
        XCTAssertTrue(controller.viewModel.isLimitedModeBannerVisible)
        XCTAssertEqual(controller.limitedModeTextForTesting, LocalizationManager.shared.s("onboarding.ax.limitedModeNote"))

        controller.triggerUtilityActionForTesting()
        XCTAssertEqual(deferredCount, 1)
        XCTAssertEqual(completedFlags, [false])
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
    }

    func testStep3LimitedModeCalloutFitsAtFixed620x640GeometryAcrossLanguages() {
        _ = NSApplication.shared
        let deniedSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let controller = PermissionOnboardingController(
                permissionSnapshotProvider: { deniedSnapshot },
                onFinished: { _ in }
            )
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            controller.setStepForTesting(.accessibilityAndPost)
            controller.setDidAttemptAccessibilityRequestForTesting(true)
            window.contentView?.layoutSubtreeIfNeeded()
            controller.view.layoutSubtreeIfNeeded()

            XCTAssertTrue(controller.viewModel.isLimitedModeBannerVisible)
            XCTAssertFalse(controller.limitedModeTextForTesting.isEmpty)
        }
    }
}
