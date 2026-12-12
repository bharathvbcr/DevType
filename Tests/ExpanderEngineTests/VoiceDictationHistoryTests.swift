import Foundation
import XCTest
@testable import ExpanderEngine

final class VoiceDictationHistoryTests: XCTestCase {
    override func setUp() {
        super.setUp()
        VoicePreferences.resetAllForTesting()
    }

    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testDictationHistoryReturnsDeliveredAndUndeliveredNewestFirstExcludingEmpty() throws {
        let base = try makeTemporaryDirectory(named: "mixed")
        defer { try? FileManager.default.removeItem(at: base) }
        let now = Date(timeIntervalSince1970: 10_000)

        try writeSession(
            in: base,
            name: "older-delivered",
            createdAt: now.addingTimeInterval(-120),
            rawText: "older raw",
            finalText: "Older delivered.",
            delivered: true
        )
        try writeSession(
            in: base,
            name: "newer-undelivered",
            createdAt: now.addingTimeInterval(-30),
            rawText: "newer raw",
            finalText: "Newer undelivered.",
            delivered: false
        )
        try writeSession(
            in: base,
            name: "empty-session",
            createdAt: now,
            rawText: "   \n ",
            finalText: "   ",
            delivered: true
        )

        let service = VoiceRecoveryService()
        let history = service.dictationHistory(baseDirectory: base)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(VoiceRecoveryService.recoveredText(history[0]), "Newer undelivered.")
        XCTAssertFalse(history[0].isDelivered)
        XCTAssertEqual(VoiceRecoveryService.recoveredText(history[1]), "Older delivered.")
        XCTAssertTrue(history[1].isDelivered)

        // recoverableUndelivered still hides delivered sessions for Activity Center.
        let undelivered = service.recoverableUndelivered(baseDirectory: base)
        XCTAssertEqual(undelivered.count, 1)
        XCTAssertEqual(VoiceRecoveryService.recoveredText(undelivered[0]), "Newer undelivered.")
    }

    func testDictationHistoryHonorsStandardCandidateDirectoryLimit() throws {
        let base = try makeTemporaryDirectory(named: "limit-50")
        defer { try? FileManager.default.removeItem(at: base) }
        let now = Date(timeIntervalSince1970: 20_000)

        for idx in 0..<55 {
            let timestamp = now.addingTimeInterval(Double(idx))
            try writeSession(
                in: base,
                name: String(format: "session-%03d", idx),
                createdAt: timestamp,
                rawText: "raw \(idx)",
                finalText: "Session \(idx)",
                delivered: true
            )
        }

        let service = VoiceRecoveryService()
        let report = service.scanReport(baseDirectory: base)
        XCTAssertEqual(report.candidateDirectoriesObserved, 55)
        XCTAssertEqual(
            report.candidateDirectoriesInspected,
            VoiceRecoveryService.ScanLimits.standard.maximumCandidateDirectories
        )
        XCTAssertEqual(report.candidateDirectoriesSkippedByLimit, 5)

        let history = service.dictationHistory(baseDirectory: base)
        XCTAssertEqual(history.count, 50)
        XCTAssertEqual(VoiceRecoveryService.recoveredText(history[0]), "Session 54")
    }

    func testClearAllHistoryRemovesEverySessionDirectory() throws {
        let base = try makeTemporaryDirectory(named: "clear-all")
        defer { try? FileManager.default.removeItem(at: base) }
        let now = Date(timeIntervalSince1970: 30_000)

        try writeSession(
            in: base,
            name: "delivered",
            createdAt: now.addingTimeInterval(-10),
            rawText: "secret transcript one",
            finalText: "Secret transcript one.",
            delivered: true
        )
        try writeSession(
            in: base,
            name: "undelivered",
            createdAt: now,
            rawText: "secret transcript two",
            finalText: "Secret transcript two.",
            delivered: false
        )

        let service = VoiceRecoveryService()
        let result = service.clearAllHistory(baseDirectory: base)
        XCTAssertEqual(result.removed, 2)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(service.dictationHistory(baseDirectory: base).isEmpty)
    }

    func testPruneWithOffRetentionRemovesDeliveredWhileKeepingUndelivered() throws {
        let base = try makeTemporaryDirectory(named: "prune-off")
        defer { try? FileManager.default.removeItem(at: base) }
        let now = Date(timeIntervalSince1970: 40_000)

        try writeSession(
            in: base,
            name: "delivered-now",
            createdAt: now,
            rawText: "delivered",
            finalText: "Delivered.",
            delivered: true
        )
        try writeSession(
            in: base,
            name: "undelivered-now",
            createdAt: now,
            rawText: "undelivered",
            finalText: "Undelivered.",
            delivered: false
        )

        let service = VoiceRecoveryService()
        let removed = service.prune(
            olderThan: VoicePreferences.HistoryRetention.off.maxAge,
            keepingAtMost: VoiceRecoveryService.defaultHistoryRetentionLimit,
            baseDirectory: base,
            now: now
        )
        XCTAssertEqual(removed, 1)

        let remaining = service.dictationHistory(baseDirectory: base)
        XCTAssertEqual(remaining.count, 1)
        XCTAssertFalse(remaining[0].isDelivered)
    }

    func testHistoryRetentionPreferenceDefaultsAndRoundTrips() {
        XCTAssertEqual(VoicePreferences.historyRetention, .sevenDays)
        XCTAssertEqual(VoicePreferences.HistoryRetention.off.maxAge, 0)
        XCTAssertEqual(VoicePreferences.HistoryRetention.twentyFourHours.maxAge, 24 * 60 * 60)
        XCTAssertEqual(VoicePreferences.HistoryRetention.sevenDays.maxAge, 7 * 24 * 60 * 60)

        VoicePreferences.historyRetention = .off
        XCTAssertEqual(VoicePreferences.historyRetention, .off)

        VoicePreferences.historyRetention = .twentyFourHours
        XCTAssertEqual(VoicePreferences.historyRetention, .twentyFourHours)

        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(VoicePreferences.historyRetention, .sevenDays)
    }

    func testDiagnosticSummaryAndActivityHistoryNeverContainTranscriptPlaintext() throws {
        let base = try makeTemporaryDirectory(named: "privacy")
        defer { try? FileManager.default.removeItem(at: base) }
        let secretPhrase = "PRIVATE-DICTATION-CANARY-98765"
        let now = Date(timeIntervalSince1970: 50_000)

        try writeSession(
            in: base,
            name: "canary-session",
            createdAt: now,
            rawText: secretPhrase,
            finalText: secretPhrase,
            delivered: false
        )

        let service = VoiceRecoveryService()
        let report = service.scanReport(baseDirectory: base)
        XCTAssertFalse(report.diagnosticSummary.contains(secretPhrase))
        XCTAssertFalse(report.diagnosticSummary.contains(base.path))

        let session = try XCTUnwrap(report.sessions.first)
        let storeURL = base.appendingPathComponent("activity.json")
        let activityStore = ActivityHistoryStore(fileURL: storeURL)
        let event = ActivityHistoryStore.ActivityEvent(
            timestamp: now,
            signal: .voiceRecovery(
                sessionID: session.id,
                characterCount: secretPhrase.count,
                recordedAt: now
            )
        )
        XCTAssertEqual(activityStore.recordBatch([event]), .persisted)
        let rawActivityJSON = try String(contentsOf: storeURL, encoding: .utf8)
        XCTAssertFalse(rawActivityJSON.contains(secretPhrase))
        XCTAssertFalse(rawActivityJSON.contains(base.path))
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory(named name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceDictationHistory-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeSession(
        in base: URL,
        name: String,
        createdAt: Date,
        rawText: String,
        finalText: String,
        delivered: Bool
    ) throws {
        let sessionID = VoiceSessionID()
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)

        let target = TargetLease(
            bundleIdentifier: "com.example.editor",
            processIdentifier: 101,
            acquiredAt: createdAt
        )
        let snapshot = VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            createdAt: createdAt,
            speechProvider: SpeechProviderDescriptor(
                id: "test.speech",
                displayName: "Test Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly,
                supportsStreaming: false,
                supportsContextualStrings: false
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "test.correction",
                displayName: "Test Correction",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly,
                supportsStructuredOutput: false
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: target
        )
        let raw = RawTranscript(
            text: rawText,
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )
        let final = FinalTranscript(
            text: finalText,
            rawTranscript: raw,
            validationOutcome: .notApplicable,
            timestamp: createdAt
        )
        let receipt = DeliveryReceipt(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            targetLease: target,
            deliveredTextLength: finalText.count,
            evidenceQuality: .verifiedDirectAX,
            deliveredAt: createdAt,
            latencyMs: 1
        )

        try JSONEncoder().encode(snapshot).write(to: dir.appendingPathComponent("manifest.json"))
        try JSONEncoder().encode(raw).write(to: dir.appendingPathComponent("raw-transcript.json"))
        try JSONEncoder().encode(final).write(to: dir.appendingPathComponent("final-transcript.json"))
        if delivered {
            try JSONEncoder().encode(receipt).write(to: dir.appendingPathComponent("delivery-receipt.json"))
        }
        try FileManager.default.setAttributes([.modificationDate: createdAt], ofItemAtPath: dir.path)
    }
}
