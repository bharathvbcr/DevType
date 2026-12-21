import ApplicationServices
import XCTest
@testable import ExpanderEngine

final class SpeechTriggerEngineTests: XCTestCase {
    private static let sourcePID: pid_t = 5_151

    override func setUp() {
        super.setUp()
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

    // MARK: - SelectionReader explicit user action

    private final class ThreadRecorder {
        private let lock = NSLock()
        private var mainOnlyOffMain: [String] = []
        private var ipcOnMain: [String] = []
        private var calls: [String] = []

        func mainOnly(_ name: String) {
            lock.lock(); defer { lock.unlock() }
            calls.append(name)
            if !Thread.isMainThread { mainOnlyOffMain.append(name) }
        }

        func offMainOnly(_ name: String) {
            lock.lock(); defer { lock.unlock() }
            calls.append(name)
            if Thread.isMainThread { ipcOnMain.append(name) }
        }

        func note(_ name: String) {
            lock.lock(); calls.append(name); lock.unlock()
        }

        var violationsOffMain: [String] { lock.lock(); defer { lock.unlock() }; return mainOnlyOffMain }
        var violationsOnMain: [String] { lock.lock(); defer { lock.unlock() }; return ipcOnMain }
        func count(_ name: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return calls.filter { $0 == name }.count
        }
    }

    func testReadSelectionForExplicitUserActionRunsOffMainAndAuthorizesCopyTier() {
        let recorder = ThreadRecorder()
        let delivered = expectation(description: "explicit user selection read delivered")
        var outcome: SelectionReader.Outcome?
        var deliveredOnMain = false

        let suite = "SpeechTriggerEngineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let monitor = SelectionMonitor(defaults: defaults, environment: .fixed())
        let checker = AXContextChecker(
            settle: AXSettleRetry(
                delay: 0, isMainThread: { false }, sleep: { _ in }, scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                recorder.offMainOnly("focusProbes")
                return .init(candidates: [], summary: "systemWide:noValue appScoped:noValue chain:noValue")
            },
            manualAccessibilityWrite: { _ in
                recorder.offMainOnly("manualAccessibilityWrite")
                return .attributeUnsupported
            }
        )
        let platform = SelectionReader.Platform(
            frontmostApp: {
                recorder.mainOnly("frontmostApp")
                return .init(pid: Self.sourcePID, bundleID: "com.example.speech-test")
            },
            isAXTrusted: { _ in recorder.note("isAXTrusted"); return true },
            canPostEvents: { recorder.note("canPostEvents"); return true },
            isSecureInputActive: { recorder.note("isSecureInputActive"); return false },
            isProcessFrontmost: { pid in
                recorder.note("isProcessFrontmost")
                return pid == Self.sourcePID
            }
        )

        SelectionReader.readExplicitUserAction(
            checker: checker,
            muteStore: AppMuteStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("speech-mute-\(UUID().uuidString).json")
            ),
            monitor: monitor,
            now: Date(),
            diagnostics: nil,
            clipboardCapture: {
                recorder.offMainOnly("clipboardCapture")
                return .captured("spoken from copy tier")
            },
            platform: platform,
            completion: {
                outcome = $0
                deliveredOnMain = Thread.isMainThread
                delivered.fulfill()
            }
        )

        wait(for: [delivered], timeout: 15)
        XCTAssertTrue(deliveredOnMain)
        XCTAssertEqual(recorder.violationsOffMain, [])
        XCTAssertEqual(recorder.violationsOnMain, [])
        XCTAssertEqual(recorder.count("clipboardCapture"), 1)
        if case .selection(let result)? = outcome {
            XCTAssertEqual(result.text, "spoken from copy tier")
        } else {
            XCTFail("Expected .selection outcome from explicit user action, got \(String(describing: outcome))")
        }
    }

    func testReadExplicitUserActionMapsConcealedClipboardToFailureAndPropagatesMarkers() {
        let suite = "SpeechTriggerEngineTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let monitor = SelectionMonitor(defaults: defaults, environment: .fixed())
        let checker = AXContextChecker(
            settle: AXSettleRetry(
                delay: 0, isMainThread: { false }, sleep: { _ in }, scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                .init(candidates: [], summary: "systemWide:noValue appScoped:noValue chain:noValue")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )
        let platform = SelectionReader.Platform(
            frontmostApp: { .init(pid: Self.sourcePID, bundleID: "com.example.speech-test") },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isProcessFrontmost: { $0 == Self.sourcePID }
        )

        let concealedDelivered = expectation(description: "concealed outcome delivered")
        var concealedOutcome: SelectionReader.Outcome?
        SelectionReader.readExplicitUserAction(
            checker: checker,
            muteStore: AppMuteStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("speech-mute-\(UUID().uuidString).json")
            ),
            monitor: monitor,
            now: Date(),
            diagnostics: nil,
            clipboardCapture: { .concealedPayload },
            platform: platform,
            completion: {
                concealedOutcome = $0
                concealedDelivered.fulfill()
            }
        )
        wait(for: [concealedDelivered], timeout: 15)
        XCTAssertEqual(concealedOutcome, .failure(.concealedSelection))

        let transientDelivered = expectation(description: "transient outcome delivered")
        var transientOutcome: SelectionReader.Outcome?
        SelectionReader.readExplicitUserAction(
            checker: checker,
            muteStore: AppMuteStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("speech-mute-\(UUID().uuidString).json")
            ),
            monitor: monitor,
            now: Date(),
            diagnostics: nil,
            clipboardCapture: { .captured("transient selection", markers: [.transient, .autoGenerated]) },
            platform: platform,
            completion: {
                transientOutcome = $0
                transientDelivered.fulfill()
            }
        )
        wait(for: [transientDelivered], timeout: 15)
        if case .selection(let result)? = transientOutcome {
            XCTAssertEqual(result.text, "transient selection")
            XCTAssertEqual(result.clipboardPrivacyMarkers, [.transient, .autoGenerated])
        } else {
            XCTFail("Expected .selection outcome with markers, got \(String(describing: transientOutcome))")
        }
    }

    // MARK: - SelectionMonitor decoupling from AI-only flag

    func testSelectionMonitorFeatureEnabledWhenEitherAIOrSpeechTriggersEnabled() {
        let suite = "SpeechTriggerMonitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let monitor = SelectionMonitor(defaults: defaults, environment: .fixed())

        // Default: neither gate is on, so the passive AX monitor does not run for a fresh
        // install. Speak Selection reads on demand and does not need it.
        XCTAssertFalse(defaults.bool(forKey: SelectionMonitor.featureEnabledDefaultsKey))
        XCTAssertFalse(monitor.isSpeechTriggersEnabled)
        XCTAssertFalse(monitor.isFeatureEnabled)

        // Opting speech triggers in while AI is off -> monitor feature enabled.
        defaults.set(true, forKey: SelectionMonitor.speechTriggersEnabledDefaultsKey)
        XCTAssertTrue(monitor.isSpeechTriggersEnabled)
        XCTAssertTrue(monitor.isFeatureEnabled)

        // Explicitly disable speech triggers while AI is off -> monitor feature disabled.
        defaults.set(false, forKey: SelectionMonitor.speechTriggersEnabledDefaultsKey)
        XCTAssertFalse(monitor.isSpeechTriggersEnabled)
        XCTAssertFalse(monitor.isFeatureEnabled)

        // Re-enable AI while speech triggers remain off -> monitor feature enabled.
        defaults.set(true, forKey: SelectionMonitor.featureEnabledDefaultsKey)
        XCTAssertTrue(monitor.isFeatureEnabled)

        // Disable AI and re-enable speech triggers -> monitor feature enabled.
        defaults.set(false, forKey: SelectionMonitor.featureEnabledDefaultsKey)
        defaults.set(true, forKey: SelectionMonitor.speechTriggersEnabledDefaultsKey)
        XCTAssertTrue(monitor.isFeatureEnabled)
    }

    // MARK: - CommandPaletteCatalog speech commands

    func testSpeechCommandsRegisteredWithoutDictationAliasCollision() {
        let activeSpeechRuntime = PaletteRuntimeContext(
            context: .none,
            speechState: PaletteSpeechState(isEnabled: true, playback: .speaking)
        )
        let speakHits = CommandPaletteCatalog.matchCommands(
            query: "speak", loc: .shared, context: .none
        )
        XCTAssertEqual(speakHits.first?.command.id, "speech.speak")
        XCTAssertEqual(speakHits.first?.command.action, .speakSelection)
        XCTAssertNil(speakHits.first?.disabledReason)

        let readAloudHits = CommandPaletteCatalog.matchCommands(
            query: "read aloud", loc: .shared, context: .none
        )
        XCTAssertEqual(readAloudHits.first?.command.id, "speech.speak")

        let idleStopHits = CommandPaletteCatalog.matchCommands(
            query: "stop speaking", loc: .shared, context: .none
        )
        XCTAssertFalse(
            idleStopHits.contains { $0.command.id == "speech.stop" },
            "Stop Speaking must remain hidden when speech playback is idle"
        )

        let stopHits = CommandPaletteCatalog.matchCommands(
            query: "stop speaking", runtime: activeSpeechRuntime, loc: .shared
        )
        XCTAssertEqual(stopHits.first?.command.id, "speech.stop")
        XCTAssertEqual(stopHits.first?.command.action, .stopSpeaking)
        XCTAssertNil(stopHits.first?.disabledReason)

        let dictateHits = CommandPaletteCatalog.matchCommands(
            query: "dictate", loc: .shared, context: .none
        )
        XCTAssertEqual(dictateHits.first?.command.id, "voice.dictation")
    }

    func testPauseResumeSpeechPaletteCommandMatchesWithoutCollision() {
        let activeSpeechRuntime = PaletteRuntimeContext(
            context: .none,
            speechState: PaletteSpeechState(isEnabled: true, playback: .speaking)
        )

        let idlePauseHits = CommandPaletteCatalog.matchCommands(
            query: "pause speaking", loc: .shared, context: .none
        )
        XCTAssertFalse(
            idlePauseHits.contains { $0.command.id == "speech.togglePause" },
            "Pause / Resume Speaking must remain hidden when speech playback is idle"
        )

        let pauseSpeechHits = CommandPaletteCatalog.matchCommands(
            query: "pause speaking", runtime: activeSpeechRuntime, loc: .shared
        )
        XCTAssertEqual(pauseSpeechHits.first?.command.id, "speech.togglePause")
        XCTAssertEqual(pauseSpeechHits.first?.command.action, .togglePauseSpeaking)
        XCTAssertNil(pauseSpeechHits.first?.disabledReason)

        let resumeSpeechHits = CommandPaletteCatalog.matchCommands(
            query: "resume speaking", runtime: activeSpeechRuntime, loc: .shared
        )
        XCTAssertEqual(resumeSpeechHits.first?.command.id, "speech.togglePause")
        XCTAssertEqual(resumeSpeechHits.first?.command.action, .togglePauseSpeaking)

        let stopHits = CommandPaletteCatalog.matchCommands(
            query: "stop speaking", runtime: activeSpeechRuntime, loc: .shared
        )
        XCTAssertEqual(stopHits.first?.command.id, "speech.stop")

        let toggleExpansionHits = CommandPaletteCatalog.matchCommands(
            query: "pause", runtime: activeSpeechRuntime, loc: .shared
        )
        XCTAssertEqual(
            toggleExpansionHits.first?.command.id,
            "nav.toggleExpansion",
            "Bare 'pause' query must continue resolving Toggle Expansion first"
        )
    }

    func testSpeakSelectionSurfacedInSelectionContextWhenAIDisabled() {
        let rows = CommandPaletteCatalog.buildRows(
            query: "",
            groups: [],
            loc: .shared,
            aiDisabledReason: "AI disabled",
            context: .selection
        )
        let commandHits = rows.compactMap { row -> PaletteCommandHit? in
            if case .command(let hit) = row { return hit }
            return nil
        }

        XCTAssertEqual(commandHits.first?.command.id, "speech.speak")
        XCTAssertNil(
            commandHits.first?.disabledReason,
            "Speak Selection must remain selectable even when AI is disabled."
        )
    }

    func testSpeakSelectionIncludedInSelectionSuggestionsWhenAIEnabled() {
        let rows = CommandPaletteCatalog.buildRows(
            query: "",
            groups: [],
            loc: .shared,
            aiDisabledReason: nil,
            context: .selection
        )
        let commandIDs = rows.compactMap { row -> String? in
            if case .command(let hit) = row { return hit.command.id }
            return nil
        }

        XCTAssertEqual(commandIDs.first, "ai.proofread")
        XCTAssertTrue(commandIDs.contains("speech.speak"))
    }
}
