import AVFoundation
import Foundation
import XCTest
@testable import ExpanderEngine

final class VoiceRecoverableSessionSummaryTests: XCTestCase {
    private actor NoOpCaptureEngine: VoiceCaptureEngine {
        func setOnPCMBuffer(_ handler: (@Sendable (AVAudioPCMBuffer) -> Void)?) {}
        func setOnAudioLevelUpdate(_ handler: (@Sendable (Float) -> Void)?) {}
        func setOnInterruption(_ handler: (@Sendable (CaptureInterruption) -> Void)?) {}
        func startCapture(sessionDirectory: URL) async throws {}
        func stopCapture() async throws -> AudioArtifact {
            AudioArtifact(
                fileURL: URL(fileURLWithPath: "/dev/null"),
                frameCount: 16_000,
                durationSeconds: 1.0,
                byteCount: 64_000
            )
        }
        func cancelCapture() {}
    }

    private func makeSnapshot(
        sessionID: VoiceSessionID = VoiceSessionID(),
        generation: SessionGeneration,
        createdAt: Date = Date(timeIntervalSince1970: 1_750_000_000)
    ) -> VoiceSessionSnapshot {
        VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: generation,
            createdAt: createdAt,
            localeIdentifier: "en_US",
            speechProvider: SpeechProviderDescriptor(
                id: "stub.speech",
                displayName: "Stub Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "stub.correction",
                displayName: "Stub Correction",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: TargetLease(
                bundleIdentifier: "com.apple.Notes",
                processIdentifier: 42
            )
        )
    }

    private func makeRawTranscript(_ text: String) -> RawTranscript {
        RawTranscript(
            text: text,
            localeIdentifier: "en_US",
            providerID: "stub.speech",
            modelVersion: "1"
        )
    }

    func testRecoverableSessionSummaryReturnsFinalTranscriptForMatchingGeneration() async {
        let coordinator = VoiceSessionCoordinator(capture: NoOpCaptureEngine())
        let sessionID = VoiceSessionID()
        let recordedAt = Date(timeIntervalSince1970: 1_750_000_123)
        let generation = SessionGeneration(rawValue: 4)
        let raw = makeRawTranscript("raw dictation draft")
        let final = FinalTranscript(
            text: "  Final cleaned transcript.  \n",
            rawTranscript: raw,
            validationOutcome: .accepted(metrics: [:])
        )
        let state = VoiceSessionState(
            snapshot: makeSnapshot(sessionID: sessionID, generation: generation, createdAt: recordedAt),
            phase: .completed(.savedButNotInserted),
            rawTranscript: raw,
            finalTranscript: final
        )
        await coordinator.installActiveStateForTesting(state)

        let summary = await coordinator.recoverableSessionSummary(for: generation)

        XCTAssertEqual(
            summary,
            RecoverableSessionSummary(
                sessionID: sessionID,
                recordedAt: recordedAt,
                characterCount: "Final cleaned transcript.".count,
                transcript: "Final cleaned transcript."
            )
        )
    }

    func testRecoverableSessionSummaryRejectsStaleGeneration() async {
        let coordinator = VoiceSessionCoordinator(capture: NoOpCaptureEngine())
        let raw = makeRawTranscript("newer session transcript")
        let final = FinalTranscript(
            text: "newer session transcript",
            rawTranscript: raw,
            validationOutcome: .notApplicable
        )
        let state = VoiceSessionState(
            snapshot: makeSnapshot(generation: SessionGeneration(rawValue: 9)),
            phase: .completed(.savedButNotInserted),
            rawTranscript: raw,
            finalTranscript: final
        )
        await coordinator.installActiveStateForTesting(state)

        let staleSummary = await coordinator.recoverableSessionSummary(
            for: SessionGeneration(rawValue: 8)
        )
        XCTAssertNil(staleSummary)
    }

    func testRecoverableSessionSummaryFallsBackToRawTranscriptWhenFinalIsBlank() async {
        let coordinator = VoiceSessionCoordinator(capture: NoOpCaptureEngine())
        let sessionID = VoiceSessionID()
        let recordedAt = Date(timeIntervalSince1970: 1_750_000_456)
        let generation = SessionGeneration(rawValue: 2)
        let raw = makeRawTranscript("  Fallback raw transcript  ")
        let blankFinal = FinalTranscript(
            text: "   \n  ",
            rawTranscript: raw,
            validationOutcome: .fallbackToRaw(reason: .correctionRefusal)
        )
        let state = VoiceSessionState(
            snapshot: makeSnapshot(sessionID: sessionID, generation: generation, createdAt: recordedAt),
            phase: .completed(.savedButNotInserted),
            rawTranscript: raw,
            finalTranscript: blankFinal
        )
        await coordinator.installActiveStateForTesting(state)

        let summary = await coordinator.recoverableSessionSummary(for: generation)

        XCTAssertEqual(summary?.sessionID, sessionID)
        XCTAssertEqual(summary?.recordedAt, recordedAt)
        XCTAssertEqual(summary?.transcript, "Fallback raw transcript")
        XCTAssertEqual(summary?.characterCount, "Fallback raw transcript".count)
    }

    func testRecoverableSessionSummaryReturnsNilWhenBothTranscriptsAreEmpty() async {
        let coordinator = VoiceSessionCoordinator(capture: NoOpCaptureEngine())
        let generation = SessionGeneration(rawValue: 3)
        let state = VoiceSessionState(
            snapshot: makeSnapshot(generation: generation),
            phase: .completed(.savedButNotInserted),
            rawTranscript: makeRawTranscript("   \n\t "),
            finalTranscript: nil
        )
        await coordinator.installActiveStateForTesting(state)

        let summary = await coordinator.recoverableSessionSummary(for: generation)
        XCTAssertNil(summary)
    }

    func testLiveVoiceRecoverySignalDeduplicatesWithLaunchRecoveryBatchAndNeverPersistsTranscriptText() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("activity-recovery-test.json")
        let store = ActivityHistoryStore(fileURL: storeURL)
        let sessionID = VoiceSessionID()
        let recordedAt = Date(timeIntervalSince1970: 1_750_000_789)
        let secretTranscript = "Confidential dictated text that must never enter activity JSON"
        let signal = ActivitySignal.voiceRecovery(
            sessionID: sessionID,
            characterCount: secretTranscript.count,
            recordedAt: recordedAt
        )

        // 1. Live publication when .completed(.savedButNotInserted) arrives
        XCTAssertEqual(store.record(signal), .persisted)
        let afterLive = store.recentEvents()
        XCTAssertEqual(afterLive.count, 1)
        let liveEvent = try XCTUnwrap(afterLive.first)
        XCTAssertEqual(liveEvent.referenceID, sessionID.description)
        XCTAssertEqual(liveEvent.deduplicationKey, "voice-recovery-\(sessionID.description)")
        XCTAssertEqual(liveEvent.action, .reviewRecoveredVoice)

        // 2. Launch recovery batch re-publishes the same session on next startup
        let launchBatchEvent = ActivityHistoryStore.ActivityEvent(
            timestamp: recordedAt,
            signal: signal
        )
        XCTAssertEqual(store.recordBatch([launchBatchEvent]), .persisted)

        let afterLaunch = store.recentEvents()
        XCTAssertEqual(afterLaunch.count, 1, "Live and launch recovery signals must deduplicate into one row")
        XCTAssertEqual(afterLaunch.first?.id, liveEvent.id, "Deduplication must preserve the existing event ID")

        // 3. Privacy boundary: persisted activity JSON must never contain the transcript text
        let persistedJSON = try String(contentsOf: storeURL, encoding: .utf8)
        XCTAssertFalse(
            persistedJSON.contains(secretTranscript),
            "ActivityHistoryStore must never persist dictated transcript text"
        )
        XCTAssertTrue(persistedJSON.contains(sessionID.description))
    }
}
