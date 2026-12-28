import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class PermissionOverviewModelTests: XCTestCase {
    private func model(
        listen: Bool = true,
        accessibility: Bool = true,
        post: Bool = true,
        display: EngineDisplayStatus = .active,
        login: LoginItemState = .enabled,
        packaged: Bool = true,
        requested: Set<PermissionKind> = [],
        awaitingRelaunch: Set<PermissionKind> = []
    ) -> PermissionOverviewModel {
        PermissionOverviewModel(
            snapshot: PermissionSnapshot(canListenTap: listen, canUseAX: accessibility, canPostEvents: post),
            display: display,
            loginItem: login,
            canRegisterLoginItem: packaged,
            requested: requested,
            awaitingRelaunch: awaitingRelaunch
        )
    }

    func testEverythingGrantedOffersNoAction() {
        let overview = model()
        XCTAssertEqual(overview.summary, .ready)
        XCTAssertEqual(overview.rows.map(\.item), PermissionOverviewModel.Item.allCases)
        XCTAssertTrue(overview.rows.allSatisfy { $0.action == nil && $0.status == .granted })
    }

    func testMissingPermissionIsRequestedFirstAndThenOpensSettings() {
        XCTAssertEqual(
            model(accessibility: false).row(.accessibility)?.action,
            .request(.accessibility)
        )
        XCTAssertEqual(
            model(accessibility: false, requested: [.accessibility]).row(.accessibility)?.action,
            .openSettings(.accessibility)
        )
        XCTAssertNil(model(requested: [.accessibility]).row(.accessibility)?.action)
    }

    func testRelaunchLeadsOnlyForAPermissionStillMissingAfterSystemSettings() {
        let waiting = model(accessibility: false, requested: [.accessibility], awaitingRelaunch: [.accessibility])
        XCTAssertEqual(waiting.row(.accessibility)?.action, .relaunch(.accessibility))
        XCTAssertEqual(waiting.row(.accessibility)?.secondaryAction, .openSettings(.accessibility))

        let granted = model(awaitingRelaunch: [.accessibility]).row(.accessibility)
        XCTAssertNil(granted?.action)
        XCTAssertNil(granted?.secondaryAction)
    }

    func testSummaryNamesOnlyWhatStopsExpansion() {
        XCTAssertEqual(
            model(listen: false, accessibility: false, post: false, display: .needsPermissions).summary,
            .missing([.accessibility, .inputMonitoring])
        )
        XCTAssertEqual(model(post: false).summary, .insertionLimited)
        XCTAssertEqual(model(display: .tapFailed).summary, .tapFailed)
        XCTAssertEqual(model(display: .paused).summary, .ready)
        XCTAssertEqual(model(login: .disabled).summary, .ready, "The login item never affects expansion")
    }

    func testRequirementMatchesWhatExpansionNeeds() {
        let overview = model()
        XCTAssertEqual(overview.row(.accessibility)?.requirement, .required)
        XCTAssertEqual(overview.row(.inputMonitoring)?.requirement, .required)
        XCTAssertEqual(overview.row(.postEvents)?.requirement, .recommended)
        XCTAssertEqual(overview.row(.openAtLogin)?.requirement, .optional)
    }

    func testLoginItemRow() {
        XCTAssertEqual(model(login: .disabled).row(.openAtLogin)?.action, .turnOnLoginItem)
        XCTAssertEqual(model(login: .notFound).row(.openAtLogin)?.status, .off)
        XCTAssertNil(model(login: .notFound, packaged: false).row(.openAtLogin)?.action)
        let waiting = model(login: .requiresApproval).row(.openAtLogin)
        XCTAssertEqual(waiting?.status, .waitingForApproval)
        XCTAssertEqual(waiting?.action, .openLoginItems)
    }
}

@MainActor
final class PermissionsPreferencesTests: XCTestCase {
    /// Stands in for macOS. No test here asks for a real permission or opens System Settings.
    private final class FakeSystem {
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        var voice = VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined)
        var grantOnRequest = false
        var stillDenied: [Set<PermissionKind>] = []
        var settingsOpens = true
        var requests: [PermissionKind] = []
        var openedSettings: [PermissionKind] = []
        var opened: [String] = []
        var isActive = true
        var relaunches = 0
        var relaunchSucceeds = true
        var announced: [String] = []
    }

    private var previousLanguage: AppLanguage = .system
    private var loc: LocalizationManager { .shared }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    private func makePane(
        _ system: FakeSystem,
        login: FakeLoginItem = FakeLoginItem(.enabled)
    ) -> PermissionsPreferencesViewController {
        let pane = PermissionsPreferencesViewController(
            snapshotProvider: { system.snapshot },
            displayProvider: { $0.blocksDefaultEventTap ? .needsPermissions : .active },
            voiceStatusProvider: { system.voice },
            voiceRequestHandler: { _ in },
            requestHandler: { kind in
                system.requests.append(kind)
                if system.grantOnRequest {
                    system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
                }
            },
            settingsOpener: { kind, completion in
                system.openedSettings.append(kind)
                completion(system.settingsOpens)
            },
            loginItem: login,
            canRegisterLoginItem: true,
            relaunchHandler: {
                system.relaunches += 1
                return system.relaunchSucceeds
            },
            noteStillDeniedAfterSettings: { system.stillDenied.append($0) },
            isAppActive: { system.isActive },
            announce: { system.announced.append($0) },
            openRecovery: { system.opened.append("recovery") },
            openSetup: { system.opened.append("setup") },
            openDiagnostics: { system.opened.append("diagnostics") }
        )
        _ = pane.view
        pane.reload()
        return pane
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    func testGrantedPaneShowsNoCoreActions() throws {
        let pane = makePane(FakeSystem())
        for item in PermissionOverviewModel.Item.allCases {
            XCTAssertTrue(try XCTUnwrap(pane.buttonForTesting(item)).isHidden, "\(item)")
        }
        XCTAssertEqual(pane.summaryLabelForTesting.stringValue, loc.s("prefs.permissions.summary.ready"))
        XCTAssertEqual(
            pane.statusLabelForTesting(.accessibility)?.stringValue,
            loc.s("recovery.status.granted")
        )
        XCTAssertEqual(pane.statusLabelForTesting(.openAtLogin)?.stringValue, loc.s("login.state.on"))
    }

    func testRequestIsFollowedByOpenSettingsAndAnExplanation() throws {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true)
        let pane = makePane(system)
        var changes = 0
        pane.onPermissionStateChanged = { changes += 1 }
        let button = try XCTUnwrap(pane.buttonForTesting(.accessibility))
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, loc.s("recovery.request"))

        button.performClick(nil)
        XCTAssertEqual(system.requests, [.accessibility])
        XCTAssertEqual(changes, 1)
        XCTAssertFalse(pane.feedbackLabelForTesting.isHidden)
        XCTAssertEqual(
            button.title,
            PermissionCopy.localized(using: loc).openSettingsButtonTitle(for: .accessibility)
        )

        button.performClick(nil)
        XCTAssertEqual(system.requests, [.accessibility], "macOS does not prompt twice")
        XCTAssertEqual(system.openedSettings, [.accessibility])

        // Granted while System Settings is in front.
        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        XCTAssertTrue(button.isHidden)
        XCTAssertTrue(pane.feedbackLabelForTesting.isHidden, "Advice about a granted permission must go away")
        XCTAssertEqual(changes, 2)
    }

    // MARK: - Relaunch

    func testAPermissionStillOffAfterSystemSettingsOffersARelaunch() throws {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        let pane = makePane(system)
        let button = try XCTUnwrap(pane.buttonForTesting(.inputMonitoring))
        let secondary = try XCTUnwrap(pane.secondaryButtonForTesting(.inputMonitoring))
        let openSettingsTitle = PermissionCopy.localized(using: loc).openSettingsButtonTitle(for: .inputMonitoring)

        button.performClick(nil)
        pane.noteReturnToApp()
        XCTAssertEqual(button.title, openSettingsTitle, "Nobody has been to System Settings yet")
        XCTAssertTrue(secondary.isHidden)
        XCTAssertTrue(system.stillDenied.isEmpty)

        button.performClick(nil)
        XCTAssertEqual(button.title, openSettingsTitle)
        pane.noteReturnToApp()
        XCTAssertEqual(system.stillDenied, [[.inputMonitoring]], "Permission Recovery relies on this evidence")
        XCTAssertEqual(button.title, loc.s("recovery.relaunch"))
        XCTAssertEqual(button.style, .primary)
        XCTAssertFalse(secondary.isHidden)
        XCTAssertEqual(secondary.title, openSettingsTitle)
        XCTAssertTrue(pane.feedbackLabelForTesting.isHidden, "The row now says what to do")

        secondary.performClick(nil)
        XCTAssertEqual(system.openedSettings, [.inputMonitoring, .inputMonitoring])

        system.relaunchSucceeds = false
        button.performClick(nil)
        XCTAssertEqual(system.relaunches, 1)
        XCTAssertEqual(pane.feedbackLabelForTesting.stringValue, loc.s("recovery.relaunchFailed"))

        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        XCTAssertTrue(button.isHidden)
        XCTAssertTrue(secondary.isHidden)

        // Revoked later: the old trip to System Settings no longer counts.
        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        XCTAssertEqual(button.title, openSettingsTitle)
    }

    // MARK: - Emphasis, summary, focus and VoiceOver

    func testOnlyTheFirstMissingRequiredPermissionIsEmphasized() {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let pane = makePane(system, login: FakeLoginItem(.disabled))
        func primaries() -> [CapsuleButton] {
            descendants(of: pane.view)
                .compactMap { $0 as? CapsuleButton }
                .filter { $0.style == .primary && !$0.isHiddenOrHasHiddenAncestor }
        }
        let first = primaries()
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first.first === pane.buttonForTesting(.accessibility))

        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        pane.tickLiveRefreshForTesting()
        let second = primaries()
        XCTAssertEqual(second.count, 1)
        XCTAssertTrue(second.first === pane.buttonForTesting(.inputMonitoring))
    }

    func testMissingInputMonitoringAloneDoesNotClaimEverythingIsOff() {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        let pane = makePane(system)
        XCTAssertEqual(pane.summaryLabelForTesting.stringValue, loc.s("prefs.permissions.summary.triggersOff"))

        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        XCTAssertEqual(
            pane.summaryLabelForTesting.stringValue,
            loc.s("prefs.permissions.summary.missing", "Accessibility, Input Monitoring")
        )
    }

    private func show(_ pane: PermissionsPreferencesViewController) -> NSWindow {
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        return window
    }

    func testFocusMovesToTheNextActionWhenTheUsedButtonDisappears() throws {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: true)
        let pane = makePane(system)
        let window = show(pane)
        defer { window.orderOut(nil) }
        let accessibility = try XCTUnwrap(pane.buttonForTesting(.accessibility))
        let inputMonitoring = try XCTUnwrap(pane.buttonForTesting(.inputMonitoring))
        XCTAssertTrue(window.makeFirstResponder(accessibility))

        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        XCTAssertTrue(window.firstResponder === inputMonitoring)

        // Nothing is left in the text expansion card, so the voice permissions come next.
        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        let voice = try XCTUnwrap(
            descendants(of: pane.view).compactMap { $0 as? VoicePermissionsSectionView }.first
        )
        XCTAssertTrue(window.firstResponder === voice.requestButtonForTesting(.microphone))
    }

    func testStatusChangesAreSpokenOnceAndWaitForDevTypeToBeActive() throws {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        let login = FakeLoginItem(.requiresApproval)
        let pane = makePane(system, login: login)
        let window = show(pane)
        defer { window.orderOut(nil) }
        try XCTSkipUnless(window.isVisible, "No WindowServer")
        pane.reload()
        XCTAssertEqual(system.announced, [])

        system.isActive = false
        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        XCTAssertEqual(system.announced, [], "System Settings is still in front")

        login.state = .enabled
        system.isActive = true
        pane.reload()
        let expected = "\(loc.s("recovery.cap.postEvents")): \(loc.s("recovery.status.granted")). "
            + "\(loc.s("menu.openAtLogin")): \(loc.s("login.state.on"))"
        XCTAssertEqual(system.announced, [expected])
        pane.reload()
        XCTAssertEqual(system.announced.count, 1)
    }

    func testAGrantedRequestIsSpokenOnce() throws {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        system.grantOnRequest = true
        let pane = makePane(system)
        let window = show(pane)
        defer { window.orderOut(nil) }
        try XCTSkipUnless(window.isVisible, "No WindowServer")
        try XCTUnwrap(pane.buttonForTesting(.postEvents)).performClick(nil)
        XCTAssertEqual(
            system.announced,
            ["\(loc.s("recovery.cap.postEvents")): \(loc.s("recovery.status.granted"))"]
        )
    }

    func testGrantOnRequestLeavesNoFeedback() throws {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        system.grantOnRequest = true
        let pane = makePane(system)
        XCTAssertEqual(pane.summaryLabelForTesting.stringValue, loc.s("prefs.permissions.summary.limited"))

        try XCTUnwrap(pane.buttonForTesting(.postEvents)).performClick(nil)
        XCTAssertEqual(system.requests, [.postEvent])
        XCTAssertTrue(pane.feedbackLabelForTesting.isHidden)
        XCTAssertEqual(pane.summaryLabelForTesting.stringValue, loc.s("prefs.permissions.summary.ready"))
    }

    func testSettingsThatDoNotOpenAreExplained() throws {
        let system = FakeSystem()
        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        system.settingsOpens = false
        let pane = makePane(system)
        let button = try XCTUnwrap(pane.buttonForTesting(.inputMonitoring))
        button.performClick(nil)
        button.performClick(nil)
        XCTAssertEqual(
            pane.feedbackLabelForTesting.stringValue,
            PermissionCopy.localized(using: loc).settingsOpenFailureMessage(for: .inputMonitoring)
        )
    }

    func testLoginItemIsTurnedOnAndWaitsForApproval() throws {
        let login = FakeLoginItem(.disabled)
        login.stateAfterEnabling = .requiresApproval
        let pane = makePane(FakeSystem(), login: login)
        let button = try XCTUnwrap(pane.buttonForTesting(.openAtLogin))
        XCTAssertEqual(button.title, loc.s("login.action.turnOn"))

        button.performClick(nil)
        XCTAssertEqual(login.requests, [true])
        XCTAssertEqual(button.title, loc.s("login.action.openSettings"))
        XCTAssertEqual(pane.statusLabelForTesting(.openAtLogin)?.stringValue, loc.s("login.state.waiting"))

        button.performClick(nil)
        XCTAssertEqual(login.settingsOpenCount, 1)
    }

    func testStatusRefreshesDoNotReadTheLoginItem() {
        let system = FakeSystem()
        let login = FakeLoginItem(.disabled)
        let pane = makePane(system, login: login)
        let readsAfterLoading = login.stateReadCount

        pane.refreshPermissions()
        system.snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        pane.tickLiveRefreshForTesting()
        XCTAssertEqual(pane.model?.row(.inputMonitoring)?.status, .missing)
        XCTAssertEqual(login.stateReadCount, readsAfterLoading)

        login.state = .enabled // Changed in System Settings, read when the app activates.
        pane.reload()
        XCTAssertEqual(pane.statusLabelForTesting(.openAtLogin)?.stringValue, loc.s("login.state.on"))
    }

    func testLoginItemFailureIsShownInTheCard() throws {
        let login = FakeLoginItem(.notFound)
        login.failsToChange = true
        let pane = makePane(FakeSystem(), login: login)
        try XCTUnwrap(pane.buttonForTesting(.openAtLogin)).performClick(nil)
        XCTAssertFalse(pane.loginFeedbackLabelForTesting.isHidden)
        XCTAssertTrue(pane.loginFeedbackLabelForTesting.stringValue.contains("Not permitted"))
    }

    func testVoiceRowsAndHelpLinksArePresentAndLabelled() throws {
        let system = FakeSystem()
        let pane = makePane(system)
        XCTAssertTrue(descendants(of: pane.view).contains { $0 is VoicePermissionsSectionView })

        let buttons = descendants(of: pane.view).compactMap { $0 as? CapsuleButton }
        for key in ["menu.recovery", "menu.setupWizard", "menu.diagnostics"] {
            try XCTUnwrap(buttons.first { $0.title == loc.s(key) }, key).performClick(nil)
        }
        XCTAssertEqual(system.opened, ["recovery", "setup", "diagnostics"])
        for button in buttons where !button.isHiddenOrHasHiddenAncestor {
            XCTAssertFalse((button.accessibilityLabel() ?? "").isEmpty)
        }
    }

    // MARK: - Sidebar

    func testSidebarStatusOpensPermissionsAndIsReachableByKeyboard() throws {
        let system = FakeSystem()
        let controller = PreferencesViewController(hotkeyManager: nil, permissions: makePane(system))
        _ = controller.view
        controller.reloadAll()

        let button = try XCTUnwrap(controller.engineStatusButtonForTesting)
        let pill = try XCTUnwrap(controller.engineStatusPillForTesting)
        XCTAssertEqual(button.accessibilityLabel(), pill.text)
        XCTAssertEqual(button.accessibilityHelp(), loc.s("ax.preferences.engineStatus.hint"))

        var visited: [NSView] = []
        var next: NSView? = controller.navRows.first
        while let view = next, !visited.contains(where: { $0 === view }) {
            visited.append(view)
            next = view.nextKeyView
        }
        XCTAssertTrue(visited.contains { $0 === button })

        button.performClick(nil)
        XCTAssertEqual(controller.selectedTab, .permissions)
        controller.select(.general)
        XCTAssertFalse(controller.permissionsPaneForTesting.isLiveRefreshRunningForTesting)
    }

    func testTabOrderAndKeyEquivalents() {
        XCTAssertEqual(
            PreferencesTab.allCases,
            [
                .home, .general, .permissions, .snippets, .stats,
                .hotkeys, .voice, .ai, .advanced, .accessibility
            ]
        )
        let keys = PreferencesTab.allCases.indices.map { SidebarNavRow.keyEquivalent(forIndex: $0) }
        XCTAssertEqual(keys, ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"])
        XCTAssertEqual(SidebarNavRow.keyEquivalent(forIndex: 10), "")
    }

    func testEveryURLTabOpensThePreferencesTabOfTheSameName() {
        XCTAssertEqual(
            DevTypePreferencesTab.allCases.map { String(describing: $0) },
            PreferencesTab.allCases.map { String(describing: $0) }
        )
        XCTAssertEqual(
            DevTypeURLParser.parse("devtype://preferences?tab=permissions"),
            .command(.preferences(tab: .permissions))
        )
        XCTAssertEqual(
            DevTypeURLParser.parse("devtype://preferences?tab=accessibility"),
            .command(.preferences(tab: .accessibility))
        )
    }

    func testHotkeysTabShowsTheDictationShortcutAndLeadsToVoice() throws {
        let pane = HotkeysPreferencesViewController()
        var opened = 0
        pane.onOpenVoiceTab = { opened += 1 }
        _ = pane.view
        pane.reload()

        let expected = HotkeyPreferences.voiceShortcut?.keyCaps.joined(separator: " ") ?? loc.s("shortcut.none")
        XCTAssertEqual(pane.voiceShortcutPillForTesting.text, expected)
        let button = try XCTUnwrap(pane.changeVoiceShortcutButtonForTesting)
        XCTAssertTrue((button.accessibilityLabel() ?? "").hasPrefix(button.title))
        button.performClick(nil)
        XCTAssertEqual(opened, 1)
    }

    // MARK: - Home

    private func makeHome(
        posture: OnboardingPosture,
        snapshot: @escaping () -> PermissionSnapshot,
        voice: @escaping () -> VoicePermissionStatus = {
            VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined)
        },
        openRecovery: @escaping () -> Void = {},
        openVoice: @escaping () -> Void = {}
    ) throws -> HomeViewController {
        let suite = "com.devtype.tests.permissionSurfaces.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        switch posture {
        case .notStarted: break
        case .deferred: ProcessIdentity.markOnboardingDeferred(defaults: defaults)
        case .completedAccessibilityOnly, .completedFull:
            ProcessIdentity.markOnboardingCompleted(
                cdHash: "test-hash",
                path: "/Applications/DevType.app",
                posture: posture,
                defaults: defaults
            )
        }
        let center = NotificationCenter()
        let home = HomeViewController(
            checklistStore: OnboardingChecklistStore(defaults: defaults, notificationCenter: center),
            defaults: defaults,
            permissionSnapshotProvider: snapshot,
            isTapRunningProvider: { true },
            openPermissionRecovery: openRecovery,
            notificationCenter: center,
            openVoicePreferences: openVoice,
            voicePermissionStatusProvider: voice,
            voiceEngineProvider: { .appleSpeech }
        )
        _ = home.view
        return home
    }

    func testHomeNamesLimitedInsertionWithoutClaimingExpansionStopped() throws {
        var snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        var recoveries = 0
        let home = try makeHome(
            posture: .completedFull,
            snapshot: { snapshot },
            openRecovery: { recoveries += 1 }
        )
        let banner = try XCTUnwrap(home.insertionLimitedBannerForTesting)
        XCTAssertFalse(banner.isHidden)
        XCTAssertEqual(home.accessibilityOnlyBannerForTesting?.isHidden, true)
        try XCTUnwrap(home.insertionLimitedFixPermissionsButtonForTesting).performClick(nil)
        XCTAssertEqual(recoveries, 1)

        // A missing core permission has its own, more serious message.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        home.refresh()
        XCTAssertTrue(banner.isHidden)

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        home.refresh()
        XCTAssertTrue(banner.isHidden)
    }

    func testDeferredSetupDoesNotAlsoShowTheLimitedBanner() throws {
        let home = try makeHome(
            posture: .deferred,
            snapshot: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false) }
        )
        XCTAssertEqual(home.setupIncompleteBannerForTesting?.isHidden, false)
        XCTAssertEqual(home.insertionLimitedBannerForTesting?.isHidden, true)
    }

    func testOptionalVoiceRowIsUncountedAndHidesOnceReady() throws {
        var status = VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined)
        var voiceOpens = 0
        let home = try makeHome(
            posture: .completedFull,
            snapshot: { PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true) },
            voice: { status },
            openVoice: { voiceOpens += 1 }
        )
        let row = try XCTUnwrap(home.voiceSetupRowForTesting)
        XCTAssertFalse(row.isHidden)
        XCTAssertTrue(descendants(of: row).allSatisfy { !($0 is HomeChecklistRowButton) })
        XCTAssertEqual(
            descendants(of: home.view).filter { $0 is HomeChecklistRowButton }.count,
            OnboardingChecklistStore.totalMilestoneCount
        )
        XCTAssertTrue(
            home.voiceSetupDetailLabelForTesting.stringValue.contains(loc.s("home.voiceSetup.needsMicrophone"))
        )
        try XCTUnwrap(home.voiceSetupButtonForTesting).performClick(nil)
        XCTAssertEqual(voiceOpens, 1)

        status = VoicePermissionStatus(microphone: .authorized, speechRecognition: .authorized)
        home.refresh()
        XCTAssertTrue(row.isHidden)
    }

    func testVoiceSetupNeedDependsOnTheEngine() {
        typealias Status = VoicePermissionStatus
        let speechOff = Status(microphone: .authorized, speechRecognition: .denied)
        XCTAssertEqual(
            HomeViewController.voiceSetupNeedKey(status: speechOff, engine: .appleSpeech),
            "home.voiceSetup.speechOff"
        )
        XCTAssertNil(HomeViewController.voiceSetupNeedKey(status: speechOff, engine: .whisperLocal))
        XCTAssertNil(HomeViewController.voiceSetupNeedKey(status: speechOff, engine: .gemini))
        XCTAssertEqual(
            HomeViewController.voiceSetupNeedKey(
                status: Status(microphone: .restricted, speechRecognition: .authorized),
                engine: .whisperLocal
            ),
            "home.voiceSetup.managed"
        )
        XCTAssertEqual(
            HomeViewController.voiceSetupNeedKey(
                status: Status(microphone: .denied, speechRecognition: .notDetermined),
                engine: .appleSpeech
            ),
            "home.voiceSetup.microphoneOff"
        )
    }

    // MARK: - Menu

    func testFixPermissionsShowsOnlyForAProblemSetupDoesNotCover() throws {
        for display in [EngineDisplayStatus.needsPermissions, .tapFailed] {
            XCTAssertTrue(AppDelegate.offersFixPermissions(display: display, offersCompleteSetup: false))
            XCTAssertFalse(AppDelegate.offersFixPermissions(display: display, offersCompleteSetup: true))
        }
        for display in [EngineDisplayStatus.active, .paused, .secure] {
            XCTAssertFalse(AppDelegate.offersFixPermissions(display: display, offersCompleteSetup: false))
        }

        let suite = "com.devtype.tests.fixPermissions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appDelegate = AppDelegate()
        appDelegate.onboardingDefaults = defaults
        appDelegate.rebuildMenuForTesting()
        let item = try XCTUnwrap(appDelegate.fixPermissionsMenuItemForTesting)
        XCTAssertEqual(item.title, loc.s("menu.fixPermissions"))
        XCTAssertEqual(item.action, #selector(AppDelegate.openPermissionRecovery(_:)))
        XCTAssertTrue(item.isHidden, "Complete Setup is offered instead until setup is finished")
        XCTAssertEqual(appDelegate.completeSetupMenuItemForTesting?.isHidden, false)
    }
}
