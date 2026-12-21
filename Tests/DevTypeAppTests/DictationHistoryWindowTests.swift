import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
private final class FakeAudioPlaybackBackend: DictationAudioPlaybackBackend {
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

    func simulateFinish() {
        isPlaying = false
        currentTime = 0
        onDidFinish?()
    }
}

@MainActor
final class DictationHistoryWindowTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        ToastPanel.dismiss()
        VoicePreferences.resetAllForTesting()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        super.tearDown()
    }

    // MARK: - DictationAudioPlayer

    func testAudioPlayerPlayPauseSeekFinishAndStop() {
        var createdBackends: [FakeAudioPlaybackBackend] = []
        let player = DictationAudioPlayer { url in
            let backend = FakeAudioPlaybackBackend(url: url, duration: 10.0)
            createdBackends.append(backend)
            return backend
        }

        let url = URL(fileURLWithPath: "/tmp/test-capture.caf")
        XCTAssertTrue(player.load(url: url))
        XCTAssertEqual(player.state.loadedURL, url)
        XCTAssertEqual(player.state.duration, 10.0, accuracy: 0.001)
        XCTAssertFalse(player.state.isPlaying)

        XCTAssertTrue(player.togglePlayPause())
        XCTAssertTrue(player.state.isPlaying)

        player.seek(to: 4.5)
        XCTAssertEqual(player.state.currentTime, 4.5, accuracy: 0.001)

        XCTAssertTrue(player.togglePlayPause())
        XCTAssertFalse(player.state.isPlaying)

        XCTAssertTrue(player.play())
        createdBackends.first?.simulateFinish()
        XCTAssertFalse(player.state.isPlaying)
        XCTAssertEqual(player.state.currentTime, 0, accuracy: 0.001)

        XCTAssertTrue(player.play())
        player.stopPlaybackOnly()
        XCTAssertFalse(player.state.isPlaying)
        XCTAssertEqual(player.state.loadedURL, url)

        player.stop()
        XCTAssertEqual(player.state, .empty)
    }

    // MARK: - DictationHistoryWindowController

    func testHistoryWindowSearchSelectionPlaybackStopAndDeletion() throws {
        _ = NSApplication.shared

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-history-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = VoiceSessionStore(baseDirectory: base)
        let now = Date()
        let firstID = try writeSession(
            store: store,
            createdAt: now,
            text: "First alpha dictation transcript.",
            bundleID: "com.example.alpha",
            delivered: true
        )
        let secondID = try writeSession(
            store: store,
            createdAt: now.addingTimeInterval(-60),
            text: "Second beta dictation transcript.",
            bundleID: "com.example.beta",
            delivered: false
        )

        var backends: [FakeAudioPlaybackBackend] = []
        let player = DictationAudioPlayer { url in
            let backend = FakeAudioPlaybackBackend(url: url, duration: 5.0)
            backends.append(backend)
            return backend
        }

        let controller = DictationHistoryWindowController(
            recoveryService: VoiceRecoveryService(),
            baseDirectory: base,
            audioPlayer: player
        )
        defer { controller.close() }

        XCTAssertEqual(controller.sessions.map(\.id), [firstID, secondID])
        XCTAssertEqual(controller.selectedSession?.id, firstID)
        XCTAssertEqual(controller.transcriptTextView.string, "First alpha dictation transcript.")

        // Start playback on first session; switching to second session must stop playback.
        XCTAssertTrue(player.play())
        XCTAssertTrue(player.state.isPlaying)

        controller.selectSession(controller.sessions[1])
        XCTAssertEqual(controller.selectedSession?.id, secondID)
        XCTAssertFalse(player.state.isPlaying)
        XCTAssertEqual(backends.first?.stopCallCount ?? 0, 1)

        // Starting live dictation via notification must stop active playback.
        XCTAssertTrue(player.play())
        XCTAssertTrue(player.state.isPlaying)
        NotificationCenter.default.post(name: .devTypeVoiceLiveDictationWillStart, object: nil)
        XCTAssertFalse(player.state.isPlaying)

        // Closing the window must stop playback.
        XCTAssertTrue(player.play())
        XCTAssertTrue(player.state.isPlaying)
        controller.window?.close()
        XCTAssertFalse(player.state.isPlaying)

        // Search filtering narrows sessions by transcript text.
        controller.applySearchQuery("alpha")
        XCTAssertEqual(controller.sessions.map(\.id), [firstID])
        controller.applySearchQuery("")
        XCTAssertEqual(controller.sessions.count, 2)

        // Delete Audio removes only capture.caf and keeps transcript.
        let firstSession = try XCTUnwrap(controller.sessions.first { $0.id == firstID })
        XCTAssertTrue(controller.performDeleteAudio(for: firstSession))
        let updatedFirst = try XCTUnwrap(controller.sessions.first { $0.id == firstID })
        XCTAssertNil(updatedFirst.audioFileURL)
        XCTAssertEqual(updatedFirst.finalTranscript?.text, "First alpha dictation transcript.")

        // Delete Session removes the entire directory.
        let secondSession = try XCTUnwrap(controller.sessions.first { $0.id == secondID })
        XCTAssertTrue(controller.performDeleteSession(secondSession))
        XCTAssertEqual(controller.sessions.map(\.id), [firstID])
    }

    // MARK: - Helpers

    @discardableResult
    private func writeSession(
        store: VoiceSessionStore,
        createdAt: Date,
        text: String,
        bundleID: String,
        delivered: Bool
    ) throws -> VoiceSessionID {
        let sessionID = VoiceSessionID()
        let snapshot = VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            createdAt: createdAt,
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
            targetLease: TargetLease(bundleIdentifier: bundleID, processIdentifier: 1_234)
        )
        let dir = try store.createSession(snapshot: snapshot)
        let audioURL = dir.appendingPathComponent("capture.caf")
        try Data(repeating: 0x01, count: 1_024).write(to: audioURL)
        let raw = RawTranscript(
            text: text,
            localeIdentifier: "en_US",
            providerID: snapshot.speechProvider.id,
            modelVersion: "1"
        )
        try store.saveRawTranscript(raw, for: sessionID)
        let final = FinalTranscript(
            text: text,
            rawTranscript: raw,
            correctionCandidate: nil,
            validationOutcome: .notApplicable
        )
        try store.saveFinalTranscript(final, for: sessionID)
        if delivered {
            let receipt = DeliveryReceipt(
                sessionID: sessionID,
                generation: snapshot.generation,
                targetLease: snapshot.targetLease,
                deliveredTextLength: text.count,
                evidenceQuality: .verifiedDirectAX
            )
            try store.saveDeliveryReceipt(receipt, for: sessionID)
        }
        return sessionID
    }
}
