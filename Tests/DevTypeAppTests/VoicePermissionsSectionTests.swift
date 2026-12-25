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
