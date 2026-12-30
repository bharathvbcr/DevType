# Voice dictation

[Documentation](README.md) · [Permissions](PERMISSIONS_GUIDE.md) · [Privacy](../SECURITY.md)

Press `⌘⌥V` to use push-to-talk or toggle dictation. Choose the shortcut, the engine, and the delivery behavior in **Preferences → Voice**. The **Dictation Setup** card at the top says whether you can dictate now and, if not, lists each missing step with a button for it.

## Choose an engine

```mermaid
flowchart TD
    Mic[Microphone Input: 16kHz PCM] --> AudioPool[AudioBufferPool & Journal: capture.caf]
    AudioPool --> EngineRouter{Selected Engine}
    
    EngineRouter -- Apple Speech --> AppleASR["Apple SpeechAnalyzer / SFSpeechRecognizer<br/>(On-device)"]
    EngineRouter -- Local AI --> LocalAI["Apple Speech + Local Model Correction<br/>(Apple FM / Ollama)"]
    EngineRouter -- Local Whisper --> Whisper["whisper.cpp built into DevType<br/>(On-device)"]
    EngineRouter -- Gemini --> CloudGemini["Gemini Cloud Transcription<br/>(Opt-in API Key + Consent)"]
    
    AppleASR --> Correction["Correction Pipeline:<br/>Filler removal · Self-correction · Custom vocab · Styling"]
    LocalAI --> Correction
    Whisper --> Correction
    CloudGemini --> Correction
    
    Correction --> DeliveryRouter{Delivery Mode}
    DeliveryRouter --> Live["Type into document as I speak"]
    DeliveryRouter --> Bubble["Show words in bubble, insert at end"]
    DeliveryRouter --> Silent["Show nothing, insert at end"]
```

| Engine | Recognition and correction | Setup and data route |
|---|---|---|
| Apple Speech | On-device Apple recognition plus deterministic cleanup | Default. Needs microphone and Speech Recognition grants and a supported, ready locale |
| Local AI | Apple recognition, then local model correction | Prefers available Apple Foundation Models on macOS 26+; can use a configured loopback correction server |
| Local Whisper | `whisper.cpp` running inside DevType, plus deterministic cleanup | Needs a downloaded, verified model that covers your language; audio stays inside DevType |
| Gemini | Cloud transcription with built-in formatting, followed by local cleanup | Requires your API key and separate cloud-audio consent; audio and steering instructions go to Google |

On macOS 26+, Apple recognition prefers **SpeechAnalyzer** when its locale assets and service are ready. On macOS 27, `installAudioTap` is utilized where available, and the audio buffer pool is sized directly from the hardware format (supporting 100 ms / 4,800-frame buffers at 48 kHz without dropping frames). Older systems use the legacy `SFSpeechRecognizer` path with on-device recognition required. The registry can fall back to the legacy provider only after that provider independently reports ready. An unavailable cloud provider is refused rather than silently changing the selected route.

Speech assets may need installation. **Preferences → Voice** offers readiness and setup actions; checking readiness itself does not authorize a download, and DevType reserves the locale asset before reading its status so macOS does not prompt to download models that are already installed. Once assets are installed, local recognition does not require an internet connection.

Local Whisper needs no separate program: DevType downloads a pinned model from Hugging Face and checks it before use. Models whose names end in **(English)** transcribe only English. The first time you choose Local Whisper, DevType picks an English model for English dictation and a multilingual model for everything else. If you later combine an English model with another language, Preferences says so and offers **Use Base (Multilingual)**.

The default correction endpoint for Local AI is `http://localhost:11434/v1/chat/completions`. A local server is a separate process responsible for the data it receives. DevType accepts loopback hosts only, rejects URL credentials and redirects, and bounds responses. Correction routing supports Ollama-native and OpenAI-compatible endpoints; a configured URL is not proof that a model is loaded.

## Decide when words arrive

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Coord as VoiceSessionCoordinator
    participant HUD as Liquid Glass HUD Bubble
    participant Diff as TranscriptDiffEngine
    participant Pipe as TextInjectionPipeline
    participant Target as Target Application

    User->>Coord: Press ⌘⌥V (Start Speaking)
    Coord->>HUD: Display Listening & Audio Waveform
    loop Live Audio Stream
        Coord->>HUD: Stream Interim Partial Transcripts
        opt Mode: "Type into document as I speak"
            Coord->>Pipe: Stream live typed words
            Pipe->>Target: Insert live words
        end
    end
    User->>Coord: Release ⌘⌥V (Stop Dictating)
    Coord->>Coord: Finalize ASR & Run Correction Pipeline
    alt Mode: "Show in bubble" or "Show nothing"
        Coord->>Pipe: Direct insert finalized text
        Pipe->>Target: Atomic text replacement
    else Mode: "Type into document as I speak"
        Coord->>Diff: Compare live typed vs corrected text (LCS)
        Diff-->>Coord: Bounded reconciliation diff
        Coord->>Pipe: Replace diff delta (Erase / Insert corrections)
        Pipe->>Target: Reconciled text
    end
    Coord->>HUD: Animate Done / Dismiss
```

**Preferences → Voice → While you speak** controls delivery separately from the recognizer:

| Mode | While recording | At the end |
|---|---|---|
| Type into the document as I speak | Inserts live words | Reconciles with the corrected transcript when safe |
| Show words in the bubble, insert at the end | Shows live words in the HUD | Inserts the finished text |
| Show nothing, insert at the end | Shows listening status without live recognition | Inserts the finished text |

Insertion is automatic; these modes do not add an approval step. Apple final transcription needs Speech Recognition permission. Gemini and Whisper also need that permission when using Apple live previews; the no-preview mode avoids that additional requirement.

Keep the intended document focused. Delivery rechecks the target and session before changing text. It can refuse when focus, selection, permissions, or the session changes. A final correction that would remove too much visible dictated text is refused so the existing words remain. If delivery is **posted, unverified**, inspect the destination before retrying: posting a paste is not proof that the editor accepted it.

A session that detects silence automatically terminates after 2.5 s for wired microphones and 6.0 s for Bluetooth/AirPlay devices, preventing endless recording into a dead input. Switching or disconnecting your microphone mid-dictation automatically migrates capture to the new default input into the same recording (retrying transient Core Audio -10868 errors and accommodating up to two device migrations per session).

## Correction and vocabulary

The correction pipeline supports filler cleanup, self-correction handling, custom vocabulary, and Natural, Email, Chat, Code, or Verbatim styling. Use vocabulary entries for names or identifiers that recognition repeatedly misses. Model output can still change meaning; review dictated text, especially names, numbers, and code.

Local AI captures the correction provider plan at session start. Apple Foundation Models can fall back through the configured local correction routes; deterministic cleanup remains a bounded fallback. Optional **proofread before insert** runs on an on-device AI provider that is ready (Apple Intelligence, the embedded model, or a local server); it never uses a cloud provider, and falls back to the engine's usual correction when none is ready. Verbatim mode bypasses model cleanup.

## Recordings and recovery

Audio is journaled to `capture.caf` inside a per-session folder at:

```text
~/Library/Application Support/DevType/VoiceSessions/
```

These local records can contain your voice and transcript. They support recovery when recording, transcription, or delivery is interrupted; local processing does not mean nothing is saved. Use the application's voice history/recovery controls to inspect saved sessions.

Launch cleanup removes audio older than **Keep audio recordings for** (24 hours by default) once the dictation has a transcript. Audio that was never turned into text is kept until the storage limit is reached, because it is the only copy; open Dictation History to transcribe it again or delete it. If you cancelled the dictation with Escape or the Cancel button, its audio follows the normal time limit.

The session coordinator owns capture, recognition, correction, and delivery. Generation checks reject retired work; a watchdog bounds the overall session. Recovery writes use atomic replacement and size limits. A transcript existing on disk does not prove it reached the target app. The resampler flushes its withholding tail upon stop, ensuring short clips upload complete data rather than empty FLAC files. Terminal records and activity history safely skip unreadable entries rather than discarding historical records.

Detailed voice tracing is **off by default** and can include dictated text when enabled. Review local recordings and traces before sharing them. Ordinary diagnostic summaries use bounded, redacted outcomes; do not attach your entire application-support folder to a bug report.

## Troubleshooting

- **Not ready:** open **Preferences → Voice** and follow the steps in the **Dictation Setup** card. Each one has a button that fixes it or takes you to the setting.
- **Specific capture failures:** DevType diagnoses capture issues distinctly: refused buffers, full rings, disconnected microphones, and audio device stalls each emit targeted diagnostics rather than a generic "No speech detected" message. "No audio was captured" is kept strictly for stops before the first buffer arrives.
- **No microphone, or DevType hears nothing:** the Dictation Setup card names the microphone in use. **Test Microphone** shows its level for up to ten seconds; nothing is recorded or saved. DevType follows the input chosen in System Settings → Sound, which can change when you connect headphones.
- **The shortcut does nothing:** the Dictation Setup card says whether no shortcut is set, DevType's keyboard shortcuts are turned off, or a single modifier key is waiting for the Input Monitoring and Accessibility permissions. You can still start dictation from the menu bar.
- **Whisper returns nonsense for another language:** an English-only model is selected. Choose a multilingual model.
- **Local correction server unavailable:** start the server configured for Local AI and confirm its model is loaded. Those are separate checks.
- **Cloud refuses before capture:** both the API key and the explicit cloud-audio consent must be present. Choosing Gemini alone grants neither.
- **The Gemini key could not be checked:** when Google is unreachable, rate-limited, or out of quota, the key is not saved automatically. Try again later, or choose **Save Anyway** to store it unverified. A key Google rejects cannot be saved.
- **Words did not arrive:** inspect the target, delivery outcome, and saved session before retrying. Refocus the intended field; avoid replaying an ambiguous paste.

See [Architecture](ARCHITECTURE.md) for lifecycle details and [Support](../SUPPORT.md) for reporting an issue. The workflow draws inspiration from [Google Gemini Jot](https://github.com/google-gemini/jot-gemini-transcribe-macOS).
