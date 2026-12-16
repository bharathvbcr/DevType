import XCTest
@testable import ExpanderEngine

final class PaletteRuntimeContextTests: XCTestCase {

    override func setUp() {
        super.setUp()
        LocalizationManager.shared.language = .en
        AIUndoStore.clear()
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
    }

    override func tearDown() {
        AIUndoStore.clear()
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
        super.tearDown()
    }

    private func commandHits(in rows: [PaletteListRow]) -> [PaletteCommandHit] {
        rows.compactMap { row in
            if case .command(let hit) = row { return hit }
            return nil
        }
    }

    // MARK: - Central availability evaluator

    func testCentralAvailabilityEvaluatorCoversSpeechUndoAIAndCopyMode() {
        let loc = LocalizationManager.shared
        let base = PaletteRuntimeContext(
            context: .selection,
            copyMode: false,
            aiDisabledReason: nil,
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: true, playback: .idle)
        )

        XCTAssertEqual(CommandPaletteCatalog.availability(for: .undoAI, runtime: base, loc: loc), .hidden)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .togglePauseSpeaking, runtime: base, loc: loc), .hidden)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .stopSpeaking, runtime: base, loc: loc), .hidden)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .speakSelection, runtime: base, loc: loc), .available)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .ai(.proofread), runtime: base, loc: loc), .available)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .ai(.removeMarkdown), runtime: base, loc: loc), .available)

        let disabledSpeechAndAI = PaletteRuntimeContext(
            context: .selection,
            copyMode: false,
            aiDisabledReason: "AI off",
            hasAIUndo: true,
            speechState: PaletteSpeechState(isEnabled: false, playback: .speaking)
        )

        XCTAssertEqual(CommandPaletteCatalog.availability(for: .undoAI, runtime: disabledSpeechAndAI, loc: loc), .available)
        XCTAssertEqual(
            CommandPaletteCatalog.availability(for: .ai(.proofread), runtime: disabledSpeechAndAI, loc: loc),
            .disabled(reason: "AI off")
        )
        XCTAssertEqual(
            CommandPaletteCatalog.availability(for: .aiCustom(instructions: "shorten"), runtime: disabledSpeechAndAI, loc: loc),
            .disabled(reason: "AI off")
        )
        XCTAssertEqual(
            CommandPaletteCatalog.availability(for: .ai(.removeMarkdown), runtime: disabledSpeechAndAI, loc: loc),
            .available
        )
        XCTAssertEqual(
            CommandPaletteCatalog.availability(for: .speakSelection, runtime: disabledSpeechAndAI, loc: loc),
            .disabled(reason: loc.s("palette.speech.disabled"))
        )
        XCTAssertEqual(
            CommandPaletteCatalog.availability(for: .togglePauseSpeaking, runtime: disabledSpeechAndAI, loc: loc),
            .available
        )
        XCTAssertEqual(
            CommandPaletteCatalog.availability(for: .stopSpeaking, runtime: disabledSpeechAndAI, loc: loc),
            .available
        )

        let copyActive = PaletteRuntimeContext(
            context: .selection,
            copyMode: true,
            aiDisabledReason: nil,
            hasAIUndo: true,
            speechState: PaletteSpeechState(isEnabled: true, playback: .paused)
        )

        XCTAssertEqual(CommandPaletteCatalog.availability(for: .undoAI, runtime: copyActive, loc: loc), .hidden)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .ai(.proofread), runtime: copyActive, loc: loc), .hidden)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .speakSelection, runtime: copyActive, loc: loc), .hidden)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .togglePauseSpeaking, runtime: copyActive, loc: loc), .available)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .stopSpeaking, runtime: copyActive, loc: loc), .available)
        XCTAssertEqual(CommandPaletteCatalog.availability(for: .date(.iso), runtime: copyActive, loc: loc), .available)
    }

    // MARK: - Read Aloud disabled behavior

    func testDisabledReadAloudOmitsSpeakFromEmptySuggestionsAndRemovesSelectionBoost() throws {
        CommandUsageStatsStore.shared.recordUsage(for: "speech.speak")

        let disabledRuntime = PaletteRuntimeContext(
            context: .selection,
            aiDisabledReason: "AI disabled",
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: false, playback: .idle)
        )
        let speakCommand = try XCTUnwrap(CommandPaletteCatalog.commands.first { $0.id == "speech.speak" })

        XCTAssertEqual(
            CommandPaletteCatalog.contextBoost(for: speakCommand, runtime: disabledRuntime),
            0,
            "Disabled Read Aloud must remove the selection boost for speech.speak"
        )
        XCTAssertFalse(
            CommandPaletteCatalog.suggestionIDs(for: disabledRuntime).contains("speech.speak"),
            "Disabled Read Aloud must omit speech.speak from selection suggestions"
        )

        let emptyRows = CommandPaletteCatalog.buildRows(
            query: "",
            groups: [],
            runtime: disabledRuntime,
            loc: .shared
        )
        let emptyIDs = commandHits(in: emptyRows).map(\.command.id)
        XCTAssertFalse(
            emptyIDs.contains("speech.speak"),
            "Empty-query suggestions must omit speech.speak when Read Aloud is disabled, even if previously used"
        )

        let lexicalHits = CommandPaletteCatalog.matchCommands(
            query: "speak",
            runtime: disabledRuntime,
            loc: .shared
        )
        let speakHit = try XCTUnwrap(lexicalHits.first { $0.command.id == "speech.speak" })
        XCTAssertFalse(speakHit.isEnabled)
        XCTAssertEqual(speakHit.disabledReason, LocalizationManager.shared.s("palette.speech.disabled"))

        let rescuedHits = CommandPaletteCatalog.matchCommands(
            query: "zzzxyznonlexical",
            runtime: disabledRuntime,
            loc: .shared,
            semanticBoostIDs: ["speech.speak"]
        )
        let rescuedSpeak = try XCTUnwrap(rescuedHits.first { $0.command.id == "speech.speak" })
        XCTAssertFalse(rescuedSpeak.isEnabled)
        XCTAssertEqual(rescuedSpeak.disabledReason, LocalizationManager.shared.s("palette.speech.disabled"))
    }

    // MARK: - Speech playback state transitions

    func testIdlePlaybackHidesControlsAcrossAllSearchPathsAndActivePromotesThem() {
        let idleRuntime = PaletteRuntimeContext(
            context: .none,
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: true, playback: .idle)
        )

        let idleEmpty = CommandPaletteCatalog.matchCommands(query: "", runtime: idleRuntime, loc: .shared)
        XCTAssertFalse(idleEmpty.contains { $0.command.id == "speech.togglePause" || $0.command.id == "speech.stop" })

        let idleLexical = CommandPaletteCatalog.matchCommands(query: "pause speaking", runtime: idleRuntime, loc: .shared)
        XCTAssertFalse(idleLexical.contains { $0.command.id == "speech.togglePause" })

        let idleStop = CommandPaletteCatalog.matchCommands(query: "stop speaking", runtime: idleRuntime, loc: .shared)
        XCTAssertFalse(idleStop.contains { $0.command.id == "speech.stop" })

        let idleRescue = CommandPaletteCatalog.matchCommands(
            query: "zzzxyznonlexical",
            runtime: idleRuntime,
            loc: .shared,
            semanticBoostIDs: ["speech.togglePause", "speech.stop"]
        )
        XCTAssertFalse(idleRescue.contains { $0.command.id == "speech.togglePause" || $0.command.id == "speech.stop" })

        for playback in [PaletteSpeechState.Playback.speaking, .paused] {
            let activeRuntime = PaletteRuntimeContext(
                context: .selection,
                hasAIUndo: false,
                speechState: PaletteSpeechState(isEnabled: true, playback: playback)
            )
            let rows = CommandPaletteCatalog.buildRows(
                query: "",
                groups: [],
                runtime: activeRuntime,
                loc: .shared
            )
            let hits = commandHits(in: rows)
            XCTAssertGreaterThanOrEqual(hits.count, 2)
            XCTAssertEqual(hits[0].command.id, "speech.togglePause")
            XCTAssertEqual(hits[1].command.id, "speech.stop")
            XCTAssertTrue(hits[0].isEnabled)
            XCTAssertTrue(hits[1].isEnabled)
        }
    }

    // MARK: - Cache key isolation via PaletteRuntimeContext

    func testQueryCacheDistinguishesAllPaletteRuntimeContextFields() {
        CommandPaletteCatalog.invalidateCache()

        let base = PaletteRuntimeContext(
            context: .selection,
            copyMode: false,
            aiDisabledReason: nil,
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: true, playback: .idle)
        )

        let first = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: base, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 0)

        let cached = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: base, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1)
        XCTAssertEqual(first, cached)

        let speaking = PaletteRuntimeContext(
            context: .selection,
            copyMode: false,
            aiDisabledReason: nil,
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: true, playback: .speaking)
        )
        let speakingRows = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: speaking, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1)
        XCTAssertNotEqual(first, speakingRows)

        let speechDisabled = PaletteRuntimeContext(
            context: .selection,
            copyMode: false,
            aiDisabledReason: nil,
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: false, playback: .idle)
        )
        let speechDisabledRows = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: speechDisabled, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1)
        XCTAssertNotEqual(first, speechDisabledRows)

        let withUndo = PaletteRuntimeContext(
            context: .selection,
            copyMode: false,
            aiDisabledReason: nil,
            hasAIUndo: true,
            speechState: PaletteSpeechState(isEnabled: true, playback: .idle)
        )
        let withUndoRows = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: withUndo, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1)
        XCTAssertNotEqual(first, withUndoRows)

        let aiDisabled = PaletteRuntimeContext(
            context: .selection,
            copyMode: false,
            aiDisabledReason: "Unsupported locale",
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: true, playback: .idle)
        )
        let aiDisabledRows = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: aiDisabled, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1)
        XCTAssertNotEqual(first, aiDisabledRows)

        let copyMode = PaletteRuntimeContext(
            context: .selection,
            copyMode: true,
            aiDisabledReason: nil,
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: true, playback: .idle)
        )
        let copyModeRows = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: copyMode, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1)
        XCTAssertNotEqual(first, copyModeRows)

        let idleContext = PaletteRuntimeContext(
            context: .none,
            copyMode: false,
            aiDisabledReason: nil,
            hasAIUndo: false,
            speechState: PaletteSpeechState(isEnabled: true, playback: .idle)
        )
        let idleContextRows = CommandPaletteCatalog.buildRows(query: "", groups: [], runtime: idleContext, loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1)
        XCTAssertNotEqual(first, idleContextRows)
    }
}
