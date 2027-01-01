<p align="center"><img src="docs/assets/devtype_logo.png" width="96" height="96" alt="DevType app icon"></p>

# DevType

**Less typing. More of your own words.**

A native macOS menu bar app for reusable snippets, voice dictation, on-device writing tools, and deliberately copied secrets. Built with Swift and AppKit. Free and open source under the MIT license.

[Download for macOS](https://github.com/bharathvbcr/DevType/releases/latest) · [User guide](docs/USER_GUIDE.md) · [Documentation](docs/README.md) · [Benchmarks](docs/BENCHMARKS.md) · [Release notes](docs/releases/)

![DevType snippet library](docs/assets/screenshots/snippet-library.png)

<table>
  <tr>
    <td><img src="docs/assets/screenshots/command-palette.png" alt="DevType Command Palette with live preview" width="100%"></td>
    <td><img src="docs/assets/screenshots/secrets-vault.png" alt="DevType Trigger-Free Secrets Vault with Touch ID" width="100%"></td>
    <td><img src="docs/assets/screenshots/snippet-editor-shell.png" alt="DevType Snippet Editor with SHA-256 Script Approval Gate" width="100%"></td>
  </tr>
  <tr>
    <td align="center"><sub>Command Palette (<code>⌘/</code>) &amp; Live Preview</sub></td>
    <td align="center"><sub>Trigger-Free Secrets Vault &amp; Touch ID</sub></td>
    <td align="center"><sub>SHA-256 Script Approval Gate</sub></td>
  </tr>
</table>

## What you can do

<!-- CAPABILITIES:START:readme-import-export -->
- **Expand a few characters into the text you reuse.** Organize text, image, template, AI-action, and Search-Only (empty-trigger, Command Palette-only) snippets into groups. Import TextExpander, Espanso, Typinator (`.tyset` / `.typinator`), aText, DevType Package (`.devtype`), DevType Archive (`.devtypelib`), DevType JSON, Raycast JSON, CSV, Alfred, or macOS Text Replacements snippets from **Preferences → Snippets**, or pick Multiple Sources at once; export to DevType Package (`.devtype`), DevType Package Archive (`.devtype.zip`), DevType Archive (`.devtypelib`), DevType JSON, Espanso YAML, Espanso Folder, TextExpander (`.textexpander`), Raycast JSON, Alfred (`.alfredsnippets`), CSV, TSV, or macOS Text Replacements (`.plist`).
<!-- CAPABILITIES:END:readme-import-export -->
- **Find it with `⌘/`.** Search snippets, calculate, insert dates, change case, format JSON, generate UUIDs, or run a custom AI instruction. Structured queries such as `group:"Client Work" -tag:draft` narrow your library.
- **Work on selected text with `⌘⌥A`.** Proofread, rewrite, condense, translate, and use code-oriented actions through Apple Foundation Models. Remove Markdown and other deterministic text operations also work without an AI model.
- **Dictate with `⌘⌥V` and speak text with `⌘⌥S`.** Choose Apple Speech, Local AI, Local Whisper, or optional Gemini cloud transcription. Type progressively, preview in the floating bubble, or insert at the end. Press `⌘⌥S` to speak selected text aloud on-device.
- **Keep secrets separate.** Add passwords in **Copy Secret → Manage Secrets…**, then deliberately copy and paste. Secrets have no typed trigger. Local values live in Keychain-encrypted storage and are excluded from snippet exports; opt-in passphrase-encrypted `secrets.syncvault` sync is available inside `.devtype` packages (preserved when moving or converting a package layout), and full-library `.devtype` and `.devtype.zip` exports include `secrets.syncvault` by default with a notice (untick the save-panel checkbox to omit it).
<!-- CAPABILITIES:START:readme-app-control -->
- **Control where expansion happens.** Mute apps in denylist mode or switch to **Allowlist** mode to expand only in chosen apps, configure per-app trigger and delivery overrides (`app-rules.json`), keep snippets **Search-Only** in the Command Palette, pause during secure input, rebind global shortcuts, and choose whether Backspace reverses a recent expansion.
<!-- CAPABILITIES:END:readme-app-control -->

## Start here

1. **Install via Homebrew Cask** (recommended for CLI upgrades; tracks the latest published GitHub Release):

   ```sh
   brew tap bharathvbcr/devtype https://github.com/bharathvbcr/DevType
   brew trust --cask bharathvbcr/devtype/devtype
   brew install --cask devtype
   ```

   `brew install --cask devtype` delivers the latest **published** release DMG from [GitHub Releases](https://github.com/bharathvbcr/DevType/releases/latest) (matching `publishedVersion` in `docs/capabilities.json` and `Casks/devtype.rb`). Upgrade later with `brew upgrade --cask devtype`, which fetches the SHA-256 verified DMG automatically. Unreleased changes on `main` (tracked in `nextVersion` and `CHANGELOG.md` under `[Unreleased]`) are only available by building from source (see [Build and contribute](#build-and-contribute)) until the next release tag is published and promoted.
2. **Or download directly from GitHub Releases**: download `DevType-<version>.dmg` (and its companion `DevType-<version>.dmg.sha256` checksum file) from [GitHub Releases](https://github.com/bharathvbcr/DevType/releases/latest), move **DevType.app** to **Applications**, and open it. Tagged releases are signed with a `Developer ID Application` certificate, notarized and stapled by Apple for macOS Gatekeeper, and attested with GitHub build provenance.
   - To verify download integrity, Gatekeeper notarization, and cryptographic build provenance before opening the disk image, place both files in the same directory and run:

     ```sh
     shasum -a 256 -c DevType-<version>.dmg.sha256
     spctl --assess --type open --context context:primary-signature --verbose=2 DevType-<version>.dmg
     gh attestation verify DevType-<version>.dmg --repo bharathvbcr/DevType
     ```

     `shasum` confirms the download bytes match the release checksum, `spctl --assess` confirms Apple notarization and Developer ID signing, and `gh attestation verify` proves the artifact was built from the official tagged workflow in `bharathvbcr/DevType`.
   - **In-app updates**: DevType checks GitHub Releases once a day by default (opt-out in **Preferences → General**). When an update is available, DevType can download it, verify its SHA-256 digest against the release, and stage it in place, keeping the previous build for rollback.
3. Follow the permission setup for **Accessibility** and **Input Monitoring**. On ad-hoc signed upgrades, DevType detects version changes on launch and opens **Permission Recovery** automatically if macOS revoked prior grants. See [permission recovery](docs/PERMISSIONS_GUIDE.md) if macOS does not recognize the grant.
4. Open **Snippet Manager** from the menu bar. Create a text snippet with trigger `;sig` and a short signature, then try it in a regular text field.
5. Open **Preferences → Hotkeys** to review the palette, AI, and Speak Selection shortcuts, and **Preferences → Voice** to set up dictation and its shortcut.

See [installation help](docs/USER_GUIDE.md#installation) for more details.

## Requirements

| Feature | Requirement |
|---|---|
| Snippets, palette, deterministic text tools, Secrets | macOS 14 or later; core expansion needs Accessibility and Input Monitoring |
| Apple Foundation Models actions | macOS 26 or later, a compatible Mac, Apple Intelligence enabled, and an available system model |
| Dictation | Microphone permission and a ready selected recognizer; Apple transcription and live previews also use Speech Recognition permission |
| Local Whisper | A model that DevType downloads and verifies |
| Local model correction | Apple Intelligence, or a ready loopback server and its model |
| Gemini dictation | Your Google API key plus separate cloud-audio consent |

App availability and model readiness are separate. Preferences reports the selected engine's current state; an OS version alone does not guarantee it can run.

## Shortcuts

| Default global shortcut | Action |
|---|---|
| `⌘/` | Command palette |
| `⌘⌥A` | AI action palette for selected text |
| `⌘⌥V` | Voice dictation |
| `⌘⌥S` | Speak Selection |
| `⌃⌥⌘X` | Cancel Active Task |

These five global shortcuts are configurable in **Preferences → Hotkeys**, which also offers seven more, unbound by default: **Pause or Resume Speech**, **Pause or Resume Expansion**, **Mute or Unmute Frontmost App**, **New Snippet from Selection**, **New Snippet from Clipboard**, **Edit Last Expanded Snippet**, and **Focus Activity HUD**. Menu commands also expose **Snippet Manager** (`⌘⇧M`), **Preferences** (`⌘,`), and **Permission Recovery** (`⌘⇧P`); they are not additional globally registered hotkeys.

## Privacy, with the boundaries explained

Trigger matching and deterministic text tools run locally. Apple Foundation Models actions use the on-device system model. DevType has no analytics or automatic update installation.

Optional features have different data paths: Gemini uploads recorded audio and instructions to Google after consent; local servers receive transcript text over loopback; model setup downloads assets; update checks contact GitHub; URL snippet subscriptions contact the server you chose on a schedule; a library placed in a synced folder is handled by your sync provider. Voice recovery stores recordings and transcripts on disk. See the [privacy policy](SECURITY.md) and [voice guide](docs/VOICE_DICTATION.md) before choosing a route.

Secret copies clear after 90 seconds only if DevType still owns the clipboard. Concealment markers request exclusion from compatible clipboard managers; they cannot prevent another app from retaining a copy. [Secrets design and limits →](SECRETS.md)

## Benchmarks vs. macOS built-in Text Replacement

DevType is continuously gated against macOS built-in Text Replacement (`NSUserReplacementItems`) using interleaved ABBA HID runs across AppKit, Safari WebKit, and Chromium-class fields on an isolated self-hosted macOS GUI runner (`.github/workflows/baseline-benchmark.yml`). Passing release tags attach the verified `macos-text-replacement-baseline.json` artifact (with macOS version, hardware model, commit SHA, and full sample distributions) to GitHub Releases and update the published summary in [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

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
