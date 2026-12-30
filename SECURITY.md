# Security & Privacy Policy

DevType is engineered from the ground up as a **privacy-first, local-by-default** application. Because DevType operates as a system-wide text expansion utility with accessibility and input monitoring permissions, we treat user security, privacy, and data isolation with the highest priority.

Core trigger matching and deterministic text processing run locally. Optional cloud dictation, update checks, model downloads, URL snippet subscriptions, and user-selected synced folders have different data paths. The table below describes these boundaries; local processing does not mean no data is retained on disk.

---

## 🔒 Security Principles & Guarantees

### 1. On-Device by Default & Zero Telemetry
- DevType contains **zero** cloud telemetry, analytics trackers, or network reporting endpoints. Nothing about your usage is ever reported anywhere.
- AI transformations run on this Mac: Apple Foundation Models on supported macOS versions, plus deterministic offline transformations (e.g. Remove Markdown). Neither reaches the network.
- Speech dictation is local-first — Apple Speech, Local AI, and Local Whisper all keep audio on this Mac.
- DevType does not upload its trigger-matching buffer or usage telemetry. Text deliberately included in a snippet, recording, export, trace, or synced file follows that feature’s data path.
- Your snippet database stays on this Mac unless you move it (see below).

#### Where data *can* leave this Mac

Optional application data and asset paths:

| Path | Default | What is sent, and to whom |
|---|---|---|
| **Gemini dictation** | Off | Your recorded audio and steering text go to Google (`generativelanguage.googleapis.com`). Requires selecting the Gemini engine, supplying your own API key, **and** granting a separate explicit cloud-audio consent — selecting the engine and saving a key are not by themselves consent. |
| **Cloud AI text transforms** | Off | When you explicitly select **Cloud Provider** in **Preferences → AI**, store your own API key in macOS Keychain, **and** enable the separate cloud text upload consent toggle, selected text and transform instructions are sent directly over HTTPS to your chosen provider (`api.openai.com`, `api.anthropic.com`, `generativelanguage.googleapis.com`, or `openrouter.ai`) with no middleman proxy, cookies, redirects, or disk caching. Revoking the consent toggle stops uploads immediately without deleting your saved Keychain key; Secure Event Input, concealed pasteboard payloads, and muted apps remain refused. |
| **Update check** | On (opt-out) | An unauthenticated request to GitHub Releases with zero telemetry, device identifiers, or usage data. Automatic checks run at most once every 24 hours (disable in **Preferences → General**); a manual check runs when you ask it to. DevType never installs updates without your confirmation. When you choose to install an update in-app, DevType downloads the release DMG, verifies its SHA-256 digest and Apple notarization, backs up your current app for rollback, and stages the replacement in place. |
| **Model and speech-asset setup** | User-initiated | Whisper model downloads contact Hugging Face; Apple speech assets are installed through system services. Download requests expose ordinary connection metadata to their providers, and are separate from local inference. |
| **URL snippet subscriptions** | Off | When you add an HTTPS address in **Preferences → Snippets → URL Subscriptions**, or confirm a `devtype://subscribe` link, DevType downloads a read-only snippet pack from that server and then contacts it again automatically on the schedule you choose (daily by default). Overdue refreshes run shortly after launch or wake, and a failed refresh is retried about an hour later until it succeeds. Disable the subscription, choose **Manual Only**, or unsubscribe to stop automatic requests. The server (and any HTTPS address it redirects to) sees the requested address, your IP address, the request time, a static `DevType` user agent, and the version markers (`ETag` / `Last-Modified`) it sent earlier; no cookies, credentials, snippet text, or usage data are sent. Whoever controls that address controls the snippet text the pack delivers, so subscribe only to sources you trust. Secrets, images, and rich-text attachments in a pack are dropped, and its shell or script macros do not run unless you enable script macros and approve that snippet’s exact commands on this Mac. |
| **Synced snippet library** | Off | If you point your library at a folder your sync client watches (iCloud Drive, Dropbox, and similar), that provider handles your snippet text, metadata, and attached images like any other file in that folder. DevType does not sync anything on its own; this is entirely a consequence of where you put the file. |

#### Local network services

Local Whisper transcribes inside DevType: once its model is downloaded, audio is not sent over any connection. The Local AI correction service and the optional Local Neural TTS adapter use loopback networking and can work without the internet once configured. They are ordinary HTTP requests to a server on this machine — `127.0.0.1:8880` for Local Neural TTS, `localhost:11434` for correction by default — so your transcript text and spoken snippet text cross a loopback socket in plaintext to whatever process is listening on that port.

DevType restricts these requests to loopback addresses, refuses URL credentials and redirects, ignores system proxies, and bounds every response in memory (with zero disk persistence for TTS audio). It cannot verify *which* process answers: a program running under a different account on this Mac that claims an unused configured port before your real server does would receive what is sent there. If you enable a local engine, treat the port you configure as trusted. `SecretModel` records, `SnippetModel` items with `isSecret == true`, and active Secure Event Input states are refused before any loopback TTS request is built.

#### Lappi: optional local agent and caller records

When on-device palette routing runs and **Also ask Lappi which tool fits** is on (Preferences → AI, default off), DevType also sends the palette query to a local Lappi agent over a Unix-domain socket on this Mac: `LAPPI_SOCKET` when set, otherwise `$HOME/Library/Caches/qd/qd.sock`. It is not a network connection. The request carries the query text (base64 in `context_b64`) together with a task name and a random record ID; the exchange is one request line and one reply line under a single 300 ms deadline, and there is no fallback if no socket exists. The reply can only annotate the routed palette row as agreeing or differing with DevType's choice: it never inserts text and never runs anything. As with the loopback services above, DevType cannot verify which process owns that socket path, so whatever listens there receives the palette query. Nothing is asked while Secure Event Input is on or a secure field is focused.

### Local records

Voice recovery can retain audio and transcripts under `VoiceSessions` in the application-support directory. Opt-in voice tracing can include dictated text. Snippet text and secret metadata are also persisted locally; secret values are held separately in encrypted storage. Review any exported or manually shared files. See [Voice dictation](docs/VOICE_DICTATION.md#recordings-and-recovery).

**Lappi caller records (opt-in).** If **Keep local routing records for Lappi** is on (default off) and the environment variable `LAPPI_COLLECT` is not `0`, DevType appends JSON lines to `~/Library/Application Support/Lappi/heldout/caller-records/devtype/<YYYY-MM-DD>.jsonl` (UTC day files). Each routing attempt writes a decision line (record ID, timestamp, app version, the query's character count and a redacted shape rather than its text, the tool and engine chosen, and the Lappi reading) and, when you pick or cancel, an outcome line (`routed`, `command`, `snippet` or `cancel`). Nothing is written while Secure Event Input is on or a secure field is focused. The query text itself is never stored. The files are created owner-only (`0600`, directories `0700`), never leave this Mac, and are marked not admitted for training. The writer stops recording when a line exceeds 64 KiB, a day file reaches 32 MiB, or the store reaches 256 MiB, until you clear the folder. To opt out, leave the setting off or launch with `LAPPI_COLLECT=0`; to remove existing records, delete that folder. Asking Lappi and recording are independent switches.

### 2. Keystroke Protection & Fail-Closed Safety
- **Volatile Ring Buffer**: Intercepted keystrokes are temporarily held in an in-memory ring buffer solely for abbreviation prefix matching. Keystrokes are never logged, written to disk, or retained.
- **Secure Text Fields**: Whenever a password field (`NSSecureTextField`) is active or macOS `IsSecureEventInputEnabled()` is true, DevType immediately pauses event tapping and prefix matching.
- **Read Aloud (speech synthesis)**: Read Aloud enforces separate **local** and **external** admission boundaries, both gated against active macOS Secure Event Input (`IsSecureEventInputEnabled()`), empty utterances, and the 32 KiB UTF-8 byte ceiling:
  - **Local playback** (Voice Preferences previews, Snippet Editor auditions, Snippet Manager playback, and Command Palette snippet playback): refuses `SecretModel` records, secret snippets (`isSecret == true`), image snippets, and active macOS Secure Event Input without querying Accessibility focus, so local playback continues to work when Accessibility permission is not granted.
  - **External Speak Selection**: always refuses concealed pasteboard payloads (`org.nspasteboard.ConcealedType`) and active macOS Secure Event Input. For live Accessibility captures (`source == .live`), it additionally checks the captured element (or the live focused element when none was captured), verifies Accessibility trust (reporting revoked Accessibility permission separately from Secure Event Input) and fails closed when no focused element can be read or the focused element is a secure field by role or subrole (`AXSecureTextField` or `AXSecureTextArea`). For brokered `.clipboard` fallback captures (used in non-AX applications) and `.cached` captures, Accessibility focus queries are skipped while concealed-marker and Secure Event Input checks remain mandatory. Speak Selection runs admission off the main thread, discards superseded requests, records only content-free admission provenance labels, and re-validates inside `SpeechSynthesisCoordinator` before any audio plays.
- **App Muting**: Users can specify sensitive applications (e.g. password managers, financial software, terminal sessions) where DevType is completely deactivated.

### 3. Secrets Architecture
For sensitive text (e.g. passwords, API tokens), DevType provides an independent **Secrets** manager:
- Encrypted at rest using **AES-GCM** with a 256-bit key stored securely in the macOS login Keychain.
- An app-level **Touch ID/login password** gate uses `LocalAuthentication`, enabled by default where available and controlled by the existing user preference.
- `SecretModel` has no trigger or value field. Metadata occupies its own `secrets` collection in library schema 3; values are absent from library JSON, snippet exports, and diagnostic logs. Legacy UUIDs are preserved without accessing stored values during metadata migration.
- The Secrets manager reuses the existing authentication and clipboard owners. Storage repair remains the explicit Preferences → Advanced → Repair Secret Storage action; an unreadable master key is never replaced during metadata migration.
- Secret reads revalidate the selected metadata against the current library on disk. Disabled, deleted, edited, or unverifiable selections are refused, including changes made while authentication is pending.
- Complete value-edit transactions share archive exclusion. Failed and partial writes are compensated conditionally; orphan deletion rechecks current references under that exclusion and reports deferred cleanup explicitly.
- Clipboard writes carry concealed, transient, and auto-generated markers to request exclusion from compatible clipboard managers. A 90-second timer clears only the write DevType still owns; these markers cannot force another application to honor them.

For full architectural details, see [SECRETS.md](SECRETS.md).

### 4. TCC Permissions & Code Identity
DevType strictly requests only the macOS permissions required for core expansion and voice features:
- `Input Monitoring` (`ListenEvent`): Required to intercept and swallow typed trigger keystrokes.
- `Accessibility` (`AXIsProcessTrusted`): Required for atomic range replacement via macOS Accessibility APIs.
- `Post Events` (`PostEvent`): Used for fallback keystroke injection.
- `Microphone` (`AVCaptureDevice`): On-demand permission required exclusively for Smart Voice Dictation (`⌘⌥V`).
- `Speech Recognition` (`SFSpeechRecognizer`): On-demand permission used for on-device Apple Speech transcription.

Official tagged releases published from GitHub Actions are signed with a `Developer ID Application` certificate, notarized and stapled by Apple, and published with GitHub SLSA build provenance attestations. That gives macOS Gatekeeper approval without security overrides and preserves a stable designated requirement and `teamid:` Keychain partition across upgrades. Local developer builds continue to select the best available local signing identity (preferring Developer ID, then Apple Development, then a local certificate). The installer compares designated requirements and handles a changed identity separately from a normal version update.

To verify a downloaded release DMG before opening it:

```sh
spctl --assess --type open --context context:primary-signature --verbose=2 DevType-<version>.dmg
gh attestation verify DevType-<version>.dmg --repo bharathvbcr/DevType
```

---

## 🛡️ Supported Versions

We provide security updates and patches for the following versions of DevType:

| Version | Supported |
|---|:---:|
| Current Release (Latest) | ✅ Yes |
| Previous Minor Versions | ⚠️ Best effort / critical fixes only |
| Pre-release / Betas | ❌ Please update to latest |

---

## 🚨 Reporting a Vulnerability

If you discover a security vulnerability or privacy concern in DevType, please report it responsibly:

1. **Do NOT open a public GitHub issue.**
2. Report the vulnerability privately via GitHub's **Private Vulnerability Reporting** feature on the repository:
   - Navigate to the **Security** tab of the DevType repository.
   - Click on **Advisories** → **Report a vulnerability**.
3. Alternatively, contact the repository maintainers directly through GitHub profiles or project security contacts.

### What to Include in Your Report
To help us triage and resolve the issue quickly, please provide:
- A clear description of the vulnerability and its potential impact.
- Step-by-step reproduction instructions or a proof-of-concept.
- Affected macOS versions and DevType release versions.
- Any suggested mitigations or patches (if available).

### Response Timeline
- **Initial Acknowledgment**: Within 48 hours.
- **Triage & Assessment**: Within 5 business days.
- **Resolution & Release**: A fix will be developed, tested, and published as a high-priority patch.

We appreciate the security community's efforts in keeping open-source software safe and private for everyone.
