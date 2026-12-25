import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class OwnProcessPaletteCopyModeTests: XCTestCase {
    private func makeCommand(
        id: String = "test.command",
        section: PaletteSection = .commands,
        action: PaletteCommandAction
    ) -> PaletteCommand {
        PaletteCommand(
            id: id,
            section: section,
            trigger: "cmd",
            titleKey: "palette.tool.clipboard",
            subtitleKey: "palette.tool.clipboard",
            aliases: ["cmd"],
            action: action
        )
    }

    // MARK: - InlineSearchPanel.resolvedMode

    func testInsertModeResolvesToCopyOnlyWhenSourceIsOwnProcess() {
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .insert, sourceUnavailability: .ownProcess),
            .copy
        )
        XCTAssertEqual(
            InlineSearchPanel.resolvedMode(requested: .insert, sourceUnavailability: nil),
            .insert
        )
        let nonOwnProcessCauses: [SelectionReader.SourceUnavailability] = [
            .noSourceApp,
            .sourceTerminated,
            .replacedByAnotherApp,
            .focusNeverReturned
        ]
        for cause in nonOwnProcessCauses {
            XCTAssertEqual(
                InlineSearchPanel.resolvedMode(requested: .insert, sourceUnavailability: cause),
                .insert,
                "Only .ownProcess should reroute .insert to .copy (got \(cause))"
            )
        }
    }

    func testCopyAndCopySecretsModesArePreservedAcrossAllSourceStates() {
        let states: [SelectionReader.SourceUnavailability?] = [
            nil,
            .ownProcess,
            .noSourceApp,
            .sourceTerminated,
            .replacedByAnotherApp,
            .focusNeverReturned
        ]
        for state in states {
            XCTAssertEqual(
                InlineSearchPanel.resolvedMode(requested: .copy, sourceUnavailability: state),
                .copy
            )
            XCTAssertEqual(
                InlineSearchPanel.resolvedMode(requested: .copySecrets, sourceUnavailability: state),
                .copySecrets
            )
        }
    }

    // MARK: - InlineSearchPanel.copyCommandDispatch

    func testCopyModeCommandDispatchCopiesNonEmptyTextProducingCommands() {
        let textCommands: [PaletteCommandAction] = [
            .date(.iso),
            .clipboard,
            .generate(.uuid),
            .insert
        ]
        for action in textCommands {
            let command = makeCommand(action: action)
            XCTAssertEqual(
                InlineSearchPanel.copyCommandDispatch(for: command, insertText: "2026-12-13"),
                .copyText("2026-12-13")
            )
            XCTAssertEqual(
                InlineSearchPanel.copyCommandDispatch(for: command, insertText: ""),
                .ignore
            )
        }
    }

    func testCopyModeCommandDispatchExecutesNavigationCommands() {
        let targets: [PaletteNavigateAction] = [
            .preferences,
            .manageSnippets,
            .manageSecrets,
            .createSecret,
            .permissionRecovery,
            .voicePreferences,
            .createSnippet,
            .createSnippetFromClipboard,
            .editLastExpandedSnippet,
            .toggleExpansion,
            .importLibrary,
            .exportLibrary,
            .testExpansionLab,
            .keyboardShortcuts,
            .recentActivity
        ]
        for target in targets {
            let command = makeCommand(action: .navigate(target))
            XCTAssertEqual(
                InlineSearchPanel.copyCommandDispatch(for: command, insertText: ""),
                .navigate(target)
            )
        }
    }

    func testCopyModeCommandDispatchOpensTranscriptionStudio() {
        let command = makeCommand(action: .openTranscriptionStudio)
        XCTAssertTrue(command.action.isAvailableInCopyMode)
        XCTAssertEqual(
            InlineSearchPanel.copyCommandDispatch(for: command, insertText: ""),
            .openTranscriptionStudio
        )
    }

    func testCopyModeCommandDispatchRoutesSpeechPlaybackControls() {
        let pauseCommand = makeCommand(id: "speech.togglePause", action: .togglePauseSpeaking)
        let stopCommand = makeCommand(id: "speech.stop", action: .stopSpeaking)
        XCTAssertTrue(pauseCommand.action.isAvailableInCopyMode)
        XCTAssertTrue(stopCommand.action.isAvailableInCopyMode)
        XCTAssertEqual(
            InlineSearchPanel.copyCommandDispatch(for: pauseCommand, insertText: ""),
            .togglePauseSpeaking
        )
        XCTAssertEqual(
            InlineSearchPanel.copyCommandDispatch(for: stopCommand, insertText: ""),
            .stopSpeaking
        )
    }

    func testCopyModeCommandDispatchIgnoresNonClipboardSelectionCommands() {
        let ignoredActions: [PaletteCommandAction] = [
            .ai(.proofread),
            .aiCustom(instructions: "shorten"),
            .textOp(.upper),
            .count,
            .undoAI,
            .voiceDictation,
            .speakSelection
        ]
        for action in ignoredActions {
            XCTAssertFalse(action.isAvailableInCopyMode, "Expected \(action) to be excluded in copy mode")
            let command = makeCommand(action: action)
            XCTAssertEqual(
                InlineSearchPanel.copyCommandDispatch(for: command, insertText: "ignored"),
                .ignore
            )
        }
    }

    // MARK: - CommandPaletteCatalog copy-mode filtering and cache isolation

    func testBuildRowsInCopyModeOmitsSelectionOnlyCommandsAndKeepsCopyEligibleCommands() {
        CommandPaletteCatalog.invalidateCache()
        defer { CommandPaletteCatalog.invalidateCache() }

        let queries = ["", "proofread", "upper", "count", "speak", "voice", "studio", ">", "> shorten"]
        for query in queries {
            let rows = CommandPaletteCatalog.buildRows(
                query: query,
                groups: [],
                loc: .shared,
                copyMode: true
            )
            let commands = rows.compactMap { row -> PaletteCommand? in
                guard case .command(let hit) = row else { return nil }
                return hit.command
            }
            for command in commands {
                XCTAssertTrue(
                    command.action.isAvailableInCopyMode,
                    "Copy-mode query '\(query)' surfaced selection-only command \(command.id)"
                )
            }
        }

        let studioRows = CommandPaletteCatalog.buildRows(
            query: "studio",
            groups: [],
            loc: .shared,
            copyMode: true
        )
        let hasStudio = studioRows.contains { row in
            if case .command(let hit) = row, case .openTranscriptionStudio = hit.command.action {
                return true
            }
            return false
        }
        XCTAssertTrue(hasStudio, "Expected .openTranscriptionStudio to remain searchable in copy mode")
    }

    func testBuildRowsDoesNotShareCacheEntriesBetweenInsertAndCopyMode() {
        CommandPaletteCatalog.invalidateCache()
        defer { CommandPaletteCatalog.invalidateCache() }

        let insertRows = CommandPaletteCatalog.buildRows(
            query: "proofread",
            groups: [],
            loc: .shared,
            copyMode: false
        )
        let copyRows = CommandPaletteCatalog.buildRows(
            query: "proofread",
            groups: [],
            loc: .shared,
            copyMode: true
        )

        let insertHasProofread = insertRows.contains { row in
            if case .command(let hit) = row, case .ai(.proofread) = hit.command.action {
                return true
            }
            return false
        }
        let copyHasProofread = copyRows.contains { row in
            if case .command(let hit) = row, case .ai(.proofread) = hit.command.action {
                return true
            }
            return false
        }

        XCTAssertTrue(insertHasProofread, "Insert mode should include .ai(.proofread)")
        XCTAssertFalse(copyHasProofread, "Copy mode must not receive cached .ai(.proofread) from insert mode")
    }

    // MARK: - AI-transform snippet copy guards, actions, and cell preview

    func testResolveForCopyRejectsBuiltInAndCustomAITransformSnippets() {
        let builtIn = SnippetModel(
            title: "Proofread Selection",
            triggerKeyword: ";fix",
            replacementText: "",
            aiTransform: AITransformKind.proofread.rawValue
        )
        let custom = SnippetModel(
            title: "Haiku Rewrite",
            triggerKeyword: ";haiku",
            replacementText: "Rewrite the selected text as a 5-7-5 haiku without preamble.",
            aiTransform: AITransformKind.custom.rawValue
        )

        XCTAssertEqual(
            SecretMenuFlow.resolveForCopy(builtIn, clipboardText: "", lookup: { _ in nil }),
            .failure(.aiTransformSnippet)
        )
        XCTAssertEqual(
            SecretMenuFlow.resolveForCopy(custom, clipboardText: "", lookup: { _ in nil }),
            .failure(.aiTransformSnippet)
        )
    }

    func testAvailableActionsOmitsCopyForAITransformSnippetInInsertMode() {
        let aiSnippet = SnippetModel(
            title: "Condense Selection",
            triggerKeyword: ";short",
            replacementText: "",
            aiTransform: AITransformKind.condense.rawValue
        )

        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: aiSnippet, mode: .insert),
            [.expand, .togglePin, .edit, .duplicate, .delete]
        )
    }

    @MainActor
    func testSearchHitCellDisplaysAIIndicatorAndTransformLabelInsteadOfPromptText() {
        _ = NSApplication.shared
        let cell = SearchHitCellView(frame: NSRect(x: 0, y: 0, width: 640, height: 48))

        let builtIn = SnippetModel(
            title: "Proofread Selection",
            triggerKeyword: ";fix",
            replacementText: "",
            aiTransform: AITransformKind.proofread.rawValue
        )
        let builtInHit = SearchHit(snippet: builtIn, groupID: UUID(), groupName: "AI", score: 100)
        cell.configureSnippet(with: builtInHit, jumpNumber: 1)

        XCTAssertTrue(cell.previewLabel.stringValue.contains("✨"))
        XCTAssertTrue(
            cell.previewLabel.stringValue.contains(LocalizationManager.shared.s(AITransformKind.proofread.localizationKey))
        )

        let rawPrompt = "Secret internal prompt instructions that must not be shown verbatim"
        let custom = SnippetModel(
            title: "Custom Rewrite",
            triggerKeyword: ";custom",
            replacementText: rawPrompt,
            aiTransform: AITransformKind.custom.rawValue
        )
        let customHit = SearchHit(snippet: custom, groupID: UUID(), groupName: "AI", score: 100)
        cell.configureSnippet(with: customHit, jumpNumber: 2)

        XCTAssertTrue(cell.previewLabel.stringValue.contains("✨"))
        XCTAssertTrue(
            cell.previewLabel.stringValue.contains(LocalizationManager.shared.s(AITransformKind.custom.localizationKey))
        )
        XCTAssertFalse(cell.previewLabel.stringValue.contains(rawPrompt))
    }

    func testHandleCopyPaletteCommandExecutesTogglePauseAndStopSpeakingThroughSharedPath() throws {
        final class CopyModeMockSpeechController: SpeechPlaybackControlling {
            var isSpeechSynthesisEnabled: Bool { true }
            private(set) var playbackState: SpeechPlaybackState = .idle
            private(set) var togglePauseCount = 0
            private(set) var stopCount = 0
            private var observers: [UUID: (SpeechPlaybackState) -> Void] = [:]

            func speak(_ text: String) {
                setPlaybackState(.speaking)
            }

            func speak(selection: SelectionReader.Result) {
                setPlaybackState(.speaking)
            }

            func togglePause() {
                guard playbackState.isActive else { return }
                togglePauseCount += 1
                setPlaybackState(playbackState == .paused ? .speaking : .paused)
            }

            func stop() {
                stopCount += 1
                setPlaybackState(.idle)
            }

            @discardableResult
            func addStateObserver(_ observer: @escaping (SpeechPlaybackState) -> Void) -> UUID {
                let token = UUID()
                observers[token] = observer
                return token
            }

            func removeStateObserver(_ token: UUID) {
                observers.removeValue(forKey: token)
            }

            private func setPlaybackState(_ newState: SpeechPlaybackState) {
                guard playbackState != newState else { return }
                playbackState = newState
                for observer in observers.values {
                    observer(newState)
                }
            }
        }

        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let speech = CopyModeMockSpeechController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()
        speech.speak("Playback controlled from copy mode palette")

        let pauseCommand = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.id == "speech.togglePause" }
        )
        let stopCommand = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.id == "speech.stop" }
        )

        delegate.handleCopyPaletteCommand(
            pauseCommand,
            insertText: "",
            sourceApp: nil,
            selection: .failure(.noFocusedElement)
        )
        XCTAssertEqual(speech.togglePauseCount, 1)
        XCTAssertEqual(speech.playbackState, .paused)
        XCTAssertEqual(delegate.speechPlaybackState, .paused)
        XCTAssertEqual(delegate.pauseResumeSpeakingMenuItemForTesting?.title, loc.s("menu.resumeSpeaking"))

        delegate.handleCopyPaletteCommand(
            pauseCommand,
            insertText: "",
            sourceApp: nil,
            selection: .failure(.noFocusedElement)
        )
        XCTAssertEqual(speech.togglePauseCount, 2)
        XCTAssertEqual(speech.playbackState, .speaking)
        XCTAssertEqual(delegate.speechPlaybackState, .speaking)
        XCTAssertEqual(delegate.pauseResumeSpeakingMenuItemForTesting?.title, loc.s("menu.pauseSpeaking"))

        delegate.handleCopyPaletteCommand(
            stopCommand,
            insertText: "",
            sourceApp: nil,
            selection: .failure(.noFocusedElement)
        )
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertEqual(speech.playbackState, .idle)
        XCTAssertEqual(delegate.speechPlaybackState, .idle)
        XCTAssertTrue(delegate.pauseResumeSpeakingMenuItemForTesting?.isHidden == true)
    }

    // MARK: - HomeViewController search palette launch injection

    @MainActor
    func testHomeChecklistSearchPaletteRowInvokesInjectedLauncher() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-home-palette-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let suiteName = "com.devtype.tests.homeChecklist.palette.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let checklistStore = OnboardingChecklistStore(
            defaults: defaults,
            notificationCenter: NotificationCenter()
        )
        var paletteLaunches = 0

        let controller = HomeViewController(
            store: store,
            checklistStore: checklistStore,
            engine: EventTapEngine(),
            resumeTap: {},
            openSearchPalette: { paletteLaunches += 1 }
        )

        func descendants(of view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants(of: $0) }
        }

        let paletteRow = try XCTUnwrap(
            descendants(of: controller.view).compactMap { $0 as? HomeChecklistRowButton }.first {
                $0.identifier == NSUserInterfaceItemIdentifier("home.checklist.action.searchPalette")
            }
        )
        XCTAssertEqual(paletteRow.action, NSSelectorFromString("openSearchPaletteTapped"))

        paletteRow.performClick(nil)
        XCTAssertEqual(paletteLaunches, 1)
    }

    // MARK: - Source contracts

    func testOwnProcessCopyModeWiringAndNoInjectOutcomeRecording() throws {
        let panelSource = try SourceTree.text("Sources/DevTypeAppCore/InlineSearchPanel.swift")
        let openBody = try SourceTree.functionBody("static func open(", in: panelSource)
        XCTAssertTrue(openBody.contains("resolvedMode(requested: mode, sourceApp: sourceApp)"))
        XCTAssertTrue(openBody.contains("mode: effectiveMode"))

        let presentBody = try SourceTree.functionBody("private static func present(", in: panelSource)
        XCTAssertTrue(presentBody.contains("OnboardingChecklistStore.shared.markSearchPaletteOpened()"))

        let homeSource = try SourceTree.text("Sources/DevTypeAppCore/HomeViewController.swift")
        XCTAssertTrue(homeSource.contains("(NSApp.delegate as? AppDelegate)?.openCopyPalette(nil)"))

        let appSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        let copyCmdBody = try SourceTree.functionBody("func handleCopyPaletteCommand(", in: appSource)
        XCTAssertTrue(copyCmdBody.contains("clipboardCopyRouter.copy(.userText("))
        XCTAssertFalse(copyCmdBody.contains("SecretClipboard"))
        XCTAssertTrue(copyCmdBody.contains("snippet.copied.toast"))
        XCTAssertTrue(copyCmdBody.contains("handlePaletteNavigation("))
        XCTAssertTrue(copyCmdBody.contains("openTranscriptionStudio(nil)"))
        XCTAssertTrue(copyCmdBody.contains("palette.copy.empty"))
        XCTAssertFalse(copyCmdBody.contains("SourceAppDelivery"))
        XCTAssertFalse(copyCmdBody.contains("recordInjectOutcome"))

        let applyCopyBody = try SourceTree.functionBody("func applyCopyResult(", in: appSource)
        XCTAssertTrue(applyCopyBody.contains("case .failure(.aiTransformSnippet):"))
        XCTAssertTrue(applyCopyBody.contains("snippet.copied.aiTransform"))
    }
}
