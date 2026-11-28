# Feature: 002 - Voice Dictation and AI Actions

**Status**: Active Specification | **Canonical Owner**: DevType (`Sources/ExpanderEngine/Voice`, `Sources/ExpanderEngine/AI`, `Sources/DevTypeAppCore`) | **Implementation State**: Shipped; one evidence-recording task open (see `tasks.md` Phase 7).

## 1. Problem Statement & Motivation

Beyond snippets, DevType lets a user dictate into any app (`⌘⌥V`) and run text actions on a selection (`⌘⌥A`), through four recognition routes and several correction routes with different privacy properties. The failure modes this specification pins down are:

- Audio lost on a crash or device change, or a half-finished session inserted into the wrong app.
- Audio or transcript text leaving the machine without the user's explicit choice, or going to a non-loopback "local" server.
- A correction model rewriting or dropping what the user said, or echoing its own prompt into a document.
- A session whose configuration changes mid-flight, or whose invalid state transitions are ignored silently.
- AI output injected into a document with no check that it is not a leaked prompt.

Recognition and correction are separate capabilities: the shipped engines are Apple Speech, Local AI (Apple recognition plus local correction), Local Whisper (a loopback `whisper.cpp` server) and optional Gemini cloud transcription (`docs/VOICE_DICTATION.md`). Delivery reuses the canonical `TextInjectionPipeline` specified in `specs/001-snippet-expansion-and-secrets`.

`docs/VOICE_ENGINE_REDESIGN_PLAN.md` is a historical record and says so; this specification follows the shipped code and `docs/VOICE_DICTATION.md`, not that plan.

## 2. User Stories & Acceptance Scenarios

### US1: A dictation session captures audio durably and finishes or recovers (Priority: P1)

As someone dictating, my audio is written from the first frame, a session runs from an immutable configuration snapshot, and a stuck session is ended by a bounded watchdog.

**Acceptance Scenarios**:
- **Scenario 1: Untrusted timeouts are clamped before they become deadlines**
  - **Given** a stored or supplied timeout that is malformed, infinite or non-conforming
  - **When** the watchdog or the snapshot decoder reads it
  - **Then** it is clamped before nanosecond conversion and deadline construction, and arming then disarming never traps (`testMalformedDurationsAreClampedBeforeNanosecondConversion`, `testSnapshotClampsUntrustedTimeoutBeforeDeadlineConstructionAndPersistence`, `testPositiveInfinityCanBeArmedAndDisarmedWithoutTrapping` in `Tests/ExpanderEngineTests/SessionWatchdogTests.swift`).
- **Scenario 2: Lifecycle and cancellation do not leave work running**
  - **Given** a cancelled or superseded dictation
  - **When** recognition or correction completes late
  - **Then** its result is not inserted (`Tests/DevTypeAppTests/VoiceDictationLifecycleTests.swift`, `Tests/DevTypeAppTests/VoiceCorrectionDiffRaceTests.swift`).
- **Scenario 3: Capture and recovery are persisted outside the audio callback**
  - **Given** a session in progress
  - **When** audio frames arrive
  - **Then** they are buffered from a pool and written to a durable capture file, and `VoiceRecoveryService` can discover unfinished sessions (`Sources/ExpanderEngine/Voice/Audio/AudioBufferPool.swift`, `Sources/ExpanderEngine/Voice/Audio/DurableVoiceCapture.swift`, `Sources/ExpanderEngine/Voice/Persistence/VoiceRecoveryService.swift`).

### US2: The privacy route the user chose is the route that runs (Priority: P1)

As a user, cloud transcription only happens with my API key and separate consent, local servers are loopback only, and a refused route never silently becomes another.

**Acceptance Scenarios**:
- **Scenario 1: Revoked cloud consent stops audio before it is read**
  - **Given** Gemini selected and consent revoked, even mid-preparation
  - **When** a session tries to transcribe
  - **Then** it refuses before audio is read or sent, and an oversized sparse payload is rejected before transport (`testRevokedCloudConsentRefusesBeforeAudioReadOrTransport`, `testConsentRevokedDuringPayloadPreparationRefusesFinalTransport`, `testOversizedSparseAudioIsRejectedBeforeTransport` in `Tests/ExpanderEngineTests/GeminiSpeechAdapterPrivacyTests.swift`).
- **Scenario 2: Local endpoints accept only exact loopback**
  - **Given** a configured local Whisper or correction URL
  - **When** it is validated and used
  - **Then** only exact loopback HTTP hosts are accepted, remote and ambiguous authorities are rejected, redirects are refused, proxies, cookies and credential storage are not inherited, and responses are bounded (`testStrictValidatorAcceptsOnlyExactLoopbackHTTPHostsAndPreservesEndpointShape`, `testStrictValidatorRejectsRemoteAndAmbiguousAuthorities`, `testLocalTransportRefusesRedirectsInsteadOfFollowingTheProposedRequest`, `testLocalTransportDoesNotInheritProxyCookiesOrCredentialStorage` in `Tests/ExpanderEngineTests/LocalEndpointSecurityTests.swift`; limits in `Sources/ExpanderEngine/Voice/LocalEndpointSecurity.swift`).
- **Scenario 3: Apple recognition stays on-device**
  - **Given** the legacy Apple recognizer, whose readiness probe is run
  - **When** the recognizer requires the network
  - **Then** it is reported incompatible and the probe never starts recognition (`testLegacyAppleProbeRejectsRecognizerThatRequiresNetwork` in `Tests/ExpanderEngineTests/AppleOnDeviceSpeechPrivacyTests.swift`, `Sources/ExpanderEngine/Voice/Recognition/AppleOnDeviceSpeechRuntime.swift`).

### US3: Correction improves a transcript without rewriting it (Priority: P2)

As a speaker, filler words and self-corrections are cleaned, protected spans such as numbers and names survive, and a model that drops most of a sentence is refused.

**Acceptance Scenarios**:
- **Scenario 1: Ordinary speech survives and disfluencies go**
  - **Given** a golden corpus of utterances
  - **When** the correction pipeline runs
  - **Then** ordinary speech is unchanged, genuine disfluencies are removed, protected spans survive, and a verbatim policy preserves text exactly (`testOrdinarySpeechSurvivesCorrection`, `testGenuineDisfluenciesAreStillRemoved`, `testProtectedSpansSurviveCorrection`, `testVerbatimPolicyPreservesTextExactly` in `Tests/ExpanderEngineTests/CorrectionGoldenCorpusTests.swift`).
- **Scenario 2: A runaway correction is capped and validated**
  - **Given** a corrector that returns far less text than it received
  - **When** its output is validated
  - **Then** the corrector's output is rejected in favour of the deterministic result (`testCorrectorNeverDropsMostOfASentence`; `Sources/ExpanderEngine/Voice/Correction/CorrectionValidator.swift`, `Sources/ExpanderEngine/Voice/Correction/CorrectionOutputSanitizer.swift`).

### US4: Selected-text AI actions are gated and cannot leak their prompt (Priority: P2)

As a user running an action on a selection, only an eligible selection is sent to the on-device model, and an answer that carries prompt text is not injected.

**Acceptance Scenarios**:
- **Scenario 1: The selection gate decides before any model call**
  - **Given** revoked Accessibility, active Secure Input, a muted frontmost app, no focused element or an unreadable selection
  - **When** an AI or text command asks for the selection
  - **Then** the gate returns a distinct `SelectionReader.Failure` for each cause before any generation (`Sources/ExpanderEngine/AI/SelectionGate.swift`, `Tests/ExpanderEngineTests/SelectionGateTests.swift`).
- **Scenario 2: A prompt echo is stripped or refused at the delivery seam**
  - **Given** a model reply that copies a static prompt clause
  - **When** the result reaches delivery
  - **Then** it is injected only if it carries no unrecognised prompt clause, and phrases the author's own selection contains never count (`Sources/ExpanderEngine/AI/AIPromptLeakGuard.swift`, `Tests/ExpanderEngineTests/AIPromptLeakGuardTests.swift`, `Tests/ExpanderEngineTests/PromptEchoSanitizerTests.swift`).
- **Scenario 3: Deterministic transforms work without a model**
  - **Given** no available system model
  - **When** the user removes Markdown or changes case
  - **Then** the local transform runs (`Sources/ExpanderEngine/AI/AILocalTransform.swift`, `Sources/ExpanderEngine/AI/AIMarkdownStripper.swift`).

### US5: Dictation words are delivered once, to the app that was frontmost (Priority: P3)

As a user choosing a delivery mode, live typed words are reconciled with the corrected transcript without duplicating text.

**Acceptance Scenarios**:
- **Scenario 1: Live-typed words are diffed against the corrected final**
  - **Given** the mode "type into the document as I speak"
  - **When** the session finalises
  - **Then** `TranscriptDiffEngine` reconciles typed and corrected text rather than appending both (`Sources/ExpanderEngine/Voice/TranscriptDiffEngine.swift`, `Sources/ExpanderEngine/Voice/Delivery/LiveTranscriptAssembler.swift`, `Tests/DevTypeAppTests/VoiceCorrectionDiffRaceTests.swift`).

## 3. Success Metrics & Testability Criteria

- **SC-001**: Every external route has a refusal test that runs before data leaves the process (`GeminiSpeechAdapterPrivacyTests`, `LocalEndpointSecurityTests`).
- **SC-002**: Local response sizes are bounded by named constants: readiness 64 KiB, model catalogue 2 MiB, correction 1 MiB, transcription 4 MiB (`Sources/ExpanderEngine/Voice/LocalEndpointSecurity.swift`).
- **SC-003**: `Tests/ExpanderEngineTests/CorrectionGoldenCorpusTests.swift` passes for the golden corpus, including the "never drops most of a sentence" property.
- **SC-004**: Streaming-voice and follow-through benchmark ceilings run under `DEVTYPE_BENCH=1` (`Scripts/ci-local.sh` filter names `VoiceStreamingBenchmark` and `FollowThroughBenchmark`); without it the gate is announced as skipped.
- **SC-005**: `./Scripts/ci-local.sh` runs `devcouncil spec validate --all --strict` and fails when it exits non-zero.

## 4. Edge Cases & Exclusions

- **Exclusion**: Live microphone, device-change and real target-app insertion behaviour is not established by unit tests; no repository document records a passing live run.
- **Exclusion**: Model quality of Apple Foundation Models, Ollama and Whisper is not asserted; readiness reflects the selected engine's state, not an OS version.
- **Exclusion**: A local server is a separate process responsible for the data it receives; DevType only guarantees loopback and bounded transport (`docs/VOICE_DICTATION.md`).
- **Exclusion**: Gemini receives recorded audio and steering instructions after consent; that route is outside the on-device guarantee.
- **Edge**: Model downloads and update checks contact external hosts only when the user starts them (`README.md`, `docs/VOICE_DICTATION.md`).
