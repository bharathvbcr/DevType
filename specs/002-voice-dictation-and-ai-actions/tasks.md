# Tasks: 002 - Voice Dictation and AI Actions

## Phase 1: Session and Capture (Shipped)
- [x] [T-001] [US1] Run each dictation from an immutable snapshot with a reducer and a bounded watchdog `Sources/ExpanderEngine/Voice/Session/VoiceSessionSnapshot.swift` `Sources/ExpanderEngine/Voice/Session/VoiceSessionReducer.swift` `Sources/ExpanderEngine/Voice/Session/SessionWatchdog.swift` `Tests/ExpanderEngineTests/SessionWatchdogTests.swift` tests: Scripts/test.sh --filter SessionWatchdogTests
- [x] [T-002] [P] [US1] Capture audio durably through a buffer pool and a CAF writer `Sources/ExpanderEngine/Voice/Audio/AudioBufferPool.swift` `Sources/ExpanderEngine/Voice/Audio/CAFSessionWriter.swift` `Sources/ExpanderEngine/Voice/Audio/DurableVoiceCapture.swift`
- [x] [T-003] [P] [US1] Persist sessions and recover unfinished captures `Sources/ExpanderEngine/Voice/Persistence/VoiceSessionStore.swift` `Sources/ExpanderEngine/Voice/Persistence/VoiceRecoveryService.swift`
- [x] [T-004] [P] [US1] Keep cancellation and late completions from inserting stale text `Sources/DevTypeAppCore/VoiceDictationController.swift` `Sources/ExpanderEngine/Voice/Session/VoiceSessionCoordinator.swift` `Tests/DevTypeAppTests/VoiceDictationLifecycleTests.swift` `Tests/DevTypeAppTests/VoiceCorrectionDiffRaceTests.swift`

## Phase 2: Recognition Routes (Shipped)
- [x] [T-005] [US2] Select and probe providers, refusing an unavailable cloud route instead of swapping it `Sources/ExpanderEngine/Voice/Recognition/SpeechProviderRegistry.swift` `Sources/ExpanderEngine/Voice/Recognition/SpeechRecognizer.swift`
- [x] [T-006] [P] [US2] Recognise with Apple SpeechAnalyzer or the legacy recognizer, requiring on-device operation `Sources/ExpanderEngine/Voice/Recognition/AppleSpeechAnalyzerAdapter.swift` `Sources/ExpanderEngine/Voice/Recognition/LegacyAppleSpeechAdapter.swift` `Tests/ExpanderEngineTests/AppleOnDeviceSpeechPrivacyTests.swift`
- [x] [T-007] [P] [US2] Recognise through a loopback `whisper.cpp` server with a bounded payload `Sources/ExpanderEngine/Voice/Recognition/WhisperCppServerAdapter.swift` `Sources/ExpanderEngine/Voice/Recognition/WhisperAudioPayload.swift` `Sources/ExpanderEngine/Voice/Recognition/WhisperServerSetup.swift`
- [x] [T-008] [P] [US2] Transcribe through Gemini only with a key and consent that is rechecked before audio is read `Sources/ExpanderEngine/Voice/Recognition/GeminiSpeechAdapter.swift` `Sources/ExpanderEngine/Voice/GeminiAPIKeyStore.swift` `Tests/ExpanderEngineTests/GeminiSpeechAdapterPrivacyTests.swift` tests: Scripts/test.sh --filter GeminiSpeechAdapterPrivacyTests
- [x] [T-009] [US2] Accept only exact loopback endpoints and bound every local response `Sources/ExpanderEngine/Voice/LocalEndpointSecurity.swift` `Tests/ExpanderEngineTests/LocalEndpointSecurityTests.swift` tests: Scripts/test.sh --filter LocalEndpointSecurityTests

## Phase 3: Correction (Shipped)
- [x] [T-010] [US3] Correct transcripts through a pipeline with protected spans, a validator and an output sanitiser `Sources/ExpanderEngine/Voice/Correction/CorrectionPipeline.swift` `Sources/ExpanderEngine/Voice/Correction/ProtectedSpanExtractor.swift` `Sources/ExpanderEngine/Voice/Correction/CorrectionValidator.swift` `Sources/ExpanderEngine/Voice/Correction/CorrectionOutputSanitizer.swift`
- [x] [T-011] [P] [US3] Offer deterministic, Apple Foundation Models, Ollama and OpenAI-compatible correctors `Sources/ExpanderEngine/Voice/Correction/DeterministicCorrector.swift` `Sources/ExpanderEngine/Voice/Correction/FoundationLanguageModelCorrector.swift` `Sources/ExpanderEngine/Voice/Correction/OllamaCorrector.swift` `Sources/ExpanderEngine/Voice/Correction/OpenAICompatibleCorrector.swift`
- [x] [T-012] [P] [US3] Hold correction quality to a golden corpus `Tests/ExpanderEngineTests/CorrectionGoldenCorpusTests.swift` `Tests/ExpanderEngineTests/CorrectionCapStopTests.swift` tests: Scripts/test.sh --filter CorrectionGoldenCorpusTests

## Phase 4: AI Actions on Selections (Shipped)
- [x] [T-013] [US4] Gate selection reads with a distinct failure per cause `Sources/ExpanderEngine/AI/SelectionGate.swift` `Sources/ExpanderEngine/AI/SelectionReader.swift` `Tests/ExpanderEngineTests/SelectionGateTests.swift`
- [x] [T-014] [P] [US4] Check results for leaked prompt text before delivery `Sources/ExpanderEngine/AI/AIPromptLeakGuard.swift` `Tests/ExpanderEngineTests/AIPromptLeakGuardTests.swift` `Tests/ExpanderEngineTests/PromptEchoSanitizerTests.swift`
- [x] [T-015] [P] [US4] Run deterministic transforms without a model and keep undo for AI edits `Sources/ExpanderEngine/AI/AILocalTransform.swift` `Sources/ExpanderEngine/AI/AIMarkdownStripper.swift` `Sources/ExpanderEngine/AI/AIUndoStore.swift` `Tests/ExpanderEngineTests/AIUndoStoreLifecycleTests.swift`

## Phase 5: Delivery (Shipped)
- [x] [T-016] [US5] Reconcile live-typed words with the corrected transcript `Sources/ExpanderEngine/Voice/TranscriptDiffEngine.swift` `Sources/ExpanderEngine/Voice/Delivery/LiveTranscriptAssembler.swift` `Sources/ExpanderEngine/Voice/Delivery/VoiceInsertionService.swift`

## Phase 6: Gates (Shipped)
- [x] [T-017] [US1] Gate streaming-voice and follow-through ceilings behind the opt-in release benchmark `Tests/ExpanderEngineTests/VoiceStreamingBenchmarkTests.swift` `Tests/DevTypeAppTests/FollowThroughBenchmarkTests.swift` `Scripts/ci-local.sh`
- [x] [T-018] [P] [US1] Validate the specifications from the local pipeline only `Scripts/ci-local.sh` `specs/README.md`

## Phase 7: Open Work Recorded in the Repository
- [ ] [T-019] [US1] Record a passing live dictation run (microphone, device change, insertion into a real app, secure-input field) for the current commit, since no document in the repository records one `docs/VOICE_DICTATION.md` `Scripts/safari-harness.sh` `Sources/DevTypeAppCore/VoiceDictationController.swift`
