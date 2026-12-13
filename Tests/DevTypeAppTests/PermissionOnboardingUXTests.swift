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
        onFinished: @escaping (Bool) -> Void = { _ in }
    ) -> (PermissionOnboardingController, NSWindow) {
        _ = NSApplication.shared
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: snapshotProvider,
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
            XCTAssertEqual(controller.utilityButtonForTesting?.keyEquivalent, "", "utilityButton must have empty keyEquivalent on \(step)")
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
        let (controller, _) = makeControllerInWindow(snapshotProvider: { missingAll })
        let relaunchTitle = LocalizationManager.shared.s("onboarding.relaunch")

        controller.setStepForTesting(.inputMonitoring)
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.utilityButtonForTesting?.title, relaunchTitle)

        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.utilityButtonForTesting?.title, relaunchTitle)

        controller.setStepForTesting(.done)
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.utilityButtonForTesting?.title, relaunchTitle)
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
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        controller.setStepForTesting(.accessibilityAndPost)
        let utility = try XCTUnwrap(controller.utilityButtonForTesting)
        // PR #108 shows Relaunch DevType in the utility slot on Step 3 while Accessibility is
        // missing, so before a request attempt the slot is not empty: it must just not be the
        // limited-mode deferral.
        XCTAssertNotEqual(
            utility.title,
            LocalizationManager.shared.s("onboarding.openHomeLimitedMode"),
            "Open Home (Limited Mode) stays hidden before an Accessibility request attempt"
        )
        XCTAssertEqual(utility.title, LocalizationManager.shared.s("onboarding.relaunch"))
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)

        controller.setDidAttemptAccessibilityRequestForTesting(true)
        XCTAssertFalse(utility.isHidden, "Declining Accessibility on Step 3 reveals Open Home (Limited Mode)")
        XCTAssertEqual(utility.title, LocalizationManager.shared.s("onboarding.openHomeLimitedMode"))
        XCTAssertTrue(utility.keyEquivalent.isEmpty, "utilityButton must keep an empty keyEquivalent")
        XCTAssertEqual(controller.primaryButtonForTesting?.title, LocalizationManager.shared.s("onboarding.requestAccessibility"))
        XCTAssertEqual(controller.secondaryButtonForTesting?.title, LocalizationManager.shared.s("onboarding.openAccessibility"))
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(controller.limitedModeTextForTesting, LocalizationManager.shared.s("onboarding.ax.limitedModeNote"))

        utility.performClick(nil)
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
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            controller.setStepForTesting(.accessibilityAndPost)
            controller.setDidAttemptAccessibilityRequestForTesting(true)
            window.contentView?.layoutSubtreeIfNeeded()
            controller.view.layoutSubtreeIfNeeded()

            XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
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

    func testWindowShouldCloseInterceptionAndThreeSheetBranches() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let deniedSnapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)

        // Branch 1: Continue Setup & Escape keep Setup open on the current step without deferring.
        do {
            let suite = "com.devtype.tests.onboarding.closeSheet.continue.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            var presentedAlerts: [NSAlert] = []
            var nextResponse: NSApplication.ModalResponse = .alertSecondButtonReturn
            var deferredCount = 0
            var finishedFlags: [Bool] = []

            let controller = PermissionOnboardingController(
                defaults: defaults,
                permissionSnapshotProvider: { deniedSnapshot },
                isTerminatingProvider: { false },
                closeSheetPresenter: { _, alert, completion in
                    presentedAlerts.append(alert)
                    completion(nextResponse)
                },
                onDeferred: { deferredCount += 1 },
                onFinished: { finishedFlags.append($0) }
            )
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.delegate = controller
            controller.setStepForTesting(.inputMonitoring)

            XCTAssertFalse(controller.windowShouldClose(window))
            XCTAssertEqual(presentedAlerts.count, 1)
            let alert = try XCTUnwrap(presentedAlerts.first)
            XCTAssertEqual(alert.messageText, loc.s("onboarding.closeSheet.title"))
            XCTAssertEqual(alert.informativeText, loc.s("onboarding.closeSheet.message"))
            XCTAssertEqual(
                alert.buttons.map(\.title),
                [
                    loc.s("onboarding.openHomeLimitedMode"),
                    loc.s("onboarding.closeSheet.continue"),
                    loc.s("onboarding.closeSheet.closeToMenuBar")
                ]
            )
            XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
            XCTAssertEqual(alert.buttons[2].keyEquivalent, "")
            XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
            XCTAssertEqual(deferredCount, 0)
            XCTAssertTrue(finishedFlags.isEmpty)
            XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))

            // Pressing Escape (cancel response) also keeps Setup open on the same step.
            nextResponse = .cancel
            XCTAssertFalse(controller.windowShouldClose(window))
            XCTAssertEqual(presentedAlerts.count, 2)
            XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
            XCTAssertEqual(deferredCount, 0)
            XCTAssertTrue(finishedFlags.isEmpty)
            XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        }

        // Branch 2: Open Home (Limited Mode) persists deferral, calls onDeferred and onFinished(false).
        do {
            let suite = "com.devtype.tests.onboarding.closeSheet.openHome.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            var deferredCount = 0
            var finishedFlags: [Bool] = []
            let controller = PermissionOnboardingController(
                defaults: defaults,
                permissionSnapshotProvider: { deniedSnapshot },
                isTerminatingProvider: { false },
                closeSheetPresenter: { _, _, completion in
                    completion(.alertFirstButtonReturn)
                },
                onDeferred: { deferredCount += 1 },
                onFinished: { finishedFlags.append($0) }
            )
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.delegate = controller

            XCTAssertFalse(controller.windowShouldClose(window))
            XCTAssertEqual(deferredCount, 1)
            XCTAssertEqual(finishedFlags, [false])
            XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
            XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        }

        // Branch 3: Close to Menu Bar persists deferral and calls onFinished(false) without opening Home.
        do {
            let suite = "com.devtype.tests.onboarding.closeSheet.menuBar.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            var deferredCount = 0
            var finishedFlags: [Bool] = []
            let controller = PermissionOnboardingController(
                defaults: defaults,
                permissionSnapshotProvider: { deniedSnapshot },
                isTerminatingProvider: { false },
                closeSheetPresenter: { _, _, completion in
                    completion(.alertThirdButtonReturn)
                },
                onDeferred: { deferredCount += 1 },
                onFinished: { finishedFlags.append($0) }
            )
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.delegate = controller

            XCTAssertFalse(controller.windowShouldClose(window))
            XCTAssertEqual(deferredCount, 0)
            XCTAssertEqual(finishedFlags, [false])
            XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
            XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        }
    }

    func testWindowShouldCloseBypassesSheetWhenTerminatingDeferredOrCompleted() throws {
        _ = NSApplication.shared
        let deniedSnapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)

        let suite = "com.devtype.tests.onboarding.closeSheet.bypass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var isTerminating = true
        var sheetPresentations = 0
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: { deniedSnapshot },
            isTerminatingProvider: { isTerminating },
            closeSheetPresenter: { _, _, completion in
                sheetPresentations += 1
                completion(.alertSecondButtonReturn)
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.delegate = controller

        // App termination bypasses sheet.
        XCTAssertTrue(controller.windowShouldClose(window))
        XCTAssertEqual(sheetPresentations, 0)

        // Already deferred bypasses sheet.
        isTerminating = false
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        XCTAssertTrue(controller.windowShouldClose(window))
        XCTAssertEqual(sheetPresentations, 0)

        // Completed onboarding bypasses sheet.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "test-hash",
            path: "/Applications/DevType.app",
            defaults: defaults
        )
        XCTAssertTrue(controller.windowShouldClose(window))
        XCTAssertEqual(sheetPresentations, 0)
    }

    func testHomeSetupIncompleteBannerVisibilityAndActions() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        let suite = "com.devtype.tests.home.setupBanner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var resumeCalls = 0
        var recoveryCalls = 0
        let home = HomeViewController(
            defaults: defaults,
            openOnboarding: { resumeCalls += 1 },
            openPermissionRecovery: { recoveryCalls += 1 }
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        home.view.layoutSubtreeIfNeeded()

        let banner = try XCTUnwrap(home.setupIncompleteBannerForTesting)
        let resumeButton = try XCTUnwrap(home.resumeSetupButtonForTesting)
        let recoveryButton = try XCTUnwrap(home.setupBannerRecoveryButtonForTesting)

        // Hidden when onboarding is neither deferred nor completed.
        XCTAssertTrue(banner.isHidden)

        // Visible when deferred and incomplete.
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        home.refresh()
        XCTAssertFalse(banner.isHidden)
        XCTAssertEqual(resumeButton.title, loc.s("home.setupIncomplete.resume"))
        XCTAssertEqual(recoveryButton.title, loc.s("home.setupIncomplete.recovery"))

        resumeButton.performClick(nil)
        recoveryButton.performClick(nil)
        XCTAssertEqual(resumeCalls, 1)
        XCTAssertEqual(recoveryCalls, 1)

        // Hidden once onboarding completes or deferred onboarding promotes.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "test-hash",
            path: "/Applications/DevType.app",
            defaults: defaults
        )
        home.refresh()
        XCTAssertTrue(banner.isHidden)
    }

    func testMenuBarShowsCompleteSetupUntilCompletedAndKeepsSetupWizardInTroubleshooting() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        let suite = "com.devtype.tests.menu.setupItems.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let appDelegate = AppDelegate()
        appDelegate.onboardingDefaults = defaults
        appDelegate.rebuildMenuForTesting()

        let completeSetupItem = try XCTUnwrap(appDelegate.completeSetupMenuItemForTesting)
        let setupWizardItem = try XCTUnwrap(appDelegate.setupWizardMenuItemForTesting)
        let troubleshootingSubmenu = try XCTUnwrap(appDelegate.troubleshootingMenuItemForTesting?.submenu)

        XCTAssertEqual(completeSetupItem.title, loc.s("menu.completeSetup"))
        XCTAssertEqual(completeSetupItem.action, #selector(AppDelegate.openOnboarding(_:)))
        XCTAssertFalse(completeSetupItem.isHidden)

        XCTAssertEqual(setupWizardItem.title, loc.s("menu.setupWizard"))
        XCTAssertEqual(setupWizardItem.action, #selector(AppDelegate.openOnboarding(_:)))
        XCTAssertFalse(setupWizardItem.isHidden)
        XCTAssertTrue(troubleshootingSubmenu.items.contains(setupWizardItem))

        ProcessIdentity.markOnboardingCompleted(
            cdHash: "test-hash",
            path: "/Applications/DevType.app",
            defaults: defaults
        )
        appDelegate.refreshStatusItemUIForTesting()
        XCTAssertTrue(completeSetupItem.isHidden)
        XCTAssertFalse(setupWizardItem.isHidden)
    }

    func testCloseSheetHomeBannerAndMenuStringsExistInAllLanguages() {
        let keys = [
            "onboarding.openHomeLimitedMode",
            "onboarding.closeSheet.title",
            "onboarding.closeSheet.message",
            "onboarding.closeSheet.continue",
            "onboarding.closeSheet.closeToMenuBar",
            "menu.completeSetup",
            "menu.setupWizard",
            "home.setupIncomplete.title",
            "home.setupIncomplete.message",
            "home.setupIncomplete.resume",
            "home.setupIncomplete.recovery"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "[\(language.rawValue)] missing \(key)")
                XCTAssertFalse(table[key]?.isEmpty ?? true, "[\(language.rawValue)] empty value for \(key)")
            }
        }
    }
}
