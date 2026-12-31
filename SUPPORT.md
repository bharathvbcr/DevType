# Support & Community Guide

Welcome to the DevType support guide. Whether you are encountering an issue, have an idea for a feature, or want to learn how to get the most out of DevType, we are here to help!

---

## 📚 Documentation & Self-Help

Before submitting an issue, please check our documentation resources:

- **[User Guide](docs/USER_GUIDE.md)**: Complete guide to using DevType, creating snippets, using AI features, Smart Dictation, and managing shortcuts. The [command line](docs/USER_GUIDE.md#12-command-line-devtype-cli) is a source-checkout tool. The installed app does not include it.
- **[Voice Dictation Guide](docs/VOICE_DICTATION.md)**: Details on Smart Voice Dictation, speech engines, and thought-revision processing.
- **[Macro Reference](docs/MACRO_REFERENCE.md)**: Syntax reference for Mustache tags (`{{date}}`, `{{calc}}`, `{{clipboard}}`) and TextExpander tokens (`%filltext%`, `%|`, `%date%`).
- **[Permissions Guide](docs/PERMISSIONS_GUIDE.md)**: Resolving macOS Input Monitoring and Accessibility permission issues.
- **[Secrets Guide](SECRETS.md)**: Independent secret management, authentication, encrypted storage, and clipboard limits.
- **[Architecture & Internals](docs/ARCHITECTURE.md)**: Deep dive into the internal engineering of DevType.

---

## ❓ Frequently Asked Questions (FAQ)

### 1. Snippets are not expanding when I type. What should I do?
1. Press **`⌘⇧P`** (or choose **Permission Recovery** from the menu bar) to see the live status of Accessibility and Input Monitoring with one-click fixes.
2. Check the menu-bar status. A pause indicator means expansion is paused. A key with **Copy Secret** means macOS Secure Input is active: click it to open Search Secrets, choose a saved secret, then paste with `⌘V` in the password field. Right-click or Control-click the button for the full menu. Typed triggers stay paused there.
3. Ensure the active application is not in your **Muted Apps** list.
4. Try typing in standard macOS applications like TextEdit or Notes to verify system-level expansion.
5. Check **Last inject** in the diagnostic report (**Diagnostics**, `⇧⌘D`). An **Erase precondition failed** message means the replacement reached its safety check; resetting permissions does not address the reported text/cursor disagreement. When the menu shows **⚠**, it is on Diagnostics, not Permission Recovery.
6. If the report says **input or target application changed**, place the cursor in the intended field and retype the trigger. DevType cancels instead of erasing or replaying a key into a changed target.
7. If the trigger is erased and then typed back (`failedSilent` / `restoring trigger`) in Cursor, VS Code, Antigravity, or another Chromium app, open **Diagnostics**. A permission failure is not the cause when Listen, Accessibility, and Post Events are granted. Chromium/Electron delivery does not require a stable accessibility caret range after the erase; if paste still fails, the log names the refusal (target field/app changed, clipboard ownership lost, Post Events, Secure Input, or Cmd+V not posted).
8. If the diagnostic report identifies a permission failure, follow the [Permissions Guide](docs/PERMISSIONS_GUIDE.md). For an erase refusal, include the target app and the diagnostic report with the bug report. `expectedTextInScan` records whether the trigger was found; `scan=caretWindow` means only part of a large field was searched.
9. In Safari or complex web apps where DOM nodes dynamically re-render, DevType verifies control identity (`ControlIdentity`) across node replacements. If you type during an expansion, typing surrenders the hold cleanly and restores your swallowed terminator; a click surrenders the hold without typing the terminator at the new caret location.

### 2. How do I trigger On-Device AI text transforms?
Select any text in any macOS app and press **`⌘⌥A`** (Command + Option + A). You can also type assigned trigger abbreviations (e.g. `:fix`, `:rw`) when configured in **Preferences → AI**. Note that on-device Apple Foundation Models require macOS 26+, a compatible Mac, Apple Intelligence enabled, and an available system model, while **Remove Markdown** runs offline locally on all supported macOS versions (macOS 14+).

**AI says macOS paused on-device AI.** The system deferred the model request because the Mac is under heavy load, usually low memory. Quit apps you are not using and run the action again. This is not a prompt or model-capability problem, and no setting needs changing. If it recurs with plenty of free memory, include the **On-device AI** section of **Diagnostics** (`⇧⌘D`) in a bug report; it lists failure labels and counts only, never your text.

**The AI preview is blank or says another transform is running.** Use a build that includes the [1.2.0 fixes](docs/releases/v1.2.0.md). Earlier builds drew nothing in the preview or refused a replacement request while the previous one was still generating. Newer builds cancel the earlier request and run the new one.

### 3. How do I use Smart Voice Dictation?
Press or hold **`⌘⌥V`** to activate push-to-talk or toggle dictation. You can configure your speech recognition engine (Apple Speech, Local AI, Local Whisper, or Gemini) and custom vocabulary under **Preferences → Voice**.

If dictation stops or fails to capture audio, check the diagnostic message: DevType distinguishes between refused buffer sizes, full rings, stalled devices, disconnected mics, and silence auto-stop (which pauses recording after 2.5 s of silence for wired mics or 6.0 s for Bluetooth/AirPlay). "No audio was captured" indicates recording stopped before audio arrived, while "No speech detected" means audio was heard but held no intelligible words.

### 4. How do I migrate or export my snippet library?
Open **Preferences → Snippets** (or use the Snippet Manager / Command Palette) and choose **Import Snippets…** to import from **TextExpander** (`.textexpandersettings` / `.textexpanderbackup`), **Espanso** (config folder or match YAML), **Typinator** (`Sets` folder, `.tyset`, or `.typinator`), **aText** (data folder or `.atext` backup), **DevType Package** (`.devtype` or `.devtype.zip`), **DevType Archive** (`.devtypelib`), **DevType JSON**, **Raycast JSON**, **CSV**, **Alfred**, or **macOS Text Replacements** (a `.plist` export or the live list). Selecting several files imports **Multiple Sources** in one review. Your library can be exported as **DevType Package** (`.devtype`), **DevType Package Archive** (`.devtype.zip`), **DevType Archive** (`.devtypelib`), **DevType JSON**, **Espanso YAML**, **Espanso Folder**, **TextExpander** (`.textexpander`), **Raycast JSON**, **Alfred** (`.alfredsnippets`), **CSV**, **TSV**, or **macOS Text Replacements** (`.plist`) via **Export…** in **Preferences → Snippets**; secret records and values are excluded, except that full-library `.devtype` and `.devtype.zip` exports include the encrypted `secrets.syncvault` by default, with a notice (untick the save-panel checkbox to omit it).

### 5. Can I drive DevType from the terminal?
The installed app and the disk image do not include a command. From a source checkout, `./Scripts/devtype` runs `devtype-cli`, which reads and writes the same snippet library. It lists secret names and will not show or change a secret value. See [Command line](docs/USER_GUIDE.md#12-command-line-devtype-cli).

---

## 🐛 Reporting Bugs

If you find a bug:
1. Search existing [GitHub Issues](https://github.com/bharathvbcr/DevType/issues) to see if it has already been reported.
2. If not, open a new issue using our [Bug Report Form](.github/ISSUE_TEMPLATE/bug_report.yml).
3. Include your macOS version, DevType version, the application where the bug occurred, and reproduction steps.

---

## 💡 Requesting Features

Have an idea to make DevType better?
1. Check existing issues or discussions to see if a similar request exists.
2. Open a feature request using our [Feature Request Form](.github/ISSUE_TEMPLATE/feature_request.yml).
3. Explain your use case, the proposed behavior, and why it benefits users.

---

## 💬 Community Discussions & Questions

For open-ended discussions, sharing snippet libraries, or general questions:
- Use [GitHub Discussions](https://github.com/bharathvbcr/DevType/discussions) on the repository.
- Join conversations on best practices, macro formulas, and workflow optimizations.

---

## 🔒 Security Vulnerabilities

For security-sensitive issues or vulnerability reports, please follow our [Security Policy](SECURITY.md) and do not post sensitive details in public issues.
