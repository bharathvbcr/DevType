# Voice dictation

[Documentation](README.md) · [Permissions](PERMISSIONS_GUIDE.md) · [Privacy](../SECURITY.md)

Press `⌘⌥V` to use push-to-talk or toggle dictation. Configure the shortcut in **Preferences → Hotkeys** and choose the engine and delivery behavior in **Preferences → Voice**. Check readiness before starting: a selected engine is not necessarily ready to record or transcribe.

## Choose an engine

```mermaid
flowchart TD
    Mic[Microphone Input: 16kHz PCM] --> AudioPool[AudioBufferPool & Journal: capture.caf]
    AudioPool --> EngineRouter{Selected Engine}
    
    EngineRouter -- Apple Speech --> AppleASR["Apple SpeechAnalyzer / SFSpeechRecognizer<br/>(On-device)"]
    EngineRouter -- Local AI --> LocalAI["Apple Speech + Local Model Correction<br/>(Apple FM / Ollama)"]
    EngineRouter -- Local Whisper --> Whisper["whisper.cpp Loopback Server<br/>http://127.0.0.1:8080"]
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
| Local Whisper | A local `whisper.cpp` server plus deterministic cleanup | Needs an installed server and verified model; audio goes to the configured loopback endpoint |
| Gemini | Cloud transcription with built-in formatting, followed by local cleanup | Requires your API key and separate cloud-audio consent; audio and steering instructions go to Google |

On macOS 26+, Apple recognition prefers **SpeechAnalyzer** when its locale assets and service are ready. On macOS 27, `installAudioTap` is utilized where available, and the audio buffer pool is sized directly from the hardware format (supporting 100 ms / 4,800-frame buffers at 48 kHz without dropping frames). Older systems use the legacy `SFSpeechRecognizer` path with on-device recognition required. The registry can fall back to the legacy provider only after that provider independently reports ready. An unavailable cloud provider is refused rather than silently changing the selected route.

Speech assets may need installation. **Preferences → Voice** offers readiness and setup actions; checking readiness itself does not authorize a download, and DevType reserves the locale asset before reading its status so macOS does not prompt to download models that are already installed. Local Whisper setup can download the pinned `base.en` model from Hugging Face. Once assets are installed, local recognition does not require an internet connection. A local server remains a separate process responsible for the data it receives.

The default Whisper endpoint is `http://127.0.0.1:8080/inference`. The default correction endpoint is `http://localhost:11434/v1/chat/completions`. DevType accepts loopback hosts only, rejects URL credentials and redirects, and bounds responses. Correction routing supports Ollama-native and OpenAI-compatible endpoints; a configured URL is not proof that a model is loaded.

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

A session that detects silence automatically terminates after 2.5 s for wired microphones and 6.0 s for Bluetooth/AirPlay devices, preventing endless recording into a dead input. DevType enables Apple Voice Processing IO on the capture `AVAudioEngine` for real-time acoustic echo cancellation and plays start/finish feedback cues through an attached `AVAudioPlayerNode` in the same audio graph so system audio and cues are attenuated before reaching the recorder. Switching or disconnecting your microphone or output device mid-dictation automatically drains pending cues, resets the engine, and migrates capture to the new default route into the same recording (retrying transient Core Audio -10868 errors and accommodating up to two device migrations per session). If Voice Processing IO is unsupported or fails to start on the active hardware, DevType falls back cleanly to standard `AVAudioEngine` capture.

> **Bluetooth headsets:** Enabling Apple Voice Processing IO while a Bluetooth headset is active can cause macOS to negotiate bidirectional Hands-Free Profile (HFP), which temporarily lowers playback audio quality for other apps while dictation is recording. DevType restores normal audio routing when dictation stops and falls back to standard capture if Voice Processing IO cannot start.

## Correction and vocabulary

The correction pipeline supports filler cleanup, self-correction handling, custom vocabulary, and Natural, Email, Chat, Code, or Verbatim styling. Use vocabulary entries for names or identifiers that recognition repeatedly misses. Model output can still change meaning; review dictated text, especially names, numbers, and code.

Local AI captures the correction provider plan at session start. Apple Foundation Models can fall back through the configured local correction routes; deterministic cleanup remains a bounded fallback. Optional **proofread before insert** uses the on-device proofreading path on supported macOS versions. Verbatim mode bypasses model cleanup.

## Recordings and recovery

Audio is journaled to `capture.caf` inside a per-session folder at:

```text
~/Library/Application Support/DevType/VoiceSessions/
```

These local records can contain your voice and transcript. They support recovery when recording, transcription, or delivery is interrupted; local processing does not mean nothing is saved. Use the application's voice history/recovery controls to inspect saved sessions.

The session coordinator owns capture, recognition, correction, and delivery. Generation checks reject retired work; a watchdog bounds the overall session. Recovery writes use atomic replacement and size limits. A transcript existing on disk does not prove it reached the target app. The resampler flushes its withholding tail upon stop, ensuring short clips upload complete data rather than empty FLAC files. Terminal records and activity history safely skip unreadable entries rather than discarding historical records.

Detailed voice tracing is **off by default** and can include dictated text when enabled. Review local recordings and traces before sharing them. Ordinary diagnostic summaries use bounded, redacted outcomes; do not attach your entire application-support folder to a bug report.

## Troubleshooting

- **Not ready:** read the selected engine's reason in Voice preferences. Resolve its permission, asset, model, or endpoint requirement before recording again.
- **Specific capture failures:** DevType diagnoses capture issues distinctly: refused buffers, full rings, disconnected microphones, and audio device stalls each emit targeted diagnostics rather than a generic "No speech detected" message. "No audio was captured" is kept strictly for stops before the first buffer arrives.
- **Bluetooth playback quality during dictation:** Voice Processing IO can switch Bluetooth headsets into bidirectional HFP mode while recording to enable echo cancellation. Playback quality returns to normal when dictation ends.
- **No microphone:** check the selected input device and Microphone grant; reconnecting headphones can change the active input or output route.
- **Local server unavailable:** start the configured server and confirm its model is loaded. Readiness of the server and installation of its model are separate checks.
- **Cloud refuses before capture:** both the API key and the explicit cloud-audio consent must be present. Choosing Gemini alone grants neither.
- **Words did not arrive:** inspect the target, delivery outcome, and saved session before retrying. Refocus the intended field; avoid replaying an ambiguous paste.

See [Architecture](ARCHITECTURE.md) for lifecycle details and [Support](../SUPPORT.md) for reporting an issue. The workflow draws inspiration from [Google Gemini Jot](https://github.com/google-gemini/jot-gemini-transcribe-macOS).
