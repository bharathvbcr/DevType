# Verification Plan: 002 - Voice Dictation and AI Actions

## Deterministic Verification Matrix

| Check | Command | Expected Outcome | Run during authoring |
| :--- | :--- | :--- | :--- |
| Spec schema and strictness | `devcouncil spec validate 002-voice-dictation-and-ai-actions --strict --json --project-root /Users/bharath/Code/apps/DevType` | `valid: true`, no blocking findings | yes |
| Privacy tests | `Scripts/test.sh --filter GeminiSpeechAdapterPrivacyTests` and `--filter LocalEndpointSecurityTests` | all pass | no (needs full Xcode) |
| Correction corpus | `Scripts/test.sh --filter CorrectionGoldenCorpusTests` | all pass | no |
| Release benchmarks | `DEVTYPE_BENCH=1 Scripts/ci-local.sh` | ceilings hold | no |
| Spec gate | `devcouncil spec validate --all --strict` from the repository root | exit 0 | see `specs/README.md` |

## Not Verified Here

No test was run. Live microphone, Gemini, Whisper and Ollama behaviour, and Foundation Models quality, were not exercised.
