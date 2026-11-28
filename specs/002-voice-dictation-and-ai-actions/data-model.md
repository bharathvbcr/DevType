# Data Model

## 1. Entities & Types

No database. Entities are Swift types and the session files they persist.

| Entity | Defined in | Notes |
| :--- | :--- | :--- |
| `VoiceSessionSnapshot`, `VoiceSessionSnapshotFactory` | `Sources/ExpanderEngine/Voice/Session/` | Immutable per-session configuration (engine, provider, timeouts); its decoder clamps stored timeouts. |
| `VoiceSessionReducer`, `VoiceSessionCoordinator` | `Sources/ExpanderEngine/Voice/Session/` | State transitions and session orchestration. |
| `SessionWatchdog` | `Sources/ExpanderEngine/Voice/Session/SessionWatchdog.swift` | Bounded deadline for a session; clamps untrusted durations. |
| `SpeechProviderRegistry`, `SpeechRecognizer` | `Sources/ExpanderEngine/Voice/Recognition/` | Provider selection and readiness; an unavailable cloud provider is refused, not swapped. |
| `WhisperCppServerAdapter`, `GeminiSpeechAdapter` | `Sources/ExpanderEngine/Voice/Recognition/` | Loopback server and consented cloud routes. |
| `CorrectionPipeline`, `CorrectionValidator`, `ProtectedSpanExtractor` | `Sources/ExpanderEngine/Voice/Correction/` | Correction with protected spans and output validation. |
| `DurableVoiceCapture`, `CAFSessionWriter`, `AudioBufferPool` | `Sources/ExpanderEngine/Voice/Audio/` | Durable audio capture. |
| `VoiceSessionStore`, `VoiceRecoveryService` | `Sources/ExpanderEngine/Voice/Persistence/` | Session records and recovery of unfinished captures. |
| `TranscriptDiffEngine`, `LiveTranscriptAssembler` | `Sources/ExpanderEngine/Voice/` and `Voice/Delivery/` | Reconcile live-typed and corrected text. |
| `SelectionReader`, `SelectionReader.Failure` | `Sources/ExpanderEngine/AI/` | Selection capture and a distinct failure per cause. |
| `AIPromptLeakGuard` | `Sources/ExpanderEngine/AI/AIPromptLeakGuard.swift` | Process-wide check that a result carries no unrecognised prompt clause. |
| `LocalEndpointSecurity` | `Sources/ExpanderEngine/Voice/LocalEndpointSecurity.swift` | Loopback validator and bounded transport (64 KiB, 2 MiB, 1 MiB, 4 MiB response limits by use). |

## 2. Invariants

- Partial transcripts are display-only unless the user chose live typing; only finalised, validated text is persisted and inserted.
- A session never changes its configuration after its snapshot is made.
- Audio is not read or transmitted when cloud consent is absent or revoked.
- Local endpoints are exact loopback; redirects and inherited proxies, cookies and credentials are refused.
- AI output reaches a document only after the prompt-leak check.
