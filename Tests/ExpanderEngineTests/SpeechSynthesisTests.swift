import XCTest
@testable import ExpanderEngine

/// Deterministic in-memory test double for `SpeechSynthesizingBackend`.
final class FakeSpeechSynthesizerBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    struct SpokenCall: Equatable, Sendable {
        let text: String
        let voiceIdentifier: String
        let rate: Float
        let pitchMultiplier: Float
        let volume: Float
        let generation: SessionGeneration
    }

    private let lock = UnfairLock()
    private var voices: [SynthesisVoiceCandidate]
    private var eventHandler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?
    private var spokenCallsStorage: [SpokenCall] = []
    private var pauseCountStorage = 0
    private var resumeCountStorage = 0
    private var stopCountStorage = 0
    var speakShouldSucceed = true
    var pauseShouldSucceed = true
    var resumeShouldSucceed = true

    init(voices: [SynthesisVoiceCandidate] = [
        SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
    ]) {
        self.voices = voices
    }

    var spokenCalls: [SpokenCall] {
        lock.withLock { spokenCallsStorage }
    }

    var pauseCount: Int {
        lock.withLock { pauseCountStorage }
    }

    var resumeCount: Int {
        lock.withLock { resumeCountStorage }
    }

    var stopCount: Int {
        lock.withLock { stopCountStorage }
    }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock {
            eventHandler = handler
        }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        lock.withLock { voices }
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        lock.withLock {
            spokenCallsStorage.append(SpokenCall(
                text: text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume,
                generation: generation
            ))
            return speakShouldSucceed
        }
    }

    func pause() -> Bool {
        lock.withLock {
            pauseCountStorage += 1
            return pauseShouldSucceed
        }
    }

    func resume() -> Bool {
        lock.withLock {
            resumeCountStorage += 1
            return resumeShouldSucceed
        }
    }

    @discardableResult
    func stopImmediately() -> Bool {
        lock.withLock {
            stopCountStorage += 1
            return true
        }
    }
}

final class SpeechSynthesisTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        VoicePreferences.resetAllForTesting()
    }

    private func makeIsolatedRecorder() -> VoiceDiagnosticsRecorder {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-tts-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return VoiceDiagnosticsRecorder(
            traceURL: dir.appendingPathComponent("voice-trace.jsonl"),
            terminalManifestURL: dir.appendingPathComponent("voice-terminal-manifest.json")
        )
    }

    // MARK: - State Machine & Generation Tagging

    func testCoordinatorTransitionsCleanlyAcrossIdleSpeakingPausedAndIdle() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let initial = await coordinator.currentState
        XCTAssertEqual(initial, .idle)

        let gen = try await coordinator.speak("Hello DevType")
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].generation, gen)

        let speakingState = await coordinator.currentState
        XCTAssertEqual(
            speakingState,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 0, totalUTF16Length: 13)
            )
        )

        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
        let progressedState = await coordinator.currentState
        XCTAssertEqual(
            progressedState,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        XCTAssertEqual(backend.pauseCount, 1)
        let pausedState = await coordinator.currentState
        XCTAssertEqual(
            pausedState,
            .paused(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        XCTAssertEqual(backend.resumeCount, 1)
        let resumedState = await coordinator.currentState
        XCTAssertEqual(
            resumedState,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: 13)
            )
        )

        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    func testCoordinatorDiscardsStaleDelegateCallbacksFromOlderGenerations() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let gen1 = try await coordinator.speak("First utterance")
        let gen2 = try await coordinator.speak("Second utterance")
        XCTAssertGreaterThan(gen2, gen1)
        XCTAssertEqual(backend.stopCount, 1, "Starting a second utterance must stop the first")

        // Stale callbacks from gen1 must be completely ignored.
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 5), generation: gen1)
        await coordinator.handleDelegateEvent(.didPause, generation: gen1)
        await coordinator.handleDelegateEvent(.didFinish, generation: gen1)
        await coordinator.handleDelegateEvent(.didCancel, generation: gen1)

        let stateAfterStale = await coordinator.currentState
        XCTAssertEqual(
            stateAfterStale,
            .speaking(
                generation: gen2,
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 0, totalUTF16Length: 16)
            )
        )

        // Stopping advances generation so even late callbacks from gen2 are discarded.
        await coordinator.stop()
        let stoppedState = await coordinator.currentState
        XCTAssertEqual(stoppedState, .idle)

        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 0, utf16Length: 6), generation: gen2)
        let afterLateCancelProgress = await coordinator.currentState
        XCTAssertEqual(afterLateCancelProgress, .idle)
    }

    // MARK: - On-Device Voice Filter & PrivacyRoute

    func testVoiceFilterRejectsNonAppleIdentifiersAndThirdPartyAudioUnitExtensions() {
        let appleBuiltIn = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )
        let appleEnhanced = SynthesisVoiceCandidate(
            identifier: "com.apple.ttsbundle.siri_Nicky_en-US_compact",
            name: "Nicky",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )
        let thirdPartyBundle = SynthesisVoiceCandidate(
            identifier: "com.example.neuraltts.voice.alice",
            name: "Alice Cloud",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )
        let spoofedThirdPartyAU = SynthesisVoiceCandidate(
            identifier: "com.apple.spoofed.audiounit.voice",
            name: "Spoofed Extension",
            language: "en-US",
            isThirdPartyAudioUnitExtension: true
        )
        let emptySuffix = SynthesisVoiceCandidate(
            identifier: "com.apple.",
            name: "Malformed",
            language: "en-US",
            isThirdPartyAudioUnitExtension: false
        )

        let admitted = OnDeviceVoiceFilter.admittedVoices(
            from: [appleBuiltIn, appleEnhanced, thirdPartyBundle, spoofedThirdPartyAU, emptySuffix],
            privacyRoute: .onDeviceOnly
        )
        XCTAssertEqual(admitted, [appleBuiltIn, appleEnhanced])

        // Requesting a third-party voice identifier must fail closed rather than falling back.
        let resolved = OnDeviceVoiceFilter.resolveVoice(
            preferredIdentifier: thirdPartyBundle.identifier,
            candidates: [appleBuiltIn, thirdPartyBundle],
            privacyRoute: .onDeviceOnly
        )
        XCTAssertEqual(resolved, .failure(.voiceNotPermitted))
    }

    func testSynthesisProviderDescriptorEnforcesPrivacyRoutePermits() async {
        let cloudDescriptor = SynthesisProviderDescriptor(
            id: "thirdparty.cloud.tts",
            displayName: "Cloud TTS",
            modelVersion: "1.0",
            privacyRoute: .cloudPermitted
        )
        XCTAssertFalse(PrivacyRoute.onDeviceOnly.permits(cloudDescriptor.privacyRoute))
        XCTAssertTrue(PrivacyRoute.onDeviceOnly.permits(OnDeviceVoiceFilter.providerDescriptor.privacyRoute))

        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            providerDescriptor: cloudDescriptor,
            isEnabledProvider: { true }
        )

        do {
            _ = try await coordinator.speak("Should not speak", privacyRoute: .onDeviceOnly)
            XCTFail("Expected privacyRouteDenied failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .privacyRouteDenied)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    // MARK: - Secret Isolation, Secure Input & Utterance Bounds

    func testSecretSnippetAndSecretModelAreRefusedBeforeSynthesizerRuns() async {
        let backend = FakeSpeechSynthesizerBackend()
        let recorder = makeIsolatedRecorder()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            diagnosticsRecorder: recorder,
            isEnabledProvider: { true }
        )

        let secretSnippet = SnippetModel(
            title: "Production Token",
            triggerKeyword: ";tok",
            replacementText: "sk-live-secret-value",
            isSecret: true
        )
        do {
            _ = try await coordinator.speak(snippet: secretSnippet)
            XCTFail("Expected secret snippet to be refused")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let secretModel = SecretModel(title: "AWS Key")
        do {
            _ = try await coordinator.speak(secret: secretModel)
            XCTFail("Expected SecretModel to be refused")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty, "Synthesizer must never receive secret records")
        let diagnostics = recorder.recentTerminalDiagnostics()
        XCTAssertEqual(diagnostics.count, 2)
        XCTAssertTrue(diagnostics.allSatisfy {
            $0.stage == .synthesis
                && $0.provider == .appleSpeechSynthesis
                && $0.locality == .onDevice
                && $0.code == .failure(.synthesisSecretRefused)
        })
    }

    func testSecureInputActiveRefusesSynthesisBeforeSynthesizerRuns() async {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true }
        )

        do {
            _ = try await coordinator.speak("Sensitive field text")
            XCTFail("Expected secureInputActive failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secureInputActive)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    func testOversizedUtteranceExceedingByteLimitIsRefused() async {
        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(
                maximumUTF8Bytes: 64,
                isSecureContext: { false }
            ),
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true }
        )

        let oversized = String(repeating: "a", count: 65)
        do {
            _ = try await coordinator.speak(oversized)
            XCTFail("Expected exceedsByteLimit failure")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .exceedsByteLimit(byteCount: 65, limit: 64))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }

    // MARK: - TTS Preferences

    func testSpeechSynthesisPreferencesDefaultsClampingAndReset() {
        VoicePreferences.resetAllForTesting()

        XCTAssertTrue(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechSynthesisRate, VoicePreferences.defaultSpeechSynthesisRate, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisPitch, VoicePreferences.defaultSpeechSynthesisPitch, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisVolume, VoicePreferences.defaultSpeechSynthesisVolume, accuracy: 0.001)

        VoicePreferences.isSpeechSynthesisEnabled = false
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.speechSynthesisRate = 2.5
        VoicePreferences.speechSynthesisPitch = 0.1
        VoicePreferences.speechSynthesisVolume = -1.0

        XCTAssertFalse(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertEqual(VoicePreferences.speechSynthesisVoiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(VoicePreferences.speechSynthesisRate, 1.0, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisPitch, 0.5, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechSynthesisVolume, 0.0, accuracy: 0.001)

        XCTAssertEqual(UserDefaults.standard.string(forKey: "devtype.voice.tts.voiceIdentifier"), "com.apple.voice.compact.en-US.Samantha")

        VoicePreferences.resetAllForTesting()
        XCTAssertTrue(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
    }

    // MARK: - Speech Macro, Markdown & Snippet Rendering Pipeline

    func testSpeechMacroRendererCoversEveryMacroTokenCaseWithoutSideEffects() throws {
        let suiteName = "devtype.tests.speechMacro.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let counterStore = MacroCounterStore(defaults: defaults, defaultsKey: "counters")
        counterStore.set("ticket", to: 42)

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14 UTC
        let renderer = SpeechMacroRenderer(
            labels: SpeechMacroRenderer.Labels(
                clipboard: "clipboard text",
                uuid: "unique identifier",
                random: "random number"
            ),
            counterStore: counterStore,
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        )

        let template = [
            "%filltext:name=Greeting:default=Hello% %filltext:name=Customer%,",
            "area %fillarea:name=Summary:default=ready% and %fillarea:name=Notes%.",
            "popup %fillpopup:name=Priority:Low:High:default=High% / %fillpopup:name=Tier:Pro:Basic% / %fillpopup:name=Status%.",
            "%fillpart:name=Include:default=yes%included%fillpartend%",
            "%fillpart:name=Skip:default=no%skipped%fillpartend%",
            "nested %snippet:sig% clip %clipboard id %uuid% rand %random:1-100%",
            "date %date:yyyy-MM-dd% ticket %counter:ticket% %case:upper%loud%caseend%%|%key:enter%"
        ].joined(separator: " ")

        let rendered = renderer.render(template, now: fixedDate)
        XCTAssertEqual(
            rendered,
            "Hello Customer, area ready and Notes. popup High / Pro / Status. included  nested sig clip clipboard text id unique identifier rand random number date 2023-11-14 ticket 42 LOUD"
        )
        XCTAssertFalse(rendered.contains("%"))
        XCTAssertFalse(rendered.contains("("))
        XCTAssertFalse(rendered.contains(")"))
        XCTAssertFalse(rendered.contains("["))
        XCTAssertFalse(rendered.contains("]"))
        XCTAssertEqual(
            counterStore.value(for: "ticket"),
            42,
            "SpeechMacroRenderer must peek counters without advancing them"
        )

        let localized = SpeechMacroRenderer.Labels.localized()
        XCTAssertFalse(localized.clipboard.isEmpty)
        XCTAssertFalse(localized.uuid.isEmpty)
        XCTAssertFalse(localized.random.isEmpty)
    }

    func testSpeechMarkdownRendererStripsFormattingAndPreservesBlockPauses() {
        let renderer = SpeechMarkdownRenderer()
        let markdown = """
        # Project Update

        Intro with **bold**, *italic*, _underline_, ~~removed~~, `swift test`, and [DevType Docs](https://devtype.app/docs).
        ![App Icon](https://devtype.app/icon.png)

        ---

        > Quoted **note**

        - First item
        * Second item
        + Third item
        • Fourth item
        - [x] Completed task

        | Name | Role |
        | --- | --- |
        | Alice | **Engineer** |

        ```swift
        let snake_case_value = 2 * 3 * 4
        ```
        """

        let rendered = renderer.render(markdown)
        let expected = [
            "Project Update",
            "Intro with bold, italic, underline, removed, swift test, and DevType Docs.",
            "App Icon",
            "Quoted note",
            "First item",
            "Second item",
            "Third item",
            "Fourth item",
            "Completed task",
            "Name, Role",
            "Alice, Engineer",
            "let snake_case_value = 2 * 3 * 4"
        ].joined(separator: "\n")

        XCTAssertEqual(rendered, expected)
        XCTAssertFalse(rendered.contains("https://"))
        XCTAssertFalse(rendered.contains("---"))
        XCTAssertFalse(rendered.contains("# "))
        XCTAssertFalse(rendered.contains("**"))
        XCTAssertFalse(rendered.contains("```"))

        XCTAssertEqual(renderer.render("---"), "")
        XCTAssertEqual(renderer.render("***\n___\n#   \n-   "), "")
    }

    func testSnippetSpeechRendererResolvesNestedSnippetsAndGuardsCycles() {
        let renderer = SnippetSpeechRenderer(
            macroRenderer: SpeechMacroRenderer(
                labels: SpeechMacroRenderer.Labels(clipboard: "clipboard", uuid: "UUID", random: "random value")
            )
        )
        let lookup: (String) -> String? = { abbrev in
            switch abbrev {
            case "sig":
                return "Best regards, **Team**"
            case "cycleA":
                return "%snippet:cycleB%"
            case "cycleB":
                return "%snippet:cycleA%"
            default:
                return nil
            }
        }

        let rendered = renderer.render(
            content: "# Hi %filltext:name=Customer%\n\n- Check %clipboard\n\n%snippet:sig%%|",
            isMarkdownFormatted: true,
            snippetLookup: lookup
        )
        XCTAssertEqual(rendered, "Hi Customer\nCheck clipboard\nBest regards, Team")

        // Cyclic references must terminate under MacroParser.resolveNested's recursion guard.
        let cyclic = renderer.render(content: "%snippet:cycleA%", isMarkdownFormatted: false, snippetLookup: lookup)
        XCTAssertFalse(cyclic.isEmpty)
    }

    func testCoordinatorSpeakSnippetRendersMacrosMarkdownAndNestedSnippets() async throws {
        let backend = FakeSpeechSynthesizerBackend()
        let renderer = SnippetSpeechRenderer(
            macroRenderer: SpeechMacroRenderer(
                labels: SpeechMacroRenderer.Labels(clipboard: "clipboard", uuid: "UUID", random: "random value")
            )
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            speechRenderer: renderer,
            snippetLookup: { abbrev in
                abbrev == "sig" ? "Thanks, **Support**" : nil
            },
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let snippet = SnippetModel(
            title: "Reply",
            triggerKeyword: ";reply",
            replacementText: "## Hello %filltext:name=Customer%\n\n- Paste %clipboard\n- See [Guide](https://example.com)\n\n%snippet:sig%%|",
            isPlainText: false,
            contentFormat: .markdown
        )

        let expected = "Hello Customer\nPaste clipboard\nSee Guide\nThanks, Support"
        let gen = try await coordinator.speak(snippet: snippet)

        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls[0].text, expected)
        XCTAssertEqual(backend.spokenCalls[0].generation, gen)

        let state = await coordinator.currentState
        XCTAssertEqual(
            state,
            .speaking(
                generation: gen,
                progress: SpeechSynthesisProgress(
                    utf16Location: 0,
                    utf16Length: 0,
                    totalUTF16Length: expected.utf16.count
                )
            )
        )
    }

    func testAdmissionGateAndCoordinatorRefuseSecretsImagesEmptyRenderedAndOversizedSnippets() async {
        let lookupCallsLock = UnfairLock()
        var lookupCallsStorage = 0
        let lookup: @Sendable (String) -> String? = { _ in
            lookupCallsLock.withLock { lookupCallsStorage += 1 }
            return "expanded"
        }

        let backend = FakeSpeechSynthesizerBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(
                maximumUTF8Bytes: 32,
                isSecureContext: { false }
            ),
            snippetLookup: lookup,
            diagnosticsRecorder: makeIsolatedRecorder(),
            isEnabledProvider: { true }
        )

        // Secret snippet must be refused before rendering or lookup runs.
        let secretSnippet = SnippetModel(
            title: "Secret",
            triggerKeyword: ";sec",
            replacementText: "%snippet:any%",
            isSecret: true
        )
        do {
            _ = try await coordinator.speak(snippet: secretSnippet)
            XCTFail("Expected secretRefused")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .secretRefused)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Image snippet must be refused before rendering or lookup runs.
        let imageSnippet = SnippetModel(
            title: "Diagram",
            triggerKeyword: ";img",
            replacementText: "%snippet:any%",
            imagePath: "diagram.png"
        )
        do {
            _ = try await coordinator.speak(snippet: imageSnippet)
            XCTFail("Expected emptyText for image snippet")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .emptyText)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let lookupCalls = lookupCallsLock.withLock { lookupCallsStorage }
        XCTAssertEqual(lookupCalls, 0, "Secret and image snippets must never invoke nested snippet lookup")

        // Formatting-only Markdown and cursor-only plain snippets must render to empty and be refused.
        let ruleOnlySnippet = SnippetModel(
            title: "Rule",
            triggerKeyword: ";hr",
            replacementText: "---",
            isPlainText: false,
            contentFormat: .markdown
        )
        do {
            _ = try await coordinator.speak(snippet: ruleOnlySnippet)
            XCTFail("Expected emptyText for formatting-only Markdown snippet")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .emptyText)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let cursorOnlySnippet = SnippetModel(
            title: "Cursor",
            triggerKeyword: ";cur",
            replacementText: "%|%key:enter%"
        )
        do {
            _ = try await coordinator.speak(snippet: cursorOnlySnippet)
            XCTFail("Expected emptyText for non-spoken macro snippet")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .emptyText)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Rendered output exceeding byte limit must be refused.
        let oversizedSnippet = SnippetModel(
            title: "Long",
            triggerKeyword: ";long",
            replacementText: String(repeating: "a", count: 40)
        )
        do {
            _ = try await coordinator.speak(snippet: oversizedSnippet)
            XCTFail("Expected exceedsByteLimit")
        } catch let error as SpeechSynthesisFailure {
            XCTAssertEqual(error, .exceedsByteLimit(byteCount: 40, limit: 32))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(backend.spokenCalls.isEmpty)
    }
}
