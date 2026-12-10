import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionOnboardingChecklistTests: XCTestCase {
    private var previousLanguageValue: Any?

    override func setUp() {
        super.setUp()
        previousLanguageValue = LanguageDefaultsFixture.current()
    }

    override func tearDown() {
        LanguageDefaultsFixture.restore(previousLanguageValue)
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    func testDefaultChecklistViewHasThreePlainLanguageCardsAndNoTechnicalJargon() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        let controller = PermissionOnboardingController(onFinished: {})
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 620, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let visibleTexts = descendants(of: controller.view)
            .compactMap { $0 as? NSTextField }
            .filter { !$0.isHidden && !$0.stringValue.isEmpty }
            .map(\.stringValue)

        let combined = visibleTexts.joined(separator: "\n")
        XCTAssertTrue(combined.contains("Keyboard Listening"))
        XCTAssertTrue(combined.contains("Text Replacement"))
        XCTAssertTrue(combined.contains("Terminal & Cursor Support"))

        for forbidden in ["CDHash", "LIVE preflight", "TCC", "AX-only", "HID", "Privacy_PostEvent", "Step 1"] {
            XCTAssertFalse(
                combined.contains(forbidden),
                "Default onboarding screen must not display engineering jargon '\(forbidden)'"
            )
        }
    }

    func testEscapeIsBoundExclusivelyToSkipForNow() {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        var finishedCount = 0
        let controller = PermissionOnboardingController {
            finishedCount += 1
        }
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 620, height: 640))
        controller.view.layoutSubtreeIfNeeded()

        let escapeButtons = descendants(of: controller.view)
            .compactMap { $0 as? NSButton }
            .filter { $0.keyEquivalent == "\u{1b}" }

        XCTAssertEqual(escapeButtons.count, 1, "Escape must be bound to exactly one button")
        guard let skipButton = escapeButtons.first else { return }
        XCTAssertEqual(skipButton.title, LocalizationManager.shared.s("onboarding.skip"))
        XCTAssertEqual(skipButton.action, Selector(("skipAction")))

        skipButton.performClick(nil)
        XCTAssertEqual(finishedCount, 1, "Pressing Escape / Skip for now must invoke onFinished()")
    }

    func testRelaunchBannerVisibilityFollowsActionAndSettingsReturnRules() {
        let missing = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let full = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

        let initial = OnboardingChecklistState(
            snapshot: missing,
            tapRunning: false,
            cdHash: "abc",
            cdHashLoadFinished: true,
            requestInFlight: false,
            didAttemptPermissionRequest: false,
            didReturnFromSettings: false,
            recommendsRelaunch: false
        )
        XCTAssertFalse(initial.shouldShowRelaunchBanner, "Banner stays hidden on initial launch")

        let afterRequest = OnboardingChecklistState(
            snapshot: missing,
            tapRunning: false,
            cdHash: "abc",
            cdHashLoadFinished: true,
            requestInFlight: false,
            didAttemptPermissionRequest: true,
            didReturnFromSettings: false,
            recommendsRelaunch: false
        )
        XCTAssertTrue(afterRequest.shouldShowRelaunchBanner, "Banner appears after request attempt when missing")

        let afterSettings = OnboardingChecklistState(
            snapshot: missing,
            tapRunning: false,
            cdHash: "abc",
            cdHashLoadFinished: true,
            requestInFlight: false,
            didAttemptPermissionRequest: false,
            didReturnFromSettings: true,
            recommendsRelaunch: false
        )
        XCTAssertTrue(afterSettings.shouldShowRelaunchBanner, "Banner appears after returning from Settings when missing")

        let granted = OnboardingChecklistState(
            snapshot: full,
            tapRunning: true,
            cdHash: "abc",
            cdHashLoadFinished: true,
            requestInFlight: false,
            didAttemptPermissionRequest: true,
            didReturnFromSettings: true,
            recommendsRelaunch: true
        )
        XCTAssertFalse(granted.shouldShowRelaunchBanner, "Banner hides once all capabilities are granted")
    }

    func testFinishGatingPreservesProcessIdentityRules() {
        let axOnly = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let noAX = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true)

        let blockedNoAX = OnboardingChecklistState(
            snapshot: noAX,
            tapRunning: false,
            cdHash: "abc",
            cdHashLoadFinished: true,
            requestInFlight: false,
            didAttemptPermissionRequest: false,
            didReturnFromSettings: false,
            recommendsRelaunch: false
        )
        XCTAssertFalse(blockedNoAX.canFinish)

        let blockedHashLoading = OnboardingChecklistState(
            snapshot: axOnly,
            tapRunning: false,
            cdHash: nil,
            cdHashLoadFinished: false,
            requestInFlight: false,
            didAttemptPermissionRequest: false,
            didReturnFromSettings: false,
            recommendsRelaunch: false
        )
        XCTAssertFalse(blockedHashLoading.canFinish)

        let allowed = OnboardingChecklistState(
            snapshot: axOnly,
            tapRunning: false,
            cdHash: "abc",
            cdHashLoadFinished: true,
            requestInFlight: false,
            didAttemptPermissionRequest: false,
            didReturnFromSettings: false,
            recommendsRelaunch: false
        )
        XCTAssertTrue(allowed.canFinish)
    }

    func testSingleFlightDisablesEnableButtonsDuringRequest() {
        let partial = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let inFlight = OnboardingChecklistState(
            snapshot: partial,
            tapRunning: false,
            cdHash: "abc",
            cdHashLoadFinished: true,
            requestInFlight: true,
            didAttemptPermissionRequest: true,
            didReturnFromSettings: false,
            recommendsRelaunch: false
        )
        XCTAssertEqual(
            inFlight.buttonPresentation(for: .keyboardListening),
            PermissionRequestButtonPresentation(isGranted: false, isEnabled: false)
        )
        XCTAssertEqual(
            inFlight.buttonPresentation(for: .textReplacement),
            PermissionRequestButtonPresentation(isGranted: true, isEnabled: false)
        )
        XCTAssertEqual(
            inFlight.buttonPresentation(for: .terminalCursor),
            PermissionRequestButtonPresentation(isGranted: false, isEnabled: false)
        )
    }

    func testVoiceOverRowAnnouncementsReportOnlyChangedRows() {
        let loc = LocalizationManager()
        loc.language = .en

        let initial = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        XCTAssertTrue(
            OnboardingChecklistState.rowAnnouncements(previous: nil, current: initial, loc: loc).isEmpty
        )
        XCTAssertTrue(
            OnboardingChecklistState.rowAnnouncements(previous: initial, current: initial, loc: loc).isEmpty
        )

        let axGranted = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let announcements = OnboardingChecklistState.rowAnnouncements(
            previous: initial,
            current: axGranted,
            loc: loc
        )
        XCTAssertEqual(announcements, ["Text Replacement: Granted"])
    }

    func testAllOnboardingChecklistKeysResolveInAllLanguages() {
        let keys = [
            "onboarding.title",
            "onboarding.subtitle",
            "onboarding.skip",
            "onboarding.tryItNow",
            "onboarding.finishSetup",
            "onboarding.enable",
            "onboarding.openSettings",
            "onboarding.granted",
            "onboarding.optional",
            "onboarding.relaunch",
            "onboarding.relaunchPrompt",
            "onboarding.relaunchFailed",
            "onboarding.viewDiagnostics",
            "onboarding.diagnostics.title",
            "onboarding.diagnostics.guidanceTitle",
            "onboarding.cap.keyboard.title",
            "onboarding.cap.keyboard.description",
            "onboarding.cap.textReplacement.title",
            "onboarding.cap.textReplacement.description",
            "onboarding.cap.terminalCursor.title",
            "onboarding.cap.terminalCursor.description",
            "onboarding.hint.settingsOpened",
            "onboarding.hint.stillMissing",
            "onboarding.hint.finishBlockedPermission",
            "onboarding.hint.finishBlockedVerifying",
            "onboarding.ax.rowStatus",
            "onboarding.ax.statusGranted",
            "onboarding.ax.statusNotEnabled",
            "onboarding.ax.statusOptional"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                let value = table[key]
                XCTAssertNotNil(value, "Missing key '\(key)' in \(language.rawValue)")
                XCTAssertFalse(
                    value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    "Empty value for '\(key)' in \(language.rawValue)"
                )
            }
        }
    }
}
