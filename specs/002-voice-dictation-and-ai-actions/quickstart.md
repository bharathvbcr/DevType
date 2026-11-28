# Quickstart: 002 - Voice Dictation and AI Actions

## Verification Commands

Validate this specification:

```bash
devcouncil spec validate 002-voice-dictation-and-ai-actions --strict --json --project-root /Users/bharath/Code/apps/DevType
```

Run the privacy and correction tests (needs full Xcode; not run during authoring):

```bash
/Users/bharath/Code/apps/DevType/Scripts/test.sh --filter LocalEndpointSecurityTests
/Users/bharath/Code/apps/DevType/Scripts/test.sh --filter GeminiSpeechAdapterPrivacyTests
/Users/bharath/Code/apps/DevType/Scripts/test.sh --filter CorrectionGoldenCorpusTests
```

Run the full local pipeline, which includes the specification gate (not run during authoring):

```bash
/Users/bharath/Code/apps/DevType/Scripts/ci-local.sh
```

Try dictation by hand: install a build with `Scripts/install-app.sh release`, then press `⌘⌥V`. Readiness for each engine is shown in Preferences, Voice (`docs/VOICE_DICTATION.md`).
