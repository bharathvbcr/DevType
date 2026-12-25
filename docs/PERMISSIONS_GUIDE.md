# macOS Permissions & TCC Setup Guide

[All documentation](README.md) · [Support](../SUPPORT.md)

To provide in-process text expansion, trigger-swallowing, and Smart Voice Dictation across macOS, **DevType** requires specific system permissions governed by Apple's Transparency, Consent, and Control (TCC) subsystem.

This guide explains why each permission is needed, how to grant and maintain them, and how to troubleshoot permission issues.

---

## 🔐 Permission Capability Matrix

```mermaid
flowchart TD
    Launch([App Launch]) --> InputGranted{"Input Monitoring granted?<br/>CGPreflightListenEventAccess()"}

    InputGranted -- No --> WizardInput["Setup: Request, or<br/>Privacy & Security -> Input Monitoring"]
    WizardInput --> RestartNotice["Relaunch DevType if macOS<br/>offers 'Quit & Reopen'"]
    RestartNotice --> InputGranted

    InputGranted -- Yes --> AXGranted{"Accessibility granted?<br/>AXIsProcessTrustedWithOptions()"}
    AXGranted -- No --> WizardAX["Setup: Request, or<br/>Privacy & Security -> Accessibility"]
    WizardAX --> AXGranted

    AXGranted -- Yes --> CoreReady([Text Expansion Ready])
    CoreReady -. "Recommended" .-> PostEvents["Setup: Request Post Events<br/>(no System Settings list)"]

    CoreReady -. "You start dictation (⌘⌥V)" .-> MicStatus{"Microphone status?"}
    MicStatus -- Not asked yet --> PromptMic["macOS asks once:<br/>microphone access"]
    PromptMic -- Allow --> EngineCheck{"Selected engine"}
    PromptMic -- "Don't Allow" --> MicSettings["macOS does not ask again.<br/>Turn DevType on in<br/>Privacy & Security -> Microphone"]
    MicStatus -- Denied --> MicSettings
    MicSettings -. "Turned on" .-> EngineCheck
    MicStatus -- Restricted --> Managed["Set by an administrator or<br/>Screen Time; DevType cannot change it"]
    MicStatus -- Granted --> EngineCheck

    EngineCheck -- Apple Speech / Local AI --> SpeechStatus{"Speech Recognition status?"}
    SpeechStatus -- Not asked yet --> PromptSpeech["macOS asks once:<br/>speech recognition"]
    PromptSpeech -- Allow --> VoiceReady([Voice Dictation Ready])
    PromptSpeech -- "Don't Allow" --> SpeechSettings["macOS does not ask again.<br/>Turn DevType on in<br/>Privacy & Security -> Speech Recognition"]
    SpeechStatus -- Denied --> SpeechSettings
    SpeechSettings -. "Turned on" .-> VoiceReady
    SpeechStatus -- Restricted --> Managed
    SpeechStatus -- Granted --> VoiceReady

    EngineCheck -- Local Whisper / Gemini --> VoiceReady
```

| Permission | TCC Identifier | API Preflight Function | Why DevType Needs It |
|---|---|---|---|
| **Input Monitoring** | `kTCCServiceListenEvent` | `CGPreflightListenEventAccess()` | **Required** to intercept typed keystrokes and swallow trigger abbreviations before they render on screen. |
| **Accessibility** | `kTCCServiceAccessibility` | `AXIsProcessTrustedWithOptions()` | **Required** to perform atomic text range replacement directly inside focused text fields via macOS Accessibility APIs (`AXUIElement`). |
| **Post Events** | `kTCCServicePostEvent` | `CGPreflightPostEventAccess()` | **Recommended** to synthesize backspaces (`kVK_Delete`), `⌘V` paste events, and arrow navigation. Without it, terminal paste and cursor placement inside a snippet stay off; everything else works. System Settings has no list for it. |
| **Microphone** | `kTCCServiceMicrophone` | `AVCaptureDevice.authorizationStatus(for: .audio)` | **Required for Voice Dictation** to capture audio via 16kHz PCM streaming. With Apple Speech, Local AI, or Local Whisper selected, no audio leaves your Mac; the opt-in Gemini cloud engine uploads audio only after you supply your own API key and separately grant cloud-audio consent. |
| **Speech Recognition** | `kTCCServiceSpeechRecognition` | `SFSpeechRecognizer.authorizationStatus()` | **Required** when Apple Speech supplies the final transcript. For Gemini or Local Whisper it is optional and used only for the live preview, which both "While you speak" modes other than *Show nothing, insert at the end* rely on. |

The capabilities are deliberately partitioned:
- Core text expansion requires **Input Monitoring + Accessibility** together.
- Post Events powers terminal paste and cursor placement. Setup can be finished without it.
- Voice Dictation requires **Microphone** permission on-demand when push-to-talk (`⌘⌥V`) is activated, with prompt dialogs governed by `NSMicrophoneUsageDescription` in `Info.plist`.
- Apple Speech and Local AI request **Speech Recognition** before recording because they use Apple Speech for the final transcript. Gemini and Local Whisper continue without that grant unless a "While you speak" mode that shows a live preview is selected.
- Selecting Gemini is not permission to upload audio: DevType also requires a separate, explicit cloud-audio consent in Preferences before capture can start.
- DevType does not need Automation, Full Disk Access, Screen Recording, or Notifications.

---

## 🛠️ Step-by-Step Setup in macOS

When you first launch DevType, **Setup** opens automatically (Welcome → Input Monitoring → Accessibility + Post Events → Done). Welcome appears only when there is something to fix first, such as a copy running outside the Applications folder.

Afterwards, everything on this page is in **Preferences** (`⌘,`) → **Permissions**. It lists each permission with its current state and the one action that can change it, plus **Open at Login**. The status pill in Preferences opens the same place. To see Setup again, choose **Setup Wizard…** there.

### 1. Enable Input Monitoring
1. In Setup or **Preferences** → **Permissions**, click **Request**, then allow the macOS prompt.
2. If no prompt appears, open **System Settings** → **Privacy & Security** → **Input Monitoring** and turn **DevType** on.
3. If macOS offers "Quit & Reopen", accept it so DevType can start listening for triggers.

### 2. Enable Accessibility and Post Events
1. Click **Request** next to **Accessibility**, then turn **DevType** on in **System Settings** → **Privacy & Security** → **Accessibility**. macOS may ask for your password or Touch ID.
2. If DevType is not listed, click the **`+`** button and select `/Applications/DevType.app`.
3. Click **Request** next to **Post Events**. It has no list of its own in System Settings, so the request inside DevType is the only way to grant it. It is recommended, not required.

### 3. Enable Microphone (for Smart Dictation)
1. Click **Request** next to **Microphone** in **Preferences** (`⌘,`) → **Permissions**, in **Preferences** → **Voice**, or on the last step of Setup. Starting Smart Dictation with `⌘⌥V` also asks.
2. When the macOS system modal appears (*"DevType would like to access the microphone"*), click **Allow**.
3. macOS asks only once. If you clicked **Don't Allow**, turn DevType on in **System Settings** → **Privacy & Security** → **Microphone**. DevType then shows **Open Settings** instead of **Request**.

### 4. Enable Speech Recognition (for Apple Speech or Local AI)
1. Click **Request** next to **Speech Recognition** in the same places, or select **Apple Speech** or **Local AI** in **Preferences** → **Voice** and start Smart Dictation.
2. When macOS asks whether DevType may use Speech Recognition, click **Allow**.
3. As with the microphone, macOS asks only once. After that, change it in **System Settings** → **Privacy & Security** → **Speech Recognition**.
4. Gemini and Local Whisper need this grant only when a "While you speak" mode that shows a live preview is selected.

If a voice permission is shown as restricted, an administrator or Screen Time decides, and neither DevType nor you can change it here.

### 5. Open DevType at Login (optional)
1. Turn on **Open DevType at login** on the last step of Setup, or use **Open at Login** in **Preferences** → **Permissions**.
2. If DevType says it is waiting for approval, click **Open Login Items** and turn DevType on in **System Settings** → **General** → **Login Items**.

DevType never turns this on by itself. It is available only when DevType runs from the Applications folder.

### 6. Text size and spoken feedback (optional)
The first step of Setup lets you change DevType's text size. Later steps link to **Text size, contrast and speech…**, which opens **Preferences** → **Accessibility**.

---

## 💻 Local Development & Code Signing

macOS TCC binds permission grants directly to an application's **Code Signing Designated Requirement (DR)** and bundle identifier (`com.devtype.app`).

If you compile DevType locally using ad-hoc signing (`-`), Xcode or SwiftPM generates a new ephemeral ad-hoc signature on every build, which can cause macOS to invalidate prior TCC permissions.

### Which identity gets used

`./Scripts/package-app.sh` does not hardcode an identity. `./Scripts/signing-identity.sh` resolves one, best first, and you can run it yourself to see the answer:

| Order | Identity | Notes |
|---|---|---|
| 1 | `Developer ID Application: …` | Paid Apple Developer Program. The only identity that can be notarized for distribution. |
| 2 | `Apple Development: …` | **A free Apple ID is enough.** Preferred for everyday development. |
| 3 | `DevType Local Signing` | Self-signed fallback from `./Scripts/make-signing-cert.sh`. |
| 4 | ad-hoc (`-`) | Last resort. Changed code can invalidate prior grants. |

A stable designated requirement supports permission continuity across rebuilds; verify the installed copy and live TCC state after an identity change. Set `DEVTYPE_SIGN_IDENTITY` to override the choice, or to `-` to force ad-hoc.

`./Scripts/install-app.sh` does not follow this order when DevType is already installed. It keeps the installed copy's certificate, because macOS ties each permission to it, and it refuses to install a build that would lose your permissions. To change certificates on purpose, for example from Apple Development to Developer ID, run the command below and grant permissions again afterwards:

```bash
DEVTYPE_ALLOW_PERMISSION_RESET=1 ./Scripts/install-app.sh release
```

### Preferred: an Apple Development certificate (free Apple ID)

In Xcode, go to **Settings → Accounts**, add your Apple ID, then **Manage Certificates → + → Apple Development**. Confirm it landed:

```bash
security find-identity -v -p codesigning
```

### Self-signed fallback: `DevType Local Signing`

If you do not have Xcode or an Apple ID configured, create a stable local self-signed certificate:

```bash
./Scripts/make-signing-cert.sh
```

---

## 🔍 Diagnostics & Permission Recovery

If text expansion or dictation stops working:

1. Open **Preferences** (`⌘,`) → **Permissions**, or click the status pill in Preferences. Anything missing is shown there with the action that fixes it.
2. For guided help, choose **Status Menu** → **Troubleshooting** → **Permission Recovery…** (`⇧⌘P`).
   If expansion is paused, Permission Recovery says so and shows **Resume**.
3. For detailed code identity and permission states, choose **Status Menu** → **Troubleshooting** → **Diagnostics…** (`⇧⌘D`).

### A switch is on in System Settings, but DevType says the permission is missing

macOS saved the permission for an older copy of DevType. **Request** shows no prompt in this case, because macOS already has an answer. Clear the old entry:

1. Open **Permission Recovery…** (`⇧⌘P`) and click **Reset Permissions…**. If you do not see the button, click **More troubleshooting** first. Setup shows the same button when you come back from System Settings and the permission is still off.
2. Confirm. DevType clears only its own entries, and only for the permissions that are missing. If both core permissions look allowed but DevType cannot listen, it clears Input Monitoring and Accessibility. It never resets Microphone or Speech Recognition.
3. DevType relaunches. Click **Request** for each permission again.

If the reset fails, DevType names the permission. Open its list in **System Settings** → **Privacy & Security**, select DevType, remove it with the minus button, and click **Request** again.

You can also do it in Terminal. Quit DevType, then run the lines you need. Always include `com.devtype.app`: without it, the command resets that permission for every app on your Mac.

```bash
tccutil reset ListenEvent com.devtype.app        # Input Monitoring
tccutil reset Accessibility com.devtype.app
tccutil reset PostEvent com.devtype.app          # Post Events
tccutil reset Microphone com.devtype.app
tccutil reset SpeechRecognition com.devtype.app
```

### From a source checkout

Developers can reset all five at once. The script quits DevType first and exits non-zero if any reset fails:

```bash
./Scripts/reset-tcc.sh
```
