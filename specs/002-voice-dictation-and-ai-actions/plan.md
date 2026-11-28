# Implementation Plan: 002 - Voice Dictation and AI Actions

## 1. Technical Context

- **Languages**: Swift (tools 5.9, macOS 14 target). Foundation Models paths need an SDK that includes them and macOS 26 at run time (`README.md`).
- **Voice layout** (`Sources/ExpanderEngine/Voice/`): `Audio/` (capture engine, buffer pool, CAF writer, durable capture, input-device inspection), `Recognition/` (provider registry, Apple SpeechAnalyzer and legacy adapters, `WhisperCppServerAdapter`, `GeminiSpeechAdapter`, utterance accumulation), `Correction/` (pipeline, validator, sanitizer, deterministic, Apple Foundation Models, Ollama and OpenAI-compatible correctors), `Session/` (coordinator, reducer, snapshot, watchdog, task bag), `Delivery/` (live transcript assembler, insertion service), `Persistence/` (session store, recovery service).
- **AI layout** (`Sources/ExpanderEngine/AI/`): `AITextTransformer`, `AILocalTransform`, `SelectionGate`, `SelectionReader`, `AIPromptLeakGuard`, `AIUndoStore`, `PaletteToolRouter`.
- **UI** (`Sources/DevTypeAppCore/`): the dictation coordinator and HUD, the AI action palette, and the Voice and AI preference tabs.
- **Boundary**: loopback HTTP only for Whisper (`http://127.0.0.1:8080/inference` by default) and correction (`http://localhost:11434/v1/chat/completions` by default); optional Google Gemini API with a user key stored by `GeminiAPIKeyStore`.
- **Persistence**: session records and recoverable captures on disk under the support directory; preferences in `VoicePreferences` and `AIPreferences`.
- **Gates**: `Scripts/test.sh`, `Scripts/ci-local.sh`, and the opt-in release benchmarks `VoiceStreamingBenchmark` and `FollowThroughBenchmark`.

## 2. Constitution Check & Complexity Tracking

Judged against DevCouncil's `constitution.md`, which is DevCouncil-specific. DevType has no repo-local principles document equivalent to it, so none was created.

| Article | Status | Compliance Details / Justification |
| :--- | :--- | :--- |
| **I: Library-First** | PASSED | Voice and AI logic lives in the `ExpanderEngine` library; `DevTypeAppCore` holds only windows and controllers. |
| **II: CLI as First-Class Consumer** | N/A | Dictation and AI actions are interactive; the CLI (`devtype-cli`) covers the snippet library only (specification 001). |
| **III: Test-First** | PASSED | Each adapter, the watchdog and the correction pipeline have dedicated test files. Test-before-code ordering was not re-verified. |
| **IV: Fail-Closed Gates** | PASSED | Consent, loopback and size checks refuse before data is sent; an unavailable cloud provider is refused rather than swapped for another route (`docs/VOICE_DICTATION.md`). |
| **V: Single Source of Truth** | PASSED | Delivery goes through the one `TextInjectionPipeline`; a session runs from an immutable `VoiceSessionSnapshot`. |
| **VI: Memory & Allocator Symmetry** | N/A | Swift with ARC; the audio buffer pool is sized from the hardware format, not manually freed across an FFI. |
| **VII: Simplicity Limit (<= 3 modules)** | N/A | A DevCouncil module-count convention. |
| **VIII: Anti-Abstraction** | PASSED | Recognition and correction are separate protocols (`SpeechRecognizer`, `TranscriptCorrector`) because they are separately replaceable, per `docs/VOICE_DICTATION.md`. |
| **IX: Observability & Auditability** | PASSED | `VoiceDiagnosticsRecorder` and `AIDiagnosticsStore` record per-session outcomes. What each record contains was not audited here. |

## 3. Complexity Tracking

*None for shipped work.* The single open task records a live-run evidence gap and adds no module.
