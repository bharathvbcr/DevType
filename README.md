<p align="center"><img src="docs/assets/devtype_logo.png" width="96" height="96" alt="DevType app icon"></p>

# DevType

**Less typing. More of your own words.**

A native macOS menu bar app for reusable snippets, voice dictation, on-device writing tools, and deliberately copied secrets. Built with Swift and AppKit. Free and open source under the MIT license.

[Download for macOS](https://github.com/bharathvbcr/DevType/releases/latest) · [User guide](docs/USER_GUIDE.md) · [Documentation](docs/README.md) · [Release notes](docs/releases/)

![DevType snippet library](docs/assets/screenshots/snippet-library.png)

## What you can do

- **Expand a few characters into the text you reuse.** Organize text, image, template, and AI-action snippets into groups. Import TextExpander bundles or Espanso YAML; export to JSON, YAML, an Espanso folder, or CSV.
- **Find it with `⌘/`.** Search snippets, calculate, insert dates, change case, format JSON, generate UUIDs, or run a custom AI instruction. Structured queries such as `group:"Client Work" -tag:draft` narrow your library.
- **Work on selected text with `⌘⌥A`.** Proofread, rewrite, condense, translate, and use code-oriented actions through Apple Foundation Models. Remove Markdown and other deterministic text operations also work without an AI model.
- **Dictate with `⌘⌥V`.** Choose Apple Speech, Local AI, Local Whisper, or optional Gemini cloud transcription. Type progressively, preview in the floating bubble, or insert at the end.
- **Keep secrets separate.** Add passwords in **Copy Secret → Manage Secrets…**, then deliberately copy and paste. Secrets have no typed trigger. Values live in encrypted storage, separate from snippet exports.
- **Control where expansion happens.** Mute apps, pause during secure input, rebind global shortcuts, and choose whether Backspace reverses a recent expansion.

## Start here

1. **Install via Homebrew Cask** (recommended for CLI upgrades):

   ```sh
   brew tap bharathvbcr/devtype https://github.com/bharathvbcr/DevType
   brew install --cask devtype
   ```

   Upgrade later with `brew upgrade --cask devtype`, which fetches the SHA-256 verified DMG automatically.
2. **Or download directly from GitHub Releases**: download `DevType-<version>.dmg` (and its companion `DevType-<version>.dmg.sha256` checksum file) from [GitHub Releases](https://github.com/bharathvbcr/DevType/releases/latest), move **DevType.app** to **Applications**, and open it.
   - To verify a manual download before opening the disk image, place both files in the same directory and run:

     ```sh
     shasum -a 256 -c DevType-<version>.dmg.sha256
     ```

     The command prints `DevType-<version>.dmg: OK` when the bytes match. Checksums verify download integrity against the GitHub Release, but they do not prove build origin independently.
   - **In-app verified updates**: DevType checks GitHub Releases once a day by default (opt-out in **Preferences → General**). Clicking **Download Update** fetches the DMG and `.dmg.sha256` inside the app, verifies the SHA-256 digest automatically with `CryptoKit`, and opens the verified disk image in Finder so you can drag **DevType.app** into **Applications**.
3. Follow the permission setup for **Accessibility** and **Input Monitoring**. On ad-hoc signed upgrades, DevType detects version changes on launch and opens **Permission Recovery** automatically if macOS revoked prior grants. See [permission recovery](docs/PERMISSIONS_GUIDE.md) if macOS does not recognize the grant.
4. Open **Snippet Manager** from the menu bar. Create a text snippet with trigger `;sig` and a short signature, then try it in a regular text field.
5. Open **Preferences → Hotkeys** to review the palette, AI, and voice shortcuts.

The repository's release workflow permits ad-hoc signed, unnotarized builds. Read the notes for the artifact you download; signing and Gatekeeper approval are different checks. See [installation help](docs/USER_GUIDE.md#installation).

## Requirements

| Feature | Requirement |
|---|---|
| Snippets, palette, deterministic text tools, Secrets | macOS 14 or later; core expansion needs Accessibility and Input Monitoring |
| Apple Foundation Models actions | macOS 26 or later, a compatible Mac, Apple Intelligence enabled, and an available system model |
| Dictation | Microphone permission and a ready selected recognizer; Apple transcription and live previews also use Speech Recognition permission |
| Local Whisper / local model correction | A ready loopback server and its model; setup may require downloads |
| Gemini dictation | Your Google API key plus separate cloud-audio consent |

App availability and model readiness are separate. Preferences reports the selected engine's current state; an OS version alone does not guarantee it can run.

## Shortcuts

| Default global shortcut | Action |
|---|---|
| `⌘/` | Command palette |
| `⌘⌥A` | AI action palette for selected text |
| `⌘⌥V` | Voice dictation |

These shortcuts are configurable in **Preferences → Hotkeys**. Menu commands also expose **Snippet Manager** (`⌘⇧M`), **Preferences** (`⌘,`), and **Permission Recovery** (`⌘⇧P`); they are not additional globally registered hotkeys.

## Privacy, with the boundaries explained

Trigger matching and deterministic text tools run locally. Apple Foundation Models actions use the on-device system model. DevType has no analytics or automatic update installation.

Optional features have different data paths: Gemini uploads recorded audio and instructions to Google after consent; local servers receive audio or transcript text over loopback; model setup downloads assets; update checks contact GitHub; a library placed in a synced folder is handled by your sync provider. Voice recovery stores recordings and transcripts on disk. See the [privacy policy](SECURITY.md) and [voice guide](docs/VOICE_DICTATION.md) before choosing a route.

Secret copies clear after 90 seconds only if DevType still owns the clipboard. Concealment markers request exclusion from compatible clipboard managers; they cannot prevent another app from retaining a copy. [Secrets design and limits →](SECRETS.md)

## Build and contribute

Use a full Xcode installation. The package declares Swift tools 5.9 and a macOS 14 deployment target; building the Foundation Models paths requires an SDK that includes them.

```sh
git clone https://github.com/bharathvbcr/DevType.git
cd DevType
./Scripts/test.sh
./Scripts/package-app.sh release
```

The bundle is written to `.build/DevType.app`. Use `./Scripts/signing-identity.sh` to inspect the selected identity. Packaging, local installation, and release publication are distinct operations; the [developer guide](docs/DEVELOPMENT.md) covers each.

The snippet command is a separate product, `devtype-cli`. From the repository root, `swift build --product devtype-cli` and then `./Scripts/devtype` run it. Packaging does not copy it into `.build/DevType.app` or the disk image. The [user guide](docs/USER_GUIDE.md#12-command-line-devtype-cli) covers the commands.

[Contributing](CONTRIBUTING.md) · [Architecture](docs/ARCHITECTURE.md) · [Support](SUPPORT.md) · [Security reports](SECURITY.md#-reporting-a-vulnerability)

## Contributors

<!-- ALL-CONTRIBUTORS-LIST:START - Do not remove or modify this section -->
<!-- prettier-ignore-start -->
<!-- markdownlint-disable -->
<table>
  <tbody>
    <tr>
      <td align="center" valign="top" width="14.28%"><a href="https://github.com/bharathvbcr"><img src="https://github.com/bharathvbcr.png" width="100px;" alt="Bharath Chandra Vaddaram"/><br /><sub><b>Bharath Chandra Vaddaram</b></sub></a><br /><a href="#code-bharathvbcr" title="Code">💻</a> <a href="#doc-bharathvbcr" title="Documentation">📖</a> <a href="#design-bharathvbcr" title="Design">🎨</a> <a href="#maintenance-bharathvbcr" title="Maintenance">🚧</a> <a href="#security-bharathvbcr" title="Security">🛡️</a> <a href="#test-bharathvbcr" title="Tests">⚠️</a> <a href="#infra-bharathvbcr" title="Infrastructure">🚇</a></td>
    </tr>
  </tbody>
</table>

<!-- markdownlint-restore -->
<!-- prettier-ignore-end -->

<!-- ALL-CONTRIBUTORS-LIST:END -->

## License and acknowledgements

Released under the [MIT License](LICENSE). See [NOTICE](NOTICE) for full third-party license texts and adapted file inventory.

- **SnipKey Kit** (`Copyright (c) 2026 SnipKey contributors`, MIT) — Portions of `Sources/ExpanderEngine/` (abbreviation matching, macro parsing/rendering, keyboard layout buffer, Hangul composition, and sync helpers) are adapted from SnipKey Kit.
- **[Google Gemini Jot (`google-gemini/jot-gemini-transcribe-macOS`)](https://github.com/google-gemini/jot-gemini-transcribe-macOS)** (`Google LLC`, Apache-2.0) — Inspired the macOS menu-bar voice-to-text dictation workflow.
- **[whisper.cpp (`ggml-org/whisper.cpp`)](https://github.com/ggml-org/whisper.cpp)** (`Georgi Gerganov & contributors`, MIT) — Powers local on-device Whisper speech-to-text transcription.
- **[Yams (`jpsim/Yams`)](https://github.com/jpsim/Yams)** (`JP Simard & contributors`, MIT) — YAML parsing for Espanso-compatible trigger pack import/export.
