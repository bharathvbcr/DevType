import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class TranscriptionStudioTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeStudioUITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    func testTranscriptionStudioRegistersFileURLDragAndDropWithoutMicrophoneAccess() throws {
        _ = NSApplication.shared
        let scratchRoot = try makeTempDirectory()
        let registry = SpeechProviderRegistry(providers: [])
        let queue = BatchTranscriptionQueue(
            registry: registry,
            scratchRootDirectory: scratchRoot
        )
        let controller = TranscriptionStudioWindowController(queue: queue)
        defer { controller.window?.close() }

        XCTAssertNotNil(controller.window)
        XCTAssertTrue(controller.dropZoneView.registeredDraggedTypes.contains(.fileURL))
        XCTAssertTrue(
            controller.window?.contentView?.registeredDraggedTypes.contains(.fileURL) == true
        )
        XCTAssertEqual(controller.selectedExportFormat, .md)
    }

    func testAppDelegateMenuIncludesTranscriptionStudio() throws {
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.rebuildMenuForTesting()
        let menu = try XCTUnwrap(delegate.statusMenuForTesting)

        let studioItem = menu.items.first {
            $0.action == #selector(AppDelegate.openTranscriptionStudio(_:))
        }
        XCTAssertNotNil(studioItem)
        XCTAssertEqual(studioItem?.title, LocalizationManager.shared.s("menu.transcriptionStudio"))
    }

    func testTranscriptionStudioLocalizationKeysResolveInAllLanguages() {
        let keys = [
            "menu.transcriptionStudio",
            "palette.voice.transcriptionStudio",
            "palette.voice.transcriptionStudio.detail",
            "voice.studio.windowTitle",
            "voice.studio.addFiles",
            "voice.studio.dropPrompt",
            "voice.studio.status.queued",
            "voice.studio.status.extracting",
            "voice.studio.status.done",
            "voice.studio.status.failed",
            "voice.studio.status.cancelled",
            "voice.studio.words",
            "voice.studio.copy",
            "voice.studio.export",
            "voice.studio.transcribe",
            "voice.studio.cancelItem",
            "voice.studio.retryItem",
            "voice.studio.providerLabel",
            "voice.studio.queueLabel",
            "voice.studio.exportFormatsLabel",
            "voice.studio.emptyTitle",
            "voice.studio.emptySubtitle",
            "voice.studio.inProgressDetail",
            "voice.studio.footerReady",
            "voice.studio.copied",
            "voice.studio.exported",
            "voice.studio.exportFailed.title",
            "voice.studio.exportFailed.message",
            "voice.studio.unsupportedFiles",
            "voice.studio.transcriptLabel",
            "voice.studio.segmentField.ax",
            "voice.studio.progress.ax",
            "voice.studio.cancelItem.ax",
            "voice.studio.retryItem.ax",
            "voice.studio.announced.completed",
            "voice.studio.announced.failed",
            "voice.studio.announced.cancelled"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(
                    table[key],
                    "Missing localization key \(key) in \(language.rawValue)"
                )
            }
        }
    }

    // MARK: - Finder "Open With" never starts a cloud upload on its own

    func testOpenWithAutoStartsOnlyForProvidersThatKeepAudioLocal() {
        typealias Studio = TranscriptionStudioWindowController
        XCTAssertTrue(Studio.shouldAutoStart(origin: .studio, providerRoute: .cloudPermitted))
        XCTAssertTrue(Studio.shouldAutoStart(origin: .studio, providerRoute: .onDeviceOnly))
        XCTAssertTrue(Studio.shouldAutoStart(origin: .openWith, providerRoute: .onDeviceOnly))
        XCTAssertTrue(Studio.shouldAutoStart(origin: .openWith, providerRoute: .localNetworkOnly))
        XCTAssertFalse(
            Studio.shouldAutoStart(origin: .openWith, providerRoute: .cloudPermitted),
            "Open With must wait for an explicit Transcribe before uploading to a cloud provider"
        )
        XCTAssertFalse(Studio.shouldAutoStart(origin: .openWith, providerRoute: nil))
    }

    func testOpenWithRoutesMediaToTheStudioAndStillRefusesOtherFiles() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+URLs.swift")
        XCTAssertTrue(source.contains("openTranscriptionStudio(enqueueing: mediaFileURLs, origin: .openWith)"))
        XCTAssertTrue(source.contains("if MediaAudioExtractor.isSupportedMediaURL(url) {"))
        XCTAssertTrue(source.contains("title: loc.s(\"url.refuse.unknown\")"))
    }

    // MARK: - Accessibility

    func testTranscriptTableAndSegmentCellAccessibility() throws {
        _ = NSApplication.shared
        let previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        defer { LocalizationManager.shared.language = previousLanguage }

        let scratchRoot = try makeTempDirectory()
        let queue = BatchTranscriptionQueue(
            registry: SpeechProviderRegistry(providers: []),
            scratchRootDirectory: scratchRoot
        )
        let controller = TranscriptionStudioWindowController(queue: queue)
        defer { controller.window?.close() }

        let expectedTableLabel = LocalizationManager.shared.s("voice.studio.transcriptLabel")
        XCTAssertFalse(expectedTableLabel.isEmpty)
        XCTAssertEqual(controller.transcriptTableView.accessibilityLabel(), expectedTableLabel)

        let item = BatchTranscriptionItem(
            sourceURL: URL(fileURLWithPath: "/tmp/interview.m4a"),
            durationSeconds: 90,
            status: .completed,
            segments: [
                SpeechSegment(segmentID: "seg-1", startSeconds: 0, durationSeconds: 5, text: "Hello world"),
                SpeechSegment(segmentID: "seg-2", startSeconds: 65, durationSeconds: 4, text: "Second line")
            ]
        )
        controller.applyQueueSnapshot([item], announceTransitions: false)

        let firstView = controller.tableView(controller.transcriptTableView, viewFor: nil, row: 0)
        let firstCell = try XCTUnwrap(firstView as? TranscriptSegmentCellView)
        XCTAssertEqual(firstCell.accessibilityRole(), .row)
        XCTAssertFalse(firstCell.timestampLabel.isAccessibilityElement())
        XCTAssertTrue(firstCell.bodyField.isEditable)
        XCTAssertTrue(firstCell.bodyField.isAccessibilityElement())
        XCTAssertEqual(
            firstCell.bodyField.accessibilityLabel(),
            LocalizationManager.shared.s("voice.studio.segmentField.ax", 1, "00:00")
        )
        let firstChildren = try XCTUnwrap(firstCell.accessibilityChildren() as? [NSView])
        XCTAssertTrue(firstChildren.contains { $0 === firstCell.bodyField })
        XCTAssertFalse(firstChildren.contains { $0 === firstCell.timestampLabel })

        let secondView = controller.tableView(controller.transcriptTableView, viewFor: nil, row: 1)
        let secondCell = try XCTUnwrap(secondView as? TranscriptSegmentCellView)
        XCTAssertEqual(
            secondCell.bodyField.accessibilityLabel(),
            LocalizationManager.shared.s("voice.studio.segmentField.ax", 2, "01:05")
        )
    }

    func testQueueItemCellViewProgressBarRowDescriptorAndActionLabels() throws {
        _ = NSApplication.shared
        let previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        defer { LocalizationManager.shared.language = previousLanguage }

        let loc = LocalizationManager.shared
        let cell = QueueItemCellView()
        let url = URL(fileURLWithPath: "/tmp/standup.m4a")

        let transcribingItem = BatchTranscriptionItem(
            sourceURL: url,
            durationSeconds: 125,
            status: .transcribing(progress: 0.42)
        )
        cell.configure(with: transcribingItem, loc: loc)

        XCTAssertTrue(cell.isAccessibilityElement())
        XCTAssertEqual(cell.accessibilityRole(), .row)
        let transcribingLabel = try XCTUnwrap(cell.accessibilityLabel())
        XCTAssertTrue(transcribingLabel.contains("standup.m4a"))
        XCTAssertTrue(transcribingLabel.contains("02:05"))
        XCTAssertTrue(transcribingLabel.contains("42%"))

        XCTAssertFalse(cell.progressBar.isHidden)
        XCTAssertEqual(cell.progressBar.accessibilityRole(), .progressIndicator)
        XCTAssertEqual(try XCTUnwrap(cell.progressBar.accessibilityMinValue() as? Double), 0.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(cell.progressBar.accessibilityMaxValue() as? Double), 1.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(cell.progressBar.accessibilityValue() as? Double), 0.42, accuracy: 0.001)
        XCTAssertEqual(cell.progressBar.accessibilityLabel(), loc.s("voice.studio.progress.ax", "standup.m4a"))

        let cancelLabel = loc.s("voice.studio.cancelItem.ax", "standup.m4a")
        XCTAssertEqual(cell.actionButton.accessibilityLabel(), cancelLabel)
        XCTAssertEqual(cell.accessibilityCustomActions()?.map(\.name), [cancelLabel])
        let activeChildren = try XCTUnwrap(cell.accessibilityChildren() as? [NSView])
        XCTAssertTrue(activeChildren.contains { $0 === cell.progressBar })

        let failedItem = BatchTranscriptionItem(
            sourceURL: url,
            durationSeconds: 125,
            status: .failed("Offline")
        )
        cell.configure(with: failedItem, loc: loc)

        XCTAssertTrue(cell.progressBar.isHidden)
        let failedLabel = try XCTUnwrap(cell.accessibilityLabel())
        XCTAssertTrue(failedLabel.contains("standup.m4a"))
        XCTAssertTrue(failedLabel.contains(loc.s("voice.studio.status.failed")))
        let retryLabel = loc.s("voice.studio.retryItem.ax", "standup.m4a")
        XCTAssertEqual(cell.actionButton.accessibilityLabel(), retryLabel)
        XCTAssertEqual(cell.accessibilityCustomActions()?.map(\.name), [retryLabel])

        let completedItem = BatchTranscriptionItem(
            sourceURL: url,
            durationSeconds: 125,
            status: .completed
        )
        cell.configure(with: completedItem, loc: loc)

        XCTAssertTrue(cell.progressBar.isHidden)
        XCTAssertTrue(cell.actionButton.isHidden)
        XCTAssertNil(cell.accessibilityCustomActions())
        let completedLabel = try XCTUnwrap(cell.accessibilityLabel())
        XCTAssertTrue(completedLabel.contains("standup.m4a"))
        XCTAssertTrue(completedLabel.contains(loc.s("voice.studio.status.done")))
    }

    func testQueueStatusTransitionsAnnounceTerminalStatesOnceWithoutProgressTicks() throws {
        _ = NSApplication.shared
        let previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        defer { LocalizationManager.shared.language = previousLanguage }

        var posted: [(String, NSAccessibilityPriorityLevel)] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, _ in
                posted.append((message, priority))
            }
        )
        let scratchRoot = try makeTempDirectory()
        let queue = BatchTranscriptionQueue(
            registry: SpeechProviderRegistry(providers: []),
            scratchRootDirectory: scratchRoot
        )
        let controller = TranscriptionStudioWindowController(
            queue: queue,
            announcementCoordinator: coordinator
        )
        defer { controller.window?.close() }

        let loc = LocalizationManager.shared
        let completedID = UUID()
        let failedID = UUID()
        let cancelledID = UUID()
        let url1 = URL(fileURLWithPath: "/tmp/clip1.wav")
        let url2 = URL(fileURLWithPath: "/tmp/clip2.wav")
        let url3 = URL(fileURLWithPath: "/tmp/clip3.wav")

        controller.applyQueueSnapshot([BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .queued)])
        controller.applyQueueSnapshot([BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .extracting)])
        controller.applyQueueSnapshot([
            BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .transcribing(progress: 0.25))
        ])
        controller.applyQueueSnapshot([
            BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .transcribing(progress: 0.75))
        ])
        XCTAssertTrue(posted.isEmpty, "Intermediate queued, extracting, and transcribing updates must not announce")

        let completedSnapshot = [BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .completed)]
        controller.applyQueueSnapshot(completedSnapshot)
        controller.applyQueueSnapshot(completedSnapshot)
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted[0].0, loc.s("voice.studio.announced.completed", "clip1.wav"))
        XCTAssertEqual(posted[0].1, .medium)

        controller.applyQueueSnapshot([
            BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .completed),
            BatchTranscriptionItem(id: failedID, sourceURL: url2, status: .queued)
        ])
        let failedSnapshot = [
            BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .completed),
            BatchTranscriptionItem(id: failedID, sourceURL: url2, status: .failed("Engine error"))
        ]
        controller.applyQueueSnapshot(failedSnapshot)
        controller.applyQueueSnapshot(failedSnapshot)
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[1].0, loc.s("voice.studio.announced.failed", "clip2.wav"))
        XCTAssertEqual(posted[1].1, .high)

        controller.applyQueueSnapshot([
            BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .completed),
            BatchTranscriptionItem(id: failedID, sourceURL: url2, status: .failed("Engine error")),
            BatchTranscriptionItem(id: cancelledID, sourceURL: url3, status: .queued)
        ])
        let cancelledSnapshot = [
            BatchTranscriptionItem(id: completedID, sourceURL: url1, status: .completed),
            BatchTranscriptionItem(id: failedID, sourceURL: url2, status: .failed("Engine error")),
            BatchTranscriptionItem(id: cancelledID, sourceURL: url3, status: .cancelled)
        ]
        controller.applyQueueSnapshot(cancelledSnapshot)
        controller.applyQueueSnapshot(cancelledSnapshot)
        XCTAssertEqual(posted.count, 3)
        XCTAssertEqual(posted[2].0, loc.s("voice.studio.announced.cancelled", "clip3.wav"))
        XCTAssertEqual(posted[2].1, .medium)
    }
}
