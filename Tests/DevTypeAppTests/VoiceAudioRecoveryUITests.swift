import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
private final class FakeRecoveryAudioPlaybackBackend: DictationAudioPlaybackBackend {
    let url: URL
    var duration: TimeInterval
    var currentTime: TimeInterval = 0
    private(set) var isPlaying = false
    var onDidFinish: (() -> Void)?

    private(set) var playCallCount = 0
    private(set) var pauseCallCount = 0
    private(set) var stopCallCount = 0

    init(url: URL, duration: TimeInterval = 12.0) {
        self.url = url
        self.duration = duration
    }

    @discardableResult
    func play() -> Bool {
        playCallCount += 1
        isPlaying = true
        return true
    }

    func pause() {
        pauseCallCount += 1
        isPlaying = false
    }

    func stop() {
        stopCallCount += 1
        isPlaying = false
        currentTime = 0
    }
}

private enum FakeAudioDecodeError: Error {
    case unfinalizedCapture
}

@MainActor
final class VoiceAudioRecoveryUITests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        VoicePreferences.resetAllForTesting()
        VoicePreferences.speechEngine = .appleSpeech
    }

    override func tearDown() {
        ToastPanel.dismiss()
        VoicePreferences.resetAllForTesting()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeAudioOnlySession(audioBytes: Int = 40_000) throws -> RecoverableVoiceSession {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-audio-recovery-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        let audioURL = dir.appendingPathComponent("capture.caf")
        try Data(repeating: 0x41, count: audioBytes).write(to: audioURL)

        let snapshot = VoiceSessionSnapshot(
            generation: SessionGeneration(rawValue: 1),
            speechProvider: SpeechProviderDescriptor(
                id: VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy,
                displayName: "Apple Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: VoiceSessionSnapshotFactory.ProviderID.deterministicCorrector,
                displayName: "Built-in",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: TargetLease(bundleIdentifier: "com.example.editor", processIdentifier: 1_234)
        )
        return RecoverableVoiceSession(
            snapshot: snapshot,
            directoryURL: dir,
            audioFileURL: audioURL,
            rawTranscript: nil,
            finalTranscript: nil,
            receipt: nil,
            isDelivered: false
        )
    }

    private nonisolated static func makeRetranscriptionResult(
        text: String
    ) -> VoiceSessionCoordinator.RetranscriptionResult {
        let speechProvider = SpeechProviderDescriptor(
            id: VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy,
            displayName: "Apple Speech",
            modelVersion: "1",
            privacyRoute: .onDeviceOnly
        )
        let raw = RawTranscript(
            text: text,
            localeIdentifier: "en_US",
            providerID: speechProvider.id,
            modelVersion: "1"
        )
        let final = FinalTranscript(
            text: text,
            rawTranscript: raw,
            correctionCandidate: nil,
            validationOutcome: .notApplicable
        )
        return VoiceSessionCoordinator.RetranscriptionResult(
            rawTranscript: raw,
            finalTranscript: final,
            resolvedSpeechProvider: speechProvider,
            resolvedCorrectionProvider: nil
        )
    }

    func testRecoveredDictationWindowAudioOnlyEnablesCopyAndInsertAfterRetranscription() async throws {
        _ = NSApplication.shared
        let session = try makeAudioOnlySession()
        var createdBackends: [FakeRecoveryAudioPlaybackBackend] = []
        let player = DictationAudioPlayer { url in
            let backend = FakeRecoveryAudioPlaybackBackend(url: url, duration: 9.0)
            createdBackends.append(backend)
            return backend
        }

        let expectedTranscript = "Recovered dictation from saved audio."
        let controller = RecoveredDictationWindowController(
            session: session,
            audioPlayer: player,
            retranscribeHandler: { _, _, _ in
                Self.makeRetranscriptionResult(text: expectedTranscript)
            }
        )
        defer { controller.close() }

        let audioView = try XCTUnwrap(controller.audioRecoveryViewForTesting)
        XCTAssertTrue(audioView.playPauseButton.isEnabled)
        XCTAssertTrue(audioView.retranscribeButton.isEnabled)
        XCTAssertFalse(controller.copyButtonForTesting.isEnabled)
        XCTAssertFalse(controller.insertButtonForTesting.isEnabled)

        audioView.playPauseButton.performClick(nil)
        XCTAssertEqual(createdBackends.count, 1)
        XCTAssertTrue(player.isPlaying)

        audioView.retranscribeButton.performClick(nil)
        await audioView.retranscribeTaskForTesting?.value

        XCTAssertEqual(controller.transcriptTextViewForTesting.string, expectedTranscript)
        XCTAssertTrue(controller.copyButtonForTesting.isEnabled)
        XCTAssertTrue(controller.insertButtonForTesting.isEnabled)
        XCTAssertFalse(player.isPlaying)
    }

    func testVoiceRecoveryPopoverAudioOnlyTransitionsToTranscriptOnRetranscription() async throws {
        _ = NSApplication.shared
        let session = try makeAudioOnlySession()
        var createdBackends: [FakeRecoveryAudioPlaybackBackend] = []
        let player = DictationAudioPlayer { url in
            let backend = FakeRecoveryAudioPlaybackBackend(url: url, duration: 7.0)
            createdBackends.append(backend)
            return backend
        }

        var copiedText: String?
        var insertedPayload: (VoiceSessionID, String)?
        let expectedTranscript = "Transcribed inside the recovery popover."
        let viewController = VoiceRecoveryPopoverViewController(
            content: .recoveredAudio(session: session),
            onCopy: { copiedText = $0 },
            onInsert: { insertedPayload = ($0.id, $1) },
            onDiscard: { _ in },
            onRetry: {},
            onClose: {},
            audioPlayer: player,
            retranscribeHandler: { _, _, _ in
                Self.makeRetranscriptionResult(text: expectedTranscript)
            }
        )
        _ = viewController.view

        let audioView = try XCTUnwrap(viewController.audioRecoveryViewForTesting)
        let copyButton = try XCTUnwrap(viewController.copyButtonForTesting)
        let insertButton = try XCTUnwrap(viewController.insertButtonForTesting)

        XCTAssertTrue(audioView.playPauseButton.isEnabled)
        XCTAssertTrue(audioView.retranscribeButton.isEnabled)
        XCTAssertFalse(copyButton.isEnabled)
        XCTAssertFalse(insertButton.isEnabled)

        audioView.playPauseButton.performClick(nil)
        XCTAssertEqual(createdBackends.count, 1)
        XCTAssertTrue(player.isPlaying)

        audioView.retranscribeButton.performClick(nil)
        await audioView.retranscribeTaskForTesting?.value

        XCTAssertEqual(viewController.transcriptTextViewForTesting?.string, expectedTranscript)
        XCTAssertTrue(copyButton.isEnabled)
        XCTAssertTrue(insertButton.isEnabled)

        copyButton.performClick(nil)
        XCTAssertEqual(copiedText, expectedTranscript)

        insertButton.performClick(nil)
        XCTAssertEqual(insertedPayload?.0, session.id)
        XCTAssertEqual(insertedPayload?.1, expectedTranscript)
    }

    func testLiveDictationNotificationStopsPlaybackAndCancelsInFlightRetranscription() async throws {
        _ = NSApplication.shared
        let session = try makeAudioOnlySession()
        let player = DictationAudioPlayer { url in
            FakeRecoveryAudioPlaybackBackend(url: url, duration: 8.0)
        }

        let startedExpectation = expectation(description: "retranscription started")
        let cancelledExpectation = expectation(description: "retranscription cancelled")
        let controller = RecoveredDictationWindowController(
            session: session,
            audioPlayer: player,
            retranscribeHandler: { _, _, _ in
                startedExpectation.fulfill()
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    cancelledExpectation.fulfill()
                    throw error
                }
                return Self.makeRetranscriptionResult(text: "should not complete")
            }
        )
        defer { controller.close() }

        let audioView = try XCTUnwrap(controller.audioRecoveryViewForTesting)
        audioView.playPauseButton.performClick(nil)
        XCTAssertTrue(player.isPlaying)

        NotificationCenter.default.post(name: .devTypeVoiceLiveDictationWillStart, object: nil)
        XCTAssertFalse(player.isPlaying)

        audioView.retranscribeButton.performClick(nil)
        await fulfillment(of: [startedExpectation], timeout: 2.0)

        NotificationCenter.default.post(name: .devTypeVoiceLiveDictationWillStart, object: nil)
        await fulfillment(of: [cancelledExpectation], timeout: 2.0)
        await audioView.retranscribeTaskForTesting?.value

        XCTAssertFalse(controller.copyButtonForTesting.isEnabled)
        XCTAssertFalse(controller.insertButtonForTesting.isEnabled)
    }

    func testUnfinalizedCaptureDecodeFailureShowsMessageAndPreservesSession() throws {
        _ = NSApplication.shared
        let session = try makeAudioOnlySession()
        let player = DictationAudioPlayer { _ in
            throw FakeAudioDecodeError.unfinalizedCapture
        }
        var discardCalled = false
        let controller = RecoveredDictationWindowController(
            session: session,
            audioPlayer: player,
            discardHandler: { _ in
                discardCalled = true
                return true
            }
        )
        defer { controller.close() }

        let audioView = try XCTUnwrap(controller.audioRecoveryViewForTesting)
        audioView.playPauseButton.performClick(nil)

        let expectedMessage = LocalizationManager.shared.s("voice.recovery.audioDecodeFailed")
        XCTAssertEqual(audioView.retranscribeStatusLabel.stringValue, expectedMessage)
        XCTAssertFalse(audioView.retranscribeStatusLabel.isHidden)
        XCTAssertFalse(audioView.playPauseButton.isEnabled)
        XCTAssertFalse(audioView.retranscribeButton.isEnabled)
        XCTAssertTrue(controller.deleteButtonForTesting.isEnabled)
        XCTAssertFalse(discardCalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(session.audioFileURL).path))
    }

    func testAudioOnlyRecoveryLocalizationKeysExistAcrossAllLanguages() {
        let keys = [
            "activity.recovery.activityDetails.audioOnly",
            "activity.recovery.guidance.audioOnly",
            "voice.recovery.audioOnly",
            "voice.recovery.audioDecodeFailed"
        ]
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            for key in keys {
                let value = LocalizationManager.shared.s(key)
                XCTAssertFalse(value.isEmpty, "Empty localization for \(key) in \(language.rawValue)")
                XCTAssertNotEqual(value, key, "Missing localization for \(key) in \(language.rawValue)")
            }
        }
    }
}
