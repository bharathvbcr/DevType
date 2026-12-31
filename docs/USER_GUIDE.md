# DevType User Guide

[All documentation](README.md) · [Support](../SUPPORT.md)

Welcome to the comprehensive user manual for **DevType** — the native macOS text expander and on-device AI writing assistant.

---

## 📑 Table of Contents
1. [Installation](#installation)
2. [Permissions Setup](#2-permissions-setup)
3. [Creating & Managing Snippets](#3-creating--managing-snippets)
4. [Using Dynamic Macros & Templates](#4-using-dynamic-macros--templates)
5. [On-Device AI Assistant (macOS 26+)](#5-on-device-ai-assistant-macos-26)
6. [Smart Voice Dictation (`⌘⌥V`)](#6-smart-voice-dictation-v)
7. [Fuzzy Command Palette (`⌘/`)](#7-fuzzy-command-palette-)
8. [Secrets & Touch ID](#8-secrets--touch-id)
9. [Importing & Exporting Libraries](#9-importing--exporting-libraries)
10. [Preferences & Customization](#10-preferences--customization)
11. [Troubleshooting & FAQs](#11-troubleshooting--faqs)
12. [Command line (`devtype-cli`)](#12-command-line-devtype-cli)

---

## Installation

### Download Release
1. Download the latest `DevType-<version>.dmg` from the [GitHub Releases Page](https://github.com/bharathvbcr/DevType/releases/latest).
2. Open the disk image and drag **DevType.app** to your `/Applications` folder.
3. Launch DevType from `/Applications` or Spotlight (`⌘Space`).

Official GitHub releases are signed with a `Developer ID Application` certificate, notarized and stapled by Apple, and open directly through macOS Gatekeeper without Privacy & Security overrides. Upgrading between signed releases preserves your Accessibility, Input Monitoring, and Keychain grants.

To verify Gatekeeper notarization and GitHub build provenance before opening the disk image:

```sh
spctl --assess --type open --context context:primary-signature --verbose=2 DevType-<version>.dmg
gh attestation verify DevType-<version>.dmg --repo bharathvbcr/DevType
```

Core features require macOS 14+. Apple Foundation Models actions additionally require macOS 26+, a compatible Mac, Apple Intelligence enabled, and an available model.

---

## 2. Permissions Setup

When you first launch DevType, the **Permissions Setup Wizard** will guide you through granting two standard macOS privacy permissions:

1. **Accessibility**: Allows DevType to perform fast, non-intrusive text replacement directly inside your active application.
2. **Input Monitoring**: Enables DevType to listen for your typed snippet triggers and swallow the trigger characters.

The last step also offers **Microphone** and **Speech Recognition**. Only Smart Dictation uses them, and you can finish without them.

> [!TIP]
> For a detailed guide and troubleshooting tips for permissions, see the [Permissions Guide](PERMISSIONS_GUIDE.md).

---

## 3. Creating & Managing Snippets

### Opening the Snippet Manager
Click the **DevType icon** in your macOS menu bar and select **Snippet Manager…** (or press `⌘⇧M`).

### Creating a New Snippet
1. Click the **`+`** button in the bottom toolbar.
2. **Label / Title**: A descriptive name (e.g. `Work Email Signature`).
3. **Trigger / Abbreviation**: The keyword you type to activate the snippet (e.g. `;sig` or `:email`), or leave it empty / choose **Search-Only** invocation mode so the snippet never expands on typing and is inserted strictly from the Command Palette (`⌘/`).
4. **Snippet Content**: The replacement text.

```mermaid
flowchart LR
    User[Type Trigger: e.g. ;sig] --> Tap[DevType Event Tap]
    Tap --> Match{Abbreviation Matched?}
    Match -- Yes --> Swallow[Swallow Trigger Keystrokes]
    Swallow --> Render[Render Macros & Templates]
    Render --> Insert[Inject Expanded Text into Active Field]
    Match -- No --> PassThrough[Pass Through Unaltered]
```

### Snippet Types
- **Plain Text**: Standard text expansion.
- **Dynamic Template**: Text containing Mustache (`{{...}}`) or TextExpander (`%...%`) macro tags.
- **Image Snippets**: Paste a rich image directly from a trigger keyword.
- **AI Action Snippets**: Triggers that run an on-device AI transform over your current text selection (created from the built-in template catalog or the editor).
- **Search-Only Snippets**: Empty-trigger (or `Search-Only` invocation mode) snippets that never expand while typing and do not participate in trigger-conflict checks or group affixes, remaining searchable and insertable from the Command Palette (`⌘/`).

Secrets are managed separately in **menu bar → Copy Secret → Manage Secrets…**; they are not a snippet type in the editor.

### Searching Snippets
Type in the search field at the top of the Snippet Manager to quickly filter your library. Multi-word queries match conjunctively across triggers, labels, tags, and content (e.g. `sig email`), matching the same ranking logic used in the Command Palette.

---

## 4. Using Dynamic Macros & Templates

DevType supports rich dynamic macros. You can mix and match Mustache tags or TextExpander syntax:

### Date & Time
- `{{date}}`: Inserts today's date in your system locale.
- `{{date:yyyy-MM-dd}}`: Custom date pattern (e.g. `2026-08-16`).
- `{{date:us}}` / `{{date:iso}}`: Preset formatting.
- `{{date:iso:+1d}}` / `%@+1D%`: Date arithmetic — offset by days, weeks, months, hours, and more.
- `{{time}}`: Current time.

### Dynamic Clipboard & Caret
- `{{clipboard}}` / `%clipboard`: Inserts the current clipboard text literally. Template-shaped text such as `{{cursor}}` is preserved and does not run as another macro.
- `{{cursor}}` or `%|`: Places your caret at that position after all substitutions and case transforms. The first marker wins across both syntaxes, including snippets with emoji or length-changing Unicode text.
- `{{snippet:other_trigger}}` / `%snippet:other_trigger%`: Re-uses content from another snippet dynamically.

### Safe Inline Calculations
- `{{calc: 15 * 4}}` → `60`
- `{{calc: (1200 / 12) + 8}}` → `108`

### Generated Values
- `{{uuid}}`, `{{random:1-100}}`, `{{random:hex:8}}`: Fresh values on every expansion.
- `{{counter:name}}` / `%counter:name%`: Persistent counters that bump on each expansion (optional step, e.g. `%counter:tickets:+5%`).

### Case Transforms
- `{{upper:…}}` / `{{lower:…}}` / `{{title:…}}` / `{{sentence:…}}`
- TextExpander block form: `%case:upper% … %caseend%`.

### Interactive Fill-in Fields
Need to prompt yourself for a variable before inserting? Use TextExpander fill-in tags:
```text
Hi %filltext:name=Client Name%,

Thank you for reaching out regarding %filltext:name=Project%. We will follow up by %date:full%.

Best,
Alex
```
Typing the trigger opens a dialog for the field values before expansion. Multi-line (`%fillarea%`), drop-down (`%fillpopup%`), and optional sections (`%fillpart%…%fillpartend%`) are supported too.

### Parameterized Triggers
You can embed typed wildcard slots directly in a trigger — such as `:pr{num:digits}` with a body of `https://github.com/org/repo/pull/{{num}}` — so typing `:pr42` followed by a delimiter expands to `https://github.com/org/repo/pull/42`. Parameterized triggers require at least a 2-character literal prefix, support up to 2 slots (`digits`, `word`, `alnum`, `any`) separated by a literal, and are capped at **128** compiled parameterized triggers per library (triggers past 128 do not fire and are reported in diagnostics).

### Keystroke Macros (`%key:`)
Keystroke macros press a key at their position in the snippet, so `Jane%key:tab%Doe` types `Jane` in one field, presses Tab, and types `Doe` in the next. Supported keys: `enter`/`return`, `tab`, `shift-tab`, `esc`/`escape`, `space`, `up`, `down`, `left`, `right`, `backspace`/`delete`, `forward-delete`, `home`, `end`, `pageup`, `pagedown`. Command, Control, Option and Fn chords and function keys are never pressed; imports flag them as unsupported. A snippet may press at most 32 keys. Keys need the **Post Events** permission.

Typed expansion stops early, leaving what it has already typed, when:
- the text before a key could not be confirmed (a Unicode-typed segment, or a paste the app does not let DevType read back) and the app's **Post-Paste Actions** delivery rule (General > Delivery Rules) is not **Cursor & Trailing Keys**;
- a Tab, Shift-Tab, Return or Escape moves focus to something that is not an editable text field, or to a password field;
- you type, switch apps, or press Escape.

A stopped expansion is announced to VoiceOver and is never offered for undo. Secret snippets, Inline Search, the palette and hotkeys press keys only at the very end of a snippet: an inline key there is refused, so a password is never typed into whatever field a Tab lands on.

For the full list of tags, modifiers, and parameterized trigger rules, see the [Macro Reference Guide](MACRO_REFERENCE.md).

---

## 5. On-Device AI Assistant (macOS 26+)

DevType comes with private, on-device AI writing tools powered by Apple Foundation Models, alongside local offline text tools:

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant App as Active App (Mail/Notes/Editor)
    participant DevType as DevType AI Palette (⌘⌥A)
    participant FM as Apple Foundation Models (Local)
    participant Diff as Diff Preview Panel

    User->>App: Highlight text to transform
    User->>DevType: Press ⌘⌥A
    DevType->>App: Read selected text via AX
    DevType->>User: Present Action Palette (Proofread, Rewrite, Code...)
    User->>DevType: Select Action
    DevType->>FM: Execute transformation locally
    FM-->>DevType: Generated response
    alt Direct Replace Mode (e.g. Proofread)
        DevType->>App: Replace selection in place
    else Preview Mode (e.g. Rewrite / Tone Shift)
        DevType->>Diff: Display side-by-side Diff View
        User->>Diff: Click "Replace" (or Copy / Retry)
        Diff->>App: Insert approved text
    end
```

1. **Highlight Text** in any application.
2. Press **`⌘⌥A`** (Command + Option + A).
3. Choose an Action:
   - ✍️ **Proofread**: Fix grammar, punctuation, and typos directly in place.
   - 🔄 **Rewrite** / 🗣️ **Paraphrase**: Polish text for clarity, flow, or fresh wording.
   - 🔀 **Merge & Rewrite**: Deduplicate and fold overlapping notes, fragments, or resume bullets into one coherent passage with instructions to preserve facts and formatting. Review the result before accepting it.
   - 📈 **Expand** / 📉 **Condense**: Elaborate on ideas or tighten text while preserving meaning.
   - 👔 **Tone Shift**: Make text more *Formal* or *Friendly*.
   - 📋 **Bulletize**: Transform paragraph text into clean bullet points.
   - 💡 **Prompt Enhance**: Rewrite a draft into a sharper LLM prompt.
   - 🧑‍💻 **Code Engineering**:
     - **Explain Code**: Algorithmic and logic breakdown.
     - **Docstring Generator**: Generate language-idiomatic doc comments (SwiftDoc, JSDoc, PyDoc, RustDoc).
     - **Fix Code**: Detect and repair logic bugs and syntax issues.
     - **Unit Test Generator**: Draft tests for selected code; run and review them in your project.
     - **Explain Regex**: Plain-English token-by-token regular expression explanation.
     - **SQL Query Generator**: Draft SQL from natural-language requests.
   - 📦 **Git Commit Message**: Conventional commit summaries (`feat:`, `fix:`, `refactor:`) from diffs.
   - 🗂️ **JSON Converter**: Convert lists, tables, or unformatted data into clean JSON.
   - 🌐 **Translate**: To English from romanized Telugu/Hindi (or native script), or English → romanized Telugu / Hindi.
   - 📝 **Markdown Tools**:
     - **Convert to Markdown**: Format plain text into clean Markdown headings, lists, and code blocks.
     - **Remove Markdown** *(Offline on macOS 14+)*: Strip Markdown formatting into clean plain prose locally without requiring an AI model.
   - ⌨️ **Custom Prompt**: Type your own instruction (e.g. `> Translate to Spanish`) — also available directly from the Command Palette with a `>` prefix.

### Live Diff Preview
Proofread and Remove Markdown replace in place by default; every other action streams into a preview panel showing the result (with diff view). Press `Enter` to accept, `Esc` to discard, or use Retry to re-roll the result. Per-action delivery can be switched between direct replace and preview under **Preferences → AI**, and **Undo last AI** at the top of the Command Palette reverts the most recent transform.

**Verified replace & Safari delivery.** When inserting an AI result, DevType waits for focus to return to the specific text control rather than pasting blindly into a window or container element. In browsers such as Safari, DevType uses a proven read mirror to verify that the replace landed. If the field still holds the original after the miss window, the result remains safely on your clipboard with a "didn't land" notice and is never pasted twice.

**Changing your mind mid-generation.** While a preview is still generating you can change the tone, pick a different action, press Retry, or open a second preview. DevType stops the earlier request and runs the new one after it unwinds, so the preview never goes blank or reports that another transform is already running. A result that arrives for a request you have already replaced is ignored. If the generated text is blank, the preview shows it as a failure and leaves Replace unavailable, so a selection is never overwritten with nothing.

### When macOS pauses the on-device model
Under heavy load, usually low memory, macOS may defer an Apple Foundation Models request. DevType recognizes this and shows *“macOS paused on-device AI because this Mac is under heavy load, usually low memory. Quit apps you aren’t using, then try again.”* instead of a generic failure. The model and your prompt are fine; free memory and repeat the action. The same guidance appears in the dictation bubble when a spoken AI command is deferred. A deferral is recorded in AI diagnostics under its own label, separate from model failures, and a request you cancel by replacing it is not recorded as a failure at all.

---

## 6. Smart Voice Dictation (`⌘⌥V`)

DevType includes local-first, privacy-respecting speech-to-text dictation with thought-revision processing inspired by Google Gemini Jot:

```mermaid
flowchart LR
    HotKey["Press ⌘⌥V"] --> HUD["Floating Liquid Glass HUD<br/>(Live waveform & speech preview)"]
    HUD --> Engine{"Speech Recognition Engine<br/>(Apple Speech / Local AI / Whisper / Gemini)"}
    Engine --> Polish["Thought-Revision & Polish<br/>(Self-corrections · Filler removal · Tone style)"]
    Polish --> Insert["Smart Insertion<br/>(Direct insert or diff reconciliation)"]
```

- **Push-to-Talk or Toggle**: Press or hold **`⌘⌥V`** to dictate into whatever application has focus.
- **Dictation Setup**: The first card in **Preferences → Voice** says whether you can dictate now, lists what is still missing with a button for each step, names the microphone in use, and has a **Test Microphone** button that records nothing.
- **Selectable Recognizers** in **Preferences → Voice**:
  - 🍎 **Apple Speech**: On-device recognition with deterministic formatting. macOS 26 prefers SpeechAnalyzer when ready; the legacy recognizer is a readiness-checked fallback. Locale support, permissions, and speech assets matter.
  - 🧠 **Local AI**: On-device Apple Speech recognition polished by local Apple Intelligence Foundation Models (macOS 26+) or a local HTTP endpoint (Ollama / llama.cpp).
  - ⚡ **Local Whisper**: Runs `whisper.cpp` inside DevType, with no separate server. It needs a one-time model download; models marked **(English)** transcribe only English.
  - ☁️ **Gemini 3.5 Transcribe**: Opt-in cloud engine with native disfluency and punctuation handling. Inert until you store your own API key in your login Keychain and separately grant cloud-audio consent in Preferences; a missing prerequisite is refused before recording.
- **Thought-Revision & Smart Polish**: Automatically handles mid-sentence self-corrections ("tomorrow at 3... actually make that 4 PM"), removes verbal fillers (*"um"*, *"uh"*, *"like"*), and applies custom vocabulary.
- **Multi-Register Tone**: Style transcripts for *Natural*, *Email*, *Chat*, *Code* (identifier formatting), or *Verbatim*.
- **Liquid Glass HUD**: Non-activating floating HUD using Apple Liquid Glass (`NSGlassEffectView`) on macOS 26+ (with `NSVisualEffectView` fallback on earlier systems) that meters microphone levels and streams live partial transcripts without stealing keyboard focus.
- **Silence Auto-Stop & Device Migration**: Sessions automatically terminate when silence is detected (2.5 s for wired mics, 6.0 s for Bluetooth/AirPlay). Switching or disconnecting your microphone mid-dictation automatically continues recording on the new default input.

For complete voice architecture details, see [docs/VOICE_DICTATION.md](VOICE_DICTATION.md).

---

## 7. Fuzzy Command Palette (`⌘/`)

Press **`⌘/`** anywhere in macOS to bring up DevType's unified Command Palette:

- **Selection-Aware Suggestions**: When opened with selected text, the empty palette automatically surfaces AI transforms and local text operations first, keeping perishable actions above the fold while pushing navigation down.
- **Dynamic Section Leading**: Sections are led by their best hit rather than a static commands/AI/snippets order, so a high-scoring snippet or transform immediately surfaces above lower-scoring commands.
- **Search Snippets**: Type fuzzy or multi-word keywords to find and insert snippets without remembering abbreviations. Results highlight matches, honor diacritics, and are ranked by how often (and how recently) *you* use them — the top rows show `⌘1`–`⌘9` quick-insert hints. The palette processes at most 512 characters and 12 terms per query. Body search covers the first 2,000 characters of each snippet.
- **Precise Library Search**: Use `"best regards"` for a phrase, `title:signature`, `trigger:sig`, `group:"Client Work"`, `tag:billing`, or `content:invoice` to select a field, and `-draft` or `-tag:personal` to exclude literal matches. Combine terms to narrow the result. The manager also supports `is:enabled`, `is:disabled`, `is:image`, `is:ai`, and `is:text`; the insertion palette still omits disabled entries. These filters share one search engine. Direct manager queries process at most 4,096 UTF-8 bytes and 12 terms. Queries that exceed the limits or have an empty filter value show a reason and no results. Shorten the query or finish the filter to continue; exclusions are never silently discarded.
- **Conversational Search (optional)**: Turn on **Preferences → AI → Semantic Search Routing** to let available on-device Apple Foundation Models resolve a natural-language query through DevType's date, text-operation, or snippet tools. Routing has an 8-second safety deadline; offline results appear immediately.
- **Math Calculator**: Type `= 45 * 12.5` to evaluate inline and insert or copy the result.
- **Custom AI**: Type `> make this sound like a Slack message` to run a one-shot on-device AI instruction over your current selection.
- **Date Offsets & Tools**: Type `tomorrow`, `date+7`, `+3w`, `next friday`, or `epoch` to insert calculated dates; ISO and full formats included.
- **Clipboard Tools**: Insert the current clipboard contents as text, or run a live character/word/line count preview.
- **Text Operations**: UPPERCASE, lowercase, Title Case, Sentence case, snake_case, kebab-case, camelCase, PascalCase, sort/dedupe/trim/number lines, Base64 / URL / HTML encode–decode, JSON pretty/compact, SHA-256 and MD5 digests.
- **Portable Text**: Line operations accept CRLF, CR, LF and Unicode line separators and produce LF. URL Encode encodes one URL component, including query delimiters; it does not preserve a complete URL's separators. JSON formatters accept scalar values (`true`, `42`, `null`) as well as arrays and objects. Naming tools retain Unicode letters and digits without transliteration.
- **Generators**: UUIDs, lorem ipsum, and strong random passwords.
- **Quick Navigation**: Jump straight to Preferences, the Snippet Manager, or the Permission Recovery window.

---

## 8. Secrets & Touch ID

Open **menu bar → Copy Secret → Manage Secrets…**, **Preferences → Snippets → Manage Secrets…**, or type "secrets" in the Command Palette to add a secret with a name and value. There is no trigger or shortcut to configure. The **Secrets** chip in the snippet manager opens this separate manager.

1. Add or edit a secret. Stored values are never prefilled. The editor conceals newly entered text by default; **Show/Hide** reveals only what you are entering in that sheet.
2. Select an enabled secret and copy it from the manager, **Copy Secret** submenu, or **Search Secrets**. Return copies the selected manager row; Delete removes it when the list has focus.
3. Authenticate when required. Touch ID supports a system-password fallback; the short reuse window is invalidated when DevType resigns active. Turning off an active, available authentication requirement needs fresh authentication; cancelling leaves it enabled.
4. Focus the destination and paste with `⌘V`. When macOS Secure Input is active, the menu bar's **Copy Secret** button opens Search Secrets directly. Control-click or right-click opens the full menu.

Copies clear after 90 seconds if DevType still owns the clipboard; **Preferences → Snippets → Secrets** can change that to between 15 and 180 seconds, and **Ask every time** there turns off the 30-second reuse window. Concealed/transient markers request exclusion from compatible clipboard managers, but cannot stop another app from retaining a copy. The submenu shows up to 20 entries and reports omitted entries; use Search Secrets for the rest.

Values are AES-GCM encrypted with a master key in Keychain. Secret metadata occupies a separate collection in the library; values do not enter library JSON or snippet exports. If storage needs attention, use **Preferences → Advanced → Repair Secret Storage**. See [Secrets](../SECRETS.md) for recovery and device-only key limitations. The [command line](#12-command-line-devtype-cli) can list that metadata. It will not print or change a value.

---

## 9. Importing & Exporting Libraries

Easily migrate your entire snippet library:
1. Open **Preferences → Snippets** (or use the Snippet Manager or Command Palette) and choose **Import Snippets…**.
<!-- CAPABILITIES:START:user-guide-importers -->
2. Select your export file or folder from any of the 12 supported formats:
   - **TextExpander**: a settings bundle (`.textexpandersettings`) or backup (`.textexpanderbackup`) — DevType auto-detects common sync locations.
   - **Espanso**: a config folder, `match` directory, package, or any `.yml` match file.
   - **Typinator**: a `Sets` folder (`~/Library/Application Support/Typinator/Sets/`), `.tyset` set, or `.typinator` archive — DevType auto-detects local Typinator libraries, adapts Typinator macros, and preserves set hierarchy and app rules.
   - **aText**: aText snippet library.
   - **DevType Package**: a DevType library package (`.devtype` or `.devtype.zip`).
   - **DevType Archive**: a DevType library archive (`.devtypelib`).
   - **DevType JSON**: a native DevType library export (`.json`).
   - **Raycast JSON**: exported Raycast snippet JSON files.
   - **CSV**: comma-separated snippet tables with trigger and replacement columns.
   - **Alfred**: Alfred snippet collections (`.alfredsnippets` or exported folders).
   - **macOS Text Replacements**: a Text Replacements `.plist` dragged out of System Settings, or the live list on this Mac.
   - **Multiple Sources**: select several files or folders at once; each is detected on its own and all of them land in one import review.
<!-- CAPABILITIES:END:user-guide-importers -->
3. DevType automatically translates triggers, macro tags, image attachments (`image_path`), per-app filters, and case propagation. Unsupported constructs are reported cleanly rather than silently dropped.

### Exporting
<!-- CAPABILITIES:START:user-guide-exporters -->
Use **Export…** in **Preferences → Snippets** (or the Snippet Manager / Command Palette) to save your library in any of the 12 supported formats:
- **DevType Package** (`.devtype`): Lossless macOS package bundle holding `snippets.json`, `Images/`, `muted-apps.json`, `app-rules.json`, portable `preferences.json`, and `injection-policies.json`.
- **DevType Package Archive** (`.devtype.zip`): Portable ZIP archive of a `.devtype` package bundle.
- **DevType Archive** (`.devtypelib`): Lossless ZIP archive holding `library.json` and validated image attachments.
- **DevType JSON**: Snippet groups and their metadata without bundled image files or device preferences.
- **Espanso YAML**: Standard single-file YAML configuration compatible with Espanso.
- **Espanso Folder**: A `match/`-style directory containing one YAML file per group plus referenced images, written atomically.
- **TextExpander** (`.textexpander`): Standalone TextExpander XML property list with cursor (`%|`) and date-token translation.
- **Raycast JSON** (`.json`): Raycast snippet JSON array with translated dynamic placeholders (`{cursor}`, `{clipboard}`, `{date}`, `{argument}`).
- **Alfred** (`.alfredsnippets`): Alfred snippet archive with translated dynamic placeholders (`{cursor}`, `{clipboard}`, `{date}`, `{random}`, `{snippet}`).
- **CSV**: Spreadsheet-friendly export with columns for title, trigger, replacement, and group.
- **TSV**: Tab-separated spreadsheet export with the same columns and formula-injection protection as CSV.
- **macOS Text Replacements** (`.plist`): A Text Replacements property list (`Text Substitutions.plist`). It omits images, rich text formatting, and DevType-only settings such as AI transforms, case propagation, and group policies.
<!-- CAPABILITIES:END:user-guide-exporters -->

Exports to other apps never contain live commands: `{{shell:…}}` and `{{script:…}}` macros are written as plain text, and the save panel lists them with the other macros that could not be translated.

Snippet exports exclude secret records and values. When opt-in passphrase-encrypted `secrets.syncvault` sync is active inside a `.devtype` package, **Move Library…** and package layout conversions preserve `secrets.syncvault`, and full-library **DevType Package** (`.devtype`) and **DevType Package Archive** (`.devtype.zip`) exports include the encrypted `secrets.syncvault` (still protected by your sync passphrase) by default, with a notice in the save panel and the export summary; untick the save-panel checkbox to omit it. Partial exports and all other formats never embed `secrets.syncvault`.

Preferences → Snippets also shows the active library location. **Move Library…** copies the
library to a folder such as iCloud Drive or Dropbox, **Link to Existing…** adopts an existing
`.devtype` package or JSON library after backing up the local one, and **Stop Syncing** returns to
the local store. A failed relocation is reported without changing the active library.

---

## 10. Preferences & Customization

Open **DevType Preferences** from the menu bar or press **`⌘,`**. The window features 10 dedicated tabs:

1. 🏠 **Home**: First-class getting started dashboard displaying engine status, quick actions (New Snippet, Templates, Import), live scratchpad test field, active shortcuts summary, and top/recent snippets.
2. ⚙️ **General**: Startup settings (Launch at login), the Backspace expansion-undo switch, expansion announcements for VoiceOver, application language (System, English, 한국어, 日本語), automatic update checks (on by default, opt-out in Preferences → General, at most once a day with zero telemetry; DevType never installs updates without your confirmation), **Muted Apps** (denylist) / **Allowlist** app-filtering mode, and per-app trigger and delivery overrides.
3. 🔐 **Permissions**: What macOS currently lets DevType do for text expansion, voice dictation, and opening at login, with a button to allow whatever is missing.
4. 📚 **Snippets**: Secrets security configuration (Touch ID requirement), library location controls, import/export buttons, and trigger-conflict detection.
5. 📊 **Stats**: Track expansion counts, keystrokes saved, and snippet usage across your library.
6. ⌨️ **Hotkeys**: Customizable shortcut recorders for all 12 global hotkeys — Command Palette (`⌘/`), AI Action Palette (`⌘⌥A`), Smart Dictation (`⌘⌥V`), Speak Selection (`⌘⌥S`), Cancel Active Task (`⌃⌥⌘X`), and, unbound by default, Pause or Resume Speech, Pause or Resume Expansion, Mute or Unmute Frontmost App, New Snippet from Selection, New Snippet from Clipboard, Edit Last Expanded Snippet, and Focus Activity HUD — plus hotkey macro actions.
7. 🎙️ **Voice**: A Dictation Setup card with permissions and a microphone test, the dictation shortcut, a speech engine selector (Apple Speech, Local AI, Local Whisper, Gemini) with live readiness indicators, on-device speech output for Speak Selection, prompt tone styles, a "While you speak" mode (type as you speak, show words in the bubble and insert at the end, or show nothing and insert at the end), custom phonetic vocabulary dictionary, and voice action triggers.
8. ✨ **AI** (macOS 26+): Enable on-device transforms, configure per-action output delivery (direct replace vs diff preview), manage application allowlists, and toggle optional semantic search routing.
9. 🔧 **Advanced**: Engine options including dedicated event-tap thread toggle, memory logging, live diagnostic readout, and maintenance actions.
10. ♿ **Accessibility**: Text size, contrast, motion, spoken feedback, timing, and sounds for DevType itself. See [Accessibility options](#accessibility-options).

<!-- CAPABILITIES:START:user-guide-app-filtering-summary -->
App filtering and per-app overrides are persisted in `app-rules.json` (and travel inside `.devtype` packages). In **Muted Apps** (denylist) mode, DevType expands everywhere except listed apps; in **Allowlist** mode, DevType expands only in listed apps. The menu bar adapts automatically (**Mute Frontmost App** / **Allow Frontmost App**, **Muted Apps…**), and per-app rules let you override trigger/delimiter policies and delivery backends for individual apps.
<!-- CAPABILITIES:END:user-guide-app-filtering-summary -->

### Recent Activity

Choose **Recent Activity…** from the menu bar to review warnings and events that DevType recorded, across expansion, Secure Input, library, import/export, AI, dictation, and hotkey categories, such as permission problems, DevType not listening for triggers, and recordings kept for review. Each entry offers the action that fits it: **Fix Permissions**, **Open Manager**, **Open Settings**, **Open Test Lab**, **Copy Diagnostics**, **Review Dictation**, or the matching AI, Voice, or Hotkey settings pane.

- **Keyboard:** Return or double-click runs the selected entry's action; Delete removes it from history; Escape closes the window. The window can be minimized with `⌘M`.
- **Clear History** is disabled when there is nothing to clear and asks for confirmation otherwise. It removes diagnostic records and retained voice dictations listed there; it never touches snippets, secrets, or settings.
- If the saved history cannot be read safely, the window says so and offers to clear it. Closing and reopening the window refreshes the list and its language.
- Entries are typed signals (category plus a suggested action) that are localized when shown, so they follow the app language.

---

### Accessibility options

**Preferences → Accessibility** changes how DevType looks, speaks, and waits. It is separate from the macOS Accessibility *permission*, which lets DevType type into other apps; **Check Permission…** at the top opens that. `devtype://preferences?tab=accessibility` opens the tab directly.

- **Display**: Set **Text size** to 110%, 125%, or 150% for DevType's windows and panels. Increase contrast, reduce motion, reduce transparency, or differentiate without color in DevType only. If macOS already has one of these on, its switch is on and locked: DevType never overrides the system setting. Pop-up menus and other standard controls keep following macOS.
- **Spoken feedback** (VoiceOver): **Expansion announcements** covers snippets that expand, are refused, or are undone, and can be turned off. **Messages and tasks** covers on-screen messages, dictation, and other tasks, and can be limited to warnings and errors, which are always spoken. Shortcut hints at the end of task messages can be turned off separately.
- **Timing**: Keep messages on screen two or four times as long. Set how long Backspace can undo an expansion (0.5 to 5 seconds) and how long DevType waits before expanding a trigger that is also the start of a longer one (100 to 2000 ms). Changes apply at once, and **Reset Timing** restores all three.
- **Missed a message?** Choose **Show Last Message** from the menu bar to bring back the latest warning or error. DevType keeps it only until it quits.
- **Sound**: Dictation has different sounds for starting, finishing, and failing; **Preview Sounds** plays them. If macOS is set to flash the screen for alert sounds, turn on **Use the macOS alert sound instead**, because only that sound triggers the flash.
- **AI previews**: Short selections open a small bar that only a pointer can use. Choose the full panel to work from the keyboard. DevType always uses the full panel while VoiceOver, Switch Control, or Full Keyboard Access is on.
- **Running tasks from the keyboard**: **Cancel Active Task** (`⌃⌥⌘X`) stops the current task from any app. To reach the buttons on the activity display, record a shortcut for **Focus Activity HUD** in **Preferences → Hotkeys**; it has none by default.

### Backspace expansion undo

**Preferences → General → Typing → Undo expansion with Backspace** controls DevType's automatic reversal of a recently expanded snippet. It is enabled by default. Turn it off to make Backspace perform ordinary deletion. The change is immediate, persists across launches, and clears outstanding expansion-undo records. Re-enabling it applies to future expansions. The time limit is 2 seconds; change it in **Preferences → Accessibility → Timing**. Native `⌘Z`, snippet-editor Undo, and **Undo last AI** are separate features.

When enabled, DevType checks that the original process and field still match before reversing an expansion. Input, focus changes, engine pause, and cancellation can revoke queued work. If the field is unreadable after intervening input, reversal is refused. “Posted, unverified” means DevType sent the paste but could not confirm receipt; it is not confirmed success or confirmed failure.

## 11. Troubleshooting & FAQs

- **Text is not expanding**: Press **`⌘⇧P`** to open Permission Recovery and read the message at the top. **Diagnostics** shows the **Last expansion**. A permission failure and an erase refusal need different remedies; see [expansion troubleshooting](../SUPPORT.md#1-snippets-are-not-expanding-when-i-type-what-should-i-do). A **⚠** on the menu bar item is shown on **Diagnostics** (`⇧⌘D`), not on Permission Recovery.
- **Safari / WebKit expansions**: In web pages where fields dynamically re-render (such as SPAs or complex forms), DevType tracks element identity (`ControlIdentity`) across node replacements. If you type during an expansion, typing in the same app surrenders the hold cleanly and restores your terminator without mangling text.
- **Voice dictation stopped or reports an error**: DevType provides distinct diagnostic notices: a full buffer ring, stalled audio device, disconnected microphone, or quiet silence each report their exact cause. "No audio was captured" indicates recording stopped before audio arrived, while "No speech detected" means audio was captured but held no intelligible words.
- **Expansion cancelled after moving the cursor**: Refocus the intended field and retype the trigger. DevType rechecks the target field, input and live permissions before delayed paste and cursor actions. Switching to a different field or app can cancel the pending operation. A fluctuating accessibility caret range in Chromium/Electron editors after the trigger is erased is not treated as a moved caret.
- **Paste reported as unverified**: DevType posted the paste but could not confirm a relevant text change. Check the target before repeating the expansion; the app does not automatically replay an ambiguous paste.
- **Library conflict recovery**: Recovery validates the selected library and saves verified recovery copies before removing alternate versions. An adoption failure keeps recovery alternatives. If the library was adopted but cleanup is pending, the dialog shows that status and the recovery folder; retry cleanup after the underlying file-access problem is resolved.
- **Accidental expansion in games or terminals**: Add the app to your **Muted Apps** list (or switch to **Allowlist** mode to allow expansion only in chosen apps) in Preferences → General, configure per-app trigger or delivery overrides (`app-rules.json`), or toggle the frontmost app from the menu bar (**Mute Frontmost App** / **Allow Frontmost App**).
- **Shortcut conflicts**: Re-record your global hotkeys in **Preferences → Hotkeys**.
- **Need help?**: Check our [Support Guide](../SUPPORT.md) or open an issue on GitHub.

---

## 12. Command line (`devtype-cli`)

The installed app and the disk image do not include a terminal command. `devtype-cli` is built from a checkout of this repository. It reads and writes the same snippet library the app uses, and it expands templates with the same macro renderer.

### Build and run

From the repository root:

```sh
swift build --product devtype-cli
./Scripts/devtype --help
./Scripts/devtype --release status
```

`./Scripts/devtype` runs the debug build. Pass `--release` before the command to run the release build. With no arguments, the command prints help and exits. It starts an interactive session only when you run `repl`.

### Which library

`--library` is the path of one JSON file. Without it, the command uses the first of these that applies:

1. `snippets.json` inside the directory named by `DEVTYPE_STORE_DIR`
2. The library path saved by the app (**Preferences → Snippets**)
3. `~/Library/Application Support/DevType/snippets.json`

`status` with no `--library` reads the library the app is using. Point experiments at another file:

```sh
./Scripts/devtype --library /tmp/scratch.json snippet add --trigger :hi --text "hello"
```

`status`, list, get, search, set, remove, and `expand --trigger` leave a missing file uncreated and report that it is missing. A path that is a directory is refused. `snippet add` checks `--trigger` and `--text` before it creates anything. The first add on a new file also writes the built-in examples `:eml`, `:tdate`, `:hello`, and `:func`, the same examples the app writes on a first launch. A library selected with `--library` or `DEVTYPE_STORE_DIR` keeps its backups in a `Backups` folder next to that file.

### Commands

```text
devtype-cli [--json] [--library <file>] <command>

status
group list
secret list
snippet list [--group <name>] [--limit <n>]
snippet search <query> [--limit <n>]
snippet get <id-or-trigger>
snippet add --trigger <trigger> --text <body> [--title <title>] [--group <name>]
            [--enabled true|false] [--case-sensitive true|false]
            [--propagate-case true|false] [--word-boundary true|false]
snippet set <id-or-trigger> [--text <body>] [--title <title>] [--trigger <trigger>]
            [--group <name>] [--enabled true|false] [--case-sensitive true|false]
            [--propagate-case true|false] [--word-boundary true|false]
snippet remove <id-or-trigger>
expand (--trigger <trigger> | --text <body>) [--typed <typed>] [--now <iso8601>]
       [--clipboard <text>] [--allow-disabled]
repl
```

`snippet list` and `group list` show user snippets and groups. Secrets are not rows in those lists. `secret list` is id, title, and whether the secret is enabled.

`snippet get`, `set`, and `remove` take a snippet id or a trigger. An id match is exact. A trigger match prefers the exact spelling, then a unique case-insensitive match. Two matches is an error that names the ids. Two case-sensitive spellings, such as `Hi` and `hi`, are allowed to coexist, so `get HI` matches both.

`snippet add` uses the trigger as the title when you omit `--title`, turns word boundary on, and puts the snippet in **General**. `--group` with a new name creates that user group. There is no command to rename or delete a group. Removing the last snippet leaves the empty group. `snippet set` needs at least one change. An exact trigger already in the library is refused. A case-insensitive match is also refused when neither snippet is case-sensitive.

A search query that starts with `-` is read as a flag until you put `--` in front of it:

```sh
./Scripts/devtype snippet search -- -tag:work
```

Search includes disabled snippets. An empty query is a usage error.

### Secrets

`secret list`, and `snippet get` of a secret's id, print metadata only: no trigger, no replacement, and no value. `snippet set`, `snippet remove`, and `expand` refuse a secret id. Adding a snippet into the reserved secret group is refused. The command never asks you to type a secret, never prints one, and does not open the keychain.

### Expansion

`expand --trigger` renders a saved snippet. `expand --text` renders the text you pass and does not open a library. Expansion does not read the clipboard. Pass `--clipboard` when the template needs that text. `--now` is an ISO-8601 time for date tokens; omit it to use the current time. `--typed` changes case only when that snippet was saved with `--propagate-case true`.

A disabled snippet, or a snippet in a disabled group, is refused unless you pass `--allow-disabled`. An image snippet is refused; the app pastes those. A template that needs fill-in fields returns the rendered text and the fields. The command does not prompt.

### JSON, repl, and exit status

`--json` prints one pretty-printed JSON object on stdout. Failures then go to stdout as well, including a usage error when the argument list contains the token `--json`. Without it, `expand` prints the rendered text followed by a newline, lists are tab-separated, and other errors are `error: …` on stderr.

Exit status is 0 for success, 2 when the arguments are wrong, and 1 for any other failure.

`repl` reads one command per line until `quit`, `exit`, or end of input. Blank lines are ignored. It keeps `--json`, `--library`, and `--allow-disabled` from the way you started it. A line can pass its own `--library`. A line cannot turn those session flags off. The greeting is on stderr, so a JSON session's stdout stays the command results. Leaving the repl exits 0 even when a line failed; read each line's own result.

The command does not import or export a library, and it does not create, edit, or delete secrets. Flag values may be written as `--flag value` or `--flag=value`. On, off, and the other yes/no flags accept `true`, `false`, `yes`, `no`, `1`, and `0`. `--limit` is a positive integer up to 100000.
