import AVFoundation
import Foundation
import XCTest
@testable import ExpanderEngine

final class VoiceHistoryAndRetranscriptionTests: XCTestCase {

    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    // MARK: - VoicePreferences Retention & Storage Cap

    func testVoicePreferencesRetentionAndDiskCapDefaultsAndClamping() {
        VoicePreferences.resetAllForTesting()

        XCTAssertEqual(
            VoicePreferences.audioRetentionSeconds,
            VoicePreferences.defaultAudioRetentionSeconds
        )
        XCTAssertEqual(
            VoicePreferences.transcriptRetentionSeconds,
            VoicePreferences.defaultTranscriptRetentionSeconds
        )
        XCTAssertEqual(
            VoicePreferences.historyMaxDiskBytes,
            VoicePreferences.defaultHistoryMaxDiskBytes
        )
        XCTAssertEqual(
            VoicePreferences.historyMaxSessions,
            VoicePreferences.defaultHistoryMaxSessions
        )

        VoicePreferences.audioRetentionSeconds = -10 // invalid negative -> default
        XCTAssertEqual(
            VoicePreferences.audioRetentionSeconds,
            VoicePreferences.defaultAudioRetentionSeconds
        )

        VoicePreferences.transcriptRetentionSeconds = 0 // invalid non-positive -> default
        XCTAssertEqual(
            VoicePreferences.transcriptRetentionSeconds,
            VoicePreferences.defaultTranscriptRetentionSeconds
        )

        VoicePreferences.historyMaxDiskBytes = 1_024 // below minimum (1 MB)
        XCTAssertEqual(
            VoicePreferences.historyMaxDiskBytes,
            VoicePreferences.minimumHistoryMaxDiskBytes
        )

        VoicePreferences.historyMaxSessions = 0 // below minimum (1)
        XCTAssertEqual(VoicePreferences.historyMaxSessions, 1)

        VoicePreferences.audioRetentionSeconds = VoicePreferences.AudioRetentionPreset.threeDays.rawValue
        VoicePreferences.transcriptRetentionSeconds = VoicePreferences.TranscriptRetentionPreset.thirtyDays.rawValue
        VoicePreferences.historyMaxDiskBytes = VoicePreferences.HistoryDiskCapPreset.mb500.rawValue
        XCTAssertEqual(VoicePreferences.audioRetentionSeconds, 3 * 24 * 3_600)
        XCTAssertEqual(VoicePreferences.transcriptRetentionSeconds, 30 * 24 * 3_600)
        XCTAssertEqual(VoicePreferences.historyMaxDiskBytes, 500 * 1_024 * 1_024)

        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(
            VoicePreferences.audioRetentionSeconds,
            VoicePreferences.defaultAudioRetentionSeconds
        )
        XCTAssertEqual(
            VoicePreferences.transcriptRetentionSeconds,
            VoicePreferences.defaultTranscriptRetentionSeconds
        )
        XCTAssertEqual(
            VoicePreferences.historyMaxDiskBytes,
            VoicePreferences.defaultHistoryMaxDiskBytes
        )
    }

    // MARK: - VoiceRecoveryService History Query & Audio-Only Deletion

    func testRecentHistoryReturnsDeliveredAndUndeliveredAndSupportsSearch() throws {
        let base = try makeTempDir(named: "history-search")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)
        let now = Date()

        let deliveredID = try writePersistedSession(
            store: store,
            createdAt: now,
            rawText: "deploy staging release notes",
            finalText: "Deploy staging release notes.",
            bundleID: "com.apple.Notes",
            delivered: true,
            audioByteCount: 4_096
        )
        let undeliveredID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-30),
            rawText: "refactor audio playback slider",
            finalText: "Refactor audio playback slider.",
            bundleID: "com.microsoft.VSCode",
            delivered: false,
            audioByteCount: 2_048
        )

        let service = VoiceRecoveryService()
        let all = service.recentHistory(limit: 10, baseDirectory: base)
        XCTAssertEqual(all.map(\.id), [deliveredID, undeliveredID])
        XCTAssertTrue(all[0].isDelivered)
        XCTAssertFalse(all[1].isDelivered)
        XCTAssertNotNil(all[0].audioFileURL)
        XCTAssertNotNil(all[0].audioArtifact)

        let byTranscript = service.recentHistory(query: "playback", limit: 10, baseDirectory: base)
        XCTAssertEqual(byTranscript.map(\.id), [undeliveredID])

        let byBundle = service.recentHistory(query: "Notes", limit: 10, baseDirectory: base)
        XCTAssertEqual(byBundle.map(\.id), [deliveredID])

        let limited = service.recentHistory(limit: 1, baseDirectory: base)
        XCTAssertEqual(limited.map(\.id), [deliveredID])
    }

    func testDiscardAudioRemovesCaptureFileAndPreservesTranscriptAndAuditTrail() throws {
        let base = try makeTempDir(named: "discard-audio")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)

        let sessionID = try writePersistedSession(
            store: store,
            createdAt: Date(),
            rawText: "keep this transcript",
            finalText: "Keep this transcript.",
            bundleID: "com.example.editor",
            delivered: true,
            audioByteCount: 8_192
        )

        let service = VoiceRecoveryService()
        let before = try XCTUnwrap(service.session(id: sessionID, baseDirectory: base))
        XCTAssertNotNil(before.audioFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(before.audioFileURL).path))

        XCTAssertTrue(service.discardAudio(for: before))

        let after = try XCTUnwrap(service.session(id: sessionID, baseDirectory: base))
        XCTAssertNil(after.audioFileURL)
        XCTAssertEqual(after.finalTranscript?.text, "Keep this transcript.")
        XCTAssertEqual(after.rawTranscript?.text, "keep this transcript")
        XCTAssertTrue(after.isDelivered)
        XCTAssertNotNil(after.receipt)
    }

    // MARK: - Independent Audio/Transcript Retention & Disk-Size Cap Pruning

    func testPruneIndependentAudioRetentionKeepsTranscriptReadable() throws {
        let base = try makeTempDir(named: "prune-independent")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)
        let now = Date()

        // Session is 2 days old: audio expired (> 24h), transcript still valid (< 7d).
        let midID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-2 * 24 * 3_600),
            rawText: "two day old dictation",
            finalText: "Two day old dictation.",
            bundleID: "com.example.app",
            delivered: true,
            audioByteCount: 16_384
        )
        // Session is 10 days old: whole session expired (> 7d).
        let oldID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-10 * 24 * 3_600),
            rawText: "ten day old dictation",
            finalText: "Ten day old dictation.",
            bundleID: "com.example.app",
            delivered: true,
            audioByteCount: 16_384
        )
        // Session is 1 hour old: both audio and transcript valid.
        let freshID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-1_800),
            rawText: "fresh dictation",
            finalText: "Fresh dictation.",
            bundleID: "com.example.app",
            delivered: false,
            audioByteCount: 16_384
        )

        let service = VoiceRecoveryService()
        let report = service.pruneReport(
            olderThan: 7 * 24 * 3_600,
            audioOlderThan: 24 * 3_600,
            keepingAtMost: 50,
            maxDiskBytes: nil,
            baseDirectory: base,
            now: now
        )

        XCTAssertEqual(report.removedSessions, 1)
        XCTAssertEqual(report.removedAudioFiles, 1)
        XCTAssertGreaterThan(report.freedBytes, 0)

        XCTAssertNil(service.session(id: oldID, baseDirectory: base))

        let mid = try XCTUnwrap(service.session(id: midID, baseDirectory: base))
        XCTAssertNil(mid.audioFileURL)
        XCTAssertEqual(mid.finalTranscript?.text, "Two day old dictation.")

        let fresh = try XCTUnwrap(service.session(id: freshID, baseDirectory: base))
        XCTAssertNotNil(fresh.audioFileURL)
        XCTAssertEqual(fresh.finalTranscript?.text, "Fresh dictation.")
    }

    func testPruneDiskCapEvictsOldestAudioFirstBeforeDeletingWholeSessions() throws {
        let base = try makeTempDir(named: "prune-disk-cap")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)
        let now = Date()

        let oldestID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-300),
            rawText: "oldest session",
            finalText: "Oldest session.",
            bundleID: "com.example.app",
            delivered: true,
            audioByteCount: 40_000
        )
        let middleID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-200),
            rawText: "middle session",
            finalText: "Middle session.",
            bundleID: "com.example.app",
            delivered: true,
            audioByteCount: 40_000
        )
        let newestID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-100),
            rawText: "newest session",
            finalText: "Newest session.",
            bundleID: "com.example.app",
            delivered: true,
            audioByteCount: 40_000
        )

        // Cap at 65 KB: removing the oldest two capture.caf files (80 KB freed) brings total
        // well under 65 KB while preserving all three sessions' transcripts.
        let service = VoiceRecoveryService()
        let report = service.pruneReport(
            olderThan: 7 * 24 * 3_600,
            audioOlderThan: 7 * 24 * 3_600,
            keepingAtMost: 50,
            maxDiskBytes: 65_000,
            baseDirectory: base,
            now: now
        )

        XCTAssertEqual(report.removedAudioFiles, 2)
        XCTAssertEqual(report.removedSessions, 0)
        XCTAssertGreaterThanOrEqual(report.freedBytes, 80_000)

        let oldest = try XCTUnwrap(service.session(id: oldestID, baseDirectory: base))
        let middle = try XCTUnwrap(service.session(id: middleID, baseDirectory: base))
        let newest = try XCTUnwrap(service.session(id: newestID, baseDirectory: base))

        XCTAssertNil(oldest.audioFileURL)
        XCTAssertNil(middle.audioFileURL)
        XCTAssertNotNil(newest.audioFileURL)
        XCTAssertEqual(oldest.finalTranscript?.text, "Oldest session.")
        XCTAssertEqual(middle.finalTranscript?.text, "Middle session.")
        XCTAssertEqual(newest.finalTranscript?.text, "Newest session.")
    }

    func testHistoryAndPruneLeaveTheLiveSessionAlone() throws {
        let base = try makeTempDir(named: "live-session")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)
        let now = Date()
        let finishedID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-200),
            rawText: "finished",
            finalText: "Finished.",
            bundleID: "com.example.app",
            delivered: true,
            audioByteCount: 40_000
        )
        // The coordinator's in-flight session: a manifest and a capture.caf still being written.
        let liveID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-10),
            rawText: "still delivering",
            finalText: "Still delivering.",
            bundleID: "com.example.app",
            delivered: false,
            audioByteCount: 40_000
        )
        let registry = VoiceLiveSessionRegistry()
        registry.begin(liveID)
        let service = VoiceRecoveryService(sessionStore: store, liveSessions: registry)

        XCTAssertEqual(service.recentHistory(baseDirectory: base).map(\.id), [finishedID])
        // #137's Recent Dictations menu goes through the same query (one owner for history).
        XCTAssertEqual(service.recentHistorySessions(baseDirectory: base).map(\.id), [finishedID])

        // A disk cap that would otherwise take the newest audio must not touch the live capture.
        _ = service.pruneReport(
            olderThan: 7 * 24 * 3_600,
            audioOlderThan: 0,
            keepingAtMost: 1,
            maxDiskBytes: 0,
            baseDirectory: base,
            now: now
        )
        let live = try XCTUnwrap(service.session(id: liveID, baseDirectory: base))
        XCTAssertNotNil(live.audioFileURL, "prune must not delete the live session's capture.caf")

        registry.end(liveID)
        XCTAssertTrue(service.recentHistory(baseDirectory: base).map(\.id).contains(liveID))
    }

    func testDiskCapNeverEvictsUndeliveredSessions() throws {
        let base = try makeTempDir(named: "disk-cap-undelivered")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)
        let now = Date()
        let undeliveredID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-300),
            rawText: "only copy",
            finalText: "Only copy of this.",
            bundleID: "com.example.app",
            delivered: false,
            audioByteCount: 1_000
        )
        let deliveredID = try writePersistedSession(
            store: store,
            createdAt: now.addingTimeInterval(-100),
            rawText: "delivered",
            finalText: "Delivered.",
            bundleID: "com.example.app",
            delivered: true,
            audioByteCount: 1_000
        )
        let service = VoiceRecoveryService(sessionStore: store, liveSessions: VoiceLiveSessionRegistry())
        // A zero-byte cap cannot be met by audio eviction alone; phase 2 runs.
        let report = service.pruneReport(
            olderThan: 7 * 24 * 3_600,
            audioOlderThan: nil,
            keepingAtMost: 50,
            maxDiskBytes: 0,
            baseDirectory: base,
            now: now
        )
        XCTAssertNil(service.session(id: deliveredID, baseDirectory: base), "delivered sessions are evictable")
        let kept = try XCTUnwrap(
            service.session(id: undeliveredID, baseDirectory: base),
            "the disk cap must not delete the only copy of undelivered text"
        )
        XCTAssertEqual(kept.finalTranscript?.text, "Only copy of this.")
        XCTAssertEqual(report.removedSessions, 1)
    }

    // MARK: - Isolated Offline Re-transcription

    func testRetranscribeSavesUpdatedTranscriptsAndPreservesManifestAndReceipt() async throws {
        let base = try makeTempDir(named: "retranscribe-ok")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)

        let sessionID = try writePersistedSession(
            store: store,
            createdAt: Date(),
            rawText: "original raw words",
            finalText: "Original final words.",
            bundleID: "com.example.editor",
            delivered: true,
            audioByteCount: 4_096
        )

        let sessionDir = base.appendingPathComponent(sessionID.rawValue.uuidString, isDirectory: true)
        let originalManifestData = try Data(
            contentsOf: sessionDir.appendingPathComponent("manifest.json")
        )
        let originalReceiptData = try Data(
            contentsOf: sessionDir.appendingPathComponent("delivery-receipt.json")
        )

        let speechRegistry = SpeechProviderRegistry()
        let stubRecognizer = StubSpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
            privacyRoute: .onDeviceOnly,
            behavior: .segments([
                SpeechSegment(segmentID: "seg-1", text: "retranscribed raw text", finality: .final)
            ])
        )
        await speechRegistry.register(stubRecognizer)

        let correctionRegistry = CorrectionProviderRegistry()
        let stubCorrector = StubCorrector(
            id: VoiceSessionSnapshotFactory.ProviderID.deterministicCorrector,
            privacyRoute: .onDeviceOnly,
            // A proofread the CorrectionValidator accepts (capitalised, punctuated); a prefix like
            // "Polished: " adds more than maxAdditionRatio and is rejected back to raw.
            behavior: .transform { raw in raw.prefix(1).uppercased() + raw.dropFirst() + "." }
        )
        await correctionRegistry.register(stubCorrector)

        let coordinator = VoiceSessionCoordinator(
            capture: UnusedCaptureEngine(),
            store: store,
            speechRegistry: speechRegistry,
            correctionRegistry: correctionRegistry
        )

        let service = VoiceRecoveryService()
        let session = try XCTUnwrap(service.session(id: sessionID, baseDirectory: base))

        let result = try await coordinator.retranscribe(
            session: session,
            engine: .whisperLocal,
            tone: .email
        )

        XCTAssertEqual(stubRecognizer.transcribeCallCount, 1)
        XCTAssertEqual(stubCorrector.correctCallCount, 1)
        XCTAssertEqual(
            stubCorrector.lastRequest?.policy,
            VoiceSessionSnapshotFactory.correctionPolicy(tone: .email, verbatim: false)
        )
        XCTAssertEqual(result.rawTranscript.text, "retranscribed raw text")
        XCTAssertEqual(result.finalTranscript.text, "Retranscribed raw text.")

        // Verify persisted files: raw & final updated; manifest & delivery-receipt byte-identical.
        let reloaded = try XCTUnwrap(service.session(id: sessionID, baseDirectory: base))
        XCTAssertEqual(reloaded.rawTranscript?.text, "retranscribed raw text")
        XCTAssertEqual(reloaded.finalTranscript?.text, "Retranscribed raw text.")
        XCTAssertTrue(reloaded.isDelivered)

        let afterManifestData = try Data(
            contentsOf: sessionDir.appendingPathComponent("manifest.json")
        )
        let afterReceiptData = try Data(
            contentsOf: sessionDir.appendingPathComponent("delivery-receipt.json")
        )
        XCTAssertEqual(afterManifestData, originalManifestData)
        XCTAssertEqual(afterReceiptData, originalReceiptData)

        // Live state on the coordinator must remain completely untouched.
        let stoppedLive = await coordinator.stopSession()
        XCTAssertFalse(stoppedLive)
    }

    func testRetranscribeWithCloudEngineRequiresCloudAudioConsent() async throws {
        VoicePreferences.hasCloudAudioConsent = false

        let base = try makeTempDir(named: "retranscribe-consent")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = VoiceSessionStore(baseDirectory: base)

        let sessionID = try writePersistedSession(
            store: store,
            createdAt: Date(),
            rawText: "private recording",
            finalText: "Private recording.",
            bundleID: "com.example.editor",
            delivered: false,
            audioByteCount: 2_048
        )

        let speechRegistry = SpeechProviderRegistry()
        let cloudStub = StubSpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.gemini,
            privacyRoute: .cloudPermitted,
            behavior: .segments([SpeechSegment(segmentID: "seg-1", text: "should not run", finality: .final)])
        )
        await speechRegistry.register(cloudStub)

        let coordinator = VoiceSessionCoordinator(
            capture: UnusedCaptureEngine(),
            store: store,
            speechRegistry: speechRegistry,
            correctionRegistry: CorrectionProviderRegistry()
        )

        let session = try XCTUnwrap(VoiceRecoveryService().session(id: sessionID, baseDirectory: base))

        do {
            _ = try await coordinator.retranscribe(
                session: session,
                engine: .gemini,
                tone: .chat
            )
            XCTFail("Expected CloudAudioConsentRequiredError when cloud audio consent is absent")
        } catch is CloudAudioConsentRequiredError {
            // Expected
        }

        XCTAssertEqual(cloudStub.transcribeCallCount, 0)
    }

    // MARK: - Helpers

    private func makeTempDir(named name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-history-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func writePersistedSession(
        store: VoiceSessionStore,
        createdAt: Date,
        rawText: String,
        finalText: String,
        bundleID: String,
        delivered: Bool,
        audioByteCount: Int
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
            targetLease: TargetLease(bundleIdentifier: bundleID, processIdentifier: 4_242)
        )
        let dir = try store.createSession(snapshot: snapshot)

        let audioURL = dir.appendingPathComponent("capture.caf")
        try Data(repeating: 0x41, count: audioByteCount).write(to: audioURL)
        let artifact = AudioArtifact(
            fileURL: audioURL,
            format: "caf",
            sampleRate: 16_000,
            channelCount: 1,
            frameCount: 32_000,
            durationSeconds: 2.0,
            byteCount: Int64(audioByteCount),
            sha256Hex: "deadbeef",
            gapCount: 0
        )
        try store.saveAudioArtifact(artifact, for: sessionID)

        let raw = RawTranscript(
            text: rawText,
            localeIdentifier: "en_US",
            providerID: snapshot.speechProvider.id,
            modelVersion: "1"
        )
        try store.saveRawTranscript(raw, for: sessionID)

        let final = FinalTranscript(
            text: finalText,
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
                deliveredTextLength: finalText.count,
                evidenceQuality: .verifiedDirectAX
            )
            try store.saveDeliveryReceipt(receipt, for: sessionID)
        }
        return sessionID
    }
}

/// Re-transcription never captures; the coordinator only needs an engine to exist.
private actor UnusedCaptureEngine: VoiceCaptureEngine {
    func setOnPCMBuffer(_ handler: (@Sendable (AVAudioPCMBuffer) -> Void)?) {}
    func setOnAudioLevelUpdate(_ handler: (@Sendable (Float) -> Void)?) {}
    func setOnInterruption(_ handler: (@Sendable (CaptureInterruption) -> Void)?) {}
    func startCapture(sessionDirectory: URL) throws {
        XCTFail("re-transcription must not start live capture")
    }

    func stopCapture() async throws -> AudioArtifact {
        XCTFail("re-transcription must not stop live capture")
        return AudioArtifact(fileURL: URL(fileURLWithPath: "/dev/null"), frameCount: 0, durationSeconds: 0, byteCount: 0)
    }

    func cancelCapture() {}
}
