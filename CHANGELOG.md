# Changelog

Curated notes for each tag live in `docs/releases/<tag>.md`. The publisher reads that file. This changelog matches it. Older tags are linked, not copied.

## [Unreleased]

## [1.7.0]

**DevType 1.7.0 — local and opt-in cloud AI, richer snippets, library packages, and an accessibility pass**

Full notes: `docs/releases/v1.7.0.md`. About 400 pull requests merged since 1.6.1 land together. Highlights: downloadable local models that run in a separate process; opt-in cloud AI with your own key and redaction before sending; an inline rewrite bar; native rich-text snippets; trigger aliases, parameterized triggers and a conflict picker; context macros and approved shell macros; `.devtype` packages, mounted folders and three-way merge; Typinator, aText, Alfred folder and macOS Text Replacement importers; Dictation History and Transcription Studio; an in-app updater with rollback.

### Library & sync

- **`.devtype` library packages.** Save As, Move and "Migrate to package" write the library as a `DevTypeLibrary.devtype` Finder package holding `snippets.json` (or, in the per-group layout, a manifest and one file per group), `Images/`, `muted-apps.json`, `preferences.json` and, only when opted in, `secrets.syncvault`. The mute list and the allowlisted portable preferences travel only inside a package. While the library is the local default or a loose synced `.json` file, both stay in Application Support exactly as before, so an upgrade keeps the existing mute list. Leaving a package (Stop Syncing, or linking a loose `.json`) copies the package's mute list back to Application Support.
- **Delivery rules and macro counters travel in packages.** A `.devtype` package also carries `injection-policies.json` (per-app delivery rules) and the `%counter%` values inside `preferences.json`. The first launch with a package library that has no `injection-policies.json` copies the existing rules from Application Support into it. Counter changes are written to the package at most every half second, not on every expansion.
- **Package sidecars are restored only when chosen.** Importing a `.devtype` package offers its muted apps, portable preferences and per-app delivery rules as separate checkboxes in the import preview. Delivery rules are never pre-selected, because they replace the local rules. All of them are applied only after the snippets are saved. An unreadable `injection-policies.json` is reported in the import summary.
- **Full-library package exports include the encrypted secret vault.** When secret sync is on, exporting the whole library as `.devtype` or `.devtype.zip` copies `secrets.syncvault` into the export unless you untick it, and the export summary says so.
- **Downgrade-safe location.** `devtype.storeFileURL` stores the `snippets.json` inside the package, not the package directory. A build without package support then still opens the same library. This holds for the single-file layout only: older builds cannot open a per-group package. This build accepts either form.
- **Security impact: opt-in encrypted secret sync.** Turning on secret sync exports Keychain-backed secret values into `secrets.syncvault` in the synced folder. The vault is sealed with AES-GCM (CryptoKit). The header (format, version, KDF algorithm, iteration count, salt) is authenticated as AAD. The key is derived from a user passphrase with PBKDF2-HMAC-SHA256 (`SecretVaultBackup.deriveKey`), 600,000 iterations by default; vaults claiming fewer than 100,000 or more than 5,000,000 are refused. The passphrase is never written to the package, the synced folder or `UserDefaults`. Unlocking requires the biometric gate. Anyone who obtains the synced folder can mount an offline guessing attack limited only by passphrase strength. The feature is off unless the user enables it.
- **Per-group directory libraries never delete what they did not write.** Saving a per-group directory library removes a stale `groups/*.json` only when it is byte-identical to the version DevType last wrote or read. A group file another Mac synced in meanwhile is kept and loaded. A missing or evicted directory location is reported as missing, not treated as an empty library.

### Scope rules

- **Window-title scope.** A snippet or group can be limited to, or kept out of, windows whose title matches a pattern (substring or `*` glob). The title is read through Accessibility and cached per window, so matching never waits on it.
- **Regex window-title and executable rules.** A window-title pattern that starts with `regex:` is now a case-insensitive regular expression (evaluated by the linear-time `LinearRegex`, compiled once per library snapshot). This changes the meaning of an existing pattern that already began with `regex:`: it used to match that literal text as a substring. Espanso `filter_title` and `filter_exec` rules import as these regex and executable-path rules, and the import preview's App Rules tab maps Espanso app filters to bundle IDs.
- **Mixed-version sync drops the new scope fields.** The regex window-title and executable-path scope lists are optional fields with no `schemaVersion` bump, the same convention as earlier scope fields. A Mac running an older build that saves the shared library writes it without them, so those rules are lost for every Mac. Update every synced Mac before adding them.
- **Browser-URL rules.** The scope sheet offers URL rules for Safari, Chrome, Arc, Brave, Edge, Vivaldi, Opera, Orion, Firefox and Zen, and for installed web apps. The address is read through Accessibility. If it cannot be read, a URL rule fails closed: the snippet does not fire.
- **Security impact.** URL rules need no new permission: DevType sends no Apple Events to browsers. A cold-cache check waits at most 0.25 s before the trigger is erased. Provisioned Developer ID builds gain one entitlement, a Keychain access group for opt-in iCloud Keychain vault sync; local builds and the current release workflow do not have it.

### Delivery

- **Per-app delivery rules.** General > Delivery Rules picks the delivery backend (Auto, Unicode Typing, Clipboard Paste) and the paste shortcut, globally or per app. An app rule is authoritative for the backend, Auto included. A rule with no shortcut uses the global one. A rich snippet (formatting or images) always pastes through the clipboard, even under a Unicode Typing rule.
- **Inline key macros run in order.** A typed snippet such as `Jane%key:tab%Doe` now types `Jane`, presses Tab and types `Doe` into the next field, instead of being refused. Supported keys: Return, Tab, Shift-Tab, Escape, Space, the arrows, Delete, Forward Delete, Home, End, Page Up and Page Down; at most 32 per expansion. Command, Control, Option and Fn chords and function keys are never pressed, and imports flag them as unsupported. A key that follows text DevType could not confirm (Unicode typing, or a paste the app does not let it read back) is pressed only when that app's **Post-Paste Actions** delivery rule is **Cursor & Trailing Keys**; otherwise the expansion stops there. A Tab that lands on something other than an editable text field, or on a password field, also stops it. A stopped expansion is announced to VoiceOver and is not undoable.
- **Security impact: secrets never run inline keys.** Secret snippets, Inline Search, the palette and hotkeys still press keys only at the end of a snippet and refuse an inline key before typing anything, so a password cannot land in whatever field a Tab moves to.
- **No keys after a paste DevType cannot confirm.** After a paste Accessibility cannot read (Chrome, Electron, terminals), DevType moves the caret or presses trailing `%key:` macros only if the **Post-Paste Actions** delivery rule allows it, globally or for that app. It is off by default, matching earlier builds. The hidden default `devtype.inject.actionsAfterUnverifiedPaste` overrides the rule. The per-host settle delays it waits (`DevTypePostPasteSettleSeconds`, `DevTypePostPasteSettleOverrides`, and per-bundle profiles in `inject-timing.json`) are hidden tuning knobs with no UI.
- **`inject-timing.json` schema 2.** The file now also stores per-bundle settle profiles. An older build sees a newer schema, moves the file aside, and starts measuring paste latency from scratch. Nothing else is lost.

### Expansion

- **At most 128 parameterized triggers fire per library.** Parameterized triggers (`:pr{num:digits}`-style) now compile into the matcher only up to `ParameterizedTriggerMatcher.maxCompiledParameterizedTriggers` (128), in library order, because each one is scanned on the event-tap thread after every literal miss. This is a behaviour change: the 129th and later enabled parameterized triggers no longer fire. They are not shown in the editor; they are named only in `silentNoExpandDiagnostics` (reason `parameterized-trigger-budget`, hashed). Invalid parameterized triggers are still skipped as invalid and do not count against the cap.

## [1.6.1]

**DevType 1.6.1 — backlog consolidation: speech output, import workbench, fill-in preview, and safety fixes**

Full notes: `docs/releases/v1.6.1.md`. Fifty reviewed pull requests from the backlog land together with the Waylode terminal fix. Highlights: on-device speech output with Stop Speaking and Speak Selection; push-to-talk, Escape cancel and cancel on sleep or quit for dictation; DevType JSON, Raycast, CSV and Alfred importers and an Espanso/TextExpander migration workbench; a live-preview fill-in panel; Markdown rich text; group expansion policy; onboarding and Home checklist; off-main-thread store work. Integration fixes: CRLF CSV import, permission restore on unreadable libraries, opt-in selection monitor, plain-text default for existing snippets, group save no longer changing expansion behaviour, and fill-in copy.

### Delivery

- **Waylode (formerly GitPulse) terminals are recognised as terminals.** `dev.vbcr.waylode` (and its Labs build), `dev.vbcr.gitpulse` and `com.gitpulse.desktop` join the IDE list in `AXContextChecker`, so a focused xterm.js input (`AXTextArea` labelled "Terminal input") takes the clipboard path directly instead of first attempting an Accessibility write that reports success without reaching the session. Waylode's other fields, including its prompt box under agent terminals, are not classified as terminals, because the decision follows the focused field and its label, not the whole app.

### Continuous integration & build tooling

- **Swift build caches are strictly isolated by runner and Xcode.** A macOS 14 restore prefix could load a macOS 26 build cache. `Scripts/ci-cache-key.sh` keys caches by runner OS, architecture, runner label, and Xcode version in `.github/actions/swift-build-cache/action.yml`, `.github/workflows/ci.yml`, and `release.yml`.
- **Shared hygiene and bundle verification across local CI and workflows.** Script syntax (`sh -n`), plist linting (`plutil -lint`), and file hygiene are unified into `Scripts/ci-hygiene.sh`. `Scripts/purge-stale-module-cache.sh` purges cross-SDK compiler module caches before test runs, and `Scripts/verify-packaged-bundle.sh` validates the packaged `.build/DevType.app` bundle structure, codesign validity, and embedded resources.
- **Dedicated self-tests** added to the local CI suite: `Scripts/test-ci-cache-isolation.sh`, `Scripts/test-purge-stale-module-cache.sh`, and `Scripts/test-verify-packaged-bundle.sh`.
- **Automated commit and PR attribution disabled for Claude Code.** Added tracked `.claude/settings.json` configured with `"attribution": { "commit": "", "pr": "", "sessionUrl": false }` to suppress automated co-authorship trailers across Claude Code versions (including < 2.1.281), and updated `.gitignore` to keep machine-local `.claude/*` state uncommitted.
- **Repository hygiene and `.gitignore` exclusions.** Expanded `.gitignore` to comprehensively exclude internal working reports (build reports, wave reports, audit reports, branch and release reports), GitPulse local state and task board definitions (`.gitpulse/`, `tasks/`, `*.tasks.json`), git worktrees, benchmark caches, and agent plan scratchpads.

### Documentation & acknowledgements

- **Third-party component acknowledgements.** Added explicit attributions in `LICENSE` and `README.md` for SnipKey Kit (abbreviation matching, macro rendering, keyboard layout buffer, Hangul composition, sync helpers), Google Gemini Jot (macOS dictation workflow inspiration), whisper.cpp (local speech-to-text), and Yams (Espanso YAML parsing).
- **Updated copyright holder** in `LICENSE`.

### Command line

- **Checkout command for the snippet library.** `devtype-cli` reads and writes the library the app uses, through `SnippetStore` and `MacroRenderer`. `./Scripts/devtype` runs the built binary. The product is not named `devtype`, and packaging does not put it in `DevType.app` or the disk image.
- **Secrets stay in the keychain.** `secret list` prints metadata. Set, remove, and expand refuse a secret id. The command does not accept or print a value.
- **A missing library is not created by a read.** The first `snippet add` on a new file also writes the built-in examples (`:eml`, `:tdate`, `:hello`, `:func`).

## [1.5.0]

**DevType 1.5.0 — Safari delivery hardening, voice dictation recovery, and verified replace**

The GitHub artifact follows the project's existing ad-hoc signed, unnotarized distribution policy. Gatekeeper may reject it. Notarization stays off (9c73c04). Local packages use the available Apple Development identity.

Safari delivery hardening (field report 2026-10-25, 1.3.0 build 389, macOS 27.0.1: a Safari proofread was refused because the paste target resolved to Safari's window, and typed expansions in Safari were mostly delivered unverified), voice dictation hardening on macOS 27, eager clipboard publication with marker precedence, and the live Safari test harness.

### Typed expansions

- **Input arriving mid-expansion is seen again.** A real event tap on Apple silicon delivers `CGEvent.timestamp` in mach ticks (build 438 logged `ratio=0.0240`), and the engine read it as nanoseconds, so the guard that aborts an expansion when you type after it armed could never fire. The input clock now measures the unit on the first real event, converts, and logs both ratios once per launch.
- **A field WebKit replaces is followed only when it is the same control.** One owner (`ControlIdentity`) decides for the erase, the paste, the delivery check and the AI confirm. Same process, text role and frame, and no contradicting host identity (`AXDOMIdentifier`, `AXIdentifier`, placeholder, parent role). A different control re-rendered at the same frame is refused.
- **Typing that outruns an expansion keeps its terminator.** If the type-ahead hold gives up on a key in the same app before anything was written, the expansion is abandoned and the swallowed key is posted back, then the held keys. Whether a post from the tap reaches the app before the key that ended the hold is not yet verified live. A click still drops the terminator rather than risk typing it where the caret went, and a hold that ends because focus left the app (a fill-in panel, another app) is left to the expansion's own checks. A wait for a previous unread paste is capped at half the hold (0.175 s), after which the expansion publishes over it, as every expansion did before the wait existed.
- **A partial erase is put back only where the field proves it.** The restore needs the field to equal its pre-erase state minus exactly the posted keys (one settle re-read for a mirror one key behind). An unreadable field or an overstated count gets the plain refusal.
- **A stale read right after an AX write is no longer a verdict.** It waits one settle before an app is condemned as lying, so a landed write is not erased into.
- **Fewer silent misses.** A Secure Input release is read live instead of waiting up to 350 ms for the poll; a key swallowed into type-ahead no longer aborts the expansion it waits on; paused, suspended and autorepeat input clear a half-typed trigger; Fn/Globe resets it; a key with no character (a dead key) counts as input.
- **Every abort is counted.** Matched-but-not-expanded now carries a reason for user input after arm, focus moved, gate refused, render failed, fill-in aborted, and AI refused (including the planner's refusal).

### AI rewrite (proofread and friends)

- **The source app's window is not a paste target.** Waiting for focus to return treats a window, sheet, drawer, popover or application element as focus that has not arrived. The selection's own element is kept from the read, focus is put back on it only when the host's answer confirms it and only if you have not acted since, and focus is read again before ⌘V. A refusal logs where the settle stopped and how long it took.
- **A replace is checked after it pastes.** If the field still holds the original after the miss window, the result stays on the clipboard with a "didn't land" notice and is never pasted twice. The result stays on the board for the whole window, and no miss is called once the clipboard has changed hands. In Safari the check uses its proven read mirror; Chromium/Electron mirrors that lag stay untrusted.
- **Autorepeat of the accept key does not cancel the delivery it started.**

### Clipboard

- **Snippets are published directly again.** A lazily provided payload (tried and reverted on this branch) made the reading app wait on DevType's main thread (1.57 s in a 1.5 s blocked-main-thread test) and left nothing behind on a crash.
- **The clipboard markers come first.** Concealed/Transient markers now precede the payload inside one item, so a clipboard manager never sees a secret unmarked (2.4% of samples before).
- **Your clipboard comes back on quit.** A paste still holding the board when DevType quits is restored in `applicationWillTerminate`.
- **⌘V is found on Dvorak-QWERTY-⌘ and similar layouts** (the key is resolved under Command).
- **A copy you make while a paste is publishing is not lost**, and image snippets go through the same checked publication.

### Voice dictation

- **Dictation records again on macOS 27.** The microphone tap ignores the requested buffer size and delivers 100 ms (4,800 frames at 48 kHz); the capture pool refused every such buffer, so each session recorded nothing and said "No speech detected". The pool is now sized from the hardware format (verified on the built-in mic: 48,000 frames in 3 s).
- **A failed capture says what failed.** A refused buffer, a full ring, a switched or stalled microphone, and a missing input device each have their own message; "No audio was captured" is kept for a stop before the first buffer, and "No speech detected" only for audio that held no speech.
- **A microphone that goes quiet stops the session at once** — before or after its first buffer — after 2.5 s for wired inputs and 6 s for Bluetooth/AirPlay, instead of waiting for you to finish talking into nothing.
- **Switching or losing the microphone mid-dictation keeps recording.** The new default input is reopened into the same recording (at most twice per session) and the missing interval is measured from the tap's timestamps. Starting while the device is still settling (Core Audio -10868) is retried instead of reported as no microphone.
- **The end of every recording is kept.** The resampler's withheld tail is flushed for the recording and the Gemini upload, and clips shorter than one FLAC block are no longer uploaded as an empty file.
- **Apple Speech no longer asks to download a model that is installed.** The locale's asset is reserved before its status is read.
- **The live preview survives a pause**: only immediately failing recognition tasks count toward giving up.
- **Newer diagnostics no longer erase history.** Voice terminal records and activity history skip and count an entry they cannot read instead of discarding the file. Builds up to 1.3.0 still discard on first read of a file written by this version.
- The macOS 27 `installAudioTap` is used where available; `DEVTYPE_HARDWARE_MIC=1` and `DEVTYPE_HARDWARE_MIC_SWITCH=1` run the opt-in real-microphone tests (the latter briefly switches the default input and sample rate, and restores them).

### Diagnostics and tooling

- `Scripts/safari-harness.sh` drives the installed DevType against a local test page in Safari (plain input, textarea, contenteditable, node-swapping and SPA fields, fast typing, Secure Input, held modifiers, AI proofread) and reports field contents, clipboard restore and the relevant log lines. It types on your machine: run it yourself, `--dry-run` first.
- AX elements carried across threads go through one `AXElementHandle`, which clears the Swift 6 `Sendable` warnings.

## [1.3.0]

See [docs/releases/v1.3.0.md](docs/releases/v1.3.0.md).

## [1.2.1]

See [docs/releases/v1.2.1.md](docs/releases/v1.2.1.md).

## [1.2.0]

See [docs/releases/v1.2.0.md](docs/releases/v1.2.0.md).

## [1.1.0]

See [docs/releases/v1.1.0.md](docs/releases/v1.1.0.md).
