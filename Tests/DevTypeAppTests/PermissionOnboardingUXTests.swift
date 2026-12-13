import AppKit
import ExpanderEngine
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

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func makeControllerInWindow(
        snapshotProvider: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        isTapRunningProvider: @escaping () -> Bool = { false },
        relaunchHandler: (() -> Bool)? = nil,
        onFinished: @escaping (Bool) -> Void = { _ in }
    ) -> (PermissionOnboardingController, NSWindow) {
        _ = NSApplication.shared
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: snapshotProvider,
            isTapRunningProvider: isTapRunningProvider,
            relaunchHandler: relaunchHandler,
            onFinished: onFinished
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()
        return (controller, window)
    }

    func testTroubleshootingDisclosureStartsCollapsedAndExpandsOnClick() {
        let (controller, _) = makeControllerInWindow()

        XCTAssertFalse(controller.isTroubleshootingExpandedForTesting)
        XCTAssertTrue(controller.troubleshootingBlockForTesting.isHidden)
        XCTAssertEqual(
            controller.troubleshootingToggleButtonForTesting.title,
            LocalizationManager.shared.s("onboarding.troubleshooting.title")
        )

        controller.troubleshootingToggleButtonForTesting.performClick(nil)

        XCTAssertTrue(controller.isTroubleshootingExpandedForTesting)
        XCTAssertFalse(controller.troubleshootingBlockForTesting.isHidden)
        let diagnosticsText = controller.troubleshootingTextForTesting
        XCTAssertFalse(diagnosticsText.isEmpty)
        XCTAssertTrue(
            diagnosticsText.contains(ProcessIdentity.shared.bundleIdentifier),
            "Expanded troubleshooting details should show the running bundle identifier"
        )

        // Clicking again collapses it cleanly.
        controller.troubleshootingToggleButtonForTesting.performClick(nil)
        XCTAssertFalse(controller.isTroubleshootingExpandedForTesting)
        XCTAssertTrue(controller.troubleshootingBlockForTesting.isHidden)
    }

    func testTroubleshootingDetailsRefreshOnLanguageChange() {
        LocalizationManager.shared.language = .en
        let (controller, _) = makeControllerInWindow()
        controller.troubleshootingToggleButtonForTesting.performClick(nil)
        let englishTitle = controller.troubleshootingToggleButtonForTesting.title
        let englishBody = controller.troubleshootingTextForTesting

        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.troubleshootingToggleButtonForTesting.title,
            LocalizationManager.shared.s("onboarding.troubleshooting.title")
        )
        XCTAssertNotEqual(controller.troubleshootingToggleButtonForTesting.title, englishTitle)
        XCTAssertNotEqual(controller.troubleshootingTextForTesting, englishBody)

        LocalizationManager.shared.language = .ko
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.troubleshootingToggleButtonForTesting.title,
            LocalizationManager.shared.s("onboarding.troubleshooting.title")
        )
    }

    func testEscapeIsBoundExclusivelyToCancelButtonAndDismissesOnEveryStep() {
        for step in PermissionOnboardingController.Step.allCases {
            var finishedCount = 0
            var completedFlags: [Bool] = []
            let (controller, _) = makeControllerInWindow { completed in
                finishedCount += 1
                completedFlags.append(completed)
            }
            controller.setStepForTesting(step)

            let cancel = controller.cancelButtonForTesting
            XCTAssertFalse(cancel.isHidden, "cancelButton must stay visible on \(step)")
            XCTAssertEqual(cancel.keyEquivalent, "\u{1b}", "Escape must stay bound to cancelButton on \(step)")
            XCTAssertEqual(
                cancel.title,
                LocalizationManager.shared.s("onboarding.skip"),
                "cancelButton must never be relabeled on \(step)"
            )
            XCTAssertEqual(controller.relaunchButtonForTesting?.keyEquivalent, "", "relaunchButton must have empty keyEquivalent on \(step)")
            XCTAssertEqual(controller.limitedModeButtonForTesting?.keyEquivalent, "", "limitedModeButton must have empty keyEquivalent on \(step)")
            XCTAssertEqual(controller.secondaryButtonForTesting?.keyEquivalent, "", "secondaryButton must have empty keyEquivalent on \(step)")
            XCTAssertEqual(controller.backButtonForTesting?.keyEquivalent, "", "backButton must have empty keyEquivalent on \(step)")
            XCTAssertEqual(controller.primaryButtonForTesting?.keyEquivalent, "\r", "primaryButton must keep Return on \(step)")

            cancel.performClick(nil)
            XCTAssertEqual(finishedCount, 1, "Triggering cancelButton on \(step) must invoke onFinished()")
            // Escape skips setup; it must never report onboarding as completed (PR #38's flag).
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

            for step in PermissionOnboardingController.Step.allCases {
                controller.setStepForTesting(step)
                window.contentView?.layoutSubtreeIfNeeded()
                controller.view.layoutSubtreeIfNeeded()

                let visibleLabels = descendants(of: controller.view)
                    .compactMap { $0 as? NSTextField }
                    .filter { !$0.isHidden && !$0.stringValue.isEmpty && !$0.isEditable }

                XCTAssertFalse(visibleLabels.isEmpty)
                for label in visibleLabels where label.cell?.wraps == true {
                    let width = max(1, label.bounds.width)
                    let required = ceil(label.attributedStringValue.boundingRect(
                        with: NSSize(width: width, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading]
                    ).height)
                    let cellDecoration = (label.font?.pointSize ?? 11) + 4
                    XCTAssertGreaterThanOrEqual(
                        label.bounds.height + cellDecoration,
                        required,
                        "[\(language.rawValue)] step \(step) label clipped (width=\(width), height=\(label.bounds.height), required=\(required)): \(label.stringValue)"
                    )
                }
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
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            controller.setStepForTesting(.done)
            window.contentView?.layoutSubtreeIfNeeded()
            controller.view.layoutSubtreeIfNeeded()

            let loc = LocalizationManager.shared
            XCTAssertFalse(controller.sandboxFieldForTesting.isEnabled)
            XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.inactiveHint"))
            XCTAssertEqual(
                controller.sandboxFieldForTesting.placeholderString,
                loc.s("onboarding.sandbox.inactivePlaceholder")
            )
            XCTAssertFalse(controller.sandboxActionsStackForTesting.isHidden)
            XCTAssertFalse(controller.sandboxTestExpansionButtonForTesting.isHidden)
            XCTAssertFalse(controller.sandboxOpenSettingsButtonForTesting.isHidden)

            let visibleLabels = descendants(of: controller.view)
                .compactMap { $0 as? NSTextField }
                .filter { !$0.isHidden && !$0.stringValue.isEmpty && !$0.isEditable }

            for label in visibleLabels where label.cell?.wraps == true {
                let width = max(1, label.bounds.width)
                let required = ceil(label.attributedStringValue.boundingRect(
                    with: NSSize(width: width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                ).height)
                let cellDecoration = (label.font?.pointSize ?? 11) + 4
                XCTAssertGreaterThanOrEqual(
                    label.bounds.height + cellDecoration,
                    required,
                    "[\(language.rawValue)] inactive Done sandbox label clipped (width=\(width), height=\(label.bounds.height), required=\(required)): \(label.stringValue)"
                )
            }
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
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
    }

    func testWelcomeAdvancesPastGrantedInputMonitoringToAccessibility() {
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { listenOnly })

        XCTAssertEqual(controller.currentStepForTesting, .welcome)
        controller.primaryButtonForTesting?.performClick(nil)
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

        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)

        controller.backButtonForTesting?.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertTrue(controller.isAutoAdvancePausedForTesting)

        // Even if the permission flickers denied -> granted while reviewing via Back, stay put.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        _ = controller.handleLiveRefreshTickForTesting()
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        XCTAssertFalse(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)

        // Clicking Continue clears the manual-review pause and advances.
        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertFalse(controller.isAutoAdvancePausedForTesting)
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)
    }

    func testRelaunchUtilityButtonAppearsOnPermissionAndDoneStepsWhenNeeded() {
        let missingAll = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var relaunchCalls = 0
        let (controller, _) = makeControllerInWindow(
            snapshotProvider: { missingAll },
            relaunchHandler: {
                relaunchCalls += 1
                return true
            }
        )
        let relaunchTitle = LocalizationManager.shared.s("onboarding.relaunch")

        controller.setStepForTesting(.welcome)
        XCTAssertEqual(controller.recoveryRowForTesting?.isHidden, true)
        XCTAssertEqual(controller.relaunchButtonForTesting?.isHidden, true)
        XCTAssertEqual(controller.limitedModeButtonForTesting?.isHidden, true)

        controller.setStepForTesting(.inputMonitoring)
        XCTAssertEqual(controller.recoveryRowForTesting?.isHidden, false)
        XCTAssertEqual(controller.relaunchButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.relaunchButtonForTesting?.title, relaunchTitle)
        controller.relaunchButtonForTesting?.performClick(nil)
        XCTAssertEqual(relaunchCalls, 1)

        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertEqual(controller.recoveryRowForTesting?.isHidden, false)
        XCTAssertEqual(controller.relaunchButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.relaunchButtonForTesting?.title, relaunchTitle)
        controller.relaunchButtonForTesting?.performClick(nil)
        XCTAssertEqual(relaunchCalls, 2)

        controller.setStepForTesting(.done)
        XCTAssertEqual(controller.recoveryRowForTesting?.isHidden, false)
        XCTAssertEqual(controller.relaunchButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.relaunchButtonForTesting?.title, relaunchTitle)
        controller.relaunchButtonForTesting?.performClick(nil)
        XCTAssertEqual(relaunchCalls, 3)

        let allGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        let (readyController, _) = makeControllerInWindow(
            snapshotProvider: { allGranted },
            isTapRunningProvider: { true }
        )
        readyController.setStepForTesting(.done)
        XCTAssertEqual(readyController.recoveryRowForTesting?.isHidden, true)
        XCTAssertEqual(readyController.relaunchButtonForTesting?.isHidden, true)
        XCTAssertEqual(readyController.limitedModeButtonForTesting?.isHidden, true)
    }

    func testStep3RevealsOpenHomeLimitedModeAfterAccessibilityDeclineAndPersistsDeferredState() throws {
        _ = NSApplication.shared
        let suite = "com.devtype.tests.onboarding.step3Defer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var deferredCount = 0
        var relaunchCount = 0
        var completedFlags: [Bool] = []
        let deniedSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: { deniedSnapshot },
            relaunchHandler: {
                relaunchCount += 1
                return true
            },
            onDeferred: { deferredCount += 1 },
            onFinished: { completed in completedFlags.append(completed) }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        controller.setStepForTesting(.accessibilityAndPost)
        let relaunchButton = try XCTUnwrap(controller.relaunchButtonForTesting)
        let limitedModeButton = try XCTUnwrap(controller.limitedModeButtonForTesting)
        let recoveryRow = try XCTUnwrap(controller.recoveryRowForTesting)

        XCTAssertFalse(recoveryRow.isHidden)
        XCTAssertFalse(relaunchButton.isHidden)
        XCTAssertEqual(relaunchButton.title, LocalizationManager.shared.s("onboarding.relaunch"))
        XCTAssertTrue(
            limitedModeButton.isHidden,
            "Open Home (Limited Mode) stays hidden before an Accessibility request attempt"
        )
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)

        controller.setDidAttemptAccessibilityRequestForTesting(true)
        XCTAssertFalse(recoveryRow.isHidden)
        XCTAssertFalse(
            relaunchButton.isHidden,
            "Relaunch DevType must remain visible alongside Open Home (Limited Mode) on Step 3"
        )
        XCTAssertEqual(relaunchButton.title, LocalizationManager.shared.s("onboarding.relaunch"))
        XCTAssertTrue(relaunchButton.keyEquivalent.isEmpty)
        XCTAssertFalse(limitedModeButton.isHidden, "Declining Accessibility on Step 3 reveals Open Home (Limited Mode)")
        XCTAssertEqual(limitedModeButton.title, LocalizationManager.shared.s("onboarding.openHomeLimitedMode"))
        XCTAssertTrue(limitedModeButton.keyEquivalent.isEmpty, "limitedModeButton must keep an empty keyEquivalent")
        XCTAssertEqual(controller.primaryButtonForTesting?.title, LocalizationManager.shared.s("onboarding.requestAccessibility"))
        XCTAssertEqual(controller.secondaryButtonForTesting?.title, LocalizationManager.shared.s("onboarding.openAccessibility"))
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(controller.limitedModeTextForTesting, LocalizationManager.shared.s("onboarding.ax.limitedModeNote"))

        // Clicking Relaunch DevType invokes relaunch without deferring onboarding.
        relaunchButton.performClick(nil)
        XCTAssertEqual(relaunchCount, 1)
        XCTAssertEqual(deferredCount, 0)
        XCTAssertEqual(completedFlags, [])

        // Clicking Open Home (Limited Mode) defers onboarding without invoking relaunch.
        limitedModeButton.performClick(nil)
        XCTAssertEqual(relaunchCount, 1)
        XCTAssertEqual(deferredCount, 1)
        XCTAssertEqual(completedFlags, [false])
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
    }

    func testStepActionModelResolvesEveryStepAndPermissionStateDeterministically() {
        let noneGranted = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let listenAndAX = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        let allGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

        // Step 1: Welcome always hides the recovery row and Back button.
        for snapshot in [noneGranted, listenOnly, axOnly, allGranted] {
            let model = OnboardingStepActionModel.resolve(
                step: .welcome,
                snapshot: snapshot,
                isTapRunning: false,
                didAttemptInputMonitoringRequest: true,
                didAttemptAccessibilityRequest: true,
                requestInFlight: true,
                cdHashLoadFinished: false
            )
            XCTAssertFalse(model.showsBack)
            XCTAssertEqual(
                model.primary,
                OnboardingFooterButtonModel(titleKey: "onboarding.continue", action: .advance, isEnabled: true)
            )
            XCTAssertNil(model.secondary)
            XCTAssertNil(model.relaunch)
            XCTAssertNil(model.limitedMode)
            XCTAssertNil(model.trailingRecovery)
            XCTAssertFalse(model.showsRecoveryRow)
            XCTAssertFalse(model.showsLimitedModeBanner)
        }

        // Step 2: Input Monitoring
        let imInitial = OnboardingStepActionModel.resolve(
            step: .inputMonitoring,
            snapshot: noneGranted,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: false,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertTrue(imInitial.showsBack)
        XCTAssertEqual(
            imInitial.primary,
            OnboardingFooterButtonModel(titleKey: "onboarding.request", action: .requestInputMonitoring, isEnabled: true)
        )
        XCTAssertEqual(
            imInitial.secondary,
            OnboardingFooterButtonModel(titleKey: "onboarding.openSettings", action: .openSettings(.inputMonitoring), isEnabled: true)
        )
        XCTAssertEqual(
            imInitial.relaunch,
            OnboardingFooterButtonModel(titleKey: "onboarding.relaunch", action: .relaunchApp, isEnabled: true)
        )
        XCTAssertTrue(imInitial.showsRecoveryRow)

        let imAttemptedInFlight = OnboardingStepActionModel.resolve(
            step: .inputMonitoring,
            snapshot: noneGranted,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: true,
            didAttemptAccessibilityRequest: false,
            requestInFlight: true,
            cdHashLoadFinished: true
        )
        XCTAssertEqual(
            imAttemptedInFlight.primary,
            OnboardingFooterButtonModel(titleKey: "onboarding.continueWithoutListen", action: .advance, isEnabled: false)
        )
        XCTAssertEqual(imAttemptedInFlight.relaunch?.action, .relaunchApp)

        let imGranted = OnboardingStepActionModel.resolve(
            step: .inputMonitoring,
            snapshot: listenOnly,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: false,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertEqual(
            imGranted.primary,
            OnboardingFooterButtonModel(titleKey: "onboarding.continue", action: .advance, isEnabled: true)
        )
        XCTAssertNil(imGranted.relaunch)
        XCTAssertFalse(imGranted.showsRecoveryRow)

        // Step 3: Accessibility & Post Events
        let axBeforeAttempt = OnboardingStepActionModel.resolve(
            step: .accessibilityAndPost,
            snapshot: noneGranted,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: false,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertTrue(axBeforeAttempt.showsBack)
        XCTAssertEqual(
            axBeforeAttempt.primary,
            OnboardingFooterButtonModel(titleKey: "onboarding.requestAccessibility", action: .requestAccessibility, isEnabled: true)
        )
        XCTAssertEqual(
            axBeforeAttempt.secondary,
            OnboardingFooterButtonModel(titleKey: "onboarding.openAccessibility", action: .openSettings(.accessibility), isEnabled: true)
        )
        XCTAssertEqual(
            axBeforeAttempt.relaunch,
            OnboardingFooterButtonModel(titleKey: "onboarding.relaunch", action: .relaunchApp, isEnabled: true)
        )
        XCTAssertNil(axBeforeAttempt.limitedMode)
        XCTAssertFalse(axBeforeAttempt.showsLimitedModeBanner)
        XCTAssertTrue(axBeforeAttempt.showsRecoveryRow)

        let axAfterDecline = OnboardingStepActionModel.resolve(
            step: .accessibilityAndPost,
            snapshot: noneGranted,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: true,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertEqual(
            axAfterDecline.relaunch,
            OnboardingFooterButtonModel(titleKey: "onboarding.relaunch", action: .relaunchApp, isEnabled: true)
        )
        XCTAssertEqual(
            axAfterDecline.limitedMode,
            OnboardingFooterButtonModel(titleKey: "onboarding.openHomeLimitedMode", action: .openHomeLimitedMode, isEnabled: true)
        )
        XCTAssertEqual(axAfterDecline.trailingRecovery, axAfterDecline.limitedMode)
        XCTAssertTrue(axAfterDecline.showsLimitedModeBanner)
        XCTAssertTrue(axAfterDecline.showsRecoveryRow)

        let axInFlight = OnboardingStepActionModel.resolve(
            step: .accessibilityAndPost,
            snapshot: noneGranted,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: true,
            requestInFlight: true,
            cdHashLoadFinished: true
        )
        XCTAssertFalse(axInFlight.primary.isEnabled)
        XCTAssertEqual(axInFlight.secondary?.isEnabled, false)
        XCTAssertEqual(axInFlight.relaunch?.action, .relaunchApp)
        XCTAssertNil(axInFlight.limitedMode)
        XCTAssertFalse(axInFlight.showsLimitedModeBanner)

        let axWithoutPost = OnboardingStepActionModel.resolve(
            step: .accessibilityAndPost,
            snapshot: axOnly,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: true,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertEqual(
            axWithoutPost.primary,
            OnboardingFooterButtonModel(titleKey: "onboarding.continueAXOnly", action: .advance, isEnabled: true)
        )
        XCTAssertEqual(
            axWithoutPost.secondary,
            OnboardingFooterButtonModel(titleKey: "onboarding.requestPostEvents", action: .requestPostEvents, isEnabled: true)
        )
        XCTAssertEqual(axWithoutPost.relaunch?.action, .relaunchApp)
        XCTAssertNil(axWithoutPost.limitedMode)

        let axAllGranted = OnboardingStepActionModel.resolve(
            step: .accessibilityAndPost,
            snapshot: allGranted,
            isTapRunning: true,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: true,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertEqual(
            axAllGranted.primary,
            OnboardingFooterButtonModel(titleKey: "onboarding.continue", action: .advance, isEnabled: true)
        )
        XCTAssertNil(axAllGranted.relaunch)
        XCTAssertNil(axAllGranted.limitedMode)
        XCTAssertFalse(axAllGranted.showsRecoveryRow)

        // Step 4: Done
        let doneBlocked = OnboardingStepActionModel.resolve(
            step: .done,
            snapshot: noneGranted,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: true,
            requestInFlight: false,
            cdHashLoadFinished: false
        )
        XCTAssertFalse(doneBlocked.showsBack)
        XCTAssertEqual(
            doneBlocked.primary,
            OnboardingFooterButtonModel(titleKey: "onboarding.finish", action: .finish, isEnabled: false)
        )
        XCTAssertEqual(
            doneBlocked.secondary,
            OnboardingFooterButtonModel(titleKey: "onboarding.testExpansion", action: .testExpansion, isEnabled: true)
        )
        XCTAssertEqual(doneBlocked.relaunch?.action, .relaunchApp)
        XCTAssertNil(doneBlocked.trailingRecovery)
        XCTAssertTrue(doneBlocked.showsRecoveryRow)

        let doneTapStopped = OnboardingStepActionModel.resolve(
            step: .done,
            snapshot: listenAndAX,
            isTapRunning: false,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: false,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertTrue(doneTapStopped.primary.isEnabled)
        XCTAssertEqual(doneTapStopped.relaunch?.action, .relaunchApp)
        XCTAssertNil(doneTapStopped.postEventsRecovery)

        let doneMissingPost = OnboardingStepActionModel.resolve(
            step: .done,
            snapshot: listenAndAX,
            isTapRunning: true,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: false,
            requestInFlight: true,
            cdHashLoadFinished: true
        )
        XCTAssertTrue(doneMissingPost.primary.isEnabled)
        XCTAssertNil(doneMissingPost.relaunch)
        XCTAssertEqual(
            doneMissingPost.trailingRecovery,
            OnboardingFooterButtonModel(titleKey: "onboarding.requestPostEvents", action: .requestPostEvents, isEnabled: false)
        )
        XCTAssertTrue(doneMissingPost.showsRecoveryRow)

        let doneFullyReady = OnboardingStepActionModel.resolve(
            step: .done,
            snapshot: allGranted,
            isTapRunning: true,
            didAttemptInputMonitoringRequest: false,
            didAttemptAccessibilityRequest: false,
            requestInFlight: false,
            cdHashLoadFinished: true
        )
        XCTAssertTrue(doneFullyReady.primary.isEnabled)
        XCTAssertNil(doneFullyReady.relaunch)
        XCTAssertNil(doneFullyReady.trailingRecovery)
        XCTAssertFalse(doneFullyReady.showsRecoveryRow)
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
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            controller.setStepForTesting(.accessibilityAndPost)
            controller.setDidAttemptAccessibilityRequestForTesting(true)
            window.contentView?.layoutSubtreeIfNeeded()
            controller.view.layoutSubtreeIfNeeded()

            XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
            XCTAssertEqual(controller.recoveryRowForTesting?.isHidden, false)
            XCTAssertEqual(controller.relaunchButtonForTesting?.isHidden, false)
            XCTAssertEqual(controller.limitedModeButtonForTesting?.isHidden, false)
            if let relaunch = controller.relaunchButtonForTesting,
               let limitedMode = controller.limitedModeButtonForTesting {
                let relaunchFrame = relaunch.convert(relaunch.bounds, to: controller.view)
                let limitedModeFrame = limitedMode.convert(limitedMode.bounds, to: controller.view)
                XCTAssertLessThan(
                    relaunchFrame.maxX,
                    limitedModeFrame.minX,
                    "[\(language.rawValue)] Recovery row buttons must not overlap at 620x640"
                )
                XCTAssertLessThanOrEqual(
                    limitedModeFrame.maxX,
                    controller.view.bounds.width,
                    "[\(language.rawValue)] Open Home (Limited Mode) must fit within 620pt width"
                )
            }
            let visibleLabels = descendants(of: controller.view)
                .compactMap { $0 as? NSTextField }
                .filter { !$0.isHidden && !$0.stringValue.isEmpty && !$0.isEditable }

            for label in visibleLabels where label.cell?.wraps == true {
                let width = max(1, label.bounds.width)
                let required = ceil(label.attributedStringValue.boundingRect(
                    with: NSSize(width: width, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                ).height)
                let cellDecoration = (label.font?.pointSize ?? 11) + 4
                XCTAssertGreaterThanOrEqual(
                    label.bounds.height + cellDecoration,
                    required,
                    "[\(language.rawValue)] Step 3 limited-mode label clipped (width=\(width), height=\(label.bounds.height), required=\(required)): \(label.stringValue)"
                )
            }
        }
    }
}
