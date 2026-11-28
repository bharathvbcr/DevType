# Technical Research & Alternatives

## 1. Options Evaluated

- **Four engines instead of one.** Apple Speech (default, on-device), Local AI (Apple recognition then local correction), Local Whisper (`whisper.cpp` loopback server) and opt-in Gemini cloud; recognition and correction are separate capabilities (`docs/VOICE_DICTATION.md`).
- **SpeechAnalyzer first, legacy recognizer as fallback.** On macOS 26 and later Apple recognition prefers SpeechAnalyzer when its locale assets are ready; the registry falls back to the legacy provider only after that provider independently reports ready (`docs/VOICE_DICTATION.md`).
- **Loopback-only local routes.** Whisper and correction endpoints accept exact loopback hosts, reject URL credentials and redirects, and bound responses (`Sources/ExpanderEngine/Voice/LocalEndpointSecurity.swift`).
- **Why the redesign plan is not authoritative.** `docs/VOICE_ENGINE_REDESIGN_PLAN.md` states that its "current state" refers to commit `4e3e488` and that its engine work has landed; the Voxtral and Fun-ASR selections it criticises were removed.
- **Delivery reuse.** Dictation inserts through `TextInjectionPipeline` rather than a second injector (`docs/ARCHITECTURE.md`).

## 2. Benchmarks & Memory Impact

- `Tests/ExpanderEngineTests/VoiceStreamingBenchmarkTests.swift` and `Tests/DevTypeAppTests/FollowThroughBenchmarkTests.swift` hold release ceilings run only under `DEVTYPE_BENCH=1` (`Scripts/ci-local.sh`). This specification quotes no figure from them and did not run them.
- Audio buffers come from a pool sized from the hardware format; `docs/VOICE_DICTATION.md` states 100 ms (4,800-frame) buffers at 48 kHz without dropping frames on macOS 27 where `installAudioTap` is available. That claim was not measured here.

## 3. Navigation Evidence

- DevMap: see specification 001 research; the same gap applies. Paths, symbols and test names were confirmed with `rg` and direct reads.
- Waylode Insights MCP tools were not available to this authoring session; `git status --porcelain` was clean before the specification files were added.

## 4. Unverified

- **No test was run** during authoring.
- **Live microphone, device-change and real target-app insertion behaviour**: no document in the repository records a passing live run.
- **Gemini, Ollama and Whisper behaviour** against real services was not exercised; tests use stubbed transports.
- **Foundation Models availability and quality** depend on the machine and were not exercised.
- **The 100 ms buffer claim** from `docs/VOICE_DICTATION.md` was not re-measured.
