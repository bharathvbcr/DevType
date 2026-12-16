import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class VoiceWindowAccessibilityCoordinatorTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var tempDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        ToastPanel.dismiss()
        VoicePreferences.resetAllForTesting()
        DevTypeAccessibility.isVoiceCaptureActive = false
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeCoordinatorSpy(
        immediateSchedule: Bool = true
    ) -> (
        coordinator: VoiceWindowAccessibilityCoordinator,
        announced: () -> [(String, NSAccessibilityPriorityLevel)],
        flushPending: () -> Void
    ) {
        var events: [(String, NSAccessibilityPriorityLevel)] = []
        var pending: (() -> Void)?
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                events.append((message, priority))
            },
            schedule: { _, block in
                if immediateSchedule {
                    block()
                    return {}
                }
                pending = block
                return { pending = nil }
            }
        )
        let coordinator = VoiceWindowAccessibilityCoordinator(
            announcementCoordinator: voCoordinator,
            localization: .shared
        )
        return (
            coordinator,
            { events },
            {
                let block = pending
                pending = nil
                block?()
            }
        )
    }

    private func makeTempDirectory(prefix: String = "DevTypeVoiceAXTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    private func descendants(of root: NSView) -> [NSView] {
        var result: [NSView] = []
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            result.append(view)
            stack.append(contentsOf: view.subviews)
        }
        return result
    }

    @discardableResult
    private func writeHistorySession(
        store: VoiceSessionStore,
        createdAt: Date,
        text: String,
        bundleID: String,
        delivered: Bool,
        withAudio: Bool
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
        if withAudio {
            let audioURL = dir.appendingPathComponent("capture.caf")
            try Data(repeating: 0x01, count: 1_024).write(to: audioURL)
        }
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

    // MARK: - Coordinator Unit Tests (No Windows)

    func testBatchStatusDiffingEmitsOncePerTerminalTransitionAndSuppressesProgress() {
        let (coordinator, announced, _) = makeCoordinatorSpy()
        let fileA = BatchTranscriptionItem(
            sourceURL: URL(fileURLWithPath: "/tmp/interview.m4a"),
            status: .queued
        )
        let fileB = BatchTranscriptionItem(
            sourceURL: URL(fileURLWithPath: "/tmp/lecture.wav"),
            status: .queued
        )
        let fileC = BatchTranscriptionItem(
            sourceURL: URL(fileURLWithPath: "/tmp/memo.mp3"),
            status: .queued
        )

        // Intermediate states stay silent.
        coordinator.announceBatchStatusTransitions(for: [fileA, fileB, fileC])
        XCTAssertTrue(announced().isEmpty)

        var extractingA = fileA
        extractingA.status = .extracting
        coordinator.announceBatchStatusTransitions(for: [extractingA, fileB, fileC])
        XCTAssertTrue(announced().isEmpty)

        var progressA1 = fileA
        progressA1.status = .transcribing(progress: 0.25)
        coordinator.announceBatchStatusTransitions(for: [progressA1, fileB, fileC])
        var progressA2 = fileA
        progressA2.status = .transcribing(progress: 0.75)
        coordinator.announceBatchStatusTransitions(for: [progressA2, fileB, fileC])
        XCTAssertTrue(announced().isEmpty, "Intermediate progress updates must be suppressed")

        // Terminal transitions emit once each with mapped priority.
        var completedA = fileA
        completedA.status = .completed
        var failedB = fileB
        failedB.status = .failed("Model error")
        var cancelledC = fileC
        cancelledC.status = .cancelled
        coordinator.announceBatchStatusTransitions(for: [completedA, failedB, cancelledC])

        let eventsAfterFirstTerminal = announced()
        XCTAssertEqual(eventsAfterFirstTerminal.count, 3)
        XCTAssertEqual(
            eventsAfterFirstTerminal[0].0,
            LocalizationManager.shared.s("voice.studio.announced.completed", "interview.m4a")
        )
        XCTAssertEqual(eventsAfterFirstTerminal[0].1, .medium)
        XCTAssertEqual(
            eventsAfterFirstTerminal[1].0,
            LocalizationManager.shared.s("voice.studio.announced.failed", "lecture.wav")
        )
        XCTAssertEqual(eventsAfterFirstTerminal[1].1, .high)
        XCTAssertEqual(
            eventsAfterFirstTerminal[2].0,
            LocalizationManager.shared.s("voice.studio.announced.cancelled", "memo.mp3")
        )
        XCTAssertEqual(eventsAfterFirstTerminal[2].1, .medium)

        // Re-delivering the same terminal snapshot does not re-announce.
        coordinator.announceBatchStatusTransitions(for: [completedA, failedB, cancelledC])
        XCTAssertEqual(announced().count, 3)

        // Retrying a failed item resets its tracking so a subsequent failure announces again.
        var retriedB = fileB
        retriedB.status = .queued
        coordinator.announceBatchStatusTransitions(for: [completedA, retriedB, cancelledC])
        XCTAssertEqual(announced().count, 3)

        coordinator.announceBatchStatusTransitions(for: [completedA, failedB, cancelledC])
        XCTAssertEqual(announced().count, 4)
        XCTAssertEqual(announced().last?.1, .high)
    }

    func testSeedBatchStatusesPreventsAnnouncingPreexistingTerminalItems() {
        let (coordinator, announced, _) = makeCoordinatorSpy()
        let completed = BatchTranscriptionItem(
            sourceURL: URL(fileURLWithPath: "/tmp/old.m4a"),
            status: .completed
        )
        coordinator.seedBatchStatuses(from: [completed])
        coordinator.announceBatchStatusTransitions(for: [completed])
        XCTAssertTrue(announced().isEmpty)
    }

    func testCoalescedSearchAnnouncementsCollapseRapidQueries() {
        let (coordinator, announced, flushPending) = makeCoordinatorSpy(immediateSchedule: false)

        coordinator.announceSearchResults(count: 10)
        coordinator.announceSearchResults(count: 3)
        coordinator.announceSearchResults(count: 1)
        XCTAssertTrue(announced().isEmpty)

        flushPending()
        XCTAssertEqual(announced().count, 1)
        XCTAssertEqual(announced().first?.0, VoiceOverAnnouncementCoordinator.resultsCountMessage(1))
        XCTAssertEqual(announced().first?.1, .medium)
    }

    func testRetranscriptionAnnouncementsMapPrioritiesCorrectly() {
        let (coordinator, announced, _) = makeCoordinatorSpy()

        coordinator.announceRetranscription(.started)
        coordinator.announceRetranscription(.completed(providerName: "Whisper"))
        coordinator.announceRetranscription(.failed)
        coordinator.announceRetranscription(.consentRequired)

        let events = announced()
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].0, LocalizationManager.shared.s("voice.history.retranscribe.running"))
        XCTAssertEqual(events[0].1, .medium)
        XCTAssertEqual(
            events[1].0,
            LocalizationManager.shared.s("voice.history.retranscribe.done", "Whisper")
        )
        XCTAssertEqual(events[1].1, .medium)
        XCTAssertEqual(events[2].0, LocalizationManager.shared.s("voice.history.retranscribe.failed"))
        XCTAssertEqual(events[2].1, .high)
        XCTAssertEqual(
            events[3].0,
            LocalizationManager.shared.s("voice.history.retranscribe.consentRequired")
        )
        XCTAssertEqual(events[3].1, .high)
    }

    // MARK: - Window Audits & Integration

    func testTranscriptionStudioPassesAccessibilityAuditAndExposesSemantics() throws {
        let scratchRoot = try makeTempDirectory(prefix: "StudioAX")
        let queue = BatchTranscriptionQueue(
            registry: SpeechProviderRegistry(providers: []),
            scratchRootDirectory: scratchRoot
        )
        let (coordinator, announced, _) = makeCoordinatorSpy()
        let controller = TranscriptionStudioWindowController(
            queue: queue,
            accessibilityCoordinator: coordinator
        )
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        XCTAssertEqual(
            controller.transcriptTableView.accessibilityLabel(),
            LocalizationManager.shared.s("voice.studio.transcriptLabel")
        )

        let transcribingItem = BatchTranscriptionItem(
            sourceURL: URL(fileURLWithPath: "/tmp/standup.m4a"),
            durationSeconds: 75,
            status: .transcribing(progress: 0.45),
            segments: [
                SpeechSegment(segmentID: "s1", startSeconds: 0, durationSeconds: 5, text: "Hello team"),
                SpeechSegment(segmentID: "s2", startSeconds: 65, durationSeconds: 4, text: "Next topic")
            ]
        )
        var failedItem = BatchTranscriptionItem(
            sourceURL: URL(fileURLWithPath: "/tmp/broken.wav"),
            durationSeconds: 12,
            status: .queued
        )

        controller.applyQueueSnapshot([transcribingItem, failedItem])
        XCTAssertTrue(announced().isEmpty)

        // Audit the full window with active progress bar, Cancel/Retry buttons, and editable segments.
        VoiceAccessibilityAudit.assertClean(window: window)

        // Verify QueueItemCellView uses AsyncProgressBarView + file-scoped Cancel label + row descriptor.
        let queueCell0 = try XCTUnwrap(
            controller.tableView(
                controller.queueTableView,
                viewFor: controller.queueTableView.tableColumns.first,
                row: 0
            )
        )
        XCTAssertTrue(queueCell0.isAccessibilityElement())
        XCTAssertEqual(queueCell0.accessibilityRole(), .row)
        XCTAssertTrue(queueCell0.accessibilityLabel()?.contains("standup.m4a") == true)

        let cell0Descendants = descendants(of: queueCell0)
        let progressBar = try XCTUnwrap(cell0Descendants.compactMap { $0 as? AsyncProgressBarView }.first)
        XCTAssertEqual(progressBar.accessibilityRole(), .progressIndicator)
        XCTAssertEqual(progressBar.accessibilityValue() as? Double ?? -1, 0.45, accuracy: 0.001)
        XCTAssertEqual(
            progressBar.accessibilityLabel(),
            LocalizationManager.shared.s("voice.studio.progress.ax", "standup.m4a")
        )

        let cancelButton = try XCTUnwrap(cell0Descendants.compactMap { $0 as? GlassIconButton }.first)
        XCTAssertEqual(
            cancelButton.accessibilityLabel(),
            LocalizationManager.shared.s("voice.studio.cancelItem.ax", "standup.m4a")
        )

        // Verify TranscriptSegmentCellView labels editable bodyField with 1-based index and timestamp.
        let segmentCell1 = try XCTUnwrap(
            controller.tableView(
                controller.transcriptTableView,
                viewFor: controller.transcriptTableView.tableColumns.first,
                row: 1
            )
        )
        XCTAssertTrue(segmentCell1.isAccessibilityElement())
        XCTAssertEqual(segmentCell1.accessibilityRole(), .row)
        let editableFields = descendants(of: segmentCell1)
            .compactMap { $0 as? NSTextField }
            .filter(\.isEditable)
        let bodyField = try XCTUnwrap(editableFields.first)
        XCTAssertEqual(
            bodyField.accessibilityLabel(),
            LocalizationManager.shared.s("voice.studio.segment.ax", 2, "01:05")
        )

        // Transition second item to .failed -> emits high-priority announcement & Retry label includes filename.
        failedItem.status = .failed("Decode failed")
        controller.applyQueueSnapshot([transcribingItem, failedItem])
        XCTAssertEqual(announced().count, 1)
        XCTAssertEqual(
            announced().first?.0,
            LocalizationManager.shared.s("voice.studio.announced.failed", "broken.wav")
        )
        XCTAssertEqual(announced().first?.1, .high)

        let queueCell1 = try XCTUnwrap(
            controller.tableView(
                controller.queueTableView,
                viewFor: controller.queueTableView.tableColumns.first,
                row: 1
            )
        )
        let retryButton = try XCTUnwrap(descendants(of: queueCell1).compactMap { $0 as? GlassIconButton }.first)
        XCTAssertEqual(
            retryButton.accessibilityLabel(),
            LocalizationManager.shared.s("voice.studio.retryItem.ax", "broken.wav")
        )

        VoiceAccessibilityAudit.assertClean(window: window)
    }

    func testDictationHistoryPassesAccessibilityAuditAndAnnouncesSearchAndRetranscription() async throws {
        let base = try makeTempDirectory(prefix: "HistoryAX")
        let store = VoiceSessionStore(baseDirectory: base)
        let now = Date()
        try writeHistorySession(
            store: store,
            createdAt: now,
            text: "Release notes draft",
            bundleID: "com.example.notes",
            delivered: true,
            withAudio: true
        )
        try writeHistorySession(
            store: store,
            createdAt: now.addingTimeInterval(-120),
            text: "Standup summary",
            bundleID: "com.example.chat",
            delivered: false,
            withAudio: false
        )

        let (coordinator, announced, flushPending) = makeCoordinatorSpy(immediateSchedule: false)
        let controller = DictationHistoryWindowController(
            recoveryService: VoiceRecoveryService(),
            baseDirectory: base,
            retranscribeHandler: { _, _, _ in
                let raw = RawTranscript(
                    text: "Updated release notes",
                    localeIdentifier: "en_US",
                    providerID: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
                    modelVersion: "1"
                )
                let final = FinalTranscript(
                    text: "Updated release notes",
                    rawTranscript: raw,
                    correctionCandidate: nil,
                    validationOutcome: .notApplicable
                )
                return VoiceSessionCoordinator.RetranscriptionResult(
                    rawTranscript: raw,
                    finalTranscript: final,
                    resolvedSpeechProvider: SpeechProviderDescriptor(
                        id: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
                        displayName: "Whisper",
                        modelVersion: "1",
                        privacyRoute: .onDeviceOnly
                    ),
                    resolvedCorrectionProvider: nil
                )
            },
            localization: .shared,
            accessibilityCoordinator: coordinator
        )
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        // Audit entire Dictation History window (including rows with and without audio).
        VoiceAccessibilityAudit.assertClean(window: window)

        // Verify retranscribeSpinner has a non-empty label.
        let spinners = descendants(of: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? NSProgressIndicator }
        let spinner = try XCTUnwrap(spinners.first)
        XCTAssertEqual(
            spinner.accessibilityLabel(),
            LocalizationManager.shared.s("voice.history.retranscribe.spinner.ax")
        )

        // Verify DictationHistoryRowView exposes row descriptor and hides decorative waveform image.
        let row0 = try XCTUnwrap(
            controller.tableView(
                controller.tableView,
                viewFor: controller.tableView.tableColumns.first,
                row: 0
            )
        )
        XCTAssertTrue(row0.isAccessibilityElement())
        XCTAssertEqual(row0.accessibilityRole(), .row)
        XCTAssertTrue(row0.accessibilityLabel()?.contains("Release notes draft") == true)
        XCTAssertTrue(
            row0.accessibilityLabel()?.contains(LocalizationManager.shared.s("voice.history.row.hasAudio.ax")) == true
        )
        let waveformImages = descendants(of: row0).compactMap { $0 as? NSImageView }
        XCTAssertFalse(waveformImages.isEmpty)
        for imageView in waveformImages {
            XCTAssertFalse(imageView.isAccessibilityElement())
        }

        // Verify coalesced search result announcements.
        controller.applySearchQuery("Release")
        flushPending()
        XCTAssertEqual(announced().last?.0, VoiceOverAnnouncementCoordinator.resultsCountMessage(1))
        XCTAssertEqual(announced().last?.1, .medium)

        // Trigger re-transcription via button click and verify started + completed announcements.
        let retranscribeTitle = LocalizationManager.shared.s("voice.history.retranscribe")
        let retranscribeButton = try XCTUnwrap(
            descendants(of: try XCTUnwrap(window.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.accessibilityLabel() == retranscribeTitle }
        )
        retranscribeButton.performClick(nil)

        // Allow the MainActor Task inside beginRetranscription to complete.
        for _ in 0..<20 {
            if announced().contains(where: {
                $0.0 == LocalizationManager.shared.s("voice.history.retranscribe.done", "Whisper")
            }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let messages = announced().map(\.0)
        XCTAssertTrue(messages.contains(LocalizationManager.shared.s("voice.history.retranscribe.running")))
        XCTAssertTrue(messages.contains(LocalizationManager.shared.s("voice.history.retranscribe.done", "Whisper")))
    }

    func testVoiceHUDPanelPassesAccessibilityAuditAcrossStates() {
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        VoiceAccessibilityAudit.assertClean(window: hud)

        hud.updateState(.streaming(transcript: "Testing voice audit", modelName: "Apple Speech", mode: .handsFree))
        VoiceAccessibilityAudit.assertClean(window: hud)

        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 11),
            isPaused: false,
            voiceName: "Samantha"
        ))
        VoiceAccessibilityAudit.assertClean(window: hud)

        hud.updateState(.success(text: "Done"))
        VoiceAccessibilityAudit.assertClean(window: hud)

        hud.updateState(.error(
            message: "Delivery failed",
            action: .recoverTranscript(sessionID: VoiceSessionID(), characterCount: 12, recordedAt: Date())
        ))
        VoiceAccessibilityAudit.assertClean(window: hud)
    }

    // MARK: - Negative Audit Tests

    func testVoiceAccessibilityAuditFailsWhenControlsLoseLabelsOrRoles() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        let unlabeledButton = NSButton(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        unlabeledButton.title = ""
        unlabeledButton.setAccessibilityLabel("")
        root.addSubview(unlabeledButton)

        let unlabeledTable = NSTableView(frame: NSRect(x: 0, y: 40, width: 200, height: 60))
        root.addSubview(unlabeledTable)

        let unlabeledField = NSTextField(frame: NSRect(x: 0, y: 110, width: 200, height: 24))
        unlabeledField.isEditable = true
        root.addSubview(unlabeledField)

        let unlabeledSpinner = NSProgressIndicator(frame: NSRect(x: 0, y: 140, width: 16, height: 16))
        root.addSubview(unlabeledSpinner)

        let unlabeledProgress = AsyncProgressBarView(frame: NSRect(x: 0, y: 160, width: 100, height: 5))
        root.addSubview(unlabeledProgress)

        let exposedUnlabeledImage = NSImageView(frame: NSRect(x: 0, y: 180, width: 16, height: 16))
        root.addSubview(exposedUnlabeledImage)

        let decorativeImage = NSImageView(frame: NSRect(x: 24, y: 180, width: 16, height: 16))
        // Opt out on the object carrying the semantics (the control and its cell).
        decorativeImage.dtSetAccessibilityElement(false)
        XCTAssertFalse(decorativeImage.isAccessibilityElement())
        XCTAssertEqual(decorativeImage.cell?.isAccessibilityElement(), false, "The opt-out must reach the cell")
        root.addSubview(decorativeImage)

        let unlabeledCell = NSTableCellView(frame: NSRect(x: 0, y: 210, width: 200, height: 40))
        root.addSubview(unlabeledCell)

        let violations = VoiceAccessibilityAudit.audit(rootView: root)
        XCTAssertTrue(violations.contains { $0.viewType == "NSButton" })
        XCTAssertTrue(violations.contains { $0.viewType == "NSTableView" })
        XCTAssertTrue(violations.contains { $0.viewType == "NSTextField" })
        XCTAssertTrue(violations.contains { $0.viewType == "NSProgressIndicator" })
        XCTAssertTrue(violations.contains { $0.viewType == "AsyncProgressBarView" })
        XCTAssertTrue(violations.contains { $0.viewType == "NSImageView" })
        XCTAssertTrue(violations.contains { $0.viewType == "NSTableCellView" })
        // Only one NSImageView violation (the decorative image opted out cleanly).
        XCTAssertEqual(violations.filter { $0.viewType == "NSImageView" }.count, 1)
    }

    func testAuditAcceptsCheckBoxRoleOnlyOnTheHUDHeaderToggles() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))

        let stray = NSButton(title: "Stray", target: nil, action: nil)
        stray.frame = NSRect(x: 0, y: 0, width: 80, height: 22)
        stray.setAccessibilityLabel("Stray")
        stray.setAccessibilityRole(.checkBox)
        stray.cell?.setAccessibilityRole(.checkBox)
        root.addSubview(stray)

        let pin = NSButton(title: "", target: nil, action: nil)
        pin.frame = NSRect(x: 100, y: 0, width: 22, height: 22)
        pin.identifier = NSUserInterfaceItemIdentifier("voice.hud.pin")
        pin.setAccessibilityLabel("Pin")
        pin.setAccessibilityRole(.checkBox)
        pin.cell?.setAccessibilityRole(.checkBox)
        root.addSubview(pin)

        let violations = VoiceAccessibilityAudit.audit(rootView: root)
        XCTAssertEqual(violations.filter { $0.viewType == "NSButton" }.count, 1)
        XCTAssertNil(violations.first { $0.identifier == "voice.hud.pin" })
    }

    // MARK: - Localization Coverage

    func testVoiceAccessibilityLocalizationKeysResolveAcrossAllConcreteLanguages() {
        let keys = [
            "voice.history.retranscribe.spinner.ax",
            "voice.history.row.hasAudio.ax",
            "voice.studio.transcriptLabel",
            "voice.studio.cancelItem.ax",
            "voice.studio.retryItem.ax",
            "voice.studio.progress.ax",
            "voice.studio.segment.ax",
            "voice.studio.announced.completed",
            "voice.studio.announced.failed",
            "voice.studio.announced.cancelled"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                let value = table[key] ?? ""
                XCTAssertFalse(
                    value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Missing or empty localization key \(key) in \(language.rawValue)"
                )
            }
        }
    }
}
