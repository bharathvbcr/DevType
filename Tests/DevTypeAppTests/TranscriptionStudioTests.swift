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
            "voice.studio.unsupportedFiles"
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
}
