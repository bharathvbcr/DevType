# Changelog

Curated notes for each tag live in `docs/releases/<tag>.md`. The publisher reads that file. This changelog matches it. Older tags are linked, not copied.

## [Unreleased]

## [1.6.0]

**DevType 1.6.0 — AI results that stay on your text, guided permission and secrets setup, and accessibility controls**

Full notes: `docs/releases/v1.6.0.md`.

### AI tools and proofreading

- **Earlier text no longer turns up in new results.** Prompts no longer quote sentences from past AI results, the text around the cursor or the page address.
- **Nothing selected means nothing changed.** The AI shortcut now asks you to select text. Before, it rewrote the text around the cursor and pasted a second copy beside it.
- **Rejected results leave the screen.** If a result fails DevType's checks, the preview clears and Replace is off. The check now also runs while the result is still arriving. If a connection drops partway, the text so far stays with an error message.
- **Model notes stay out of your text.** Reasoning blocks, chat control tokens and common opening lines such as "Here is the corrected text:" are removed. An answer that the model reports as cut off is a failure and is not inserted.
- **The right text is picked up.** DevType no longer uses an earlier selection when the app reports that nothing is selected, or old clipboard contents when it copies a selection for you.
- **Embedded models** keep emoji and non-Latin letters intact, and accept longer text.
- **Voice commands** work when dictation adds a full stop, as in "Dev, rewrite this." "Proofread final insertion" now works on the last inserted text.
- **Suggestions** no longer repeat what you typed, and they keep the space before the next word.
- **Long selections with Ollama** are no longer cut short without notice. DevType asks for a larger context when it needs one, and says so when the text is too long.
- **Cloud results with a damaged private value** (an email address, phone or card number that DevType had hidden) are no longer inserted directly. The preview shows them with a warning; without a preview you get an error.
- **Anthropic works again.** The default model, Claude 3.5 Haiku, was retired by Anthropic. The default is now Claude Haiku 5.5, and requests no longer include a setting that current Claude models refuse.
- **Dictation cleanup** now catches most cases where the model answers what you said, or where text appears after a silent recording. It is less likely to drop a word before "sorry" when you are apologizing.
- **"Proofread final insertion"** stops when it can tell that you moved to a different field.
- **Typed AI triggers** no longer use text you had selected but have since sent or typed over.
- Results from a copied line are always previewed first, because some editors copy the whole line when nothing is selected.
- The compact AI preview uses its full width for the title, fits its content, and opens in full when VoiceOver needs it.

### Permissions and setup

- **Reset stale permissions from inside DevType.** When a switch looks on in System Settings but macOS still blocks DevType, Permission Recovery and Setup now offer **Reset Permissions…**. It clears DevType's own entries for the text expansion permissions that are not working, relaunches, and lets you allow them again. No Terminal needed.
- **Open at Login in Setup.** The last step has an opt-in switch that shows the real state, including when macOS is waiting for your approval.
- **Set Up Voice… in Setup.** The last step shows your dictation shortcut and leads straight to the voice options.
- **Updated permissions guide** covering the Permissions pane, Open at Login, Post Events, the reset button, and what to do after denying the microphone.
- **Permissions tab.** Preferences now has one place that shows what macOS lets DevType do, what is missing, and the one step that fixes it, including voice dictation and Open at Login.
- **Clickable status.** The status at the bottom of the Preferences sidebar opens the Permissions tab, works from the keyboard, and updates while System Settings is open.
- **Open at Login tells the truth.** When macOS is waiting for your approval, the switch stays on and a button takes you to Login Items. Copies of DevType that are not installed explain why the option is unavailable.
- **You are told when expansion stops.** If a required permission is turned off after setup, DevType says which one, and a new Fix Permissions… menu item appears. It also tells you when expansion works again.
- **Clearer limited mode.** Home and Preferences now say when terminal paste and cursor placement are off because Post Events is missing, instead of showing Active.
- **Voice setup on Home.** An optional row under Getting Started shows what voice dictation still needs. It does not count toward your progress.
- The Hotkeys tab now shows the Voice Dictation shortcut, with a button to change it in the Voice tab.
- Diagnostic reports include the Open at Login state.
- `devtype://preferences?tab=permissions` and `?tab=accessibility` open the new tabs, and Command-0 selects the tenth tab.
- Setup returns after macOS quits and reopens DevType to apply Input Monitoring, instead of leaving no window.
- Setup's last page now says what is true: blocked without Accessibility, partly set up without Input Monitoring or while the listener is stopped, and paused with a Resume button when expansion is paused.
- After a refused Input Monitoring request, Setup leads with Open Settings, and it remembers the choice to continue without Input Monitoring.
- Setup offers Reset Permissions prominently only when an old entry in System Settings is a likely cause. Otherwise it is in Troubleshooting details.
- Text size is on the first page of Setup for every install, and the other pages link to text size, contrast and speech options.
- Setup names the other running copy of DevType, gives its location and can show it in Finder.
- Setup uses one name for each permission in English, Korean and Japanese.
- The Open at Login switch in Setup shows the real state, and an existing login item can be turned off from a copy outside Applications.
- Setup's buttons and starter triggers wrap at larger text sizes, and each page opens at the top.
- Escape on a completed Setup finishes it instead of recording it as skipped. In the try-it box, the first Escape clears the text.
- VoiceOver reads each Setup page in full, and announces new buttons and a login item approval.
- Permission Recovery now says when expansion is paused and offers **Resume**, instead of reporting a failure.
- Permission Recovery explains problems in plain language. Technical details are on the Diagnostics tab and under More troubleshooting.
- The recommended action in Permission Recovery appears at the top, above the permission list, and only one kind of button is emphasized at a time.
- In Permission Recovery, **Reset Permissions…** and **Relaunch** are recommended only when a permission is still off after you return from System Settings, not right after a first request.
- VoiceOver announces a permission change once DevType is in front again, instead of speaking over System Settings.
- Home shows **Resume** and says expansion is paused in the try-it area and checklist, instead of describing a missing permission. When DevType is not listening although every permission is allowed, the button is **Open Permission Recovery**.
- Permissions outside Setup now use the same names as System Settings: Accessibility and Input Monitoring, plus Post Events.
- Korean: "Complete Setup…" no longer reads as if setup were already done. Japanese: the relaunch hint now says to restart DevType.
- Preferences > Permissions now offers Relaunch DevType when a permission is still off after you return from System Settings, instead of only sending you back to a switch that may already be on.
- Preferences > Permissions highlights only the next required permission; optional ones no longer look equally urgent.
- Without Input Monitoring, Preferences now says that typed triggers are off while the Command Palette and hotkeys still work.
- VoiceOver now announces permission and Open at Login changes made in System Settings when you return to Preferences > Permissions, and keyboard focus moves to the next action when a granted permission's button disappears.
- Preferences now offers to turn on Open at Login only when DevType is in the Applications folder, matching Setup.
- The Secrets window's sync status and setup steps wrap instead of being cut off, including at larger text sizes.

### Secrets

- The Secrets window marks secrets that have no value on this Mac and offers to unlock the library's encrypted sync vault when that is where they may be.
- Copying or expanding a secret without a value now explains a locked sync vault, and tries again once you unlock it.
- The Secrets window shows whether secrets sync between your Macs, with a button to set it up. The iCloud key-sharing switch is hidden in builds that cannot use it.
- Snippets settings can change the sync passphrase after Touch ID or your login password. If the change fails, the old passphrase keeps working.
- Entering a wrong sync passphrase now explains what to do if you forgot it.
- Turning off secret sync warns you when the sync vault may hold the only copy of a value, and offers to unlock and sync first.
- DevType shows when your secrets were last backed up. It reminds you about secrets that exist only on this Mac until you export them or choose Not Now.
- Vault Recovery offers only the actions that can fix the current problem: unlock the keychain, authorize access, or restore and reset.
- A locked login keychain is now shown as locked, with a button to unlock it, instead of as a healthy vault.
- **Secret protection explains what is missing.** If your Mac has no login password, no enrolled fingerprint, or a sensor that is locked out or disconnected, Preferences and the protection popover say so. When the fix is in System Settings, they offer a button to open it.
- **Ask every time.** Preferences > Snippets > Secrets can now ask for Touch ID or your password on every copy instead of reusing a check for 30 seconds.
- **Choose how long a copied secret stays on the clipboard**: 15, 30, 60, 90 or 180 seconds. Making either setting looser needs authentication while DevType requires it for secrets.
- **Safer passphrases.** Passphrase sheets have a Show button and tell you whether a new passphrase is weak, fair or strong. A passphrase of only spaces is no longer accepted.
- **More ways to reach your secrets**: Manage Secrets in Preferences, Manage Secrets and Add Secret in the Command Palette, an add button in an empty Search Secrets panel, and Add Secrets in the import summary when secrets were skipped.
- **Clearer cloud API key set-up** in AI preferences: open the provider's key page, test a saved key, reuse your Gemini key from Voice, and confirm before deleting. A key that could not be checked because you were offline or rate limited is now kept.
- Secret protection settings now name what your Mac actually uses instead of always saying Touch ID.
- Sleep, the display turning off, screen lock and switching users now lock the sync vault and remove a copied secret from the clipboard. **Lock Secrets Now** clears the copied secret too.
- The timer that clears a copied secret keeps counting while the Mac sleeps.

### Voice

- When a missing permission, key or model stops dictation, the voice HUD now shows a button that goes straight to the fix. Read Aloud does the same for the Accessibility permission and its local voice engine.
- On Macs where an organization or Screen Time blocks the microphone or speech recognition, dictation now says so instead of pointing to a setting you cannot change.
- Push-to-talk no longer goes silent the first time you use it. If you let go of the key to answer the macOS permission prompt, DevType tells you when the microphone is ready and never starts recording on its own.
- Choosing Local Whisper without its model downloaded now stops before recording and says whether the model is missing or still downloading.
- If Local Whisper cannot run and Apple Speech transcribes instead, the HUD names the engine that was used.
- Gemini dictation checks for an API key before asking for consent to upload audio.
- **Dictation Setup.** Preferences > Voice now opens with a card that says whether you can dictate with the selected engine. If you cannot, it lists each missing step with a button for it.
- **Test your microphone.** The card names the microphone in use and shows its level for up to ten seconds. Nothing is recorded or saved.
- Voice permission buttons now appear only when they can do something. A permission that your organization or Screen Time controls says so.
- Local Whisper picks a multilingual model the first time you choose it for a language other than English, and warns when an English-only model does not match your dictation language.
- Apple Speech now says whether its model needs downloading, is downloading, is temporarily unavailable, or cannot run on-device for your language.
- If Google cannot be reached or is rate-limiting, you can choose Save Anyway to keep a Gemini API key unverified. Keys that Google rejects are still never saved. A new button opens the page where you can get a key.
- Voice preferences explains why the dictation shortcut does nothing when none is set, keyboard shortcuts are turned off, or keyboard monitoring is not running.
- The voice documentation now says that Local Whisper runs inside DevType and that the dictation shortcut is in Preferences > Voice.
- Read Aloud no longer stops a new reading when an earlier one ends late, and its highlight follows whole words in order.
- The voice HUD says when your chosen voice is not installed on this Mac and another one is used.

### Accessibility

- New Accessibility tab in Preferences: set text size, contrast, motion, transparency, spoken feedback, timing, and sounds for DevType in one place.
- Make text in DevType's windows and panels 110%, 125%, or 150% of the standard size. The change applies right away.
- Increase contrast, reduce motion, reduce transparency, or differentiate without color in DevType only. Settings already on in macOS always stay on.
- Choose how long messages stay on screen, how long Backspace can undo an expansion, and how long DevType waits before expanding a trigger that starts a longer one. No Terminal command or relaunch needed.
- The VoiceOver feedback setting in General is now called Expansion announcements, and a separate setting covers messages and tasks.
- Preview the dictation start, finish, and failure sounds, or use the macOS alert sound if you rely on the screen flash.
- The macro palette, completion suggestions, Transcription Studio timestamps, and empty lists now make room for larger text.
- AI previews open in the full, keyboard-operable panel when VoiceOver, Switch Control, or Full Keyboard Access is on. A new setting, **Show previews in** (Preferences > AI), makes that the choice for everyone.
- Escape cancels the inline rewrite bar without clicking into it, and VoiceOver announces when a result is ready or has failed.
- The inline rewrite bar grows with the text size and wraps its buttons instead of clipping them.
- Scrolling no longer dismisses warnings and errors, and a click dismisses them only once they have been up long enough to read.
- **Show Last Message** in the menu bar menu brings back the latest warning or error that DevType showed as a pop-up message since you opened it.
- Messages and the voice HUD follow the new message duration setting.
- DevType's spoken messages can be limited to warnings and errors, and spoken shortcut hints can be turned off. Expansion announcements and spoken messages sync with your library; text size, contrast, motion, transparency and message duration stay on each Mac.
- Dictation has distinct sounds for start, finish, and failure. An option restores the macOS alert sound, which can also flash the screen.
- Keyboard focus returns to the Request button (or another control that was only briefly disabled) when a permission request ends, instead of staying on an unrelated control. After a grant it moves to the next control.
- Requesting Microphone or Speech Recognition from the keyboard in Setup no longer moves focus to Finish.
- VoiceOver now says when Microphone or Speech Recognition access changes in System Settings, once DevType is active again.
- With VoiceOver on, Test Microphone tells you to speak before it starts listening, and the button explains that it listens for 10 seconds.
- Home keeps keyboard focus on Getting Started rows, starter triggers and snippet rows when you return to DevType or a status changes.

### Snippets, import and export

- **Expansion sound and confirmation.** Preferences > General can play a sound or show a short message when DevType confirms that a snippet expanded. Some apps, such as Chrome, do not let DevType confirm it. Both are off by default, and a secret snippet is never named.
- **Export to TextExpander, Raycast JSON, Alfred and TSV.** Espanso exports now use Espanso's own variables. DevType names the macros that the chosen format cannot keep, and exports them as plain text. Secret snippets are never exported to these formats.
- **Typinator and aText imports** turn counters, case changes, nested snippets and inline scripts into DevType macros. A condition becomes a choice you make when the snippet expands. Imported scripts need your approval before they run.
- DevType can import tab-separated (`.tsv`) files.
- Fill-in fields marked to remember their last value keep it after DevType quits. The values stay on this Mac, unencrypted in a file only your account can read.
- Holding Option, Shift, Control or Command while a snippet expands no longer deletes whole words or breaks the paste.
- Typing while a snippet is being inserted is held until the insertion finishes, for up to 1.6 seconds, and no longer arrives out of order.
- New Snippet from Clipboard and the search preview no longer ignore your clipboard after DevType restores it.
- The per-app rule that keeps or discards the character you type to trigger an expansion now also applies to snippets that use the clipboard.

### Diagnostics

- Crash reports are matched to the DevType process that crashed, so an old report no longer appears after a Force Quit. A report that macOS writes late is picked up.

## [1.5.0]

**DevType 1.5.0 — local and opt-in cloud AI, richer snippets, voice, library packages, and reliable delivery**

Full notes: `docs/releases/v1.5.0.md`.

### Status, setup and editing

- **The menu bar names the problem.** The button says "Vault Needs Repair", "Vault Needs Attention", "Library Needs Attention" or "Insertion Limited" instead of "Active" beside a warning badge, which looked like unfinished setup. The tooltip and VoiceOver explain each problem.
- **A lost or damaged vault key is reported.** A missing, mismatched or malformed vault key now shows in the menu bar and in Vault Recovery, which used to call the vault healthy. Vault Recovery opens Manage Secrets for these, where a backup can be restored or the vault reset.
- **Repair reports only what it verified.** Repair Secret Storage and Vault Recovery count an item as repaired only after it reads back without a password dialog. An item macOS still withholds afterwards is reported as still needing authorization.
- **No more reset prompt after a repair.** Manage Secrets kept the key status it had read before a repair, so a successful repair uncovered a banner offering to reset a working vault. A key macOS is only withholding is also no longer called missing, and the reset confirmation says when secrets are still recoverable or the vault is working.
- **Vault status refreshes sooner.** DevType checks the vault again after the keychain is unlocked, and when the menu opens while a problem is showing.
- **Security impact: tests cannot reach the user's keychain.** Under XCTest the default secret, writing-style and API-key stores no longer use the app's login-keychain items. Before, they shared the real vault key with the installed app. The shipped app's keychain access is unchanged.
- **Local updates keep your permissions.** `Scripts/install-app.sh` signs with the certificate the installed copy already uses instead of switching to a newly added one. A build that would clear the granted permissions is refused before the running app is touched, unless `DEVTYPE_ALLOW_PERMISSION_RESET=1` is set.
- **Voice permissions in Setup and Recovery.** The last step of Setup and Permission Recovery list Microphone and Speech Recognition, each with the button that works in its current state. Both are optional. Permission descriptions use the full width of their row instead of a narrow column.
- **Nothing is cut off in the snippet editor.** Behavior options, suggestions, tags and aliases wrap onto more lines instead of running past the edge. The form scrolls when it needs more room, and Cancel and Save stay in place. Trigger conflicts show the full sentence.
- **Rich-text snippets with images no longer look edited.** Opening one and changing nothing could show unsaved changes a second later, in the snippet editor and in the inspector, and ask before closing. Edits to the text, its formatting or an image still count.
- **Snippets page filters and tags stay readable.** Filters wrap when the list is narrow. Rows show the tags that fit and a "+N" for the rest, and group counts no longer disappear beside long names.
- **The template picker's group headers scroll with their templates.** On macOS 27, changing the text size while a header floated above the list raised an AppKit exception.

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

### Engineering detail: speech, import, editing and command line

#### Voice and speech
- **Speech output.** An on-device AVSpeechSynthesizer engine (#91) with pause and resume, a Speech Output card in Voice preferences for voice, rate, pitch and volume (#78), a menu-bar speaking status with one-click Stop Speaking (#79), and a Speak Selection hotkey (⌥⌘S) plus Command Palette and Snippet Editor triggers (#92).
- **Dictation control.** Modifier push-to-talk on the event tap (#53); a bare Escape cancels an active dictation (#100); dictation is cancelled on sleep, lock, user switch and quit (#101); sound cues no longer overlap an open microphone (#87).
- **Recovery and tone.** A recovery popover for dictations that were saved but not inserted (#42); output tone, verbatim mode and per-app tone overrides are wired into the request (#20); VoiceOver announcements in the HUD (#99); spoken dictionary rules are preserved across the pipeline (#64).

#### Snippets, import and editing
- **Import.** Auto-detecting importers for DevType JSON, Raycast JSON, CSV and Alfred archives (#41), and a migration workbench that translates Espanso forms, vars and `global_vars`, keeps TextExpander case adaptation, and reports per-item diagnostics (#46).
- **Fill-in.** A split live-preview fill-in panel and visual builder (#49); fill-in drafts resume, panels can be pinned, and multiline fields route keys correctly (#69).
- **Rich text.** Markdown-authored rich text compiled at expansion (#71).
- **Expansion policy.** Group-inherited expansion policy with custom delimiter sets (#62).
- **Palette and conflicts.** Snippet actions in the palette (⌘K), create-from-clipboard and fill-in copy (#40); inline trigger edit in the conflict resolver (#65). While the picker is on, the resolver marks snippets that share a trigger as "Asks" instead of naming a winner that does not exist.

#### App shell and preferences
- Plain-language onboarding with collapsible diagnostics (#45), an onboarding sandbox and a Getting Started checklist on Home (#38), cleaner window navigation and menu (#58), split AI preferences with the experimental Lappi switches gated (#72), a shared app selector (#67), a shared async activity coordinator with progress and cancel (#61), AI undo that survives source-app reactivation (#63), and theme-reactive surfaces (#17).

#### Performance and safety
- Store mutations and image staging run off the main thread (#94); single-candidate trigger conflict checks (#88); precomputed Markdown constructs for streaming AI output (#77); incremental prefix caching in live voice (#98); a shared local HTTP correction pipeline (#96).
- Symlink-safe image store confinement (#15), bounded image loading (#6), O_NOFOLLOW file-permission and trace writes (#7), and secure-text-field guards for selection reading (#76).

#### Delivery
- **Waylode terminals are recognised as terminals.** A focused xterm.js input in Waylode (formerly GitPulse) takes the clipboard path instead of an Accessibility write that reported success without reaching the session.

#### Build, CI and site
- CI cancels only superseded pull-request runs (#12); shell, Python and workflow static analysis (#28); a pinned SwiftLint/SwiftFormat baseline gate (#59); a native pre-commit hook and installer (#16); spec-gate auto-detection (#13); SHA-256 checksums published beside the release DMG (#27).
- Site accessibility: dark-mode accent contrast, semantic feature cards, wrapping mobile navigation, a non-sticky header, tinted controls with stronger borders, and a rem type scale for 200% text (#4, #9, #8, #47, #14, #19).

#### Fixes found during integration
- **CSV import read CRLF files as one row**, so DevType could not import its own CSV export.
- **Restoring permissions on an unreadable library file failed** after the O_NOFOLLOW change; the mode is now restored by path without opening the file, keeping the symlink refusal.
- **The background selection monitor stays opt-in.** The speech-trigger setting no longer turns it on for every user.
- **Existing snippets keep plain-text expansion.** A snippet without a stored format is plain text, not Markdown; bare URLs in substituted values are not turned into links.
- **Saving a group no longer changes how its snippets fire** unless the policy was changed.
- **Copy after the fill-in panel works.**
- **The pre-commit hook no longer runs its fixtures inside the commit's index.**
- **Speech Output settings now drive playback**, and push-to-talk state is cleared when a session is cancelled by Escape or at quit.
- An interior backslash in an image file name is a file-name character again, and the "Choose App" button uses an SF Symbol that exists.

#### Delivery

- **Waylode (formerly GitPulse) terminals are recognised as terminals.** `dev.vbcr.waylode` (and its Labs build), `dev.vbcr.gitpulse` and `com.gitpulse.desktop` join the IDE list in `AXContextChecker`, so a focused xterm.js input (`AXTextArea` labelled "Terminal input") takes the clipboard path directly instead of first attempting an Accessibility write that reports success without reaching the session. Waylode's other fields, including its prompt box under agent terminals, are not classified as terminals, because the decision follows the focused field and its label, not the whole app.

#### Continuous integration & build tooling

- **Swift build caches are strictly isolated by runner and Xcode.** A macOS 14 restore prefix could load a macOS 26 build cache. `Scripts/ci-cache-key.sh` keys caches by runner OS, architecture, runner label, and Xcode version in `.github/actions/swift-build-cache/action.yml`, `.github/workflows/ci.yml`, and `release.yml`.
- **Shared hygiene and bundle verification across local CI and workflows.** Script syntax (`sh -n`), plist linting (`plutil -lint`), and file hygiene are unified into `Scripts/ci-hygiene.sh`. `Scripts/purge-stale-module-cache.sh` purges cross-SDK compiler module caches before test runs, and `Scripts/verify-packaged-bundle.sh` validates the packaged `.build/DevType.app` bundle structure, codesign validity, and embedded resources.
- **Dedicated self-tests** added to the local CI suite: `Scripts/test-ci-cache-isolation.sh`, `Scripts/test-purge-stale-module-cache.sh`, and `Scripts/test-verify-packaged-bundle.sh`.
- **Automated commit and PR attribution disabled for Claude Code.** Added tracked `.claude/settings.json` configured with `"attribution": { "commit": "", "pr": "", "sessionUrl": false }` to suppress automated co-authorship trailers across Claude Code versions (including < 2.1.281), and updated `.gitignore` to keep machine-local `.claude/*` state uncommitted.
- **Repository hygiene and `.gitignore` exclusions.** Expanded `.gitignore` to comprehensively exclude internal working reports (build reports, wave reports, audit reports, branch and release reports), GitPulse local state and task board definitions (`.gitpulse/`, `tasks/`, `*.tasks.json`), git worktrees, benchmark caches, and agent plan scratchpads.

#### Documentation & acknowledgements

- **Third-party component acknowledgements.** Added explicit attributions in `LICENSE` and `README.md` for SnipKey Kit (abbreviation matching, macro rendering, keyboard layout buffer, Hangul composition, sync helpers), Google Gemini Jot (macOS dictation workflow inspiration), whisper.cpp (local speech-to-text), and Yams (Espanso YAML parsing).
- **Updated copyright holder** in `LICENSE`.

#### Command line

- **Checkout command for the snippet library.** `devtype-cli` reads and writes the library the app uses, through `SnippetStore` and `MacroRenderer`. `./Scripts/devtype` runs the built binary. The product is not named `devtype`, and packaging does not put it in `DevType.app` or the disk image.
- **Secrets stay in the keychain.** `secret list` prints metadata. Set, remove, and expand refuse a secret id. The command does not accept or print a value.
- **A missing library is not created by a read.** The first `snippet add` on a new file also writes the built-in examples (`:eml`, `:tdate`, `:hello`, `:func`).

### Engineering detail: Safari, clipboard and dictation hardening

#### Typed expansions

- **Input arriving mid-expansion is seen again.** A real event tap on Apple silicon delivers `CGEvent.timestamp` in mach ticks (build 438 logged `ratio=0.0240`), and the engine read it as nanoseconds, so the guard that aborts an expansion when you type after it armed could never fire. The input clock now measures the unit on the first real event, converts, and logs both ratios once per launch.
- **A field WebKit replaces is followed only when it is the same control.** One owner (`ControlIdentity`) decides for the erase, the paste, the delivery check and the AI confirm. Same process, text role and frame, and no contradicting host identity (`AXDOMIdentifier`, `AXIdentifier`, placeholder, parent role). A different control re-rendered at the same frame is refused.
- **Typing that outruns an expansion keeps its terminator.** If the type-ahead hold gives up on a key in the same app before anything was written, the expansion is abandoned and the swallowed key is posted back, then the held keys. Whether a post from the tap reaches the app before the key that ended the hold is not yet verified live. A click still drops the terminator rather than risk typing it where the caret went, and a hold that ends because focus left the app (a fill-in panel, another app) is left to the expansion's own checks. A wait for a previous unread paste is capped at half the hold (0.175 s), after which the expansion publishes over it, as every expansion did before the wait existed.
- **A partial erase is put back only where the field proves it.** The restore needs the field to equal its pre-erase state minus exactly the posted keys (one settle re-read for a mirror one key behind). An unreadable field or an overstated count gets the plain refusal.
- **A stale read right after an AX write is no longer a verdict.** It waits one settle before an app is condemned as lying, so a landed write is not erased into.
- **Fewer silent misses.** A Secure Input release is read live instead of waiting up to 350 ms for the poll; a key swallowed into type-ahead no longer aborts the expansion it waits on; paused, suspended and autorepeat input clear a half-typed trigger; Fn/Globe resets it; a key with no character (a dead key) counts as input.
- **Every abort is counted.** Matched-but-not-expanded now carries a reason for user input after arm, focus moved, gate refused, render failed, fill-in aborted, and AI refused (including the planner's refusal).

#### AI rewrite (proofread and friends)

- **The source app's window is not a paste target.** Waiting for focus to return treats a window, sheet, drawer, popover or application element as focus that has not arrived. The selection's own element is kept from the read, focus is put back on it only when the host's answer confirms it and only if you have not acted since, and focus is read again before ⌘V. A refusal logs where the settle stopped and how long it took.
- **A replace is checked after it pastes.** If the field still holds the original after the miss window, the result stays on the clipboard with a "didn't land" notice and is never pasted twice. The result stays on the board for the whole window, and no miss is called once the clipboard has changed hands. In Safari the check uses its proven read mirror; Chromium/Electron mirrors that lag stay untrusted.
- **Autorepeat of the accept key does not cancel the delivery it started.**

#### Clipboard

- **Snippets are published directly again.** A lazily provided payload (tried and reverted on this branch) made the reading app wait on DevType's main thread (1.57 s in a 1.5 s blocked-main-thread test) and left nothing behind on a crash.
- **The clipboard markers come first.** Concealed/Transient markers now precede the payload inside one item, so a clipboard manager never sees a secret unmarked (2.4% of samples before).
- **Your clipboard comes back on quit.** A paste still holding the board when DevType quits is restored in `applicationWillTerminate`.
- **⌘V is found on Dvorak-QWERTY-⌘ and similar layouts** (the key is resolved under Command).
- **A copy you make while a paste is publishing is not lost**, and image snippets go through the same checked publication.

#### Voice dictation

- **Dictation records again on macOS 27.** The microphone tap ignores the requested buffer size and delivers 100 ms (4,800 frames at 48 kHz); the capture pool refused every such buffer, so each session recorded nothing and said "No speech detected". The pool is now sized from the hardware format (verified on the built-in mic: 48,000 frames in 3 s).
- **A failed capture says what failed.** A refused buffer, a full ring, a switched or stalled microphone, and a missing input device each have their own message; "No audio was captured" is kept for a stop before the first buffer, and "No speech detected" only for audio that held no speech.
- **A microphone that goes quiet stops the session at once** — before or after its first buffer — after 2.5 s for wired inputs and 6 s for Bluetooth/AirPlay, instead of waiting for you to finish talking into nothing.
- **Switching or losing the microphone mid-dictation keeps recording.** The new default input is reopened into the same recording (at most twice per session) and the missing interval is measured from the tap's timestamps. Starting while the device is still settling (Core Audio -10868) is retried instead of reported as no microphone.
- **The end of every recording is kept.** The resampler's withheld tail is flushed for the recording and the Gemini upload, and clips shorter than one FLAC block are no longer uploaded as an empty file.
- **Dictation audio is deleted after 24 hours by default.** Launch cleanup removes a `capture.caf` older than the audio limit, and the first launch applies this to recordings made by earlier versions. **Keep audio recordings for** in Voice settings sets the limit, from 1 hour to 30 days. Transcripts have their own limit, 7 days by default for dictations that were inserted.
- **Audio that was never turned into text is not treated as replaceable.** When a recording holds sound but has no readable transcript and was never inserted, the time limit does not remove it. Under the 50-dictation limit it ranks with undelivered text, and under the storage limit it goes only after every replaceable recording, oldest first. Pressing Escape or Cancel marks a dictation as discarded, so its audio still follows the time limit; sleep, lock and quit do not.
- **Apple Speech no longer asks to download a model that is installed.** The locale's asset is reserved before its status is read.
- **The live preview survives a pause**: only immediately failing recognition tasks count toward giving up.
- **Newer diagnostics no longer erase history.** Voice terminal records and activity history skip and count an entry they cannot read instead of discarding the file. Older builds still discard on first read of a file written by this version.
- The macOS 27 `installAudioTap` is used where available; `DEVTYPE_HARDWARE_MIC=1` and `DEVTYPE_HARDWARE_MIC_SWITCH=1` run the opt-in real-microphone tests (the latter briefly switches the default input and sample rate, and restores them).

#### Diagnostics and tooling

- `Scripts/safari-harness.sh` drives the installed DevType against a local test page in Safari (plain input, textarea, contenteditable, node-swapping and SPA fields, fast typing, Secure Input, held modifiers, AI proofread) and reports field contents, clipboard restore and the relevant log lines. It types on your machine: run it yourself, `--dry-run` first.
- AX elements carried across threads go through one `AXElementHandle`, which clears the Swift 6 `Sendable` warnings.

### Engineering detail: images, backups, case matching and selection reads

#### Highlights

- **Image snippets keep their file bytes.** Expanding a stored PNG, JPEG, GIF, or TIFF publishes that file's own bytes under one native pasteboard type, within the import cap. Animated GIF is no longer flattened by re-encoding. bmp, webp, heic, unknown extensions, and unreadable or over-cap files still fall back to TIFF+PNG. Copy is unchanged (3e073cd). An attachment is validated once per import (6a69648).
- **Espanso image export round-trips.** A directory export writes `images/<safe name>` beside the match files with a relative path, and fails closed when the attachment is missing or leaves the store (6f4f1e9).
- **Restore from Backup.** Snippet saves keep the 20 newest library copies plus the newest per day for 30 days. Replace with Defaults, Restore from Backup, Save As / Move Library, and Stop Syncing write a safety backup first and fail closed when that backup cannot be written. Safety copies are capped per kind: the newest 10, every copy younger than 30 days, and always the newest (21ed769, a101f73). Preferences → Snippets gains Restore from Backup…, with the date, snippet count, and trigger kind.
- **`devtype://` opens a closed set of screens.** The allowlist is new, palette, preferences, dictation/toggle, and copy. Those URLs do not expand text and do not read a secret. The macro catalog used by the palette now lives in the engine (7f8ed1e).
- **Preview can format a table and show a word diff.** A bounded column-and-row result becomes Markdown. `toTable` is available to the on-device AI transform and the palette. Every transform kind uses one grapheme-safe word diff (7a434d0).
- **An AI replace pastes only over the original selection.** Proofread, rewrite, and the other selection deliveries read the text, take focus for the panel, then paste with ⌘V. Nothing used to check that the selection survived that round trip, so a host that collapsed it left the result beside the original. The delivery now carries the original text. Still selected: paste, as before. Moved or collapsed: re-select the original, read it back, then paste. Gone, ambiguous, or unreadable: refuse, leave the result on the clipboard, and toast "Selection changed — result copied. Select the original text and press ⌘V." A ⌘C capture, which Accessibility cannot see, stays an unverified paste. Typing a trigger is still an insert (75557ae).

#### Match Trigger Case (sig / Sig / SIG)

- **New snippet option:** case-insensitive snippets gain a **Match Trigger Case** switch in the editor (shown only while Case Sensitive is off). Typing the trigger Capitalized or in ALL CAPS shapes the expansion the same way (6ad2094).
- **Espanso-compatible shape rules:** only the first two letters of the typed trigger are read and non-letters are skipped. Upper+Upper or a lone capital means ALL CAPS, Upper+lower means first letter upper, and anything that starts lowercase (including mixed `sIG`) or has no letter stays as written.
- **Narrower than Espanso, on purpose:** only text written in the snippet template is reshaped. Fill-in values, clipboard text, dates and generated values keep their own case, as do spans an explicit `{{upper:…}}`-style transform already shaped. Cursor markers are remapped when uppercasing changes length (`ß` → `SS`).
- **Importer:** Espanso `propagate_case` matches now import with the option on. The old "output case adaptation is unavailable" note is gone; a new note counts matches that use `uppercase_style: capitalize | capitalize_words`, which DevType imports with the default case shapes.

#### Selection reads no longer block the main thread

- **No beachball on AI hotkey, palette, or voice command:** selection reads run on a dedicated serial queue and hand their result back on main (e77b5bf).
- **Latest press wins:** the AI hotkey, palette AI actions, and the inline search panel only act on the most recent press. A second palette press while the first is still reading closes it instead of queueing a second panel, and a stale read cannot raise a stale alert.
- **AX retries never sleep on main:** focus-query retries and the Chromium accessibility rescue use one bounded policy (`AXSettleRetry`) that waits only off main and reports when a poll was skipped rather than passing it off as zero polls (c7e1400).
- **One focused element per expansion:** an expansion resolves the focused element once and threads it through the entry re-check, IME probe, erase guard, AX writes, delivery check, caret placement and trigger restore. No collaborator inside an inject queries focus through a default argument (68d4412). The frontmost app is resolved on the main queue before that read is dispatched (ced9d82).

#### Local Lappi routing (opt-in, off by default)

- **Ask Lappi which tool fits:** when on-device palette routing runs, DevType can also ask a local Lappi agent over a Unix socket on this Mac (300 ms limit). An answer only annotates the routed row as agreeing or differing; it never inserts text or runs anything (24cc8d8).
- **Local routing records:** optionally records which tool routing chose and which row you picked, to `Application Support/Lappi/heldout` — the phrase's length and shape, never its text. Records are bounded per day and in total, stay on this Mac, and are never used for training. `LAPPI_COLLECT=0` disables collection.
- Nothing is sent or written while secure input is on. Both switches live in Preferences → AI and default off.

#### UI strings move to resource tables

- English, Korean and Japanese UI strings ship as `.strings` resource tables (`Sources/ExpanderEngine/Localization/Resources/<lang>.lproj/`, eight tables per language) instead of Swift dictionary literals (3c50ecd).
- The user-chosen UI language still wins over the system language. Malformed tables, missing languages and keys defined twice are reported at load.
- **Pseudolocale for layout checks:** `DEVTYPE_PSEUDOLOCALE=1` (or `-devtype.debug.pseudolocale YES`) accents, brackets and pads every string by about 40%, keeping format specifiers intact.

#### Engine internals

- Text injection's undo policy, route choice, entry-gate refusals, swallowed-key and completion-guard types, the image-snippet path and text resolution each have their own owner. The inject/undo ledger owns its single lock (93a21d1).

#### Fixes

- **A blank reading is taken again before a replace is refused.** The field can answer empty for a moment when the host comes back to the front. The guard re-reads up to four times, 50 ms apart, and names the focused role in the refusal log. A copy-captured original is not waited on. A reading with no selected text and no range uses the selection reader's ladder; a caret range still means the selection moved (5e8c5f8).
- **A blank window is not that field.** Safari proofread left focus on the browser window while the page restored, and the settle re-read that window until it refused. A blank application, window, sheet, drawer, or popover is resolved again, and the rest of the inject confirms on the element that appears. A blank text element, web area, or element whose role cannot be read stays put. A container that already shows the original is trusted. A window that never yields a field still refuses, on the same budget (5410662).
- **Accessibility trees that time out get one more probe.** A cold Chromium launch often answers `.cannotComplete` inside the 50 ms write. DevType probes once more after the cooldown with the longer retry budget, and that follow-up does not schedule another (a8e00b9).
- **A refusal no longer sticks in the preview.** A streamed snapshot that already matches refusal prose is not published. A refusal failure clears insertable text and disables Replace, Copy, and Replace-and-Copy. Other failures keep a useful partial (6cc33d5), including the newest partial that was still queued when the failure overtook it (d7cda42). Partials and completions are applied on the main queue in call order, so a partial published just before completion still reaches the text view (f0488d8).
- **The update alert's Close button ends the modal** even when it runs before AppKit publishes `NSApp.modalWindow` (c77485c).
- **Secrets archive transactions wait with `sync`.** The body runs before the lease call returns, and it stays non-escaping. The main thread still refuses a busy lock without waiting. This does not widen who can read or write a secret (883fde5, 87f2303). A stalled clock does not take the lock (7f5c622).
- **An unclean exit is recorded** when the launch sentinel file is still there on the next launch (e628dd6). Crash-report thread indexes 0 and 1 are both read (7832f28).
- **Voice.** The link detector does not run on a transcript that cannot contain a link (79eb049). Protected-span extraction is bounded so a repeated-letter transcript cannot stall ICU (0376972), matches case-folded email letters without an overlap walk that does not stop (174640c), and skips duplicate dictionary terms (84c856e). Microphone buffers are copied before the tap reuses them (cd7eff5), including float64 samples, which have no `floatChannelData` (c7f724f). A spawned whisper-server is probed on 127.0.0.1, and stop returns without sleeping out the SIGTERM grace (ad5396c). On macOS 14 that probe stays on the root URL it is bound to instead of climbing to `/../` (52c4d9a). A dead child is not reported ready (442a65d), and a hung probe is cancelled (a487676). Gemini redirects are refused and a failed FLAC scratch file is removed (575548a).
- **Palette and correction.** A phrase neither date parser accepts does not insert today, and an unknown text-op id does not echo the input (9543de0). Macro ids match only after ASCII case-fold (cf43023). A local model that stops because it hit its length cap is not inserted (61d4350). A search is tokenized on the trimmed query the cache is keyed on, so an unclosed quote with a trailing space does not reuse the shorter query's answer (6f2714e).
- **Selection and paste.** An oversized Accessibility selection is released and refused as too large (719f70d). Unrestorable pasteboard representations are not materialized (a839525). The windowed paste-hold count is trusted only for hosts that count UTF-16 (da22479).
- **Libraries.** An unreadable library stays in place until an overwrite commits (2af88a8, 0e0f561). Saves are refused while an unreadable settings file could not be quarantined (ee8b9cc). Undecodable persisted data is preserved and the failure is surfaced (94e8af0). Export destinations are checked, and a failed restore can be recovered (c3a4a15). A directory moved aside as a backup keeps mode 0700, so it stays searchable (c031aaa). A stale language resolution is not published (6fa1337).
- **Windows.** `makeKeyAndOrderFront` and `orderFrontRegardless` go through an Objective-C `@try`, so a leftover remote-view exception does not abort the process. The toast and the voice HUD still do not become key (a9df1a2). Production windows no longer call `showWindow`, which ordered the window on the Swift caller before that catch (3a81a2c).
- **Lappi.** A socket that is not mode 0600, not our uid, or not a socket is refused before any request bytes are written (94fedc6, e488aae).

#### Hardening

- **A packaged bundle that still says 0.1.7 (build 2) fails CI.** That pair is the source `Info.plist` placeholder. The old gate looked for 1.0.0 / 1, which this repository does not stamp. Git-describe builds, including `+dirty`, still pass (9915186).
- **A release whose public download does not match the built DMG is put back into draft.** `/releases/latest` does not keep offering it. Replacing an already-public release with `DEVTYPE_ALLOW_REPUBLISH=1` does not re-draft that release (9652c98).
- **GitHub Actions are pinned to the current v4 commits, checkout does not persist credentials, and only the publish job has `contents: write`** (9c73c04).
- **The local Lappi socket and the secret archive lock stay narrow.** See the fixes above. Performance work caches hot-path scans, palette queries, voice transcripts, and the streaming HUD, and moves notification-driven Accessibility reads off the main thread (1418067, 90db0a7, 6cf3b8c, 6d84383, 1f5d176, 01d639d). The benchmark self-test uses an injected clock, so a slow scheduler cannot pass or fail the min-of-N rule (07a6b6e). Secret-archive waiters block on the lock instead of sampling it every 10 ms, so a waiter is not starved into the 5 second refusal. This does not widen who can read or write a secret (86a21c7).
- **Keyboard-layout calls stay on the main queue.** Other queues read a snapshot. That is what keeps a selection read off main from tripping the macOS 27 text-input assert (c772b4c).
- **The hosted macOS 14 and macOS 26 compilers can build the suite.** Swift 5.10 could not type-check the backup retention tables, and Swift 6.3.3 rejected a socket listener captured before its declaration. Both are split so those runners compile (9e03615). The macOS 14 whisper probe is in the fixes above (52c4d9a).
- **A package whose toolchain was not read fails.** `xcodebuild` or `xcrun` producing nothing used to stamp `unknown`, and the gate only checked that the keys existed. Those placeholders are now refused before they are written (a848e02).

#### Breaking changes

- A corrupt typed-path allowlist now denies every app. It used to decode as an empty list, which meant every app (8951428).
- An undecodable or newer-schema timing or capability file is moved aside and kept, rather than overwritten (8951428).

## [1.2.0]

See [docs/releases/v1.2.0.md](docs/releases/v1.2.0.md).

## [1.1.0]

See [docs/releases/v1.1.0.md](docs/releases/v1.1.0.md).
