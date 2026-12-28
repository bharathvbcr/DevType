import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SetupOptionRowsTests: XCTestCase {
    private final class FakeLoginItem: LoginItemControlling {
        var current: LoginItemState
        var settles: LoginItemState?
        var error: Error?
        private(set) var reads = 0
        private(set) var requests: [Bool] = []
        private(set) var settingsOpened = 0

        init(_ state: LoginItemState) { current = state }

        var state: LoginItemState {
            reads += 1
            return current
        }

        func setEnabled(_ enabled: Bool) throws -> LoginItemState {
            requests.append(enabled)
            if let error { throw error }
            current = settles ?? (enabled ? .enabled : .disabled)
            return current
        }

        func openSystemSettings() { settingsOpened += 1 }
    }

    private struct Refused: LocalizedError {
        var errorDescription: String? { "refused by test" }
    }

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var openedTabs: [PreferencesTab] = []
    private var announcements: [String] = []
    private var finished: [Bool] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        suiteName = "com.devtype.tests.setupOptions.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        AccessibilityDisplayPreferences.defaults = defaults
        openedTabs = []
        announcements = []
        finished = []
    }

    override func tearDown() {
        // Restores the size in every live view before the fake domain goes away.
        AccessibilityDisplayPreferences.textScale = nil
        AccessibilityDisplayPreferences.defaults = .standard
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeController(
        snapshot: PermissionSnapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
        installState: BundleInstallState = .installedAtPreferredPath,
        isVoiceOverOn: Bool = false,
        shortcut: DevTypeShortcut? = nil,
        loginItem: LoginItemControlling? = nil
    ) -> (PermissionOnboardingController, NSWindow) {
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: { snapshot },
            voiceStatusProvider: { VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined) },
            voiceRequestHandler: { _ in },
            isTapRunningProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
            bundleInstallStateProvider: { installState },
            siblingPathsProvider: { [] },
            isApplicationActiveProvider: { true },
            refreshCoordinator: { _ in },
            accessibilityAnnouncementPoster: { [weak self] _, text in self?.announcements.append(text) },
            isVoiceOverEnabledProvider: { isVoiceOverOn },
            voiceShortcutProvider: { shortcut },
            loginItem: loginItem ?? FakeLoginItem(.disabled),
            openPreferencesHandler: { [weak self] tab in self?.openedTabs.append(tab) },
            resetHandler: nil,
            stopEventTap: {},
            onFinished: { [weak self] in self?.finished.append($0) }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 620, height: 640))
        return (controller, window)
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                DispatchQueue.main.async { drained.fulfill() }
            }
        }
        wait(for: [drained], timeout: 10)
    }

    // MARK: - Open at Login

    func testDoneStepShowsTheLiveLoginStateWithoutChangingIt() {
        let login = FakeLoginItem(.enabled)
        let (controller, _) = makeController(loginItem: login)
        // Setup opens on Done when nothing is missing, so leave it to see the other steps.
        controller.setStepForTesting(.accessibilityAndPost)
        let readsBefore = login.reads
        controller.renderForTesting()
        XCTAssertEqual(login.reads, readsBefore, "only Done needs the login item")

        controller.setStepForTesting(.done)
        XCTAssertEqual(login.reads, readsBefore + 1)
        XCTAssertFalse(controller.loginItemRowForTesting.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(controller.loginItemRowForTesting.switchForTesting.state, .on)
        let reads = login.reads
        controller.renderForTesting()
        XCTAssertEqual(login.reads, reads, "a render must not ask the system service again")
        XCTAssertTrue(login.requests.isEmpty)
    }

    func testWaitingForApprovalKeepsTheSwitchOnAndLeadsToSystemSettings() {
        let login = FakeLoginItem(.disabled)
        login.settles = .requiresApproval
        let row = SetupLoginItemRowView(controller: login)
        var announced: [String] = []
        row.onAnnounce = { announced.append($0) }
        row.refresh(isInstalled: true)
        XCTAssertEqual(row.switchForTesting.state, .off)
        XCTAssertTrue(row.settingsButtonForTesting.isHidden)

        row.switchForTesting.performClick(nil)

        let waiting = LocalizationManager.shared.s("onboarding.login.waiting")
        XCTAssertEqual(login.requests, [true])
        XCTAssertEqual(row.switchForTesting.state, .on)
        XCTAssertEqual(row.detailTextForTesting, waiting)
        XCTAssertEqual(announced, [waiting])
        XCTAssertFalse(row.settingsButtonForTesting.isHidden)
        row.settingsButtonForTesting.performClick(nil)
        XCTAssertEqual(login.settingsOpened, 1)

        // Back from System Settings after approving, which VoiceOver hears.
        login.current = .enabled
        row.invalidate()
        row.refresh(isInstalled: true)
        XCTAssertTrue(row.settingsButtonForTesting.isHidden)
        XCTAssertEqual(announced, [waiting, LocalizationManager.shared.s("onboarding.login.approved")])
        row.refresh(isInstalled: true)
        XCTAssertEqual(announced.count, 2)
    }

    func testRefusedChangeReturnsTheSwitchAndSaysWhy() {
        let login = FakeLoginItem(.disabled)
        login.error = Refused()
        let row = SetupLoginItemRowView(controller: login)
        row.refresh(isInstalled: true)
        row.switchForTesting.performClick(nil)
        XCTAssertEqual(row.switchForTesting.state, .off)
        XCTAssertTrue(row.detailTextForTesting.contains("refused by test"))
    }

    func testCopyOutsideApplicationsCannotBecomeALoginItem() {
        let login = FakeLoginItem(.disabled)
        let row = SetupLoginItemRowView(controller: login)
        row.refresh(isInstalled: false)
        XCTAssertFalse(row.switchForTesting.isEnabled)
        XCTAssertEqual(row.switchForTesting.state, .off)
        XCTAssertEqual(
            row.detailTextForTesting,
            LocalizationManager.shared.s("onboarding.login.needsApplications")
        )
        XCTAssertEqual(login.reads, 1)
    }

    /// An item that already exists is shown as it is, and can be turned off from any copy.
    func testExistingLoginItemCanBeTurnedOffOutsideApplications() {
        let login = FakeLoginItem(.enabled)
        let row = SetupLoginItemRowView(controller: login)
        row.refresh(isInstalled: false)
        XCTAssertTrue(row.switchForTesting.isEnabled)
        XCTAssertEqual(row.switchForTesting.state, .on)
        row.switchForTesting.performClick(nil)
        XCTAssertEqual(login.requests, [false])
        XCTAssertEqual(row.switchForTesting.state, .off)
        XCTAssertFalse(row.switchForTesting.isEnabled)
    }

    // MARK: - Voice

    func testDoneStepShowsTheDictationShortcut() {
        let loc = LocalizationManager.shared
        let (unset, _) = makeController()
        unset.setStepForTesting(.done)
        XCTAssertEqual(unset.voiceShortcutTextForTesting, loc.s("onboarding.voice.noShortcut"))

        let shortcut = DevTypeShortcut(keyCode: 9, carbonModifiers: 256)
        let (bound, _) = makeController(shortcut: shortcut)
        bound.setStepForTesting(.done)
        XCTAssertEqual(
            bound.voiceShortcutTextForTesting,
            loc.s("onboarding.voice.shortcut", shortcut.displayString)
        )
    }

    func testSetUpVoiceFinishesSetupThenOpensVoicePreferences() {
        let (controller, _) = makeController()
        controller.setStepForTesting(.done)
        XCTAssertEqual(
            controller.setUpVoiceButtonForTesting.title,
            LocalizationManager.shared.s("onboarding.voice.setUp")
        )
        controller.setUpVoiceButtonForTesting.performClick(nil)
        XCTAssertEqual(finished, [true])
        XCTAssertTrue(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertTrue(openedTabs.isEmpty, "Home opens first")
        drainMainQueue()
        XCTAssertEqual(openedTabs, [.voice])
    }

    func testSetUpVoiceWithoutAccessibilityDoesNotCompleteSetup() {
        let (controller, _) = makeController(
            snapshot: PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        )
        controller.setStepForTesting(.done)
        XCTAssertEqual(
            controller.setUpVoiceButtonForTesting.title,
            LocalizationManager.shared.s("onboarding.voice.setUpLater")
        )
        controller.setUpVoiceButtonForTesting.performClick(nil)
        drainMainQueue()
        XCTAssertFalse(finished.contains(true))
        XCTAssertFalse(ProcessIdentity.isOnboardingCompleted(defaults: defaults))
        XCTAssertEqual(openedTabs, [.voice])
    }

    // MARK: - Accessibility

    func testWelcomeChangesTheTextSizeAndLeadsToTheOptions() {
        let (controller, window) = makeController(installState: .relocatedAppBundle)
        controller.setStepForTesting(.welcome)
        let row = controller.textSizeRowForTesting
        XCTAssertFalse(row.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(
            row.popupForTesting.numberOfItems,
            AccessibilityDisplayPreferences.allowedTextScales.count + 1
        )
        XCTAssertEqual(row.popupForTesting.indexOfSelectedItem, 0)

        row.popupForTesting.selectItem(at: row.popupForTesting.numberOfItems - 1)
        row.popupForTesting.sendAction(row.popupForTesting.action, to: row.popupForTesting.target)
        XCTAssertEqual(
            AccessibilityDisplayPreferences.textScale,
            AccessibilityDisplayPreferences.allowedTextScales.last
        )

        row.optionsButtonForTesting.performClick(nil)
        XCTAssertEqual(openedTabs, [.accessibility])
        XCTAssertTrue(finished.isEmpty)
        XCTAssertNotNil(window.contentViewController)

        controller.setStepForTesting(.inputMonitoring)
        XCTAssertTrue(row.isHidden)
    }

    /// A clean install never shows Welcome, so its first step has the row and the rest a link.
    func testCleanInstallHasTheTextSizeOnItsFirstStep() {
        let missing = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let (controller, _) = makeController(snapshot: missing)
        XCTAssertEqual(controller.currentStepForTesting, .inputMonitoring)
        controller.renderForTesting()
        XCTAssertFalse(controller.textSizeRowForTesting.isHidden)
        XCTAssertTrue(controller.accessibilityOptionsButtonForTesting.isHidden)
        for step in [PermissionOnboardingController.Step.accessibilityAndPost, .done] {
            controller.setStepForTesting(step)
            XCTAssertTrue(controller.textSizeRowForTesting.isHidden, "\(step)")
            XCTAssertFalse(controller.accessibilityOptionsButtonForTesting.isHidden, "\(step)")
        }
    }

    func testLongStarterTriggerKeepsItsChipNarrow() {
        let chip = StarterTriggerChipButton(
            snippet: SnippetModel(
                title: "Long",
                triggerKeyword: ":" + String(repeating: "trigger", count: 30),
                replacementText: "x"
            ),
            target: nil,
            action: nil
        )
        let natural = chip.fittingSize.width
        chip.maximumWidth = 220
        XCTAssertGreaterThan(natural, 220)
        XCTAssertLessThan(chip.fittingSize.width, natural)
    }

    func testDoneStepLinksToTheOptions() {
        let (controller, _) = makeController()
        controller.setStepForTesting(.done)
        XCTAssertFalse(controller.accessibilityOptionsButtonForTesting.isHidden)
        controller.accessibilityOptionsButtonForTesting.performClick(nil)
        XCTAssertEqual(openedTabs, [.accessibility])
        XCTAssertTrue(finished.isEmpty)
    }

    func testVoiceOverHearsAboutTheOptionsOnce() {
        let hint = LocalizationManager.shared.s("onboarding.accessibility.voiceOverHint")
        let (controller, window) = makeController(isVoiceOverOn: true)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        controller.setStepForTesting(.done)
        controller.setStepForTesting(.inputMonitoring)
        controller.setStepForTesting(.done)
        XCTAssertEqual(announcements.filter { $0.contains(hint) }.count, 1)
    }

    func testWithoutVoiceOverTheHintIsNotAnnounced() {
        let hint = LocalizationManager.shared.s("onboarding.accessibility.voiceOverHint")
        let (controller, window) = makeController()
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        controller.setStepForTesting(.done)
        XCTAssertFalse(announcements.contains { $0.contains(hint) })
    }
}
