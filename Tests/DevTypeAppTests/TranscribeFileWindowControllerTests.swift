import AppKit
import ExpanderEngine
import UniformTypeIdentifiers
import XCTest
@testable import DevTypeAppCore

@MainActor
final class TranscribeFileWindowControllerTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        super.tearDown()
    }

    func testDurationFormatting() {
        XCTAssertEqual(TranscribeFilePresentation.formattedDuration(0), "00:00")
        XCTAssertEqual(TranscribeFilePresentation.formattedDuration(258), "04:18")
        XCTAssertEqual(TranscribeFilePresentation.formattedDuration(3_665), "1:01:05")
        XCTAssertEqual(TranscribeFilePresentation.formattedDuration(-5), "00:00")
    }

    func testSubtitleAndInsertButtonFormatting() {
        let loc = LocalizationManager.shared
        XCTAssertEqual(
            TranscribeFilePresentation.subtitle(
                fileName: "voice-memo-standup.m4a",
                durationSeconds: 258,
                localization: loc
            ),
            "voice-memo-standup.m4a · 04:18"
        )
        XCTAssertEqual(
            TranscribeFilePresentation.subtitle(
                fileName: "voice-memo-standup.m4a",
                durationSeconds: nil,
                localization: loc
            ),
            "voice-memo-standup.m4a"
        )
        XCTAssertEqual(
            TranscribeFilePresentation.insertButtonTitle(targetAppName: "Slack", localization: loc),
            "Insert into Slack"
        )
        XCTAssertEqual(
            TranscribeFilePresentation.insertButtonTitle(targetAppName: nil, localization: loc),
            "Insert into Previous App"
        )
    }

    func testSupportedAudioContentTypesIncludeExpectedFormats() {
        let identifiers = Set(TranscribeFilePresentation.supportedAudioContentTypes.map(\.identifier))
        XCTAssertTrue(identifiers.contains(UTType.mpeg4Audio.identifier))
        XCTAssertTrue(identifiers.contains(UTType.mp3.identifier))
        XCTAssertTrue(identifiers.contains(UTType.wav.identifier))
        XCTAssertTrue(identifiers.contains(UTType.aiff.identifier))
        if let caf = UTType(filenameExtension: "caf") {
            XCTAssertTrue(identifiers.contains(caf.identifier))
        }
        if let flac = UTType(filenameExtension: "flac") {
            XCTAssertTrue(identifiers.contains(flac.identifier))
        }
    }

    func testErrorMessagesAreActionable() {
        let loc = LocalizationManager.shared
        let unreadable = TranscribeFilePresentation.errorMessage(
            for: FileTranscriptionError.unreadableAudioFile(fileName: "broken.m4a"),
            localization: loc
        )
        XCTAssertTrue(unreadable.contains("broken.m4a"))

        let oversized = TranscribeFilePresentation.errorMessage(
            for: FileTranscriptionError.payloadTooLarge(
                providerDisplayName: "Local whisper.cpp Server",
                limitDescription: "64 MB (~35 min)"
            ),
            localization: loc
        )
        XCTAssertTrue(oversized.contains("64 MB (~35 min)"))
        XCTAssertTrue(oversized.contains("Local whisper.cpp Server"))

        let consent = TranscribeFilePresentation.errorMessage(
            for: FileTranscriptionError.cloudConsentRequired(providerDisplayName: "Gemini"),
            localization: loc
        )
        XCTAssertTrue(consent.contains("Gemini"))
    }

    func testWindowControllerStateTransitionsAndCancellation() {
        _ = NSApplication.shared
        var openedVoicePreferences = false
        var insertedTranscript: String?

        let controller = TranscribeFileWindowController(
            sourceApp: nil,
            service: FileTranscriptionService(registry: SpeechProviderRegistry(providers: [])),
            configurationProvider: {
                FileTranscriptionConfiguration(
                    preferredProviderID: VoiceSessionSnapshotFactory.ProviderID.whisperServer,
                    preferredProviderDisplayName: "Local whisper.cpp Server",
                    privacyRoute: .localNetworkOnly
                )
            },
            onInsertTranscript: { text, _ in
                insertedTranscript = text
            },
            onOpenVoicePreferences: {
                openedVoicePreferences = true
            }
        )

        XCTAssertEqual(controller.state, .idle)

        controller.applyState(.transcribing(
            fileName: "standup.m4a",
            durationSeconds: 258,
            providerName: "Local whisper.cpp Server"
        ))
        XCTAssertEqual(
            controller.state,
            .transcribing(
                fileName: "standup.m4a",
                durationSeconds: 258,
                providerName: "Local whisper.cpp Server"
            )
        )

        controller.cancelTranscription()
        if case .cancelled = controller.state {
            // Expected state after cancel
        } else {
            XCTFail("Expected cancelled state, got \(controller.state)")
        }

        controller.applyState(.completed(
            fileName: "standup.m4a",
            durationSeconds: 258,
            providerName: "Local whisper.cpp Server",
            transcript: "Morning everyone."
        ))
        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "standup.m4a",
                durationSeconds: 258,
                providerName: "Local whisper.cpp Server",
                transcript: "Morning everyone."
            )
        )
        XCTAssertNil(insertedTranscript)
        XCTAssertFalse(openedVoicePreferences)
    }
}
