# Feature: 001 - Snippet Expansion, Delivery and Secrets

**Status**: Active Specification | **Canonical Owner**: DevType (`Sources/ExpanderEngine`, `Sources/DevTypeAppCore`, `Sources/DevTypeSafety`, `Sources/DevTypeCLI`) | **Implementation State**: Shipped; two evidence-recording tasks open (see `tasks.md` Phase 8).

## 1. Problem Statement & Motivation

DevType is a native macOS menu bar app (Swift, AppKit, SwiftPM, macOS 14 deployment target in `Package.swift`) that turns a short typed trigger into reusable text, and stores passwords as deliberately copied secrets. Doing that through a global keystroke tap and into arbitrary third-party text fields has failure modes this specification exists to pin down:

- Swallowing or replaying the wrong keystrokes, so text is lost or duplicated in the target application.
- Expanding or logging while a password field has focus, or in an app the user muted.
- Reporting an expansion as delivered when the target never accepted it, or leaving the user's clipboard changed.
- A secret value reaching a snippet export, a diagnostic, a typed trigger, a nested snippet, or the command line.
- A library write (import, relocation, conflict, crash) silently dropping snippets or secrets.

The engine lives in the `ExpanderEngine` library target; window and controller ownership lives in `DevTypeAppCore`; a small Objective-C target `DevTypeSafety` contains exceptions that must not unwind through Swift frames; `DevTypeCLI` gives agents and scripts in-process access to the snippet library. Voice dictation and AI actions are specified separately in `specs/002-voice-dictation-and-ai-actions`.

## 2. User Stories & Acceptance Scenarios

### US1: A typed trigger expands in place, or is passed through untouched (Priority: P1)

As someone typing in any app, I get my snippet in place of its trigger, and every keystroke that is not part of a trigger reaches the app exactly as typed.

**Acceptance Scenarios**:
- **Scenario 1: Non-matching keystrokes pass through, candidate prefixes are held**
  - **Given** an enabled library with a trigger `;sig`
  - **When** the user types characters that cannot start a trigger, then types `;sig` and a terminator
  - **Then** the unrelated keys are not swallowed, the trigger keys are held while a prefix match is possible, and the expansion is injected once on the exact match (`docs/ARCHITECTURE.md` section "Keystroke Interception & Event Tap Engine"; `Tests/ExpanderEngineTests/TriggerPrefixScanTests.swift`, `Tests/ExpanderEngineTests/PrefixDebounceTests.swift`).
- **Scenario 2: Prefix shadowing and case folding are decided deterministically**
  - **Given** triggers that share prefixes or differ only by case or Unicode form
  - **When** the matcher resolves them
  - **Then** disabled or out-of-scope duplicates do not shadow an eligible later match, and a Turkish dotless or dotted I does not fold into a Latin I (`testDisabledEarlierDuplicateDoesNotAnswer`, `testTurkishDotlessAndDottedIDoNotFoldIntoLatinI` in `Tests/ExpanderEngineTests/NestedSnippetResolverAdversarialTests.swift`; `Tests/ExpanderEngineTests/PrefixShadowCaseFoldTests.swift`).
- **Scenario 3: Backspace reverses a recent expansion**
  - **Given** an expansion that just completed
  - **When** the user presses Backspace within the undo window
  - **Then** the typed trigger is restored, per `Tests/ExpanderEngineTests/UndoBackspaceReinjectTests.swift` and `Tests/ExpanderEngineTests/UndoHardeningTests.swift`.

### US2: The tap fails closed where expansion is unsafe (Priority: P1)

As a user typing a password or working in a muted app, DevType does nothing to my keystrokes.

**Acceptance Scenarios**:
- **Scenario 1: Secure input and muted apps pass through**
  - **Given** Secure Event Input is enabled or the frontmost app is muted
  - **When** keys arrive at the event tap
  - **Then** the tap passes them through unaltered (`SecureInputMonitor`, `AppMuteStore`; `Tests/ExpanderEngineTests/SecureInputMonitorLifecycleTests.swift`).
- **Scenario 2: Secure-input status is reflected without engine restarts**
  - **Given** the menu bar status item
  - **When** the live secure-input signal changes
  - **Then** the presentation changes independently of permission diagnostics (`Tests/ExpanderEngineTests/SecureInputPresentationTests.swift`, `Tests/DevTypeAppTests/StatusItemPresentationTests.swift`).

### US3: Delivery is verified, not assumed (Priority: P1)

As a user, an expansion is injected through the accessibility API or a paste chord, the result is checked against the target, and my clipboard is restored only when it is safe to.

**Acceptance Scenarios**:
- **Scenario 1: Unconfirmable delivery is not reported as success**
  - **Given** a target whose accessibility value cannot confirm the write
  - **When** the pipeline settles
  - **Then** the outcome is recorded as unconfirmed rather than delivered (`Tests/ExpanderEngineTests/AXUnconfirmableDeliveryTests.swift`, `Tests/ExpanderEngineTests/DeliveryVerifierTests.swift`).
- **Scenario 2: An unverified or failed paste does not restore the clipboard immediately**
  - **Given** a paste whose delivery was unverified or confirmed failed
  - **When** the clipboard hold is released
  - **Then** the original clipboard is not restored at once (`testUnverifiedHoldMustNotRestoreTheClipboardImmediately`, `testConfirmedFailureMustNotRestoreTheClipboardImmediately` in `Tests/ExpanderEngineTests/ClipboardResidencyTests.swift`).

### US4: Macros render safely from a bounded grammar (Priority: P2)

As an author of templates, I get dates, math, fill-in fields, cursor placement and nested snippets from a parser that is bounded and cannot reach secrets.

**Acceptance Scenarios**:
- **Scenario 1: Nested snippets never resolve secrets**
  - **Given** a secret and a snippet with the same name
  - **When** a `{{snippet:...}}` reference is resolved
  - **Then** the secret is dropped unconditionally (`testSecretsNeverResolveEvenWhenTheyWouldOtherwiseWinTheSlot` in `Tests/ExpanderEngineTests/NestedSnippetResolverAdversarialTests.swift`).
- **Scenario 2: Adversarial macro input is bounded**
  - **Given** oversized or malformed macro source
  - **When** it is parsed or previewed
  - **Then** scanning is bounded and rendering fails safely (`Tests/ExpanderEngineTests/MacroParserScanBoundTests.swift`, `Tests/ExpanderEngineTests/MacroHardeningTests.swift`, `Tests/ExpanderEngineTests/MacroPreviewHardeningTests.swift`).

### US5: Secrets are separate values that are only copied deliberately (Priority: P1)

As a user, I keep passwords as secrets with no trigger, and a copy is deliberate, concealed and cleared.

**Acceptance Scenarios**:
- **Scenario 1: A secret has no typed trigger and no export path**
  - **Given** a library with snippets and secrets
  - **When** the user exports the library or a typed trigger fires
  - **Then** the shared export contains no secret record and a secret is excluded from typed-trigger matching (`SECRETS.md`; `isTypedTriggerExpandable` is named there as the engine setter; `Tests/ExpanderEngineTests/IndependentSecretTests.swift`, `Tests/ExpanderEngineTests/SecretSnippetTests.swift`).
- **Scenario 2: A copy fails closed and clears itself**
  - **Given** a deliberate secret copy
  - **When** a concealment marker cannot be written
  - **Then** the payload is removed and a typed failure returned, and a successful copy schedules exactly one clear at the deadline, 90 seconds by default and only while DevType still owns the clipboard (`testAnyMissingConcealmentMarkerFailsClosedAndRemovesOurPayload`, `testSuccessfulWriteReportsDeadlineAndSchedulesExactlyOnce` in `Tests/ExpanderEngineTests/SecretClipboardWriteFailureTests.swift`; `SecretClipboard.defaultClearAfter` in `Sources/ExpanderEngine/Engine/SecretClipboard.swift`).
- **Scenario 3: Concurrent secret edits and archive locking hold**
  - **Given** concurrent secret transactions
  - **When** the archive lock is contended
  - **Then** metadata queries remain available and partial writes are compensated (`Tests/ExpanderEngineTests/SecretArchiveLockTests.swift`, `Tests/DevTypeAppTests/SecretEditConcurrencyTests.swift`).

### US6: The library survives import, conflict and relocation (Priority: P2)

As a user with an existing TextExpander or Espanso library, I can import and export without a malicious or malformed bundle reading outside its folder, and my library is never replaced by an empty one.

**Acceptance Scenarios**:
- **Scenario 1: Espanso imports are contained**
  - **Given** an Espanso config whose import or image path escapes its directory, uses `..`, or uses a backslash
  - **When** it is imported
  - **Then** the outside path is not followed or copied, and a malformed included file does not abort the batch (`testImportsOutsideConfigDirectoryAreNotFollowed`, `testAbsoluteImagePathOutsideConfigIsNotCopied`, `testMalformedImportedFileDoesNotAbortBatch` in `Tests/ExpanderEngineTests/EspansoImportContainmentTests.swift`).
- **Scenario 2: Conflicting or damaged libraries are recovered, not overwritten**
  - **Given** a library changed on disk or damaged
  - **When** the store loads or saves
  - **Then** recovery keeps raw bytes intact and fails closed (`Tests/ExpanderEngineTests/LibraryConflictRecoveryTests.swift`, `Tests/ExpanderEngineTests/LibraryRestoreRecoveryTests.swift`, `SECRETS.md` schema 3 notes).

### US7: The CLI reads and edits the library without touching secrets (Priority: P3)

As an agent or script, I can list, search, add, set, remove and expand snippets through `devtype-cli` with JSON output, and it never reads or prints a secret value.

**Acceptance Scenarios**:
- **Scenario 1: Reads do not create a library**
  - **Given** a path to a missing library
  - **When** a read command runs
  - **Then** it returns without creating the file (`testReadDoesNotCreateALibrary` in `Tests/DevTypeCLITests/DevTypeCLITests.swift`).
- **Scenario 2: A CLI write keeps the app's secret-cleanup hold**
  - **Given** a library written by the CLI while the app is or was running
  - **When** the app later loads it
  - **Then** the secret cleanup hold survives (`testALibraryTheCLICreatesKeepsTheAppsSecretCleanupHold`, `testACLIWriteWhileTheAppIsRunningKeepsTheHold`).

## 3. Success Metrics & Testability Criteria

- **SC-001**: The SwiftPM test targets contain 5,093 `func test` declarations across 430 files under `Tests/` (counted with `rg` during authoring; this counts declarations, not a passing run).
- **SC-002**: `Scripts/test.sh` is the prescribed suite entry and `Scripts/ci-local.sh` runs lint, tests, debug and release builds, packaging and bundle verification (`Scripts/ci-local.sh`).
- **SC-003**: The release performance ceilings in `Tests/ExpanderEngineTests/AuditBenchmarkTests.swift` pass under `DEVTYPE_BENCH=1 ./Scripts/ci-local.sh`; without that variable the gate is announced as skipped, never silently passed.
- **SC-004**: No export path of the library can carry a secret value, because `SecretModel` has no field to hold one (`SECRETS.md`).
- **SC-005**: `./Scripts/ci-local.sh` runs the specification gate `devcouncil spec validate --all --strict` and fails when it exits non-zero.

## 4. Edge Cases & Exclusions

- **Exclusion**: Live behaviour against real third-party apps (Safari, editors, terminals) is not established by unit tests; `Scripts/safari-harness.sh` drives a real Safari, is run by hand and is not part of CI (`docs/DEVELOPMENT.md`).
- **Exclusion**: Gatekeeper acceptance. The release workflow permits ad-hoc signed, unnotarised builds (`README.md`).
- **Exclusion**: The CLI is not copied into `DevType.app` or the disk image.
- **Exclusion**: Secrets are not a defence against another process that reads the clipboard during the clear window; concealment markers only request exclusion from compatible managers (`README.md`).
- **Edge**: `Secure Event Input` withholds keystrokes from every event tap and registered hotkey while a password field has focus, which is why secrets have no typed trigger (`SECRETS.md`).
