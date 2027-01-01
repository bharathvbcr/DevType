import AVFoundation
import Foundation
import XCTest
@testable import ExpanderEngine

/// A dictation that recorded sound but never produced text has no other copy: its `capture.caf`
/// is the user's words. Launch cleanup must not treat it as a replaceable recording.
final class VoiceUntranscribedAudioRetentionTests: XCTestCase {
    private let day: TimeInterval = 24 * 3_600
    private var base: URL!
    private var store: VoiceSessionStore!
    private var service: VoiceRecoveryService!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("untranscribed-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        store = VoiceSessionStore(baseDirectory: base)
        service = VoiceRecoveryService(sessionStore: store, liveSessions: VoiceLiveSessionRegistry())
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: base)
    }

    // MARK: - Time limit

    func testTimeLimitKeepsAudioThatWasNeverTranscribed() throws {
        let untranscribed = try write(age: 90 * day, audioBytes: 40_000)
        let blankTranscript = try write(age: 80 * day, audioBytes: 40_000, text: " \n ")
        let transcribed = try write(age: 2 * day, audioBytes: 40_000, text: "already text")

        let report = prune()

        XCTAssertTrue(hasAudio(untranscribed), "the audio is the only copy of this dictation")
        XCTAssertTrue(hasAudio(blankTranscript), "a blank transcript preserves nothing the user said")
        XCTAssertFalse(hasAudio(transcribed), "a transcribed recording still follows the time limit")
        XCTAssertEqual(report.removedAudioFiles, 1)
        XCTAssertEqual(report.removedSessions, 0)
    }

    func testTimeLimitKeepsAudioWhenTheTranscriptCannotBeRead() throws {
        let id = try write(age: 5 * day, audioBytes: 40_000, text: "will be damaged")
        for name in ["raw-transcript.json", "final-transcript.json"] {
            try Data("{ not json".utf8).write(to: store.sessionDirectory(for: id).appendingPathComponent(name))
        }

        _ = prune()

        XCTAssertTrue(hasAudio(id))
    }

    func testTimeLimitStillRemovesCapturesThatHoldNoSound() throws {
        let empty = try write(age: 2 * day, audioBytes: 4_096)

        _ = prune()

        XCTAssertFalse(hasAudio(empty))
    }

    func testTimeLimitStillRemovesAudioOfADeliveredDictationWithoutReadableText() throws {
        let delivered = try write(age: 2 * day, audioBytes: 40_000, delivered: true)

        _ = prune()

        XCTAssertFalse(hasAudio(delivered), "the words already reached the target app")
    }

    /// Cancelling is the user saying they do not want the recording, so it is not rescued.
    func testTimeLimitStillAppliesToADictationTheUserCancelled() throws {
        let expired = try write(age: 2 * day, audioBytes: 40_000)
        let recent = try write(age: day / 2, audioBytes: 40_000)
        try store.markDiscardedByUser(expired)
        try store.markDiscardedByUser(recent)

        _ = prune()

        XCTAssertFalse(hasAudio(expired))
        XCTAssertTrue(hasAudio(recent), "a mistaken cancel can still be undone within the time limit")
    }

    // MARK: - Session limit

    func testSessionLimitKeepsUntranscribedAudioAheadOfDeliveredDictations() throws {
        let untranscribed = try write(age: 3 * day, audioBytes: 40_000)
        let newerDelivered = try write(age: 60, audioBytes: 40_000, text: "inserted", delivered: true)

        _ = prune(limit: 1)

        XCTAssertTrue(hasAudio(untranscribed))
        XCTAssertNil(service.session(id: newerDelivered, baseDirectory: base))
    }

    func testSessionLimitDoesNotLetSilentCapturesDisplaceDeliveredDictations() throws {
        let delivered = try write(age: day / 2, audioBytes: 40_000, text: "inserted", delivered: true)
        for index in 1...3 { _ = try write(age: Double(index), audioBytes: 4_096) }

        _ = prune(limit: 4)
        XCTAssertNotNil(service.session(id: delivered, baseDirectory: base))
        XCTAssertEqual(service.scanRecoverableSessions(baseDirectory: base).count, 4)
    }

    // MARK: - Storage limit

    func testStorageLimitRemovesReplaceableAudioFirst() throws {
        let untranscribed = try write(age: 3 * day, audioBytes: 40_000)
        let transcribed = try write(age: 60, audioBytes: 40_000, text: "has text")

        _ = prune(maxDiskBytes: 60_000)

        XCTAssertTrue(hasAudio(untranscribed))
        XCTAssertFalse(hasAudio(transcribed))
    }

    func testStorageLimitRemovesDeliveredDictationsBeforeUntranscribedAudio() throws {
        let untranscribed = try write(age: 3 * day, audioBytes: 40_000)
        let delivered = try write(age: 60, audioBytes: 0, text: String(repeating: "word ", count: 4_000), delivered: true)

        _ = prune(maxDiskBytes: 45_000)

        XCTAssertTrue(hasAudio(untranscribed))
        XCTAssertNil(service.session(id: delivered, baseDirectory: base))
    }

    /// The limit still bounds the store: when only untranscribed audio is left, the oldest goes.
    func testStorageLimitStillBoundsUntranscribedAudioOldestFirst() throws {
        let oldest = try write(age: 3 * day, audioBytes: 40_000)
        let middle = try write(age: 2 * day, audioBytes: 40_000)
        let newest = try write(age: 1 * day, audioBytes: 40_000)

        _ = prune(maxDiskBytes: 60_000)

        XCTAssertFalse(hasAudio(oldest))
        XCTAssertFalse(hasAudio(middle))
        XCTAssertTrue(hasAudio(newest))
    }

    /// Delivered history is kilobytes. It cannot make room for recordings that are over the limit
    /// by themselves, so it must survive them.
    func testStorageLimitDoesNotSpendDeliveredHistoryOnOversizedRecordings() throws {
        let oldest = try write(age: 3 * day, audioBytes: 40_000)
        let newest = try write(age: 2 * day, audioBytes: 40_000)
        let delivered = try (1...5).map {
            try write(age: Double($0) * 60, audioBytes: 0, text: "inserted", delivered: true)
        }

        _ = prune(maxDiskBytes: 70_000)

        XCTAssertFalse(hasAudio(oldest))
        XCTAssertTrue(hasAudio(newest))
        for id in delivered { XCTAssertNotNil(service.session(id: id, baseDirectory: base)) }
    }

    // MARK: - Recovery discovery

    func testRecoverableUndeliveredIncludesAudioOnlySessionsAndExcludesSilentOrDiscardedCaptures() throws {
        let kept = try write(age: 120, audioBytes: 40_000)
        _ = try write(age: 60, audioBytes: 4_096)
        let discarded = try write(age: 30, audioBytes: 40_000)
        try store.markDiscardedByUser(discarded)

        let recovered = service.recoverableUndelivered(baseDirectory: base)

        XCTAssertEqual(recovered.map(\.id), [kept])
    }

    // MARK: - What the writer really produces

    /// `emptyCaptureByteCount` is a property of the CAF writer, so measure the writer.
    func testWriterOutputSeparatesSilentFilesFromTheShortestRecording() throws {
        let emptyURL = base.appendingPathComponent("empty.caf")
        _ = try CAFSessionWriter(outputURL: emptyURL).finalize()
        XCTAssertLessThanOrEqual(Int64(try size(emptyURL)), VoiceRecoveryService.emptyCaptureByteCount)

        let shortURL = base.appendingPathComponent("short.caf")
        let writer = try CAFSessionWriter(outputURL: shortURL)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: writer.targetFormat, frameCapacity: 1))
        buffer.frameLength = 1
        try writer.write(buffer: buffer)
        _ = try writer.finalize()
        XCTAssertGreaterThan(Int64(try size(shortURL)), VoiceRecoveryService.emptyCaptureByteCount)
    }

    // MARK: - Helpers

    private func prune(limit: Int = 50, maxDiskBytes: Int64? = nil) -> VoiceRecoveryService.PruneReport {
        service.pruneReport(
            olderThan: 7 * day,
            audioOlderThan: day,
            keepingAtMost: limit,
            maxDiskBytes: maxDiskBytes,
            baseDirectory: base,
            now: now
        )
    }

    private func hasAudio(_ id: VoiceSessionID) -> Bool {
        service.session(id: id, baseDirectory: base)?.audioFileURL != nil
    }

    private func size(_ url: URL) throws -> Int {
        try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
    }

    private func write(
        age: TimeInterval,
        audioBytes: Int,
        text: String? = nil,
        delivered: Bool = false
    ) throws -> VoiceSessionID {
        let snapshot = VoiceSessionSnapshot(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            createdAt: now.addingTimeInterval(-age),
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
            targetLease: TargetLease(bundleIdentifier: "com.example.app", processIdentifier: 4_242)
        )
        let id = snapshot.sessionID
        let directory = try store.createSession(snapshot: snapshot)
        if audioBytes > 0 {
            try Data(repeating: 0x41, count: audioBytes)
                .write(to: directory.appendingPathComponent("capture.caf"))
        }
        if let text {
            let raw = RawTranscript(
                text: text,
                localeIdentifier: "en_US",
                providerID: snapshot.speechProvider.id,
                modelVersion: "1"
            )
            try store.saveRawTranscript(raw, for: id)
            try store.saveFinalTranscript(
                FinalTranscript(text: text, rawTranscript: raw, correctionCandidate: nil, validationOutcome: .notApplicable),
                for: id
            )
        }
        if delivered {
            try store.saveDeliveryReceipt(
                DeliveryReceipt(
                    sessionID: id,
                    generation: snapshot.generation,
                    targetLease: snapshot.targetLease,
                    deliveredTextLength: text?.count ?? 0,
                    evidenceQuality: .verifiedDirectAX
                ),
                for: id
            )
        }
        return id
    }
}
