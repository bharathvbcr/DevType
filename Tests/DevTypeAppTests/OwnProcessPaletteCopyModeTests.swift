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
            .permissionRecovery,
            .voicePreferences,
            .createSnippet,
            .createSnippetFromClipboard,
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

    func testCopyModeCommandDispatchRoutesSpeechPlaybackControls() {
        let pauseCommand = makeCommand(id: "speech.togglePause", action: .togglePauseSpeaking)
        let stopCommand = makeCommand(id: "speech.stop", action: .stopSpeaking)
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
            .speakSelection,
            .openTranscriptionStudio
        ]
        for action in ignoredActions {
            let command = makeCommand(action: action)
            XCTAssertEqual(
                InlineSearchPanel.copyCommandDispatch(for: command, insertText: "ignored"),
                .ignore
            )
        }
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
        XCTAssertFalse(copyCmdBody.contains("SourceAppDelivery"))
        XCTAssertFalse(copyCmdBody.contains("recordInjectOutcome"))
    }
}
