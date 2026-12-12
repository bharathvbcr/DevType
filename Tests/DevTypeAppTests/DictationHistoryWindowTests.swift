import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class DictationHistoryWindowTests: XCTestCase {
    private var tempDir: URL!
    private var activityStore: ActivityHistoryStore!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictationHistoryWindowTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        activityStore = ActivityHistoryStore(fileURL: tempDir.appendingPathComponent("activity.json"))
    }

    override func tearDown() {
        HotkeyPreferences.clearDictationHistoryShortcut()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testProjectionFiltersByStatusAndSearchesTranscriptsAndTargetApp() {
        let delivered = makeSession(
            rawText: "raw swift pm note",
            finalText: "SwiftPM release checklist\nSecond line",
            bundleID: "com.apple.dt.Xcode",
            delivered: true
        )
        let undelivered = makeSession(
            rawText: "k8s deployment",
            finalText: "Kubernetes deployment rollout",
            bundleID: "com.tinyspeck.slackmacgap",
            delivered: false
        )

        let items = [
            DictationHistoryItem(session: delivered, appNameResolver: { _ in "Xcode" }),
            DictationHistoryItem(session: undelivered, appNameResolver: { _ in "Slack" })
        ]

        XCTAssertEqual(items[0].previewLine, "SwiftPM release checklist")
        XCTAssertEqual(items[0].characterCount, "SwiftPM release checklist\nSecond line".count)

        let deliveredOnly = DictationHistoryProjection(allItems: items, filter: .delivered, query: "")
        XCTAssertEqual(deliveredOnly.items.map(\.id), [delivered.id])

        let undeliveredOnly = DictationHistoryProjection(allItems: items, filter: .undelivered, query: "")
        XCTAssertEqual(undeliveredOnly.items.map(\.id), [undelivered.id])

        let rawMatch = DictationHistoryProjection(allItems: items, filter: .all, query: "k8s")
        XCTAssertEqual(rawMatch.items.map(\.id), [undelivered.id])

        let appMatch = DictationHistoryProjection(allItems: items, filter: .all, query: "xcode")
        XCTAssertEqual(appMatch.items.map(\.id), [delivered.id])
    }

    func testCopyAndTranscriptModeToggleUseSelectedVersion() {
        let session = makeSession(
            rawText: "raw technical term",
            finalText: "Cleaned technical term.",
            bundleID: "com.apple.TextEdit",
            delivered: true
        )
        var copied: [String] = []
        let controller = DictationHistoryWindowController(
            sessionLoader: { [session] },
            clipboardWriter: { text in
                copied.append(text)
                return true
            },
            activityStore: activityStore
        )
        controller.reloadSessions()

        XCTAssertEqual(controller.activeTranscriptText, "Cleaned technical term.")
        XCTAssertTrue(controller.performCopySelected())
        XCTAssertEqual(copied, ["Cleaned technical term."])

        controller.setTranscriptMode(.raw)
        XCTAssertEqual(controller.activeTranscriptText, "raw technical term")
        XCTAssertTrue(controller.performCopySelected())
        XCTAssertEqual(copied, ["Cleaned technical term.", "raw technical term"])
    }

    func testInsertRefusesWhenPreflightFailsAndDeliversWhenAllowed() async {
        let session = makeSession(
            rawText: "hello world",
            finalText: "Hello world.",
            bundleID: "com.apple.Notes",
            delivered: false
        )

        var insertCalls = 0
        var preflightState: VoiceRecoveryInsertPreflight = .accessibilityDenied
        let controller = DictationHistoryWindowController(
            sessionLoader: { [session] },
            preflightEvaluator: { preflightState },
            insertHandler: { _, _, _ in
                insertCalls += 1
                return true
            },
            activityStore: activityStore
        )
        controller.reloadSessions()

        let refusedAX = await controller.performInsertSelected()
        XCTAssertFalse(refusedAX)
        XCTAssertEqual(insertCalls, 0)

        preflightState = .secureInputActive
        let refusedSecure = await controller.performInsertSelected()
        XCTAssertFalse(refusedSecure)
        XCTAssertEqual(insertCalls, 0)

        preflightState = .allowed
        let delivered = await controller.performInsertSelected()
        XCTAssertTrue(delivered)
        XCTAssertEqual(insertCalls, 1)
    }

    func testDeleteAndClearAllRemoveMatchingActivityEvents() {
        let first = makeSession(rawText: "one", finalText: "One.", bundleID: "com.example.one", delivered: false)
        let second = makeSession(rawText: "two", finalText: "Two.", bundleID: "com.example.two", delivered: false)
        var storedSessions = [first, second]

        _ = activityStore.recordBatch([
            ActivityHistoryStore.ActivityEvent(
                signal: .voiceRecovery(sessionID: first.id, characterCount: 4, recordedAt: Date())
            ),
            ActivityHistoryStore.ActivityEvent(
                signal: .voiceRecovery(sessionID: second.id, characterCount: 4, recordedAt: Date())
            )
        ])
        XCTAssertEqual(activityStore.recentEvents().count, 2)

        let controller = DictationHistoryWindowController(
            sessionLoader: { storedSessions },
            discardHandler: { session in
                storedSessions.removeAll { $0.id == session.id }
                return true
            },
            clearAllHandler: {
                let count = storedSessions.count
                storedSessions.removeAll()
                return (removed: count, failed: 0)
            },
            activityStore: activityStore
        )
        controller.reloadSessions()

        controller.selectSession(id: first.id)
        XCTAssertTrue(controller.performDeleteSelected())
        XCTAssertEqual(storedSessions.count, 1)
        XCTAssertEqual(activityStore.recentEvents().count, 1)
        XCTAssertEqual(activityStore.recentEvents().first?.referenceID, second.id.description)

        XCTAssertTrue(controller.performClearAllHistory())
        XCTAssertTrue(storedSessions.isEmpty)
        XCTAssertTrue(activityStore.recentEvents().isEmpty)
    }

    func testClosingWindowClearsInMemoryTranscripts() {
        let session = makeSession(
            rawText: "sensitive dictation",
            finalText: "Sensitive dictation.",
            bundleID: "com.apple.Notes",
            delivered: true
        )
        let controller = DictationHistoryWindowController(
            sessionLoader: { [session] },
            activityStore: activityStore
        )
        controller.reloadSessions()
        XCTAssertEqual(controller.allItems.count, 1)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertTrue(controller.allItems.isEmpty)
        XCTAssertTrue(controller.filteredItems.isEmpty)
        XCTAssertNil(controller.activeTranscriptText)
    }

    // MARK: - Helpers

    private func makeSession(
        rawText: String,
        finalText: String,
        bundleID: String?,
        delivered: Bool
    ) -> RecoverableVoiceSession {
        let sessionID = VoiceSessionID()
        let now = Date()
        let lease = TargetLease(bundleIdentifier: bundleID, processIdentifier: 99, acquiredAt: now)
        let snapshot = VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            createdAt: now,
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
            targetLease: lease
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
            timestamp: now
        )
        let receipt = delivered
            ? DeliveryReceipt(
                sessionID: sessionID,
                generation: SessionGeneration(rawValue: 1),
                targetLease: lease,
                deliveredTextLength: finalText.count,
                evidenceQuality: .verifiedDirectAX,
                deliveredAt: now,
                latencyMs: 1
            )
            : nil
        return RecoverableVoiceSession(
            snapshot: snapshot,
            directoryURL: tempDir.appendingPathComponent(sessionID.description, isDirectory: true),
            audioFileURL: nil,
            rawTranscript: raw,
            finalTranscript: final,
            receipt: receipt,
            isDelivered: delivered
        )
    }
}
