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
            let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            let (controller, _) = makeControllerInWindow(
                snapshotProvider: { denied },
                onFinished: { completed in
                    finishedCount += 1
                    completedFlags.append(completed)
                }
            )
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
            XCTAssertEqual(controller.limitedModeActionButtonForTesting.keyEquivalent, "", "limitedModeActionButton must have empty keyEquivalent on \(step)")
            XCTAssertEqual(controller.secondaryButtonForTesting?.keyEquivalent, "", "secondaryButton must have empty keyEquivalent on \(step)")
            XCTAssertEqual(controller.backButtonForTesting?.keyEquivalent, "", "backButton must have empty keyEquivalent on \(step)")
            XCTAssertEqual(controller.primaryButtonForTesting?.keyEquivalent, "\r", "primaryButton must keep Return on \(step)")

            cancel.performClick(nil)
            XCTAssertEqual(finishedCount, 1, "Triggering cancelButton on \(step) must invoke onFinished()")
            // Escape skips setup; it must never report onboarding as completed (PR #38's flag).
            XCTAssertEqual(completedFlags, [false], "Dismissing on \(step) must call onFinished(false)")
        }
    }

    /// Skip beside an enabled Finish would record a complete setup as put off.
    func testEscapeOnACompleteSetupFinishesInsteadOfSkipping() throws {
        _ = NSApplication.shared
        let suite = "com.devtype.tests.onboarding.escapeFinishes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var finished: [Bool] = []
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
            },
            isTapRunningProvider: { true },
            isEngineEnabledProvider: { true },
            onFinished: { finished.append($0) }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        controller.setStepForTesting(.done)
        XCTAssertTrue(controller.cancelButtonForTesting.isHidden)

        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ))
        XCTAssertTrue(controller.view.performKeyEquivalent(with: escape))
        XCTAssertEqual(finished, [true])
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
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

    func testWizardHasThreeFocusedStepsWithoutWelcomeOrVerify() {
        // #475 keeps Welcome in the enum for anomalous installs; a clean /Applications install runs
        // the three focused steps without Welcome or Verify.
        XCTAssertEqual(
            PermissionOnboardingController.Step.allCases,
            [.welcome, .inputMonitoring, .accessibilityAndPost, .done]
        )
        XCTAssertEqual(
            PermissionOnboardingController.activeSteps(bundleInstallState: .installedAtPreferredPath, hasSiblings: false),
            [.inputMonitoring, .accessibilityAndPost, .done]
        )
    }

    func testNextActionableStepSkipsGrantedSteps() {
        let noneGranted = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let bothGranted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)

        // Default (`includeWelcome: true`, anomalous installs) opens on Welcome (#475); the clean
        // install path without Welcome is asserted with `includeWelcome: false` below.
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: noneGranted), .welcome)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: listenOnly), .welcome)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: axOnly), .welcome)
        XCTAssertEqual(PermissionOnboardingController.nextActionableStep(after: nil, snapshot: bothGranted), .done)

        XCTAssertEqual(
            PermissionOnboardingController.nextActionableStep(after: nil, snapshot: noneGranted, includeWelcome: false),
            .inputMonitoring
        )
        XCTAssertEqual(
            PermissionOnboardingController.nextActionableStep(after: nil, snapshot: listenOnly, includeWelcome: false),
            .accessibilityAndPost
        )
        XCTAssertEqual(
            PermissionOnboardingController.nextActionableStep(after: nil, snapshot: axOnly, includeWelcome: false),
            .inputMonitoring
        )
        XCTAssertEqual(
            PermissionOnboardingController.nextActionableStep(after: nil, snapshot: bothGranted, includeWelcome: false),
            .done
        )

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

    func testInitialPresentationSkipsGrantedInputMonitoringToAccessibility() {
        // A clean /Applications install skips Welcome (#475), so presentation lands on the first
        // missing permission step.
        _ = NSApplication.shared
        let listenOnly = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { listenOnly },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)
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
        let utility = try XCTUnwrap(controller.utilityButtonForTesting)
        let limitedModeButton = controller.limitedModeActionButtonForTesting
        // Before an Accessibility request attempt, Relaunch DevType is visible in the footer
        // while the limited-mode banner and its inline action stay hidden.
        XCTAssertFalse(utility.isHidden)
        XCTAssertEqual(utility.title, LocalizationManager.shared.s("onboarding.relaunch"))
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(limitedModeButton.isHidden)

        controller.setDidAttemptAccessibilityRequestForTesting(true)
        XCTAssertFalse(utility.isHidden, "Relaunch DevType must stay visible in the footer after declining Accessibility")
        XCTAssertEqual(utility.title, LocalizationManager.shared.s("onboarding.relaunch"))
        XCTAssertTrue(utility.keyEquivalent.isEmpty, "utilityButton must keep an empty keyEquivalent")
        XCTAssertEqual(controller.primaryButtonForTesting?.title, LocalizationManager.shared.s("onboarding.requestAccessibility"))
        XCTAssertEqual(controller.secondaryButtonForTesting?.title, LocalizationManager.shared.s("onboarding.openAccessibility"))
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(controller.limitedModeTextForTesting, LocalizationManager.shared.s("onboarding.ax.limitedModeNote"))
        XCTAssertFalse(limitedModeButton.isHidden, "Declining Accessibility on Step 3 reveals Open Home (Limited Mode) inside the banner")
        XCTAssertTrue(limitedModeButton.isEnabled)
        XCTAssertEqual(limitedModeButton.title, LocalizationManager.shared.s("onboarding.openHomeLimitedMode"))
        XCTAssertTrue(limitedModeButton.keyEquivalent.isEmpty, "limitedModeActionButton must keep an empty keyEquivalent")

        utility.performClick(nil)
        XCTAssertEqual(relaunchCount, 1, "Clicking utilityButton on Step 3 must invoke relaunchApp()")
        XCTAssertEqual(deferredCount, 0)
        XCTAssertTrue(completedFlags.isEmpty)
        XCTAssertFalse(ProcessIdentity.isOnboardingDeferred(defaults: defaults))

        limitedModeButton.performClick(nil)
        XCTAssertEqual(deferredCount, 1)
        XCTAssertEqual(completedFlags, [false])
        XCTAssertTrue(ProcessIdentity.isOnboardingDeferred(defaults: defaults))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
    }

    func testStep3LimitedModeBannerHidesWhenRequestInFlightOrGrantedAndRefreshesLocalization() throws {
        var snapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let (controller, _) = makeControllerInWindow(snapshotProvider: { snapshot })
        controller.setStepForTesting(.accessibilityAndPost)
        controller.setDidAttemptAccessibilityRequestForTesting(true)

        let utility = try XCTUnwrap(controller.utilityButtonForTesting)
        let limitedModeButton = controller.limitedModeActionButtonForTesting

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            controller.refreshLocalization()
            XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
            XCTAssertFalse(limitedModeButton.isHidden)
            XCTAssertEqual(
                limitedModeButton.title,
                LocalizationManager.shared.s("onboarding.openHomeLimitedMode"),
                "[\(language.rawValue)] refreshLocalization must update limitedModeActionButton title"
            )
            XCTAssertEqual(
                utility.title,
                LocalizationManager.shared.s("onboarding.relaunch"),
                "[\(language.rawValue)] utilityButton must keep Relaunch DevType title"
            )
        }

        // Hide immediately while a new Accessibility request is in flight.
        controller.setRequestInFlightForTesting(true)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(limitedModeButton.isHidden)
        XCTAssertFalse(utility.isHidden)
        XCTAssertEqual(utility.title, LocalizationManager.shared.s("onboarding.relaunch"))

        controller.setRequestInFlightForTesting(false)
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertFalse(limitedModeButton.isHidden)

        // Hide immediately once Accessibility is granted, while keeping Relaunch if Post Events is still missing.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        controller.renderForTesting()
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(limitedModeButton.isHidden)
        XCTAssertFalse(utility.isHidden)
        XCTAssertEqual(utility.title, LocalizationManager.shared.s("onboarding.relaunch"))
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
            XCTAssertFalse(controller.limitedModeActionButtonForTesting.isHidden)
            XCTAssertEqual(
                controller.limitedModeActionButtonForTesting.title,
                LocalizationManager.shared.s("onboarding.openHomeLimitedMode")
            )
            XCTAssertEqual(
                controller.utilityButtonForTesting?.title,
                LocalizationManager.shared.s("onboarding.relaunch")
            )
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

    func testDoneMissingAccessibilityShowsInlineRecoveryHidesTestExpansionAndShowsBack() {
        _ = NSApplication.shared
        let missingAX = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var openedKinds: [PermissionKind] = []
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { missingAX },
            isTapRunningProvider: { false },
            openSettingsHandler: { openedKinds.append($0) },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let loc = LocalizationManager.shared
        XCTAssertFalse(controller.permissionActionBarForTesting.isHidden)
        XCTAssertEqual(controller.permissionActionBarForTesting.targetKind, .accessibility)
        XCTAssertFalse(controller.sandboxRequestPermissionButtonForTesting.isHidden)
        XCTAssertEqual(
            controller.sandboxRequestPermissionButtonForTesting.title,
            loc.s("onboarding.requestAccessibility")
        )
        XCTAssertFalse(controller.sandboxOpenSettingsButtonForTesting.isHidden)
        XCTAssertEqual(
            controller.sandboxOpenSettingsButtonForTesting.title,
            loc.s("onboarding.openAccessibility")
        )
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, false)
        XCTAssertTrue(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, true)
        XCTAssertEqual(
            controller.sandboxHintLabelForTesting.stringValue,
            loc.s("onboarding.sandbox.blockedAXHint")
        )

        let visibleTestExpansionButtons = descendants(of: controller.view)
            .compactMap { $0 as? NSButton }
            .filter { !$0.isHidden && $0.title == loc.s("onboarding.testExpansion") }
        XCTAssertTrue(visibleTestExpansionButtons.isEmpty)

        controller.sandboxOpenSettingsButtonForTesting.performClick(nil)
        XCTAssertEqual(openedKinds, [.accessibility])
    }

    func testDoneInlineRequestAccessibilityIsSingleFlightShowsLimitedModeAndEnablesFinishOnGrant() {
        _ = NSApplication.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var requestedKinds: [PermissionKind] = []
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            requestPermissionHandler: { requestedKinds.append($0) },
            isApplicationActiveProvider: { true },
            requestSettleInterval: 0.02,
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)

        let loc = LocalizationManager.shared
        let requestButton = controller.sandboxRequestPermissionButtonForTesting
        XCTAssertTrue(requestButton.isEnabled)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)

        // Rapid double-click and programmatic re-entry must be single-flight: only one request fires while settling.
        requestButton.performClick(nil)
        requestButton.performClick(nil)
        controller.permissionActionBarForTesting.onRequest?(.accessibility)
        XCTAssertEqual(requestedKinds, [.accessibility])
        XCTAssertTrue(controller.requestInFlightForTesting)
        XCTAssertFalse(requestButton.isEnabled)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)

        // Wait for settle while Accessibility remains denied -> reveals limited-mode deferral.
        let deniedSettled = expectation(description: "Accessibility request settles while denied")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            deniedSettled.fulfill()
        }
        wait(for: [deniedSettled], timeout: 10)

        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertTrue(requestButton.isEnabled)
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(controller.limitedModeTextForTesting, loc.s("onboarding.ax.limitedModeNote"))
        // Limited Mode is offered inside its banner; the footer utility slot stays Relaunch.
        XCTAssertFalse(controller.limitedModeActionButtonForTesting.isHidden)
        XCTAssertEqual(controller.limitedModeActionButtonForTesting.title, loc.s("onboarding.openHomeLimitedMode"))
        XCTAssertEqual(controller.utilityButtonForTesting?.title, loc.s("onboarding.relaunch"))
        XCTAssertTrue(controller.statusLabelTextForTesting.contains(loc.s("onboarding.ax.stillMissing")))
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, false)

        // Second request succeeds before settle -> Finish unlocks and bar pivots to Input Monitoring.
        requestButton.performClick(nil)
        XCTAssertEqual(requestedKinds, [.accessibility, .accessibility])
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)

        let grantedSettled = expectation(description: "Accessibility request settles after grant")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            grantedSettled.fulfill()
        }
        wait(for: [grantedSettled], timeout: 10)

        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(controller.permissionActionBarForTesting.targetKind, .inputMonitoring)
        XCTAssertEqual(requestButton.title, loc.s("onboarding.requestInputMonitoring"))
    }

    func testDoneSingleTestExpansionOwnerAcrossPermissionStates() {
        _ = NSApplication.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        var tapRunning = false
        var requestedKinds: [PermissionKind] = []
        var openedKinds: [PermissionKind] = []

        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { tapRunning },
            isEngineEnabledProvider: { true },
            openSettingsHandler: { openedKinds.append($0) },
            requestPermissionHandler: { requestedKinds.append($0) },
            requestSettleInterval: 0.02,
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)

        let loc = LocalizationManager.shared

        // State 1: canUseAX && !canListenTap -> Request Input Monitoring + Open Settings + 1 Test Expansion in sandbox.
        XCTAssertFalse(controller.permissionActionBarForTesting.isHidden)
        XCTAssertEqual(controller.permissionActionBarForTesting.targetKind, .inputMonitoring)
        XCTAssertEqual(
            controller.sandboxRequestPermissionButtonForTesting.title,
            loc.s("onboarding.requestInputMonitoring")
        )
        XCTAssertEqual(
            controller.sandboxOpenSettingsButtonForTesting.title,
            loc.s("onboarding.openSettings")
        )
        XCTAssertFalse(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, true)
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, false)

        controller.sandboxOpenSettingsButtonForTesting.performClick(nil)
        controller.sandboxRequestPermissionButtonForTesting.performClick(nil)
        XCTAssertEqual(openedKinds, [.inputMonitoring])
        XCTAssertEqual(requestedKinds, [.inputMonitoring])

        // State 2: canUseAX && canListenTap && !tap -> 1 Test Expansion and Post Events in the
        // sandbox + Relaunch in the footer; Request/Open hidden.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        tapRunning = false
        controller.renderForTesting()

        XCTAssertFalse(controller.permissionActionBarForTesting.isHidden)
        XCTAssertFalse(controller.sandboxPostEventsButtonForTesting.isHidden)
        XCTAssertNil(controller.permissionActionBarForTesting.targetKind)
        XCTAssertTrue(controller.sandboxRequestPermissionButtonForTesting.isHidden)
        XCTAssertTrue(controller.sandboxOpenSettingsButtonForTesting.isHidden)
        XCTAssertFalse(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, true)
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.utilityButtonForTesting?.title, loc.s("onboarding.relaunch"))
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, false)

        // State 3: canUseAX && canListenTap && tap -> footer owns the sole Test Expansion button, Back hides.
        tapRunning = true
        controller.renderForTesting()

        XCTAssertTrue(controller.sandboxActionsStackForTesting.isHidden)
        XCTAssertTrue(controller.sandboxPostEventsButtonForTesting.isHidden)
        XCTAssertEqual(controller.utilityButtonForTesting?.title, loc.s("onboarding.requestPostEvents"))
        XCTAssertTrue(controller.sandboxTestExpansionButtonForTesting.isHidden)
        XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.secondaryButtonForTesting?.title, loc.s("onboarding.testExpansion"))
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, true)
    }

    /// The advice is read in System Settings, so it has to name the button as the page titles it.
    func testOpenSettingsHintNamesTheRequestButtonOfItsStep() {
        let missingBoth = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeControllerInWindow(snapshotProvider: { missingBoth })
        let loc = LocalizationManager.shared
        let expected: [(step: PermissionOnboardingController.Step, button: String)] = [
            (.inputMonitoring, "onboarding.request"),
            (.done, "onboarding.requestInputMonitoring")
        ]
        for (step, button) in expected {
            XCTAssertEqual(
                controller.openSettingsHintForTesting(for: .inputMonitoring, snapshot: missingBoth, step: step),
                loc.s("onboarding.hint.inputMonitoring", loc.s(button)),
                "\(step)"
            )
        }
    }

    func testDoneTitleAndActionsFollowTheState() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let granted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        var isEnabled = true
        var resumes = 0
        var requested: [PermissionKind] = []
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { isEnabled && snapshot == granted },
            isEngineEnabledProvider: { isEnabled },
            resumeEngineHandler: {
                resumes += 1
                isEnabled = true
            },
            requestPermissionHandler: { requested.append($0) },
            isApplicationActiveProvider: { true },
            refreshCoordinator: { _ in },
            onFinished: { _ in }
        )
        _ = controller.view
        controller.setStepForTesting(.done)
        defer { controller.viewDidDisappear() }
        XCTAssertEqual(controller.titleTextForTesting, loc.s("onboarding.done.title.blocked"))

        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        controller.renderForTesting()
        XCTAssertEqual(controller.titleTextForTesting, loc.s("onboarding.done.title.partial"))

        // Paused: a relaunch would come back paused, so only Resume helps.
        snapshot = granted
        isEnabled = false
        controller.renderForTesting()
        XCTAssertEqual(controller.titleTextForTesting, loc.s("onboarding.done.title.partial"))
        XCTAssertEqual(controller.statusLabelTextForTesting, loc.s("onboarding.done.summary.paused"))
        XCTAssertEqual(controller.sandboxHintLabelForTesting.stringValue, loc.s("onboarding.sandbox.pausedHint"))
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, true)
        XCTAssertFalse(controller.sandboxResumeButtonForTesting.isHidden)
        controller.sandboxResumeButtonForTesting.performClick(nil)
        XCTAssertEqual(resumes, 1)
        XCTAssertTrue(controller.sandboxResumeButtonForTesting.isHidden)
        XCTAssertEqual(controller.titleTextForTesting, loc.s("onboarding.done.title"))

        // Post Events stays reachable while the footer is busy with Relaunch.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        controller.renderForTesting()
        XCTAssertEqual(controller.titleTextForTesting, loc.s("onboarding.done.title.partial"))
        XCTAssertEqual(controller.utilityButtonForTesting?.title, loc.s("onboarding.relaunch"))
        XCTAssertFalse(controller.sandboxPostEventsButtonForTesting.isHidden)
        controller.sandboxPostEventsButtonForTesting.performClick(nil)
        XCTAssertEqual(requested, [.postEvent])
    }

    func testDoneInlineRecoveryStatesFitAtFixed620x640GeometryAcrossLanguages() {
        defer { AccessibilityDisplayPreferences.textScale = nil }
        let textScales: [Double?] = [nil, 1.25, 1.5]
        let scenarios: [(name: String, snapshot: PermissionSnapshot, tapRunning: Bool, attemptedAX: Bool)] = [
            ("missingAX", PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false), false, false),
            ("missingAXLimitedMode", PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false), false, true),
            ("missingInputMonitoring", PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false), false, false),
            ("tapStopped", PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false), false, false),
            ("paused", PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false), false, false)
        ]

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            // Pairs, not a product: every state and every size in each language is enough.
            for (index, scenario) in scenarios.enumerated() {
                _ = NSApplication.shared
                AccessibilityDisplayPreferences.textScale = textScales[index % textScales.count]
                let controller = PermissionOnboardingController(
                    permissionSnapshotProvider: { scenario.snapshot },
                    isTapRunningProvider: { scenario.tapRunning },
                    isEngineEnabledProvider: { scenario.name != "paused" },
                    onFinished: { _ in }
                )
                let window = NSWindow(contentViewController: controller)
                window.styleMask = [.titled, .closable, .miniaturizable]
                window.setContentSize(NSSize(width: 620, height: 640))
                controller.setStepForTesting(.done)
                if scenario.attemptedAX {
                    controller.setDidAttemptAccessibilityRequestForTesting(true)
                }
                window.contentView?.layoutSubtreeIfNeeded()
                controller.view.layoutSubtreeIfNeeded()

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
                        "[\(language.rawValue)] Done (\(scenario.name)) label clipped (width=\(width), height=\(label.bounds.height), required=\(required)): \(label.stringValue)"
                    )
                }

                let actionButtons = [
                    controller.sandboxRequestPermissionButtonForTesting,
                    controller.sandboxOpenSettingsButtonForTesting,
                    controller.sandboxTestExpansionButtonForTesting,
                    controller.sandboxResumeButtonForTesting,
                    controller.sandboxPostEventsButtonForTesting
                ].filter { !$0.isHidden }
                for button in actionButtons {
                    let frameInRoot = button.convert(button.bounds, to: controller.view)
                    XCTAssertGreaterThanOrEqual(
                        frameInRoot.minX,
                        0,
                        "[\(language.rawValue)] Done (\(scenario.name)) button overflows leading edge: \(button.title)"
                    )
                    XCTAssertLessThanOrEqual(
                        frameInRoot.maxX,
                        controller.view.bounds.width,
                        "[\(language.rawValue)] Done (\(scenario.name)) button overflows trailing edge: \(button.title)"
                    )
                }
            }
        }
    }

    func testDoneLimitedModeKeepsRelaunchVisibleBesideTheBannerAction() {
        _ = NSApplication.shared
        let missingAX = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var relaunchCount = 0
        var deferredCount = 0
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { missingAX },
            isTapRunningProvider: { false },
            relaunchHandler: {
                relaunchCount += 1
                return true
            },
            onDeferred: { deferredCount += 1 },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.setStepForTesting(.done)
        controller.setDidAttemptAccessibilityRequestForTesting(true)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let loc = LocalizationManager.shared
        let banner = controller.limitedModeBannerForTesting
        let limitedModeButton = controller.limitedModeActionButtonForTesting
        XCTAssertFalse(banner.isHidden)
        XCTAssertFalse(limitedModeButton.isHidden)
        XCTAssertEqual(limitedModeButton.title, loc.s("onboarding.openHomeLimitedMode"))
        XCTAssertTrue(limitedModeButton.keyEquivalent.isEmpty)
        XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.utilityButtonForTesting?.title, loc.s("onboarding.relaunch"))

        // The banner action sits fully inside the banner.
        let buttonFrame = limitedModeButton.convert(limitedModeButton.bounds, to: banner)
        XCTAssertTrue(
            banner.bounds.insetBy(dx: -0.5, dy: -0.5).contains(buttonFrame),
            "limited-mode action \(buttonFrame) must fit inside the banner \(banner.bounds)"
        )

        // The footer utility relaunches; it must not defer to Home.
        controller.utilityButtonForTesting?.performClick(nil)
        XCTAssertEqual(relaunchCount, 1)
        XCTAssertEqual(deferredCount, 0)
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

        // Branch 3: Close to Menu Bar persists deferral and calls onFinished(false) without calling onDeferred.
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
            "status.setupIncomplete",
            "status.tooltip.setupIncomplete.generic",
            "status.tooltip.setupIncomplete",
            "home.setupIncomplete.title",
            "home.setupIncomplete.message",
            "home.setupIncomplete.resume",
            "home.setupIncomplete.recovery",
            "home.axOnlyBanner.title",
            "home.axOnlyBanner.message",
            "home.axOnlyBanner.action"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "[\(language.rawValue)] missing \(key)")
                XCTAssertFalse(table[key]?.isEmpty ?? true, "[\(language.rawValue)] empty value for \(key)")
            }
        }
    }

    func testPrepareForPresentationRestartsRetainedSetupAtFirstActionableStep() {
        _ = NSApplication.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            openSettingsHandler: { _ in },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]

        // Dismissed mid-wizard after navigating Back and attempting both permission requests:
        // the step, attempt flags, and Back pause are stale state.
        controller.setStepForTesting(.inputMonitoring)
        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertTrue(controller.didAttemptInputMonitoringRequestForTesting)
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        controller.setStepForTesting(.accessibilityAndPost)
        controller.setDidAttemptAccessibilityRequestForTesting(true)
        controller.backButtonForTesting?.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertTrue(controller.isAutoAdvancePausedForTesting)
        XCTAssertTrue(controller.didAttemptAccessibilityRequestForTesting)

        controller.prepareForPresentation()
        // The test bundle is not a clean /Applications install, so restart lands on Welcome (#475).
        XCTAssertEqual(controller.currentStepForTesting, .welcome)
        XCTAssertFalse(controller.isAutoAdvancePausedForTesting)
        XCTAssertFalse(controller.didAttemptInputMonitoringRequestForTesting)
        XCTAssertFalse(controller.didAttemptAccessibilityRequestForTesting)
        controller.setStepForTesting(.inputMonitoring)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(controller.limitedModeActionButtonForTesting.isHidden)

        // Re-opened after everything was granted elsewhere: start on Done, not the old step.
        controller.setStepForTesting(.inputMonitoring)
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        controller.prepareForPresentation()
        XCTAssertEqual(controller.currentStepForTesting, .done)
    }

    func testCompleteSetupMenuItemHidesWhileSetupIsVisible() throws {
        _ = NSApplication.shared
        let suite = "com.devtype.tests.menu.completeSetupVisible.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let appDelegate = AppDelegate()
        appDelegate.onboardingDefaults = defaults
        appDelegate.rebuildMenuForTesting()
        let completeSetupItem = try XCTUnwrap(appDelegate.completeSetupMenuItemForTesting)
        XCTAssertFalse(completeSetupItem.isHidden)

        let setupWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        setupWindow.isReleasedWhenClosed = false
        appDelegate.onboardingWindowController = NSWindowController(window: setupWindow)
        setupWindow.orderFront(nil)
        defer { setupWindow.orderOut(nil) }
        appDelegate.refreshStatusItemUIForTesting()
        XCTAssertTrue(completeSetupItem.isHidden, "Complete Setup… duplicates the visible Setup window")
        XCTAssertFalse(try XCTUnwrap(appDelegate.setupWizardMenuItemForTesting).isHidden)

        setupWindow.orderOut(nil)
        appDelegate.refreshStatusItemUIForTesting()
        XCTAssertFalse(completeSetupItem.isHidden)
    }

    func testOpenSettingsUnlocksStep2BypassAndSteps3And4LimitedMode() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var openedKinds: [PermissionKind] = []

        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { denied },
            isTapRunningProvider: { false },
            openSettingsHandler: { openedKinds.append($0) },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))

        // Step 2: Open Settings records Input Monitoring attempt, keeps Request primary,
        // and reveals Continue without Input Monitoring inside the secondary banner.
        controller.setStepForTesting(.inputMonitoring)
        XCTAssertFalse(controller.didAttemptInputMonitoringRequestForTesting)
        XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.request"))
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(controller.limitedModeActionButtonForTesting.isHidden)

        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(openedKinds, [.inputMonitoring])
        XCTAssertTrue(controller.didAttemptInputMonitoringRequestForTesting)
        XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.request"))
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(controller.limitedModeTextForTesting, loc.s("onboarding.im.blocked"))
        XCTAssertFalse(controller.limitedModeActionButtonForTesting.isHidden)
        XCTAssertTrue(controller.limitedModeActionButtonForTesting.isEnabled)
        XCTAssertEqual(
            controller.limitedModeActionButtonForTesting.title,
            loc.s("onboarding.continueWithoutListen")
        )
        XCTAssertTrue(controller.limitedModeActionButtonForTesting.keyEquivalent.isEmpty)

        // Step 3: Open Settings records Accessibility attempt and reveals Limited Mode banner/button.
        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertFalse(controller.didAttemptAccessibilityRequestForTesting)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(controller.limitedModeActionButtonForTesting.isHidden)

        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(openedKinds, [.inputMonitoring, .accessibility])
        XCTAssertTrue(controller.didAttemptAccessibilityRequestForTesting)
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertFalse(controller.limitedModeActionButtonForTesting.isHidden)

        // Step 4: fresh controller clicking sandbox Open Settings unlocks Limited Mode as well.
        var step4OpenedKinds: [PermissionKind] = []
        let step4Controller = PermissionOnboardingController(
            permissionSnapshotProvider: { denied },
            isTapRunningProvider: { false },
            openSettingsHandler: { step4OpenedKinds.append($0) },
            onFinished: { _ in }
        )
        let step4Window = NSWindow(contentViewController: step4Controller)
        step4Window.styleMask = [.titled, .closable, .miniaturizable]
        step4Window.setContentSize(NSSize(width: 620, height: 640))
        step4Controller.setStepForTesting(.done)
        XCTAssertTrue(step4Controller.limitedModeBannerForTesting.isHidden)

        step4Controller.sandboxOpenSettingsButtonForTesting.performClick(nil)
        XCTAssertEqual(step4OpenedKinds, [.accessibility])
        XCTAssertTrue(step4Controller.didAttemptAccessibilityRequestForTesting)
        XCTAssertFalse(step4Controller.limitedModeBannerForTesting.isHidden)
        XCTAssertFalse(step4Controller.limitedModeActionButtonForTesting.isHidden)
    }

    func testFailedOpenSettingsDoesNotUnlockStep2BypassOrLimitedMode() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var attemptedURLs: [URL] = []

        // macOS rejects both the modern and the legacy Settings URL.
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { denied },
            isTapRunningProvider: { false },
            settingsDeepLinker: SettingsDeepLinker(openURL: { attemptedURLs.append($0); return false }),
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))

        controller.setStepForTesting(.inputMonitoring)
        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(attemptedURLs.count, 2)
        XCTAssertFalse(controller.didAttemptInputMonitoringRequestForTesting)
        XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.request"))
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(controller.limitedModeActionButtonForTesting.isHidden)

        controller.setStepForTesting(.accessibilityAndPost)
        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(attemptedURLs.count, 4)
        XCTAssertFalse(controller.didAttemptAccessibilityRequestForTesting)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(controller.limitedModeActionButtonForTesting.isHidden)
    }

    func testStep2LeadsWithSettingsAfterADenialAndBannerAdvancesWithoutListening() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var requestedKinds: [PermissionKind] = []
        let suite = "com.devtype.tests.onboarding.bypass.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let companion = PermissionDragCompanionController(
            probe: { denied },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: { denied },
            isTapRunningProvider: { false },
            settingsDeepLinker: SettingsDeepLinker(openURL: { _ in true }),
            requestPermissionHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            isApplicationActiveProvider: { true },
            requestSettleInterval: 0.02,
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        defer { controller.viewDidDisappear() }

        controller.setStepForTesting(.inputMonitoring)
        let primaryButton = try XCTUnwrap(controller.primaryButtonForTesting)
        let secondaryButton = try XCTUnwrap(controller.secondaryButtonForTesting)
        let bypassButton = controller.limitedModeActionButtonForTesting

        XCTAssertEqual(primaryButton.title, loc.s("onboarding.request"))
        XCTAssertEqual(primaryButton.keyEquivalent, "\r")
        XCTAssertTrue(bypassButton.keyEquivalent.isEmpty)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)

        // Clicking Open Settings reveals the transient hint and the secondary bypass banner
        // while keeping Request primary.
        secondaryButton.performClick(nil)
        XCTAssertTrue(controller.didAttemptInputMonitoringRequestForTesting)
        XCTAssertEqual(primaryButton.title, loc.s("onboarding.request"))
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(controller.limitedModeTextForTesting, loc.s("onboarding.im.blocked"))
        XCTAssertFalse(bypassButton.isHidden)
        XCTAssertEqual(bypassButton.title, loc.s("onboarding.continueWithoutListen"))
        XCTAssertTrue(bypassButton.keyEquivalent.isEmpty)
        XCTAssertTrue(controller.statusLabelTextForTesting.contains(
            loc.s("onboarding.hint.inputMonitoring", loc.s("onboarding.request"))
        ))

        // Clicking Request (or pressing Return) after an earlier attempt still invokes
        // requestInputMonitoring() and hides the bypass banner while requestInFlight is true.
        primaryButton.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring])
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertTrue(controller.requestInFlightForTesting)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(bypassButton.isHidden)

        // Once the request settles, the bypass banner returns with the still-missing hint.
        let settleExpectation = expectation(description: "Input Monitoring request settles")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            settleExpectation.fulfill()
        }
        wait(for: [settleExpectation], timeout: 10)
        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertFalse(bypassButton.isHidden)
        XCTAssertTrue(controller.statusLabelTextForTesting.contains(loc.s("onboarding.im.stillMissing")))

        // macOS shows its prompt once, so System Settings now leads and Request comes second.
        XCTAssertEqual(primaryButton.title, loc.s("onboarding.openSettings"))
        XCTAssertEqual(secondaryButton.title, loc.s("onboarding.request"))
        primaryButton.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring], "the main button must open System Settings now")
        secondaryButton.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring, .inputMonitoring])
        controller.presentationCoordinatorForTesting.cancelPendingSettle()
        controller.renderForTesting()

        // Clicking the bypass advances to Step 3 and clears transientHint + drag companion.
        bypassButton.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)
        XCTAssertFalse(controller.statusLabelTextForTesting.contains(loc.s("onboarding.im.stillMissing")))
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertFalse(companion.isVisible)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        guard case .idle = controller.presentationCoordinatorForTesting.state else {
            return XCTFail("bypassing Input Monitoring must reset the shared presentation coordinator to idle")
        }

        // The choice holds for the next visit, and until Input Monitoring is granted.
        XCTAssertTrue(ProcessIdentity.continuedWithoutInputMonitoring(defaults: defaults))
        var snapshot = denied
        let nextLaunch = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
        XCTAssertEqual(nextLaunch.currentStepForTesting, .accessibilityAndPost)
        _ = nextLaunch.view
        nextLaunch.setStepForTesting(.inputMonitoring)
        XCTAssertFalse(nextLaunch.limitedModeActionButtonForTesting.isHidden, "no second refusal needed")
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        nextLaunch.renderForTesting()
        XCTAssertFalse(ProcessIdentity.continuedWithoutInputMonitoring(defaults: defaults))
    }

    func testFinishingOnboardingPersistsAcceptedPosture() throws {
        _ = NSApplication.shared

        let axOnlySuite = "com.devtype.tests.onboarding.finish.axOnly.\(UUID().uuidString)"
        let axOnlyDefaults = try XCTUnwrap(UserDefaults(suiteName: axOnlySuite))
        defer { axOnlyDefaults.removePersistentDomain(forName: axOnlySuite) }

        let axOnlyController = PermissionOnboardingController(
            defaults: axOnlyDefaults,
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
            },
            isTapRunningProvider: { false },
            onFinished: { _ in }
        )
        let axOnlyWindow = NSWindow(contentViewController: axOnlyController)
        axOnlyWindow.styleMask = [.titled, .closable, .miniaturizable]
        axOnlyController.setStepForTesting(.done)
        axOnlyController.primaryButtonForTesting?.performClick(nil)

        XCTAssertEqual(
            ProcessIdentity.onboardingPosture(defaults: axOnlyDefaults),
            .completedAccessibilityOnly
        )

        let fullSuite = "com.devtype.tests.onboarding.finish.full.\(UUID().uuidString)"
        let fullDefaults = try XCTUnwrap(UserDefaults(suiteName: fullSuite))
        defer { fullDefaults.removePersistentDomain(forName: fullSuite) }

        let fullController = PermissionOnboardingController(
            defaults: fullDefaults,
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
            },
            isTapRunningProvider: { true },
            onFinished: { _ in }
        )
        let fullWindow = NSWindow(contentViewController: fullController)
        fullWindow.styleMask = [.titled, .closable, .miniaturizable]
        fullController.setStepForTesting(.done)
        fullController.primaryButtonForTesting?.performClick(nil)

        XCTAssertEqual(
            ProcessIdentity.onboardingPosture(defaults: fullDefaults),
            .completedFull
        )
    }

    func testHomeAccessibilityOnlyBannerVisibilityAndFixPermissionsAction() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        let suite = "com.devtype.tests.home.axOnlyBanner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        var recoveryCalls = 0
        let home = HomeViewController(
            defaults: defaults,
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            openPermissionRecovery: { recoveryCalls += 1 }
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        home.view.layoutSubtreeIfNeeded()

        let setupBanner = try XCTUnwrap(home.setupIncompleteBannerForTesting)
        let axOnlyBanner = try XCTUnwrap(home.accessibilityOnlyBannerForTesting)
        let fixButton = try XCTUnwrap(home.accessibilityOnlyFixPermissionsButtonForTesting)

        // Hidden before onboarding completes.
        XCTAssertTrue(setupBanner.isHidden)
        XCTAssertTrue(axOnlyBanner.isHidden)

        // Deferred onboarding shows setupIncompleteBanner only.
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        home.refresh()
        XCTAssertFalse(setupBanner.isHidden)
        XCTAssertTrue(axOnlyBanner.isHidden)

        // Completed Accessibility-only with missing Input Monitoring shows inline AX-only banner.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "test-hash",
            path: "/Applications/DevType.app",
            posture: .completedAccessibilityOnly,
            defaults: defaults
        )
        home.refresh()
        XCTAssertTrue(setupBanner.isHidden)
        XCTAssertFalse(axOnlyBanner.isHidden)
        XCTAssertEqual(fixButton.title, loc.s("home.axOnlyBanner.action"))

        fixButton.performClick(nil)
        XCTAssertEqual(recoveryCalls, 1)

        // Once Input Monitoring is granted, the inline AX-only banner hides.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        home.refresh()
        XCTAssertTrue(axOnlyBanner.isHidden)

        // Full completion posture does not show the AX-only banner.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "test-hash",
            path: "/Applications/DevType.app",
            posture: .completedFull,
            defaults: defaults
        )
        home.refresh()
        XCTAssertTrue(axOnlyBanner.isHidden)
    }

    func testCleanApplicationsInstallSkipsWelcomeWithThreeStepIndicatorAndHiddenBackButton() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let missingAll = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)

        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { missingAll },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.renderForTesting()

        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertEqual(controller.stepIndicatorTextForTesting, loc.s("onboarding.step", 1, 3))
        XCTAssertEqual(controller.visibleProgressSegmentCountForTesting, 3)
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, true)

        // Back on the first active step cannot step back into the skipped Welcome screen.
        controller.backButtonForTesting?.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)

        // Advancing to Accessibility shows Step 2 of 3 and reveals Back to Input Monitoring.
        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertEqual(controller.stepIndicatorTextForTesting, loc.s("onboarding.step", 2, 3))
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, false)
        controller.backButtonForTesting?.performClick(nil)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        XCTAssertEqual(controller.backButtonForTesting?.isHidden, true)
    }

    func testAnomalousInstallsKeepWelcomeStepWithFourStepIndicator() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let missingAll = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)

        let cases: [(BundleInstallState, [String], String)] = [
            (.relocatedAppBundle, [], "relocated"),
            (.unpackaged, [], "unpackaged"),
            (.installedAtPreferredPath, ["/Users/tester/Downloads/DevType.app"], "siblings")
        ]

        for (installState, siblings, label) in cases {
            let controller = PermissionOnboardingController(
                permissionSnapshotProvider: { missingAll },
                bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
                bundleInstallStateProvider: { installState },
                siblingPathsProvider: { siblings },
                onFinished: { _ in }
            )
            let window = NSWindow(contentViewController: controller)
            window.setContentSize(NSSize(width: 620, height: 640))
            controller.renderForTesting()

            XCTAssertEqual(controller.currentStepForTesting, .welcome, "Expected .welcome for \(label)")
            XCTAssertEqual(
                controller.stepIndicatorTextForTesting,
                loc.s("onboarding.step", 1, 4),
                "Expected 1-of-4 indicator for \(label)"
            )
            XCTAssertEqual(
                controller.visibleProgressSegmentCountForTesting,
                4,
                "Expected 4 progress segments for \(label)"
            )
            XCTAssertEqual(controller.backButtonForTesting?.isHidden, true, "Back hidden on Welcome for \(label)")
        }
    }

    func testDeferredHomePermissionButtonsRouteToSetupInsteadOfRecovery() throws {
        _ = NSApplication.shared
        let pausedKey = ProcessIdentity.userPausedDefaultsKey
        let previousPausedValue = UserDefaults.standard.object(forKey: pausedKey)
        defer {
            if let previousPausedValue {
                UserDefaults.standard.set(previousPausedValue, forKey: pausedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: pausedKey)
            }
        }
        let suite = "com.devtype.tests.home.deferredRouting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-deferred-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let checklistStore = OnboardingChecklistStore(
            defaults: defaults,
            notificationCenter: NotificationCenter()
        )
        let engine = EventTapEngine()
        engine.isEnabled = true

        var onboardingCalls = 0
        var recoveryCalls = 0
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)

        let home = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            defaults: defaults,
            engine: engine,
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            openOnboarding: { onboardingCalls += 1 },
            openPermissionRecovery: { recoveryCalls += 1 }
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        home.view.layoutSubtreeIfNeeded()

        let buttons = descendants(of: home.view).compactMap { $0 as? NSButton }
        let fixPermissionsBtn = try XCTUnwrap(
            buttons.first { $0.action == NSSelectorFromString("statusActionTapped") }
        )
        let enableListeningBtn = try XCTUnwrap(
            buttons.first { $0.action == NSSelectorFromString("scratchpadRecoveryTapped") }
        )
        let milestoneBtn = try XCTUnwrap(
            buttons.first { $0.action == NSSelectorFromString("focusScratchpadMilestoneTapped") }
        )

        fixPermissionsBtn.performClick(nil)
        enableListeningBtn.performClick(nil)
        milestoneBtn.performClick(nil)

        XCTAssertEqual(onboardingCalls, 3)
        XCTAssertEqual(recoveryCalls, 0)

        // Once onboarding is completed, the same Home permission buttons route to Permission Recovery.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "hash-complete",
            path: "/Applications/DevType.app",
            posture: .completedFull,
            defaults: defaults
        )
        home.refresh()

        let postCompleteButtons = descendants(of: home.view).compactMap { $0 as? NSButton }
        let postCompleteMilestoneBtn = try XCTUnwrap(
            postCompleteButtons.first { $0.action == NSSelectorFromString("focusScratchpadMilestoneTapped") }
        )
        fixPermissionsBtn.performClick(nil)
        enableListeningBtn.performClick(nil)
        postCompleteMilestoneBtn.performClick(nil)

        XCTAssertEqual(onboardingCalls, 3)
        XCTAssertEqual(recoveryCalls, 3)
    }

    func testStartupRoutingDelegatesToPermissionLaunchRouter() throws {
        let startupSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Startup.swift")
        let body = try SourceTree.functionBody(
            "func presentOnboardingOrRecoveryIfNeeded()",
            in: startupSource
        )
        XCTAssertTrue(body.contains("PermissionLaunchRouter.decide("))
        XCTAssertFalse(body.contains("snapshot.blocksDefaultEventTap"))
        XCTAssertTrue(body.contains("isOnboardingVisible || onboardingPresentationInFlight"))
        XCTAssertTrue(body.contains("isPermissionRecoveryVisible"))
    }

    /// macOS quits and reopens DevType after the Input Monitoring switch is turned on, which looks
    /// like any other quit.
    func testQuittingWithSetupOpenBringsItBackOnTheNextLaunch() throws {
        let terminate = try SourceTree.functionBody(
            "public func applicationWillTerminate(_ notification: Notification)",
            in: SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        )
        XCTAssertTrue(terminate.contains("if isOnboardingVisible {"))
        XCTAssertTrue(terminate.contains("ProcessIdentity.markReopenSetupOnLaunch(defaults: onboardingDefaults)"))
        let route = try SourceTree.functionBody(
            "func presentOnboardingOrRecoveryIfNeeded()",
            in: SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Startup.swift")
        )
        let consume = try XCTUnwrap(route.range(of: "consumeReopenSetupOnLaunch(defaults: onboardingDefaults)"))
        let decide = try XCTUnwrap(route.range(of: "PermissionLaunchRouter.decide("))
        XCTAssertLessThan(consume.lowerBound, decide.lowerBound)
    }

    func testOnboardingRequestDefersWarningBypassBannerAndTapAlertWhileInactiveAndResolvesOnReturn() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var isAppActive = false
        var requestedKinds: [PermissionKind] = []
        var tapAlertFlags: [Bool] = []

        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            requestPermissionHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            isApplicationActiveProvider: { isAppActive },
            requestSettleInterval: 0.02,
            refreshCoordinator: { tapAlertFlags.append($0) },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        defer { controller.viewDidDisappear() }

        // Step 2: Click Request while macOS prompt holds focus (DevType inactive).
        controller.setStepForTesting(.inputMonitoring)
        let primaryButton = try XCTUnwrap(controller.primaryButtonForTesting)
        primaryButton.performClick(nil)
        primaryButton.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring])
        XCTAssertTrue(controller.requestInFlightForTesting)
        XCTAssertFalse(primaryButton.isEnabled)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(tapAlertFlags.isEmpty)

        let imDeferred = expectation(description: "Input Monitoring settle defers while inactive")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            imDeferred.fulfill()
        }
        wait(for: [imDeferred], timeout: 10)

        XCTAssertEqual(
            controller.presentationCoordinatorForTesting.settleState,
            .deferredUntilActivation(.inputMonitoring)
        )
        XCTAssertTrue(controller.requestInFlightForTesting)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertFalse(controller.statusLabelTextForTesting.contains(loc.s("onboarding.im.stillMissing")))
        XCTAssertTrue(tapAlertFlags.isEmpty)

        // Returning to DevType with permission still denied resolves settle cleanly.
        isAppActive = true
        controller.refreshFromAppActivation()
        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertTrue(primaryButton.isEnabled)
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertTrue(controller.statusLabelTextForTesting.contains(loc.s("onboarding.im.stillMissing")))
        XCTAssertEqual(tapAlertFlags, [true])

        // Step 3: Click Request while inactive, grant AX before return -> auto-advances without flashing failure text.
        controller.setStepForTesting(.accessibilityAndPost)
        isAppActive = false
        tapAlertFlags.removeAll()
        primaryButton.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring, .accessibility])

        let axDeferred = expectation(description: "Accessibility settle defers while inactive")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            axDeferred.fulfill()
        }
        wait(for: [axDeferred], timeout: 10)
        XCTAssertEqual(
            controller.presentationCoordinatorForTesting.settleState,
            .deferredUntilActivation(.accessibility)
        )
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertFalse(controller.statusLabelTextForTesting.contains(loc.s("onboarding.ax.stillMissing")))
        XCTAssertTrue(tapAlertFlags.isEmpty)

        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        isAppActive = true
        controller.refreshFromAppActivation()
        XCTAssertEqual(controller.currentStepForTesting, .done)
        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertTrue(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertFalse(controller.statusLabelTextForTesting.contains(loc.s("onboarding.ax.stillMissing")))
        XCTAssertEqual(tapAlertFlags, [true])
    }

    func testOnboardingSuppressedPromptSettlesFrontmostAndBackOrDisappearCancelsSettle() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var isAppActive = true
        var tapAlertFlags: [Bool] = []

        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { denied },
            isTapRunningProvider: { false },
            requestPermissionHandler: { _ in },
            workspaceNotificationCenter: NotificationCenter(),
            isApplicationActiveProvider: { isAppActive },
            requestSettleInterval: 0.02,
            refreshCoordinator: { tapAlertFlags.append($0) },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        defer { controller.viewDidDisappear() }

        // Suppressed repeat TCC prompt: DevType stays active, so settle completes after interval.
        controller.setStepForTesting(.inputMonitoring)
        let primaryButton = try XCTUnwrap(controller.primaryButtonForTesting)
        primaryButton.performClick(nil)
        XCTAssertTrue(controller.requestInFlightForTesting)
        XCTAssertFalse(primaryButton.isEnabled)

        let frontmostSettled = expectation(description: "Suppressed prompt settles while frontmost")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            frontmostSettled.fulfill()
        }
        wait(for: [frontmostSettled], timeout: 10)

        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertTrue(primaryButton.isEnabled)
        XCTAssertTrue(controller.statusLabelTextForTesting.contains(loc.s("onboarding.im.stillMissing")))
        XCTAssertFalse(controller.limitedModeBannerForTesting.isHidden)
        XCTAssertEqual(tapAlertFlags, [true])

        // Clicking Back cancels a pending settle and resets coordinator state.
        controller.setStepForTesting(.accessibilityAndPost)
        isAppActive = false
        primaryButton.performClick(nil)
        XCTAssertTrue(controller.requestInFlightForTesting)
        controller.backButtonForTesting?.performClick(nil)
        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.settleState, .idle)

        // Closing the window (viewDidDisappear) also cancels any pending settle. Input Monitoring
        // was refused above, so Request is the second button here.
        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertTrue(controller.requestInFlightForTesting)
        controller.viewDidDisappear()
        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.settleState, .idle)
    }

    func testOnboardingVoiceOverAnnouncementsAreGatedOnApplicationFocus() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var isAppActive = true
        var announced: [String] = []

        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            // A clean /Applications install skips Welcome (#475), so the first announcement is
            // Step 1 rather than the Welcome screen this test does not exercise.
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            isApplicationActiveProvider: { isAppActive },
            refreshCoordinator: { _ in },
            accessibilityAnnouncementPoster: { _, announcement in
                announced.append(announcement)
            },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            controller.viewDidDisappear()
        }

        controller.setStepForTesting(.inputMonitoring)
        XCTAssertEqual(announced.count, 1)
        XCTAssertTrue(announced[0].contains(loc.s("onboarding.im.title")))

        // While DevType is inactive (macOS permission dialog or System Settings is frontmost),
        // background updates must not interrupt VoiceOver.
        isAppActive = false
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)
        XCTAssertEqual(announced.count, 1)

        // Once DevType becomes active again, the updated status is announced.
        isAppActive = true
        controller.refreshFromAppActivation()
        XCTAssertEqual(announced.count, 2)
        XCTAssertTrue(announced[1].contains(loc.s("onboarding.ax.title")))
        XCTAssertTrue(announced[1].contains(loc.s("onboarding.ax.body")))

        // A control that turns up is named once, without the step's title again.
        controller.setDidAttemptAccessibilityRequestForTesting(true)
        XCTAssertEqual(announced.count, 3)
        XCTAssertTrue(announced[2].contains(loc.s("onboarding.openHomeLimitedMode")))
        XCTAssertFalse(announced[2].contains(loc.s("onboarding.ax.title")))
        controller.renderForTesting()
        XCTAssertEqual(announced.count, 3)

        // Opening Setup again speaks again, although nothing changed.
        controller.prepareForPresentation()
        XCTAssertEqual(announced.count, 4)
        XCTAssertTrue(announced[3].contains(loc.s("onboarding.ax.title")))
    }

    func testSetupOpensAtTheTopOfTheStep() throws {
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let (controller, window) = makeControllerInWindow(snapshotProvider: { denied })
        controller.setStepForTesting(.done)
        window.contentView?.layoutSubtreeIfNeeded()
        let scrollView = try XCTUnwrap(controller.scrollViewForTesting)
        let clip = scrollView.contentView
        let bottom = try XCTUnwrap(scrollView.documentView).bounds.height - clip.bounds.height
        XCTAssertGreaterThan(bottom, 0, "Done is longer than the window")
        clip.scroll(to: NSPoint(x: 0, y: bottom))
        XCTAssertGreaterThan(clip.bounds.minY, 0)
        controller.renderForTesting()
        XCTAssertGreaterThan(clip.bounds.minY, 0, "a refresh must not move the page")
        controller.prepareForPresentation()
        XCTAssertEqual(clip.bounds.minY, 0, accuracy: 0.5)
    }

    func testHomePermissionActionsOpenSetupWhenDeferredAndRecoveryWhenCompleted() throws {
        _ = NSApplication.shared

        let suite = "com.devtype.tests.home.deferredRouting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let missingSnapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var onboardingCalls = 0
        var recoveryCalls = 0
        let engine = EventTapEngine()
        engine.isEnabled = true

        let home = HomeViewController(
            defaults: defaults,
            engine: engine,
            permissionSnapshotProvider: { missingSnapshot },
            isTapRunningProvider: { false },
            openOnboarding: { onboardingCalls += 1 },
            openPermissionRecovery: { recoveryCalls += 1 }
        )
        home.view.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        home.view.layoutSubtreeIfNeeded()

        func allButtons(in view: NSView) -> [NSButton] {
            let own = (view as? NSButton).map { [$0] } ?? []
            return own + view.subviews.flatMap { allButtons(in: $0) }
        }
        let buttons = allButtons(in: home.view)
        let statusActionButton = try XCTUnwrap(buttons.first {
            $0.action == NSSelectorFromString("statusActionTapped")
        })
        let scratchpadRecoveryButton = try XCTUnwrap(buttons.first {
            $0.action == NSSelectorFromString("scratchpadRecoveryTapped")
        })

        // Deferred posture routes Home permission buttons to Setup.
        ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        home.refresh()

        statusActionButton.performClick(nil)
        scratchpadRecoveryButton.performClick(nil)
        XCTAssertEqual(onboardingCalls, 2)
        XCTAssertEqual(recoveryCalls, 0)

        // Completed posture routes Home permission buttons to Permission Recovery.
        ProcessIdentity.markOnboardingCompleted(
            cdHash: "completed-hash",
            path: "/Applications/DevType.app",
            posture: .completedFull,
            defaults: defaults
        )
        home.refresh()

        statusActionButton.performClick(nil)
        scratchpadRecoveryButton.performClick(nil)
        XCTAssertEqual(onboardingCalls, 2)
        XCTAssertEqual(recoveryCalls, 2)
    }
}
