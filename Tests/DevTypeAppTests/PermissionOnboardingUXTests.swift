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
        onFinished: @escaping (Bool) -> Void = { _ in }
    ) -> (PermissionOnboardingController, NSWindow) {
        _ = NSApplication.shared
        let controller = PermissionOnboardingController(onFinished: onFinished)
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
            for deferredAX in [false, true] {
                let (controller, window) = makeControllerInWindow()
                controller.setDidAttemptAccessibilityRequestForTesting(deferredAX)
                controller.setCDHashLoadFinishedForTesting(true)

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
                            "[\(language.rawValue)] deferredAX=\(deferredAX) step \(step) label clipped (width=\(width), height=\(label.bounds.height), required=\(required)): \(label.stringValue)"
                        )
                    }
                }
            }
        }
    }

    func testDeferredAccessibilityShowsLimitedModeCopyAndEnablesProgressionAcrossLanguages() {
        guard !PermissionProbe().snapshot().canUseAX else { return }

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            let (controller, _) = makeControllerInWindow()
            controller.setCDHashLoadFinishedForTesting(true)

            // Step 3 before request attempt: asks to Request Accessibility.
            controller.setStepForTesting(.accessibilityAndPost)
            XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.requestAccessibility"))
            XCTAssertEqual(controller.secondaryButtonForTesting?.title, loc.s("onboarding.openAccessibility"))
            XCTAssertTrue(controller.deferredNoticeBannerForTesting.isHidden)

            // Step 3 after declined request attempt: switches to Continue without Text Replacement
            // and reveals the calm amber notice while keeping Open Accessibility visible.
            controller.setDidAttemptAccessibilityRequestForTesting(true)
            XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.continueWithoutAX"))
            XCTAssertEqual(controller.secondaryButtonForTesting?.title, loc.s("onboarding.openAccessibility"))
            XCTAssertEqual(controller.secondaryButtonForTesting?.isHidden, false)
            XCTAssertFalse(controller.deferredNoticeBannerForTesting.isHidden)
            XCTAssertEqual(controller.deferredNoticeTextForTesting, loc.s("onboarding.ax.blocked"))

            // Step 4 (Verify): allows advancing with honest limited-mode copy and Open Accessibility.
            controller.setStepForTesting(.verify)
            XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
            XCTAssertEqual(controller.bodyTextForTesting, loc.s("onboarding.verify.body.deferredAX"))
            XCTAssertEqual(controller.statusTextForTesting, loc.s("onboarding.verify.deferredAX"))
            XCTAssertEqual(controller.secondaryButtonForTesting?.title, loc.s("permission.button.openAccessibility"))

            // Step 5 (Done): allows finishing with limited-mode copy and Open Accessibility.
            controller.setStepForTesting(.done)
            XCTAssertEqual(controller.primaryButtonForTesting?.isEnabled, true)
            XCTAssertEqual(controller.primaryButtonForTesting?.title, loc.s("onboarding.finish"))
            XCTAssertEqual(controller.bodyTextForTesting, loc.s("onboarding.done.body.deferredAX"))
            XCTAssertTrue(controller.statusTextForTesting.contains(loc.s("onboarding.done.summary.deferredAX")))
            XCTAssertTrue(controller.statusTextForTesting.contains(loc.s("onboarding.done.deferredAX")))
            XCTAssertEqual(controller.utilityButtonForTesting?.isHidden, false)
            XCTAssertEqual(controller.utilityButtonForTesting?.title, loc.s("permission.button.openAccessibility"))
        }
    }
}
