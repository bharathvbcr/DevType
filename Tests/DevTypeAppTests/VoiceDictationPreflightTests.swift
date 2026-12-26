import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// What the user gets back when dictation cannot start: a message, and a button to the fix.
@MainActor
final class VoiceDictationPreflightTests: XCTestCase {
    /// A system prompt that stays open until the test answers it.
    private final class Prompt<Answer: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Answer, Never>?

        var isOpen: Bool {
            lock.lock()
            defer { lock.unlock() }
            return continuation != nil
        }

        func ask() async -> Answer {
            await withCheckedContinuation { continuation in
                store(continuation)
            }
        }

        func answer(_ value: Answer) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }

        private func store(_ newValue: CheckedContinuation<Answer, Never>) {
            lock.lock()
            continuation = newValue
            lock.unlock()
        }
    }

    private final class Outcome: @unchecked Sendable {
        struct ShownError: Equatable {
            let message: String
            let action: VoiceHUDActionKind?
        }

        private let lock = NSLock()
        private var storedErrors: [ShownError] = []
        private var storedNotices: [String] = []
        private var storedModes: [DictationMode] = []
        private var storedCodes: [VoiceTerminalDiagnostic.Code] = []

        var errors: [ShownError] { read { storedErrors } }
        var notices: [String] { read { storedNotices } }
        var startedModes: [DictationMode] { read { storedModes } }
        var terminalCodes: [VoiceTerminalDiagnostic.Code] { read { storedCodes } }

        func record(error message: String, action: VoiceHUDActionKind?) {
            read { storedErrors.append(ShownError(message: message, action: action)) }
        }

        func record(notice: String) { read { storedNotices.append(notice) } }
        func record(started mode: DictationMode) { read { storedModes.append(mode) } }
        func record(terminal code: VoiceTerminalDiagnostic.Code) { read { storedCodes.append(code) } }

        private func read<Value>(_ body: () -> Value) -> Value {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    private let loc = LocalizationManager.shared

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        EventTapEngine.shared.setVoiceSessionActive(false)
        super.tearDown()
    }

    /// Everything granted and installed; each test takes one thing away.
    private func readyEnvironment() -> VoiceDictationPreflightEnvironment {
        var environment = VoiceDictationPreflightEnvironment()
        environment.geminiKeyState = { .available("test-key") }
        environment.whisperModelIsPresent = { true }
        environment.whisperModelIsDownloading = { false }
        environment.microphoneStatus = { .authorized }
        environment.requestMicrophone = { true }
        environment.speechStatus = { .authorized }
        environment.requestSpeech = { .authorized }
        return environment
    }

    private func makeController(
        _ environment: VoiceDictationPreflightEnvironment,
        _ outcome: Outcome
    ) -> VoiceDictationController {
        VoiceDictationController.makeForTesting(
            onHideHUD: {},
            onCloseRecoveryPopover: {},
            preflight: environment,
            onBeginSession: { _, mode in outcome.record(started: mode) },
            onShowError: { message, action in outcome.record(error: message, action: action) },
            onShowReadyNotice: { outcome.record(notice: $0) },
            onPreflightTerminal: { outcome.record(terminal: $0.code) }
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), description)
    }

    /// Lets work that should not have been scheduled land, so its absence means something.
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    // MARK: - Push-to-talk during the first permission prompt

    func testKeyReleasedDuringMicrophonePromptGetsAReadyNoticeAndNeverRecords() {
        let prompt = Prompt<Bool>()
        let outcome = Outcome()
        var environment = readyEnvironment()
        environment.microphoneStatus = { .notDetermined }
        environment.requestMicrophone = { await prompt.ask() }
        let controller = makeController(environment, outcome)

        controller.startPreflightForTesting(mode: .hold, engine: .appleSpeech)
        waitUntil("the microphone prompt opened") { prompt.isOpen }
        controller.releaseHoldDictation()
        XCTAssertEqual(
            controller.lifecyclePhaseForTesting,
            .awaitingPreflight(attempt: 1, holdReleased: true)
        )

        prompt.answer(true)
        waitUntil("the user is told dictation is ready") { !outcome.notices.isEmpty }

        XCTAssertEqual(outcome.notices.count, 1)
        XCTAssertTrue(outcome.startedModes.isEmpty, "Nobody is holding the key any more.")
        XCTAssertTrue(outcome.errors.isEmpty)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
    }

    func testKeyStillHeldAfterMicrophoneGrantStartsRecording() {
        let prompt = Prompt<Bool>()
        let outcome = Outcome()
        var environment = readyEnvironment()
        environment.microphoneStatus = { .notDetermined }
        environment.requestMicrophone = { await prompt.ask() }
        let controller = makeController(environment, outcome)

        controller.startPreflightForTesting(mode: .hold, engine: .appleSpeech)
        waitUntil("the microphone prompt opened") { prompt.isOpen }
        prompt.answer(true)

        waitUntil("the held key starts a session") { outcome.startedModes == [.hold] }
        XCTAssertTrue(outcome.notices.isEmpty)
    }

    func testReleaseIsRememberedAcrossBothPermissionPrompts() {
        let microphonePrompt = Prompt<Bool>()
        let speechPrompt = Prompt<SpeechAuthorization.Status>()
        let outcome = Outcome()
        var environment = readyEnvironment()
        environment.microphoneStatus = { .notDetermined }
        environment.requestMicrophone = { await microphonePrompt.ask() }
        environment.speechStatus = { .notDetermined }
        environment.requestSpeech = { await speechPrompt.ask() }
        let controller = makeController(environment, outcome)

        controller.startPreflightForTesting(mode: .hold, engine: .appleSpeech)
        waitUntil("the microphone prompt opened") { microphonePrompt.isOpen }
        controller.releaseHoldDictation()
        microphonePrompt.answer(true)
        waitUntil("the speech prompt follows") { speechPrompt.isOpen }
        XCTAssertTrue(outcome.notices.isEmpty, "Dictation is not ready until both are answered.")

        speechPrompt.answer(.authorized)
        waitUntil("the user is told dictation is ready") { outcome.notices.count == 1 }
        XCTAssertTrue(outcome.startedModes.isEmpty)
    }

    func testMicrophoneDeniedAfterReleaseStillShowsTheErrorWithItsButton() {
        let prompt = Prompt<Bool>()
        let outcome = Outcome()
        var environment = readyEnvironment()
        environment.microphoneStatus = { .notDetermined }
        environment.requestMicrophone = { await prompt.ask() }
        let controller = makeController(environment, outcome)

        controller.startPreflightForTesting(mode: .hold, engine: .appleSpeech)
        waitUntil("the microphone prompt opened") { prompt.isOpen }
        controller.releaseHoldDictation()
        prompt.answer(false)

        waitUntil("the denial is shown") { !outcome.errors.isEmpty }
        XCTAssertEqual(outcome.errors, [.init(
            message: loc.s("voice.error.microphoneDenied"),
            action: .setup(.systemSettings(.microphone))
        )])
        XCTAssertEqual(outcome.terminalCodes, [.failure(.microphonePermissionDenied)])
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
    }

    func testEscapeAndToggleDuringPromptStillCancelSilently() {
        let cancels: [(String, (VoiceDictationController) -> Void)] = [
            ("Escape", { _ = $0.cancelActiveDictationIfNeeded() }),
            ("toggle", { $0.toggleDictation() })
        ]
        for (label, cancel) in cancels {
            let prompt = Prompt<Bool>()
            let outcome = Outcome()
            var environment = readyEnvironment()
            environment.microphoneStatus = { .notDetermined }
            environment.requestMicrophone = { await prompt.ask() }
            let controller = makeController(environment, outcome)

            controller.startPreflightForTesting(mode: .hold, engine: .appleSpeech)
            waitUntil("the microphone prompt opened") { prompt.isOpen }
            cancel(controller)
            XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle, label)

            prompt.answer(true)
            settle()
            XCTAssertTrue(outcome.startedModes.isEmpty, label)
            XCTAssertTrue(outcome.notices.isEmpty, label)
            XCTAssertTrue(outcome.errors.isEmpty, label)
        }
    }

    // MARK: - Denied and restricted

    func testDeniedMicrophoneIsReportedWithoutAskingAgain() {
        let outcome = Outcome()
        let prompt = Prompt<Bool>()
        var environment = readyEnvironment()
        environment.microphoneStatus = { .denied }
        environment.requestMicrophone = { await prompt.ask() }
        let controller = makeController(environment, outcome)

        controller.startPreflightForTesting(mode: .handsFree, engine: .appleSpeech)
        waitUntil("the denial is shown") { !outcome.errors.isEmpty }
        XCTAssertFalse(prompt.isOpen)
        XCTAssertEqual(outcome.errors.first?.action, .setup(.systemSettings(.microphone)))
    }

    func testRestrictedPermissionsNeverPointAtASwitchTheUserCannotChange() {
        XCTAssertEqual(
            VoicePermissionFailurePresentation.microphone(.restricted),
            .init(messageKey: "voice.error.microphoneRestricted", destination: nil)
        )
        XCTAssertEqual(
            VoicePermissionFailurePresentation.speechRecognition(.restricted),
            .init(
                messageKey: "voice.error.speechRecognitionRestricted",
                destination: .voicePreferences
            )
        )

        let outcome = Outcome()
        var environment = readyEnvironment()
        environment.microphoneStatus = { .restricted }
        let controller = makeController(environment, outcome)
        controller.startPreflightForTesting(mode: .handsFree, engine: .appleSpeech)
        waitUntil("the restriction is explained") { !outcome.errors.isEmpty }
        XCTAssertEqual(
            outcome.errors,
            [.init(message: loc.s("voice.error.microphoneRestricted"), action: nil)]
        )
    }

    func testDeniedSpeechRecognitionBlocksOnlyEnginesThatNeedIt() {
        var environment = readyEnvironment()
        environment.speechStatus = { .denied }

        let blocked = Outcome()
        makeController(environment, blocked)
            .startPreflightForTesting(mode: .handsFree, engine: .appleSpeech)
        waitUntil("Apple Speech is blocked") { !blocked.errors.isEmpty }
        XCTAssertEqual(blocked.errors, [.init(
            message: loc.s("voice.error.speechRecognitionDenied"),
            action: .setup(.systemSettings(.speechRecognition))
        )])

        let whisper = Outcome()
        makeController(environment, whisper).startPreflightForTesting(
            mode: .handsFree,
            engine: .whisperLocal,
            liveRecognitionRequested: true
        )
        XCTAssertEqual(whisper.startedModes, [.handsFree])
    }

    // MARK: - Engine set-up

    func testMissingWhisperModelStopsBeforeTheMicrophone() {
        for (isDownloading, key) in [
            (false, "voice.error.whisperModelMissing"),
            (true, "voice.error.whisperModelDownloading")
        ] {
            let outcome = Outcome()
            let prompt = Prompt<Bool>()
            var environment = readyEnvironment()
            environment.whisperModelIsPresent = { false }
            environment.whisperModelIsDownloading = { isDownloading }
            environment.microphoneStatus = { .notDetermined }
            environment.requestMicrophone = { await prompt.ask() }
            let controller = makeController(environment, outcome)

            controller.startPreflightForTesting(mode: .handsFree, engine: .whisperLocal)
            waitUntil("the missing model is reported") { !outcome.errors.isEmpty }

            XCTAssertEqual(
                outcome.errors,
                [.init(message: loc.s(key), action: .setup(.voicePreferences))]
            )
            XCTAssertEqual(outcome.terminalCodes, [.failure(.modelNotFound)])
            XCTAssertFalse(prompt.isOpen)
            XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        }
    }

    func testMissingGeminiKeyIsReportedBeforeAskingForUploadConsent() {
        var consentPrompts = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in consentPrompts += 1 }
        let states: [(ProviderAPIKeyStore.ReadState, String, FailureCode)] = [
            (.missing, "voice.error.geminiKeyMissing", .missingAPIKey),
            (.unavailable(.invalidData), "voice.error.keychainUnavailable", .credentialUnavailable)
        ]
        for (state, key, code) in states {
            let outcome = Outcome()
            var environment = readyEnvironment()
            environment.geminiKeyState = { state }
            let controller = makeController(environment, outcome)

            controller.startPreflightForTesting(mode: .handsFree, engine: .gemini)
            waitUntil("the key problem is reported") { !outcome.errors.isEmpty }

            XCTAssertEqual(
                outcome.errors,
                [.init(message: loc.s(key), action: .setup(.voicePreferences))]
            )
            XCTAssertEqual(outcome.terminalCodes, [.failure(code)])
        }
        XCTAssertEqual(consentPrompts, 0)
    }

    // MARK: - Failure code routing

    func testOnlySetupFailuresOfferADestination() {
        let expected: [FailureCode: VoiceSetupDestination] = [
            .microphonePermissionDenied: .systemSettings(.microphone),
            .speechRecognitionPermissionDenied: .systemSettings(.speechRecognition),
            .accessibilityPermissionDenied: .systemSettings(.accessibility),
            .noMicrophone: .soundSettings,
            .microphoneStalled: .soundSettings,
            .missingAPIKey: .voicePreferences,
            .credentialUnavailable: .voicePreferences,
            .authFailed: .voicePreferences,
            .cloudAudioConsentRequired: .voicePreferences,
            .modelNotFound: .voicePreferences,
            .modelLoadFailed: .voicePreferences,
            .modelDigestMismatch: .voicePreferences,
            .noReadyProvider: .voicePreferences,
            .endpointUnreachable: .voicePreferences
        ]
        for code in FailureCode.allCases {
            XCTAssertEqual(
                VoiceDictationController.setupDestination(for: code),
                expected[code],
                code.rawValue
            )
        }
    }
}
