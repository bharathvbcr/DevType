import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Microphone and Speech Recognition in Setup and Permission Recovery.
@MainActor
final class VoicePermissionsSectionTests: XCTestCase {
    private typealias Access = VoicePermissionStatus.Access

    private static let granted = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
    private var previousLanguage: AppLanguage = .system
    /// Stands in for macOS: the views read it, the tests change it.
    private final class FakeStatus {
        var value = VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined)
    }

    private var fake = FakeStatus()
    private var status: VoicePermissionStatus {
        get { fake.value }
        set { fake.value = newValue }
    }

    private var statusProvider: () -> VoicePermissionStatus {
        { [fake] in fake.value }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        ThemeEngine.shared.resetSimulation()
        fake = FakeStatus()
    }

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    private func makeSection(
        request: @escaping VoicePermissionsSectionView.RequestHandler = { _ in }
    ) -> VoicePermissionsSectionView {
        VoicePermissionsSectionView(statusProvider: statusProvider, requestHandler: request)
    }

    private func makeRecovery() -> PermissionRecoveryController {
        let coordinatorStatus = PermissionCoordinator.Status(
            snapshot: Self.granted,
            tapRunning: true,
            recommendsRelaunchForAX: false
        )
        return PermissionRecoveryController(
            permissionSnapshotProvider: { Self.granted },
            voiceStatusProvider: statusProvider,
            voiceRequestHandler: { _ in },
            bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
            siblingPathsProvider: { [] },
            refreshCoordinatorStatus: { _ in coordinatorStatus },
            latestCoordinatorStatusProvider: { coordinatorStatus },
            engineStateProvider: {
                .init(isEnabled: true, isSecureInputActive: false, hasAttemptedTapStart: true)
            }
        )
    }

    private func makeSetup(openSettings: @escaping (PermissionKind) -> Void = { _ in }) -> PermissionOnboardingController {
        PermissionOnboardingController(
            permissionSnapshotProvider: { Self.granted },
            voiceStatusProvider: statusProvider,
            voiceRequestHandler: { _ in },
            isTapRunningProvider: { true },
            openSettingsHandler: openSettings,
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            onFinished: { _ in }
        )
    }

    /// macOS shows its prompt once. After that a Request button would do nothing, so the row must
    /// offer System Settings instead — and nothing at all when the user cannot change it.
    func testEachStateOffersOnlyTheActionThatWorks() throws {
        let expected: [(access: Access, request: Bool, settings: Bool)] = [
            (.notDetermined, true, false),
            (.denied, false, true),
            (.authorized, false, false),
            (.restricted, false, false)
        ]
        XCTAssertEqual(Set(expected.map(\.access)), Set(Access.allCases))
        let section = makeSection()
        for kind in [PermissionKind.microphone, .speechRecognition] {
            for (access, showsRequest, showsSettings) in expected {
                // The other permission stays granted, so a mixed-up row fails here.
                status = kind == .microphone
                    ? VoicePermissionStatus(microphone: access, speechRecognition: .authorized)
                    : VoicePermissionStatus(microphone: .authorized, speechRecognition: access)
                section.refresh()
                let request = try XCTUnwrap(section.requestButtonForTesting(kind))
                let settings = try XCTUnwrap(section.settingsButtonForTesting(kind))
                XCTAssertEqual(!request.isHidden, showsRequest, "\(kind) \(access)")
                XCTAssertEqual(!settings.isHidden, showsSettings, "\(kind) \(access)")
                let label = try XCTUnwrap(section.rowForTesting(kind)).statusLabel
                XCTAssertFalse(label.stringValue.isEmpty)
                XCTAssertEqual(label.accessibilityValue() as? String, label.stringValue)
            }
        }
    }

    func testRequestAsksForItsOwnPermissionOnceAndRendersTheAnswer() async throws {
        var asked: [PermissionKind] = []
        var release: CheckedContinuation<Void, Never>?
        let started = expectation(description: "macOS was asked")
        let finished = expectation(description: "answer announced")
        let section = makeSection { kind in
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    asked.append(kind)
                    release = continuation
                    started.fulfill()
                }
            }
        }
        var announced: [String] = []
        section.onRequestFinished = {
            announced.append($0)
            finished.fulfill()
        }

        let microphone = try XCTUnwrap(section.requestButtonForTesting(.microphone))
        let speech = try XCTUnwrap(section.requestButtonForTesting(.speechRecognition))
        microphone.performClick(nil)
        await fulfillment(of: [started], timeout: 5)
        XCTAssertFalse(microphone.isEnabled)
        XCTAssertFalse(speech.isEnabled, "A second prompt must wait for the first")
        speech.performClick(nil)

        status.microphone = .authorized
        try XCTUnwrap(release).resume()
        await fulfillment(of: [finished], timeout: 5)

        XCTAssertEqual(asked, [.microphone])
        XCTAssertTrue(microphone.isHidden)
        XCTAssertTrue(speech.isEnabled)
        XCTAssertEqual(announced, ["Microphone: \(LocalizationManager.shared.s("recovery.status.granted"))"])
    }

    func testRequestsAreQuietWhereARequiredPermissionMayBeMissing() throws {
        let strong = makeSection()
        let quiet = VoicePermissionsSectionView(
            statusProvider: statusProvider,
            requestHandler: { _ in },
            emphasizesRequests: false
        )
        for kind in [PermissionKind.microphone, .speechRecognition] {
            XCTAssertEqual(try XCTUnwrap(strong.requestButtonForTesting(kind)).buttonStyle, .primary)
            XCTAssertEqual(try XCTUnwrap(quiet.requestButtonForTesting(kind)).buttonStyle, .secondary)
        }
    }

    // MARK: Changes made in System Settings

    func testChangesMadeElsewhereAreSpokenOnceAndOnlyWhileDevTypeIsActive() {
        let center = NotificationCenter()
        let activity = Activity()
        let section = VoicePermissionsSectionView(
            statusProvider: statusProvider,
            requestHandler: { _ in },
            isAppActive: { activity.isActive },
            notificationCenter: center
        )
        var spoken: [String] = []
        section.onStatusChanged = { spoken.append($0) }
        let loc = LocalizationManager.shared

        status.speechRecognition = .denied
        section.refresh()
        XCTAssertEqual(spoken, [], "A section nobody can see stays silent")

        let window = makeWindow(containing: [section])
        defer { window.close() }
        window.orderFrontRegardless()
        section.refresh()
        XCTAssertEqual(spoken, [], "Opening the window is not a change")

        activity.isActive = false
        status.microphone = .denied
        section.refresh()
        status.microphone = .authorized
        section.refresh()
        XCTAssertEqual(spoken, [], "VoiceOver is speaking for System Settings")

        activity.isActive = true
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        section.refresh()
        XCTAssertEqual(spoken, ["Microphone: \(loc.s("recovery.status.granted"))"])
    }

    private final class Activity {
        var isActive = true
    }

    // MARK: Keyboard focus

    private func makeWindow(containing views: [NSView]) -> NSWindow {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = stack
        return window
    }

    /// Setup's Done step in small: the section, Back, then Finish, which is where the window
    /// would send lost focus and where Space closes Setup.
    private func requestFromTheKeyboard(
        answer: Access,
        meanwhile: (NSWindow, _ back: NSButton, _ finish: NSButton) -> Void = { _, _, _ in }
    ) async throws -> (section: VoicePermissionsSectionView, window: NSWindow, manager: WindowFocusManager, back: NSButton) {
        var release: CheckedContinuation<Void, Never>?
        let started = expectation(description: "macOS was asked")
        let finished = expectation(description: "answered")
        let section = makeSection { _ in
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    release = continuation
                    started.fulfill()
                }
            }
        }
        section.onRequestFinished = { _ in finished.fulfill() }
        let back = NSButton(title: "Back", target: nil, action: nil)
        let finish = NSButton(title: "Finish", target: nil, action: nil)
        finish.keyEquivalent = "\r"
        let window = makeWindow(containing: [section, finish, back])
        let manager = WindowFocusManager()
        manager.attach(to: window, preferredInitialFirstResponder: { finish })

        let request = try XCTUnwrap(section.requestButtonForTesting(.microphone))
        XCTAssertTrue(window.makeFirstResponder(request))
        request.performClick(nil)
        await fulfillment(of: [started], timeout: 5)
        manager.rebuildNow()
        XCTAssertTrue(window.firstResponder === back, "Space must not finish Setup while macOS asks")

        meanwhile(window, back, finish)
        status.microphone = answer
        try XCTUnwrap(release).resume()
        await fulfillment(of: [finished], timeout: 5)
        manager.rebuildNow()
        return (section, window, manager, back)
    }

    func testFocusReturnsToTheRowThatAsked() async throws {
        let denied = try await requestFromTheKeyboard(answer: .denied)
        XCTAssertTrue(denied.window.firstResponder === denied.section.settingsButtonForTesting(.microphone))
        denied.window.close()

        status = VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined)
        let granted = try await requestFromTheKeyboard(answer: .authorized)
        XCTAssertTrue(granted.window.firstResponder === granted.section.requestButtonForTesting(.speechRecognition))
        granted.window.close()

        status = VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined)
        let unanswered = try await requestFromTheKeyboard(answer: .notDetermined)
        XCTAssertTrue(unanswered.window.firstResponder === unanswered.section.requestButtonForTesting(.microphone))
        unanswered.window.close()
    }

    /// The real windows: after a grant the keyboard is on the next permission, not on Finish in
    /// Setup or on the tabs in Recovery.
    func testAGrantMovesFocusToTheNextPermissionInSetupAndRecovery() async throws {
        let setup = makeSetup()
        _ = setup.view
        setup.setStepForTesting(.done)
        let recovery = makeRecovery()
        _ = recovery.view
        recovery.refreshPermissionsForTesting()
        // Arriving on Done queues focus for the try-it field, long before anyone can press a button.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let hosts = [
            (name: "Setup", view: setup.view, section: setup.voiceSectionForTesting),
            (name: "Recovery", view: recovery.view, section: recovery.voiceSectionForTesting)
        ]
        for host in hosts {
            status = VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined)
            host.section.refresh()
            let window = makeWindow(containing: [host.view])
            defer { window.close() }
            let request = try XCTUnwrap(host.section.requestButtonForTesting(.microphone))
            let next = try XCTUnwrap(host.section.requestButtonForTesting(.speechRecognition))
            XCTAssertTrue(window.makeFirstResponder(request), host.name)
            request.performClick(nil)
            status.microphone = .authorized
            for _ in 0..<1_000 where window.firstResponder !== next {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertTrue(window.firstResponder === next, host.name)
        }
    }

    func testFocusStaysWhereTheUserMovedItDuringTheRequest() async throws {
        var chosen: NSButton?
        let moved = try await requestFromTheKeyboard(answer: .authorized) { window, _, finish in
            window.makeFirstResponder(finish)
            chosen = finish
        }
        defer { moved.window.close() }
        XCTAssertTrue(moved.window.firstResponder === chosen)
    }

    func testRecoveryShowsVoicePermissionsAndPicksUpChangesMadeInSettings() throws {
        let controller = makeRecovery()
        _ = controller.view
        controller.refreshPermissionsForTesting()
        let section = controller.voiceSectionForTesting
        let label = try XCTUnwrap(section.rowForTesting(.microphone)).statusLabel
        XCTAssertFalse(section.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(label.stringValue, LocalizationManager.shared.s("status.notRequested"))

        // Same three core permissions: only the voice state moves.
        status.microphone = .denied
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting(), "A voice change must trigger a refresh")
        XCTAssertEqual(label.stringValue, LocalizationManager.shared.s("status.denied"))
        XCTAssertFalse(controller.handleLiveRefreshTickForTesting(), "An unchanged tick must not")
    }

    func testSetupOffersVoicePermissionsOnTheDoneStepWithoutGatingFinish() throws {
        var opened: [PermissionKind] = []
        status = VoicePermissionStatus(microphone: .denied, speechRecognition: .notDetermined)
        let controller = makeSetup { opened.append($0) }
        _ = controller.view
        controller.setStepForTesting(.inputMonitoring)
        XCTAssertTrue(controller.isVoiceSectionHiddenForTesting)

        controller.setStepForTesting(.done)
        XCTAssertFalse(controller.isVoiceSectionHiddenForTesting)
        try XCTUnwrap(controller.voiceSectionForTesting.settingsButtonForTesting(.microphone)).performClick(nil)
        XCTAssertEqual(opened, [.microphone])
        let speech = try XCTUnwrap(controller.voiceSectionForTesting.requestButtonForTesting(.speechRecognition))
        XCTAssertFalse(speech.isHidden)
        XCTAssertTrue(
            try XCTUnwrap(controller.primaryButtonForTesting).isEnabled,
            "Voice permissions are optional"
        )
    }

    /// Voice preferences knows the engine, so its Speech Recognition row says what the permission
    /// is for, and stops asking where nothing would use it.
    func testEngineContextDecidesWhetherSpeechRecognitionIsWorthAskingFor() throws {
        let engineContext = Context()
        let section = VoicePermissionsSectionView(
            statusProvider: statusProvider,
            requestHandler: { _ in },
            showsHeader: false,
            context: { engineContext.value }
        )
        let request = try XCTUnwrap(section.requestButtonForTesting(.speechRecognition))
        let settings = try XCTUnwrap(section.settingsButtonForTesting(.speechRecognition))
        for engine in TranscriptionEngine.allCases {
            for isLive in [false, true] {
                engineContext.value = .init(engine: engine, liveRecognitionRequested: isLive)
                let isUsed = engine.usesAppleSpeechForFinalTranscript || isLive
                status.speechRecognition = .notDetermined
                section.refresh()
                XCTAssertEqual(!request.isHidden, isUsed, "\(engine) live=\(isLive)")
                status.speechRecognition = .denied
                section.refresh()
                XCTAssertEqual(!settings.isHidden, isUsed, "\(engine) live=\(isLive)")
                XCTAssertFalse(
                    try XCTUnwrap(section.requestButtonForTesting(.microphone)).isHidden,
                    "Every engine needs the microphone"
                )
            }
        }
    }

    private final class Context {
        var value = VoicePermissionsSectionView.EngineContext(engine: .appleSpeech, liveRecognitionRequested: false)
    }

    func testButtonsNameTheirPermissionForVoiceOver() throws {
        let section = makeSection()
        let microphone = try XCTUnwrap(section.requestButtonForTesting(.microphone)?.accessibilityLabel())
        let speech = try XCTUnwrap(section.requestButtonForTesting(.speechRecognition)?.accessibilityLabel())
        XCTAssertTrue(microphone.contains(LocalizationManager.shared.s("permission.cap.microphone")))
        XCTAssertTrue(speech.contains(LocalizationManager.shared.s("permission.cap.speechRecognition")))
    }

    func testRestrictedPermissionSaysWhyThereIsNoButton() {
        let reason = LocalizationManager.shared.s("permission.voice.restricted")
        let section = makeSection()
        func showsReason() -> Bool {
            var pending: [NSView] = [section]
            while let view = pending.popLast() {
                if (view as? NSTextField)?.stringValue.contains(reason) == true { return true }
                pending += view.subviews
            }
            return false
        }
        XCTAssertFalse(showsReason())
        status.microphone = .restricted
        section.refresh()
        XCTAssertTrue(showsReason())
    }

    /// Granting everything removes the buttons; the row must give their space back.
    func testRowWithoutButtonsIsShorter() {
        let section = makeSection()
        section.widthAnchor.constraint(equalToConstant: 560).isActive = true
        section.layoutSubtreeIfNeeded()
        let before = section.fittingSize.height
        status = VoicePermissionStatus(microphone: .authorized, speechRecognition: .authorized)
        section.refresh()
        section.layoutSubtreeIfNeeded()
        XCTAssertLessThan(section.fittingSize.height, before - 40)
    }
}
