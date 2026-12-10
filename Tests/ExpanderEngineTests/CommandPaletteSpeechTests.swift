import ApplicationServices
import XCTest
@testable import ExpanderEngine

final class CommandPaletteSpeechTests: XCTestCase {

    private var savedLanguage: String?

    override func setUp() {
        super.setUp()
        savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        UserDefaults.standard.set(AppLanguage.en.rawValue, forKey: LocalizationManager.deviceKey)
        LocalizationManager.shared.language = .en
        AIUndoStore.clear()
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
    }

    override func tearDown() {
        AIUndoStore.clear()
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
        if let savedLanguage {
            UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
        }
        super.tearDown()
    }

    // MARK: - Command registration & aliases

    func testSpeakAndStopCommandsAreRegisteredAndDistinctFromVoiceDictation() {
        let speak = CommandPaletteCatalog.commands.first { $0.action == .speakSelection }
        let stop = CommandPaletteCatalog.commands.first { $0.action == .stopSpeaking }
        XCTAssertEqual(speak?.id, "speech.speak")
        XCTAssertEqual(stop?.id, "speech.stop")

        for query in ["speak", "read aloud", "tts"] {
            let hits = CommandPaletteCatalog.matchCommands(query: query, loc: .shared)
            XCTAssertEqual(
                hits.first?.command.id,
                "speech.speak",
                "Query '\(query)' should rank Speak Selection first, got \(hits.map(\.command.id))"
            )
        }

        let stopHits = CommandPaletteCatalog.matchCommands(query: "stop speaking", loc: .shared)
        XCTAssertEqual(
            stopHits.first?.command.id,
            "speech.stop",
            "Query 'stop speaking' should rank Stop Speaking first, got \(stopHits.map(\.command.id))"
        )

        for query in ["voice", "dictate"] {
            let hits = CommandPaletteCatalog.matchCommands(query: query, loc: .shared)
            XCTAssertEqual(
                hits.first?.command.id,
                "voice.dictation",
                "Query '\(query)' must remain routed to voice.dictation, got \(hits.map(\.command.id))"
            )
        }
    }

    // MARK: - Selection suggestions & boost regardless of AI state

    func testSpeakCommandAppearsAndBoostsOnSelectionEvenWhenAIDisabled() throws {
        let speakCommand = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.action == .speakSelection }
        )

        XCTAssertTrue(CommandPaletteCatalog.selectionSuggestionIDs.contains(speakCommand.id))
        XCTAssertTrue(
            CommandPaletteCatalog.suggestionIDs(for: .selection, aiEnabled: true)
                .contains(speakCommand.id)
        )
        XCTAssertTrue(
            CommandPaletteCatalog.suggestionIDs(for: .selection, aiEnabled: false)
                .contains(speakCommand.id)
        )

        XCTAssertGreaterThan(
            CommandPaletteCatalog.contextBoost(for: speakCommand, context: .selection, aiEnabled: true),
            0
        )
        XCTAssertGreaterThan(
            CommandPaletteCatalog.contextBoost(for: speakCommand, context: .selection, aiEnabled: false),
            0
        )

        let rowsWhenAIDisabled = CommandPaletteCatalog.buildRows(
            query: "",
            groups: [],
            loc: .shared,
            aiDisabledReason: "AI disabled",
            context: .selection
        )
        let speakHit = rowsWhenAIDisabled.compactMap { row -> PaletteCommandHit? in
            guard case .command(let hit) = row, hit.command.id == speakCommand.id else { return nil }
            return hit
        }.first
        XCTAssertNotNil(speakHit, "Speak Selection must appear when selection is active and AI is disabled")
        XCTAssertEqual(speakHit?.isEnabled, true)
    }

    // MARK: - SelectionReader explicit user action fallback

    func testExplicitUserActionAuthorizesClipboardFallbackOffMain() {
        let sourcePID: pid_t = 4243
        var capturedCount = 0
        var deliveredOnMain = false
        var outcome: SelectionReader.Outcome?
        let delivered = expectation(description: "explicit user action read delivered")

        let platform = SelectionReader.Platform(
            frontmostApp: {
                .init(pid: sourcePID, bundleID: "com.example.ax-weak-editor")
            },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isProcessFrontmost: { $0 == sourcePID }
        )
        let checker = AXContextChecker(
            settle: AXSettleRetry(
                delay: 0,
                isMainThread: { false },
                sleep: { _ in },
                scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                .init(candidates: [], summary: "systemWide:noValue appScoped:noValue chain:noValue")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )
        let monitor = SelectionMonitor(
            defaults: UserDefaults(suiteName: "CommandPaletteSpeechTests.\(UUID().uuidString)")!,
            environment: .fixed()
        )
        let muteStore = AppMuteStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("speech-mute-\(UUID().uuidString).json")
        )

        SelectionReader.readExplicitUserAction(
            checker: checker,
            muteStore: muteStore,
            monitor: monitor,
            now: Date(),
            diagnostics: nil,
            clipboardCapture: {
                XCTAssertFalse(Thread.isMainThread)
                capturedCount += 1
                return .captured("Hello from an AX-weak editor")
            },
            platform: platform
        ) { result in
            outcome = result
            deliveredOnMain = Thread.isMainThread
            delivered.fulfill()
        }

        wait(for: [delivered], timeout: 10)
        XCTAssertTrue(deliveredOnMain)
        XCTAssertEqual(capturedCount, 1)
        guard case .selection(let resolved)? = outcome else {
            return XCTFail("Expected clipboard fallback selection, got \(String(describing: outcome))")
        }
        XCTAssertEqual(resolved.text, "Hello from an AX-weak editor")
        XCTAssertEqual(resolved.source, .clipboard)
    }
}
