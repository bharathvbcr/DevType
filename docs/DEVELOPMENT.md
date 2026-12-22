# DevType Developer Guide

[All documentation](README.md) · [Support](../SUPPORT.md)

This guide covers everything you need to know to build, test, debug, package, and release **DevType**.

---

## 🛠️ Environment & Prerequisites

- **macOS 14.0 (Sonoma)** or later (macOS 26+ for Apple Foundation Models AI testing).
- **Full Xcode**, with its developer directory selected. The package declares Swift tools 5.9; use an SDK containing Foundation Models to compile the macOS 26 AI paths. Command Line Tools alone are not the supported test setup.
- **Swift 5.9+** toolchain.
- Standard developer tools (`codesign`, `plutil`, `security`, `hdiutil`).
- **Optional — `devcouncil`**: Local specification validator for `specs/`. Step 0b (`Scripts/verify-specs.sh`) auto-detects `devcouncil` on `PATH`, prints a `SKIPPED:` notice when absent, and fails loudly when `DEVTYPE_REQUIRE_DEVCOUNCIL=1` is set.

---

## 📜 Development Scripts & Tooling

All common workflows are automated via shell scripts in the `Scripts/` directory (`./ci:local` at the repo root is a shortcut for `Scripts/ci-local.sh`):

```mermaid
flowchart TD
    subgraph Dev["1. Development & Code Intelligence"]
        Code[Write / Refactor Code] --> DevMap["DevMap: Check Impact & Affected Tests"]
    end
    
    subgraph Verify["2. Local Verification"]
        DevMap --> UnitTests["Run Unit Tests<br/>(./Scripts/test.sh)"]
        UnitTests --> Coverage["Coverage & LCOV<br/>(./Scripts/test.sh --coverage)"]
        Coverage --> CI["Local CI Pipeline<br/>(./Scripts/ci-local.sh)"]
    end
    
    subgraph Package["3. Packaging & Staging"]
        CI --> Pack["Package Bundle<br/>(./Scripts/package-app.sh)"]
        Pack --> Install["Local Install & Verification<br/>(./Scripts/install-app.sh)"]
    end
    
    subgraph Release["4. Distribution Pipeline"]
        Install --> Preflight["Release Preflight<br/>(./Scripts/release-preflight.sh)"]
        Preflight --> Notarize["Sign, Notarize & Staple DMG<br/>(./Scripts/release.sh)"]
        Notarize --> Publish["Publish Release<br/>(./Scripts/publish-release.sh)"]
    end
```

| Script | Command | Purpose |
|---|---|---|
| **Signing Identity** | `./Scripts/signing-identity.sh` | Prints the identity builds will use: Developer ID → Apple Development → self-signed → ad-hoc. Read-only. |
| **Local Signing Certificate** | `./Scripts/make-signing-cert.sh` | Generates the `DevType Local Signing` self-signed cert so TCC permissions survive rebuilds. Only needed when you have no Apple Development certificate. |
| **Run Unit Tests** | `./Scripts/test.sh [-v]` | Runs the SwiftPM test suite. Targets include `ExpanderEngineTests`, `DevTypeAppTests`, and `DevTypeCLITests`. Pins `DEVELOPER_DIR` to full Xcode — Command Line Tools-only toolchains break `swift test`. |
| **Coverage (GitPulse LCOV)** | `./Scripts/test.sh --coverage` | Same suite, with Swift and `DevTypeSafety.m` instrumented, then writes `coverage/lcov.info` (per-file, per-line hit counts). `--enable-code-coverage` does the same. |
| **Package Application** | `./Scripts/package-app.sh [release\|debug]` | Compiles binaries, bundles resources, stamps version from Git, and signs `.build/DevType.app`. Skips wipe+resign when nothing changed to preserve the CDHash. |
| **Build Application** | `./Scripts/build_app.sh [release\|debug]` | Thin wrapper delegating to `package-app.sh`. |
| **Install Application** | `./Scripts/install-app.sh [release\|debug]` | Packages if needed, validates and recoverably swaps the canonical copy into `/Applications` (falls back to `~/Applications`), then quarantines stale build artifacts and a same-bundle copy at the other canonical path. Signs with the certificate the installed copy already uses, so permissions survive the update. |
| **Installer Regression** | `./Scripts/test-install-app.sh` | Hermetically exercises staged-bundle validation, rollback, quarantine uniqueness, and canonical-path cleanup entirely under a temporary directory. |
| **Local CI Verification** | `./Scripts/ci-local.sh` | Full validation pipeline: stale module-cache purge, optional DevCouncil spec gate (`Scripts/verify-specs.sh`; auto-runs when `devcouncil` is on `PATH`, skips with a `SKIPPED:` notice otherwise, or enforces with `DEVTYPE_REQUIRE_DEVCOUNCIL=1`), script syntax lint, plist lint, publication/installer fixtures, unit tests (including always-on algorithmic checks), optional release benchmark gate (`DEVTYPE_BENCH=1` via `Scripts/run-benchmarks.sh` + `Scripts/check-benchmark-baseline.py`), debug + release builds, packaging, bundle-ID/version verification (fails if placeholder versions survive), and codesign verification. |
| **Release Benchmarks** | `./Scripts/run-benchmarks.sh [--output <path>]` | Runs all seven `DEVTYPE_BENCH=1` suites (plus `BenchmarkGateSelfTests`) in release mode, rejects skipped tests, and emits a machine-readable JSON timing report. |
| **Benchmark Baseline Check** | `python3 ./Scripts/check-benchmark-baseline.py --baseline docs/benchmarks/release-baseline.json --current <report.json>` | Compares release benchmark JSON timings against the committed baseline, failing on regressions beyond the allowed factor or absolute ceiling and optionally writing a Markdown summary table. |
| **Verify Specifications** | `./Scripts/verify-specs.sh` | Runs `devcouncil spec validate --all --strict` when `devcouncil` is on `PATH`. Prints a `SKIPPED:` notice when absent unless `DEVTYPE_REQUIRE_DEVCOUNCIL=1` is set, in which case it exits non-zero. |
| **Release fixtures** | `./Scripts/ci-release-fixtures.sh` | Signing, installer, DMG/asset/preflight/version, trust-boundary and publication tests. Shared by local CI, GitHub hygiene, and the Release job. |
| **Reset Permissions** | `./Scripts/reset-tcc.sh` | Resets the macOS TCC database for `com.devtype.app` to test fresh onboarding flows. |
| **Release & Notarize** | `./Scripts/release.sh` | Build → Developer ID sign → notarize → staple → DMG. Takes no positional arguments; see configuration below. |
| **DMG Selection** | `./Scripts/select-release-dmg.sh` | Picks exactly one `DevType-<version>.dmg`; zero or multiple candidates is fatal. Has a stubbed self-test (`test-release-dmg-select.sh`). |
| **Release Preflight** | `./Scripts/release-preflight.sh` | Requires an existing exact tag at HEAD, a clean worktree, matching release notes, disabled default voice tracing, and `docs/capabilities.json` plus `docs/benchmarks/devtype-claims.json` both naming the tag. Run local CI separately. |
| **Signing Preflight** | `./Scripts/release-signing-preflight.sh` | Validates that the active signing identity meets distribution requirements. |
| **Release Version Check** | `./Scripts/verify-release-version.sh` | Refuses to package a bundle whose stamped version differs from the exact release tag. |
| **Verify Packaged Bundle** | `./Scripts/verify-packaged-bundle.sh` | Validates `.build/DevType.app` bundle structure, executable presence, Info.plist metadata, codesign validity, and required embedded resources. |
| **Asset Verification** | `./Scripts/verify-release-asset-list.sh` | Verifies published GitHub release asset inventories to prevent missing or mismatched assets. |
| **CI Cache Key** | `./Scripts/ci-cache-key.sh` | Generates isolated SwiftPM cache keys by runner OS, architecture, label, and Xcode version to prevent cross-image cache pollution. |
| **CI Hygiene** | `./Scripts/ci-hygiene.sh` | Runs shell checks (`bash -n`, `shellcheck`) on `Scripts/*.sh`, `.githooks/*`, and `./ci:local`, Python checks (`python3 -m py_compile`, `ruff check`), GitHub workflow linting (`actionlint`), property list linting (`plutil -lint`), release/lint self-test fixtures (`Scripts/ci-release-fixtures.sh`), and localization table parity checks. Shared across local and hosted CI. |
| **Swift Lint & Format** | `./Scripts/ci-swift-lint.sh [--fix]` | Enforces pinned `SwiftLint --strict` (`.swiftlint.yml`) and `SwiftFormat --lint` (`.swiftformat`) across `Sources`, `Tests`, and `Package.swift`, with `--fix` for local autofix. Fails loudly if tools are missing or version-mismatched against `Scripts/swift-lint-tools.env`. |
| **Install Lint Tools** | `./Scripts/install-swift-lint-tools.sh` | Downloads and SHA-256-verifies the exact pinned `SwiftLint` and `SwiftFormat` binaries declared in `Scripts/swift-lint-tools.env` into `~/.cache/devtype-swift-lint-tools/bin`. |
| **Install Git Hooks** | `./Scripts/install-hooks.sh [--check]` | Sets repository-local `core.hooksPath` to `.githooks` and ensures `.githooks/pre-commit` is executable. Use `--check` to verify active hook configuration without modifying Git config. |
| **Purge Stale Module Cache** | `./Scripts/purge-stale-module-cache.sh` | Purges stale Swift module caches across toolchains to eliminate compiler lockups and cross-SDK corruption. |
| **Publish Verified Draft** | `GH_REPO=owner/repo ./Scripts/publish-release.sh <tag> <dist-dir>` | Requires the remote tag to match HEAD, uploads to a draft, verifies exact notes and downloaded bytes, then publishes and rechecks. Refuses to overwrite a public release. |
| **Seed Issues** | `./Scripts/seed-good-first-issues.sh` | Seeds curated, self-contained `good first issue` candidates for open-source contributors. |
| **Safari Live Harness** | `./Scripts/safari-harness.sh --dry-run \| --live \| --add-snippet` | Drives the **installed** `/Applications/DevType.app` in a real Safari with real HID key events against `Tests/Fixtures/SafariHarness/safari-harness.html`, then writes a pass/fail table, field values and DevType log lines to `tmp/`. You launch it; it types for a few minutes. See [Safari live harness](#safari-live-harness). |
| **Snippet command** | `./Scripts/devtype [--release] …` | Runs the `devtype-cli` product against the snippet library. Build with `swift build --product devtype-cli`. Not part of `DevType.app`. See [Command line](#command-line). |

The resolver and verification scripts have dedicated self-tests (`test-signing-identity.sh`, `test-release-dmg-select.sh`, `test-release-signing-preflight.sh`, `test-release-preflight.sh`, `test-release-asset-list.sh`, `test-release-guard.sh`, `test-release-version.sh`, `test-export-lcov.sh`, `test-ci-cache-isolation.sh`, `test-ci-swift-lint.sh`, `test-purge-stale-module-cache.sh`, `test-verify-packaged-bundle.sh`, `test-release-capabilities.sh`, `test-verify-specs.sh`, `test-install-hooks.sh`) that run inside local CI with stubbed environments.

### Safari live harness

`Scripts/safari-harness.sh` (SwiftPM targets `SafariHarness` and `SafariHarnessCore`; pure logic is covered by `./Scripts/test.sh --filter SafariHarnessCoreTests`) exists because the unit tests never run against a real Safari. It is developer tooling, is not in the app bundle, and never runs in CI.

**Run it**

1. `Scripts/install-app.sh release`, then relaunch DevType, so the running process is the build of this checkout. The harness refuses unless `CFBundleVersion` equals `git rev-list --count HEAD`, the running process is `/Applications/DevType.app` and started after that binary was written.
2. Add the harness snippet once: `Scripts/safari-harness.sh --add-snippet` opens DevType's editor pre-filled (trigger `;dtharness`, text `[[DT-HARNESS-OK-7Q4X]]`); press Save. `devtype://` URLs only open the editor and the library is watched live, so there is no supported way to add it silently. The harness reads the library read-only, checks the snippet and that no other trigger collides, and never writes it; it records the library's SHA-256 and byte-compares it after the run (a change is reported, never auto-restored, because DevType owns the file while it runs). The snippet stays in your library afterwards; delete it in the Snippet Manager when you are done.
3. `Scripts/safari-harness.sh --dry-run`: preflight, library check, page, key plans and logs, nothing posted, clipboard replaced by an in-memory stand-in.
4. `Scripts/safari-harness.sh --live`: five-second countdown, then real key events. Keep your hands off the keyboard. Escape, Ctrl-C or the run deadline (`--timeout`, default 600 s) stops posting at once.

**Permissions** (macOS attributes them to the app you launched the script from, not to `SafariHarness`): Accessibility for that terminal app (also gates posting key events). Optional: Input Monitoring for it, to record the paste chord DevType itself posts in the held-modifier cases; Safari's Develop > Developer Settings > Allow JavaScript from Apple Events (and the Automation prompt) for a second read of every field through the page. Without those two the harness runs AX-only and says so. The AI case also needs Preferences > AI on and the palette hotkey enabled; otherwise it is reported `SKIP`, never `PASS`.

**Safety**: before every key event the frontmost app must be Safari, the focused element's `AXDOMIdentifier` must start `dth-` and sit in the fixture's web area (path compared), else the run aborts and the remaining cases are `NOT RUN`. The one exception is the AI case, which types `proofread` and Return into DevType's own palette after confirming that DevType process has focus. The clipboard is snapshotted before each case, compared after (types, sizes and a digest only are reported, never contents), and restored if DevType left something else on it.

**Output**: `tmp/safari-harness-<live|dry>-<time>.txt`, with the case table, each field's AX and page value, the page's own per-input event log, DevType's `[SourceFocus]`, settle-trail, `[Debounce]` and `[Inject] outcome=` lines per case (from `/usr/bin/log show`, filtered to the running DevType pid), and the once-per-launch `[Debounce] event timestamp units ratio=` line, asserted to be about 1 (DevType logs it once per launch, from its first key event, so relaunch DevType first if you want the live run to produce a fresh measurement; "not found" is reported as such, never as a pass). Exit code 0 = every case passed (skips allowed and listed), 1 = a failure or inconclusive case, 2 = preflight refused, 3 = aborted or cases not run.

### Command line

`devtype-cli` is the SwiftPM product. The executable target is `DevTypeCLIApp`; the library `DevTypeCLI` is what `DevTypeCLITests` calls in process. The binary is not named `devtype`: `Scripts/package-app.sh` finds a product path ending in `DevType`, and the default macOS volume is case-insensitive, so that name would collide with `DevType.app`. Packaging does not copy this binary into the app or the disk image. The [user guide](USER_GUIDE.md#12-command-line-devtype-cli) is the command reference.

```bash
swift build --product devtype-cli
./Scripts/devtype --help
./Scripts/test.sh --filter DevTypeCLITests
```

`./Scripts/devtype` prefers the `.build/debug/devtype-cli` (or `release`) symlink, then a built binary whose path contains `debug`/`Debug` or `release`/`Release`. `--release` selects the release configuration. A missing binary exits 1 and names the build command.

The command calls `SnippetStore` and `MacroRenderer` in process. It does not shell out to the app. The secret store it opens is in memory, with secret purge off, so it does not talk to the keychain. Secret metadata already in the library JSON is still visible, and set, remove, and expand of a secret id are refused so a later app save is not handed a library that dropped those records.

Opening a store still uses the engine's process-wide usage-stats store. The command does not record usage. Pass `--library` (a file) for a scratch library. `DEVTYPE_STORE_DIR` is a directory; the file inside it is `snippets.json`. For either of those, backups go in a `Backups` folder next to the library file. When neither is set, backups use `~/Library/Application Support/DevType`, including when the library path is the one saved in Preferences.

`--json` is one pretty-printed, key-sorted object per command, with `ok`. Failures add `error` and `message` and write nothing to stderr. The token `--json` anywhere in that argument list applies to usage errors that fail during parsing. Exit 2 is `usage`. Exit 1 is everything else. Codes include `library_missing`, `library_not_file`, `not_found`, `ambiguous`, `group_not_found`, `invalid_query`, `duplicate_trigger`, `secret_refused`, `image_snippet`, `disabled`, `render_failed`, `save_refused`, and `failed`. `save_refused` covers a newer schema, a library that changed on disk, and a save that reported a failure string.

A successful `snippet add` includes `seededExamples` (true when the file was missing, which is when the built-in examples are written) and `groupCreated`. Snippet objects include `id`, `trigger`, `title`, `label`, `group`, `groupId`, `enabled`, `groupEnabled`, `secret`, `caseSensitive`, `propagateCase`, `wordBoundary`, `plainText`, `createdAt`, and `updatedAt`. `replacement` is omitted for a secret. `image` and `tags` appear only when set and the row is not a secret. Search hits add `score`. Dates are ISO-8601, without a fractional second. Expand returns `text`, `cursorOffset` (`null` when the template has no cursor), `needsFillIn`, `fillFields` (`id`, `name`, `default`, `kind`, and `options` for a popup), and `trailingKeys`. `needsFillIn` is still success.

`repl` prepends the invocation's `--json`, `--allow-disabled`, and `--library` onto each line unless that line already has the flag. Line flags win for `--library`. The line splitter handles whitespace, single and double quotes, and backslash escapes inside quotes. It is not a POSIX shell. `quit`, `exit`, and end of input return 0 from `repl` itself. A nested `repl` is a usage error and does not start another loop.

Tests live in `Tests/DevTypeCLITests/` and use a temporary directory plus `InMemorySecretBackingStore`. They must not open `SnippetStore.shared` or the login keychain.

---

## 🧪 Testing Guidelines

DevType maintains unit, fuzz, race, persistence, controller and stress tests, including `Tests/ExpanderEngineTests/`, `Tests/DevTypeAppTests/`, and `Tests/DevTypeCLITests/`. Read the actual test summary for the selected SDK and filter; skipped tests are not passing checks. Always-on algorithmic scaling and interleaved A/B checks run on every test job across all seven benchmarked subsystems with `DEVTYPE_BENCH` unset; the seven release timing suites require `DEVTYPE_BENCH=1` (via `Scripts/run-benchmarks.sh`). Isolated native pasteboard/file-version tests do not replace physical cross-application focus, Secure Input or live iCloud validation.

**Test windows stay off your screen.** Every test target links `Tests/TestWindowShield`, which keeps each window, panel and sheet a test creates fully transparent at the WindowServer. The window's own state (`isVisible`, `alphaValue`, frame, key status) still reads as it would on screen, so the AppKit tests run, and are not skipped, while you keep working. `TestWindowShieldTests` checks this against the WindowServer and fails if any test target stops linking the shield. To watch the windows while debugging a test, set `DEVTYPE_TEST_SHOW_WINDOWS=1`.

**Each test process has its own `UserDefaults.standard`.** The same load-time hook gives every xctest process a private defaults suite, removed when the process exits. Before this, `UserDefaults.standard` was the machine-wide `com.apple.dt.xctest.tool` domain: parallel workers raced on it, and a test killed between its set and its restore left the value for the next run (the domain was found holding `AppleLanguages = ja-JP`, which changed what a layout test measured). Unset keys, including the system language, still read through from the global domain. Code that needs `Locale.preferredLanguages` to change must not set `AppleLanguages` on `.standard`; `LocalizationResolutionAttackTests` shows the process-local way (the argument domain of `UserDefaults()`). `TestDefaultsIsolationTests` fails if the isolation stops being installed. Set `DEVTYPE_TEST_SHARED_DEFAULTS=1` to run against the shared domain while debugging.

**Each test process has its own temporary directory.** The same target makes `FileManager.default.temporaryDirectory` a private `devtype-test-scratch.<pid>.<random>` folder and removes it when the process exits. The default stores' `DevType-tests-<UUID>` root and every test's own scratch folder live inside it. Before this nothing removed them, and one machine had collected over 7,000 folders holding about 15 GB. A process that crashed or was killed leaves its folder behind; the next test process removes it once that pid no longer exists, so a concurrent run's folder is never touched. `NSTemporaryDirectory()` is not redirected, so tests must not use it. `TestScratchDirectoryTests` checks all of this with real child test processes. Set `DEVTYPE_TEST_SHARED_TMP=1` to keep the files a test wrote while debugging it.

**A quick local pass: `./Scripts/test-fast.sh`.** It runs the suite with `swift test --parallel`, then runs every test that failed there again, alone, and reports a failure only if the test fails alone too. Plain `--parallel` is still not a verdict on this suite: its workers are separate processes that compete for the CPU, so a loaded machine fails timing-sensitive tests (the Paste tests) that pass alone. A test that passes in the parallel pass has passed. A test that passes only after other tests have run would fail alone as well, so check any name it reports with `./Scripts/test.sh --filter`. The reverse also happens: `SystemAuditRegressionTests.testDiagnosticSubprocessOutputIsBounded` fails in a full serial run but passed in most parallel ones, so a green fast run can sit beside a red serial one. It fails closed: no xunit report, or a re-run that matched nothing, is a failure. The merge verdict stays `./Scripts/test.sh` and `./Scripts/ci-local.sh`, and CI does not use this script. `DEVTYPE_TEST_WORKERS` sets the worker count (default: half the cores).

### Running Tests
```bash
# Run all tests
./Scripts/test.sh

# Quick parallel pass, failures re-checked alone (not a merge verdict)
./Scripts/test-fast.sh

# Instrument the suite and write coverage/lcov.info for GitPulse
./Scripts/test.sh --coverage

# Run the audit performance gate (asserts ceilings; see "Benchmark regression gate")
DEVTYPE_BENCH=1 ./Scripts/test.sh --filter AuditBenchmark

# Run with verbose output
./Scripts/test.sh -v

# Run a specific test class
./Scripts/test.sh --filter SecretSnippetStressTests

# Command-line library and expansion tests
./Scripts/test.sh --filter DevTypeCLITests

# Run a single test case
./Scripts/test.sh --filter testBiometricGateGating

# Check erase recovery, cancellation, Unicode handling, undo, and duplicate-insertion guards
./Scripts/test.sh --filter 'EraseSafetyTests|BackspaceIntegrityTests|DoubleInjectGuardTests|EraseUndoStressTests|WhitespaceFoldingStressTests|SourceContractTests'

# Show synthetic AppKit UI to check direct secret search and native status-button events
./Scripts/test.sh --filter SecretSearchWindowTests

# Check secure-input monitor lifecycle races with Thread Sanitizer
./Scripts/test.sh --scratch-path /tmp/devtype-secure-input-tsan --sanitize thread \
  --filter SecureInputMonitorLifecycleTests
```

Continuous integration (`.github/workflows/ci.yml`) runs `swift build` + `swift test` on macOS 15 (Xcode 16.4) and on the `xcode-27` image (macOS 27, Xcode 27.3) from one job definition, because `AITextTransformer` compiles against Apple Foundation Models only where `canImport(FoundationModels)` holds — the older runner guards the stub path, the newer one compiles and tests the real AI plumbing. GitHub retired its macOS 14 image in November 2026, so no hosted job runs on macOS 14, the minimum version: check that by hand before relying on it. `.github/actions/swift-build-cache` pins the Xcode for each label and exports `DEVELOPER_DIR`, because the scripts otherwise fall back to `/Applications/Xcode.app`, the image's default. The SwiftPM cache id comes from `Scripts/ci-cache-key.sh` (runner label plus Xcode version), so each image restores only a cache that label produced. Hygiene, the module-cache purge, and packaged-bundle checks are the same scripts `./ci:local` runs. Packaging jobs (`package` in `ci.yml` and the distribution job in `release.yml`) run **only on `xcode-27` runners**, because the packaged artifact must be built by a toolchain that has the Foundation Models SDK — v0.1.7 shipped a DMG built on `macos-14`, and every guarded feature compiled to its fallback. The release job must therefore track the newest SDK the code targets, not the oldest one it supports. `Scripts/verify-release-capabilities.sh` (gated by `DEVTYPE_REQUIRE_FOUNDATION_MODELS=1`) asserts that `FoundationModels.framework` is linked *and weak* before a DMG is assembled or published: weak linkage is what lets a build against a newer SDK still launch on the macOS 14 deployment target.

**Self-hosted live AI evaluation gate (`.github/workflows/ai-eval.yml`).** Because GitHub-hosted macOS runners lack on-device Apple Intelligence assets, live model quality is gated by a dedicated workflow targeting `[self-hosted, macOS, ARM64, macos-26]`. It builds and runs `AIEvalHarness` against the versioned 23-kind corpus (`Sources/AIEvalCore/Resources/corpus.v1.json`) and committed baseline (`Eval/baseline.json`) across multiple trials with automatic retry ceilings for transient `AITransformError.deferredBySystem` responses, grading all 23 model-backed kinds with deterministic rubrics and the 7 subjective writing kinds with a deterministic greedy judge. The workflow runs on trusted AI pull requests (external fork PRs are never executed automatically on the self-hosted Mac), nightly at `08:00 UTC` to detect macOS/model drift, and from tagged releases in `.github/workflows/release.yml` — but its pull-request, nightly and release triggers are dormant until the repository variable `AI_EVAL_RUNNER` is `true`, because a job targeting a runner that is not registered queues forever (and, as a release dependency, would hold every tagged release). Once a runner is registered, set the variable and add `ai-eval` back to the release job's `needs` to make it a required release gate; `workflow_dispatch` works at any time. Neither `AIEvalCore`, `AIEvalHarness`, nor the corpus is linked or bundled into `DevType.app`.

**Three AI evaluation surfaces, three questions.** They cover different features and are kept side by side rather than merged:

| Surface | What it measures | How to run | Where it runs |
| --- | --- | --- | --- |
| `AIEvalHarness` + `AIEvalCore` (`Sources/AIEvalCore/Resources/corpus.v1.json`, `Eval/baseline.json`) | Output quality of all 23 model-backed `AITransformKind`s: deterministic rubrics plus a judge for the 7 subjective kinds, scored against a committed baseline | `swift run AIEvalHarness --baseline Eval/baseline.json` | `.github/workflows/ai-eval.yml` on a self-hosted Apple Silicon runner (gated by `AI_EVAL_RUNNER`), or locally |
| `AIEvaluationSuiteTests` + `Scripts/ai-eval.sh` (`Tests/ExpanderEngineTests/Fixtures/AIEvals/*.json`) | Palette routing, voice correction and snippet tagging accuracy, written to one JSON report | `DEVTYPE_AI_EVAL=1 ./Scripts/ai-eval.sh` or `DEVTYPE_AI_EVAL=1 ./Scripts/ci-local.sh` | Local, opt-in; skipped without `DEVTYPE_AI_EVAL` |
| `AITransformBenchmarkTests` | Latency only: cold vs prewarmed time-to-first-token and total duration, multi-line proofread amplification | `DEVTYPE_BENCH=1 swift test -c release … --filter AITransformBenchmarkTests` (see the benchmark section below) | Local, opt-in; needs a live model, so it is not in `ci-local.sh`'s step-2b benchmark filter |

A later consolidation could move the `AIEvals` corpora into `AIEvalCore`; until then, a change to transform quality belongs in the harness corpus, a change to routing/correction/tagging in the `AIEvals` fixtures, and a latency change in the benchmark.

**Re-releasing a published tag.** `Scripts/publish-release.sh` refuses to touch a release that is already public, so a rerun or a second publisher bounces off it. A hot patch that has to keep its version is the one deliberate exception: `DEVTYPE_ALLOW_REPUBLISH=1` replaces the notes and the DMG in place, still behind the in-flight-workflow guard, and still ending on the same download-and-compare verification — the hatch relaxes *who may write*, never *whether the result is proven*. It prints what it is doing to a public release, because everyone who already downloaded that version ends up with different bytes under the same version string and `CFBundleVersion` is the only tell. Prefer a new patch version; reach for this only when the version itself must not move.

### Headless Test Isolation Rule
`ExpanderEngineTests` is designed to be completely **headless**:
- Tests must never require an interactive user session, window server focus, or real TCC prompts.
- All hardware/system interactions (event taps, pasteboard, biometrics, selection reader) must use mock adapters or test-isolated boundaries.
- Any test that would require interactive accessibility focus belongs in manual integration tests, not the automated headless suite.

---

## 🌐 UI Strings & Pseudolocalization

UI strings are resource tables, not Swift code: `Sources/ExpanderEngine/Localization/Resources/<lang>.lproj/<Table>.strings`, one table per area (`Preferences`, `Voice`, `Library`, …, with `Localizable` for the rest). `LocalizationTables` loads every table of every language at launch and merges each language into one key space; `LocalizationManager` only resolves the language, picks plural variants and formats. SwiftPM builds the tables into `DevType_ExpanderEngine.bundle`, which `Scripts/package-app.sh` copies into `Contents/Resources` and treats like `InfoPlist.strings`: a strings-only change re-signs the app.

- **Add or change a string**: edit the key in all three `.lproj` directories. `LocalizationParityTests` (key sets, format specifiers), `LocalizationResourceTablesTests` (same tables per language, no duplicate keys, bundle matches the source tree) and `AppStringKeyCoverageTests` (every key the UI names exists) are the gate.
- **Add a table**: add `<Table>.strings` to every `.lproj`; no code change is needed.
- **Layout checks**: launch with pseudolocalization to see truncation, clipping and hard-coded English. Every string becomes accented, bracketed and about 40% longer, with format specifiers untouched:

```bash
DEVTYPE_PSEUDOLOCALE=1 swift run DevType
```

```bash
open .build/DevType.app --args -devtype.debug.pseudolocale YES
```

---

## 🐞 Debugging & Logging

### Console.app & Unified Logging
DevType logs important runtime events using `os.Logger`:

- **Subsystem**: `com.devtype.app`
- **Categories**: `Permission`, `EventTap`, `SecureInput`, `Inject`, `Identity`, `App`, `Store`, `Debounce`, `Voice`, `Selection`, `Updates`

Filter logs in Terminal:
```bash
# Stream live logs from DevType
log stream --predicate 'subsystem == "com.devtype.app"' --level debug
```

Two retention aids exist beyond logd, which evicts aggressively:

- **`DevLogMirror`** keeps an in-process ring of the app's own log output, capped independently at 4,000 lines and 1 MiB, so a diagnostic report generated later still contains the story; it is embedded in diagnostics and reports observed/retained/evicted counts.
- **`DebugTrace`** is opt-in JSONL tracing (UserDefaults keys `DevTypeDebugTrace`, `DevTypeDebugTracePath`) for deep inject-path debugging; it is off in normal use and size-capped.

### Debugging with LLDB
To debug the running app or event tap:

```bash
# Build debug bundle and run under lldb
./Scripts/package-app.sh debug
lldb .build/DevType.app/Contents/MacOS/DevType
```

> [!NOTE]
> When attached to a debugger, `CGEventTap` callbacks may occasionally time out if a breakpoint pauses execution. The engine handles `kCGEventTapDisabledByTimeout` automatically, but you may need to resume execution in LLDB.

---

## 📦 Version Stamping & Releases

DevType avoids hardcoded version strings. `Resources/Info.plist` ships placeholders (`0.1.7` / build `2`) that are overwritten at packaging time from Git:

- **`CFBundleShortVersionString`** = nearest tag from `git describe --tags --always --dirty=+dirty` (one leading `v` stripped; e.g. `0.0.9`, or `0.0.9-3-gabc1234` when ahead of the tag, with `+dirty` appended when tracked files differ from HEAD).
- **`CFBundleVersion`** = monotonic commit count — the number macOS compares when deciding which of two bundles is newer.

Outside a Git checkout, packaging falls back to the plist values. Local CI fails the build if a placeholder version survives stamping, so field diagnostics always map to an exact commit.

For a local rebuild requested under an existing version, check whether the tag is published
before assigning that release name. Preserve an unpublished tag's original object under
`refs/archive/` and record its old and new targets alongside the build archive. Do not move a
published tag. Keep the build number derived from the new commit count, and verify the
packaged version with `Scripts/verify-release-version.sh` before installation.

Before removing old build outputs, inventory the ignored `.build/`, `build/`, and `dist/`
directories and preserve a recoverable copy of the installed app. `install-app.sh` packages
again, so carry the same configuration, Xcode toolchain, and signing identity into installation.
It validates the staged signature and both identifiers before displacing the destination, keeps the
old bundle available for rollback until the replacement verifies in place, and archives displaced
copies under unique quarantine paths. It checks the two canonical Applications paths only; it does
not claim to discover every DevType copy elsewhere on the machine. The installer
signs with the installed copy's certificate unless `DEVTYPE_SIGN_IDENTITY` names another, and it
refuses, before quitting or replacing anything, a build that does not satisfy the installed copy's
designated requirement. Set `DEVTYPE_ALLOW_PERMISSION_RESET=1` to change certificates on purpose;
TCC is then reset and permissions must be granted again. An ad-hoc or unreadable installed copy has
no grants that could carry over, so TCC is reset without the opt-in. Verify deep/strict codesign and Gatekeeper separately.

### Update Checking

DevType checks for updates itself (`Sources/ExpanderEngine/Updates/`); Sparkle is not embedded, and the inert `SUFeedURL` / `SUEnableInstallerLauncherService` keys that used to sit in `Info.plist` have been removed — they configured a framework that was never present, and pointed at an account that is not this project's.

- **`AppVersion`** parses and orders version strings. It is deliberately not a plain SemVer comparator: `git describe`'s `-<N>-g<sha>` suffix means *N commits **after*** the tag, while SemVer reads the same characters as a *pre-release **of*** it. Reading it the SemVer way tells anyone running a post-tag build to "update" to the release they are already ahead of, so the distance suffix is detected specifically and ordered above the bare tag. `AppVersionTests` pins the full ordering.
- **`UpdateChecker`** asks the GitHub Releases API for the latest release, and does nothing else — it never downloads or installs. Installing is a separate, user-confirmed step owned by **`UpdateInstaller`**: it downloads the DMG and its checksum, verifies the SHA-256, inspects the bundle's code signature and Gatekeeper (notarization) status, keeps the previous version for rollback, and only then replaces and relaunches the app. Nothing is installed without the user's confirmation.
- **Automatic update checks are on by default (opt-out).** `UpdatePreferences.automaticCheckEnabled` defaults to `true`; the user can turn checks off in *Preferences → General → Updates*. Automatic checks run at most once a day (`automaticCheckInterval`). "Check for Updates…" in the menu bar is an explicit request and always works.
- **Failure is never silence.** `UpdateCheckOutcome` keeps `.failed` and `.undeterminedLocalVersion` distinct from `.upToDate`, so a check that could not run never renders as one that ran and found nothing.
- The request carries no version, machine, or install identifier — a static `User-Agent`, an ephemeral session with no cookie or credential storage, and a bounded response read.

### Creating a Release
```bash
# One-time: notarytool credentials (paid Apple Developer Program + Developer ID certificate required)
xcrun notarytool store-credentials DevTypeNotary

# Set release_tag to the intended NEW vMAJOR.MINOR.PATCH version first.
: "${release_tag:?Set the intended new release tag before continuing}"
# Ensure docs/releases/<tag>.md is included in the release commit.
# Set "nextVersion" in docs/capabilities.json to the upcoming version (leaving
# "publishedVersion" aligned with the latest published tag and Casks/devtype.rb),
# then regenerate docs/benchmarks/devtype-claims.json from a release benchmark run.
# Preflight verifies that the tag matches nextVersion (or publishedVersion), that
# both manifests agree, and that Casks/devtype.rb matches publishedVersion. After
# GitHub Releases publishes the DMG, the blocking promote-release job opens a
# CI-tested pull request that updates Casks/devtype.rb and publishedVersion atomically.
./Scripts/run-benchmarks.sh --output .build/benchmark-report.json
python3 ./Scripts/emit-devtype-claims.py --report .build/benchmark-report.json
# Commit and tag locally, then validate that exact clean release commit.
# If the tag already exists, inspect its local and remote state first; never
# move a published tag. Preserve an unpublished tag object before replacing it.
git commit -m "your release changes"
git tag -a "$release_tag" -m "Release $release_tag"
./ci:local
./Scripts/release-preflight.sh "$release_tag"

# Local release installation using the available signing identity
./Scripts/install-app.sh release
./Scripts/verify-release-version.sh "$release_tag" \
  "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/DevType.app/Contents/Info.plist)"

# Build, sign, notarize, staple, and produce dist/DevType-<version>.dmg
DEVTYPE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./Scripts/release.sh

# Dry run without notarization (local-only DMG; never upload this artifact)
DEVTYPE_SKIP_NOTARIZE=1 ./Scripts/release.sh

# Explicit untrusted tagged publication when Developer ID/notarization is unavailable
DEVTYPE_RELEASE_TAG="$release_tag" \
  DEVTYPE_SKIP_AUTO_CERT=1 \
  DEVTYPE_SKIP_NOTARIZE=1 \
  DEVTYPE_ALLOW_UNTRUSTED_RELEASE=1 \
  ./Scripts/release.sh
```

Environment knobs: `DEVTYPE_SIGN_IDENTITY` (Developer ID identity), `DEVTYPE_NOTARY_PROFILE` (default `DevTypeNotary`), `DEVTYPE_NOTARY_KEYCHAIN` (optional keychain path holding the profile), `DEVTYPE_NOTARY_KEY_PATH` / `DEVTYPE_NOTARY_KEY_ID` / `DEVTYPE_NOTARY_ISSUER_ID` (explicit App Store Connect API key auth), and `DEVTYPE_SKIP_NOTARIZE=1` for local-only dry runs. A tagged unnotarized release must additionally set `DEVTYPE_ALLOW_UNTRUSTED_RELEASE=1`; this is an explicit local trust downgrade, not used by the GitHub Actions release workflow. The release workflow uses the protected `release` environment (restricted to `v*.*.*` tags) to import the `Developer ID Application` certificate into an ephemeral keychain, notarize and staple both `DevType.app` and the DMG, attest build provenance via `actions/attest-build-provenance`, and delete all temporary keychain and key material in an `always()` cleanup step.

Push `main` and verify its CI before pushing the release tag. The tag-triggered Release workflow calls the full CI workflow from the same commit and waits for macOS 15, Xcode 27, packaging, and hygiene (including publication fixtures). It does not re-run `ci-local.sh` or the Swift engine suite after that reusable CI has passed. CI uses a distinct concurrency group so the reusable workflow cannot cancel its caller, and cancels only superseded pull request runs (leaving `main`, manual dispatches, and release calls uninterrupted). Direct `v*` tag pushes do not start a second CI suite. Each job has a timeout.

After `ci:local` and DMG construction, `publish-release.sh` creates or resumes a draft. It verifies remote tag provenance, exact title and notes (including trailing newlines), the complete asset inventory, and a byte-identical download before publication. It repeats verification after publication. API errors fail the job; downloads retry at most five times. Upload or draft-verification failures leave a draft for inspection and retry. Extra assets must be inspected and removed deliberately before retrying. An already published release is never overwritten by a rerun; inspect its state and use a new version for changed artifacts. `python3 Scripts/test-release-publication.py` exercises these paths locally without contacting GitHub.

---

## 🔒 Security & Privacy Review

Before submitting changes, ensure:
1. No external network dependencies or telemetry SDKs are included.
2. `SecureInputMonitor` and `NSSecureTextField` fail-closed protection remain fully tested.
3. Sensitive credentials are only handled via `SecretStore` with AES-GCM encryption.

## devtype:// URL scheme and Services

`devtype://` is registered in `Resources/Info.plist` (`CFBundleURLTypes`) and handled only by `application(_:open:)`. There is no `kAEGetURL` handler, so one open is not delivered twice. The allowlist is `new`, `palette`, `preferences`, `dictation/toggle`, and `copy`. There is deliberately no `expand` action: a URL must not inject text into the frontmost app and must not read a secret.

Security impact, which needs a maintainer's sign-off before this is merged: once the app is installed, any local process or web page can ask macOS to open a `devtype://` URL. That is a new entry point. It does not widen Accessibility or Input Monitoring use. The mitigations in `DevTypeURLParser` and `AppDelegate.performDevTypeURL` are:

- Unknown hosts, foreign schemes, dotted hosts, userinfo, and a non-empty port are refused. Unknown query keys are ignored.
- Values are percent-decoded once (`URLComponents.queryItems`). `hello%2520world` stays `hello%20world`. `application(_:open:)` passes `URL.absoluteString`. On the 2026-10-14 SDK that string still holds the original percent-encoding (`hello%2520world` stays intact), so the app does not decode a second time. A `new` URL is seeded with `DevTypeURLCommand.editorDraft`, which is case-sensitive and `isSecret: false`.
- Trigger, title, and replacement are bounded by `SnippetImportLimits` (trigger and title 512, replacement 100_000). A raw URL longer than the replacement limit plus 4096 is refused before parse. A preferences tab longer than 64 characters is refused. Oversized URL values are rejected, not truncated.
- `new`, `palette`, and `preferences` only open UI. Nothing is saved.
- `copy` and `dictation/toggle` do nothing until `DevTypeAlert.confirm` returns. Copy then uses the existing non-secret `copyToClipboard` path.
- Copy matches `triggerKeyword` exactly. An empty trigger is malformed and does not match a snippet whose trigger is empty. Any secret match, including a disabled secret, is refused before `SecretStore` is read and before `copyToClipboard`. Two or more non-secret matches copy nothing.
- The copy log line is built only from a result tag and the originating bundle id (`DevTypeURLCopyAudit.line`). The trigger, title, and body are not parameters of that function. The bundle id comes from the current Apple Event's sender pid and is passed through `DevTypeLog.boundedPublicIdentifier`.

The Services item "New DevType Snippet from Selection" (`newSnippetFromSelection`) reuses the palette's captured-selection draft. It reads `public.utf8-plain-text` and, if that is absent, the legacy `NSStringPboardType`. It does not take another Accessibility selection read. A blank or missing selection sets the Services error to `ai.refuse.noSelection` ("No selected text"), not the AI-palette alert. `userData` is optional so a Services call without `NSUserData` does not trap.

`./Scripts/package-app.sh` checks that the sealed `Info.plist` still contains the `devtype` scheme and the `newSnippetFromSelection` message. A local package on 2026-10-14 passed those checks. That package was not installed, and `lsregister` was not run against `/Applications`.

## App Intents from a SwiftPM package

No. Shortcuts will not list an App Intent that was only compiled by `swift build` and sealed by `Scripts/package-app.sh`.

Evidence, gathered on 2026-10-14 with Xcode's toolchain (`appintentsmetadataprocessor` is at `/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/appintentsmetadataprocessor`):

- A temporary `OpenCommandPaletteIntent` (`AppIntent`, title "Open Command Palette") was added to `DevTypeAppCore` and referenced so the linker kept it. `DEVTYPE_SKIP_AUTO_CERT=1 ./Scripts/package-app.sh` ran `swift build -c debug` and sealed `.build/DevType.app`. The script's log shows no invocation of `appintentsmetadataprocessor`.
- The sealed Mach-O contained the strings `OpenCommandPaletteIntent` and `Open Command Palette`, so the intent was compiled and linked.
- `find` over `.build/DevType.app` and `.build` found no `Metadata.appintents`, no `ExtractedAppShortcutsMetadata.strings`, and no `.actionsdata`.
- The spike source was removed after that check. Nothing in this tree registers an App Intent.

The supported automation path is the URL scheme above: a Shortcut's Open URL action can call `devtype://palette` or `devtype://new?title=&trigger=&text=`. That path was covered by `DevTypeURLCommandTests`. It was not clicked through in Shortcuts, because installing or `lsregister`ing this bundle would take the `com.devtype.app` registration from the copy already on this Mac.

## Catalogue move

Macro rows now live on `CommandPaletteCatalog.macros` (`Sources/ExpanderEngine/Sync/PaletteMacros.swift`). `MacroCatalog` is gone. `docs/ARCHITECTURE.md`, `docs/UNWIRED_INVENTORY.md`, and `docs/releases/v1.2.0.md` still say `MacroCatalog`; those files were left as they were.

## Verify an installation separately

The installer validates the new package, swaps the canonical application recoverably, quarantines the displaced app, and compares designated signing requirements before deciding whether TCC needs recovery. Read the actual installed bundle's version, executable hash, signature, and running process path. Passing a hardcoded expected version to the checker is not an installation check.

Inventory old builds before packaging; the packager removes known legacy bundles. Preserve release logs, tag provenance, and a recoverable archive when replacing artifacts. A local install or tag does not publish a GitHub release. Pushing a version tag triggers publication and must be deliberate.

An Apple Development signature supports local installation; it does not establish notarized distribution. Run Gatekeeper assessment separately from `codesign` and report the actual outcome.

## Semantic routing default

Stage-2 palette routing (`PaletteToolRouter`) stays **off** unless the user turns it on. The switch is **Preferences → AI → Semantic Search Routing**. The key is `devtype.ai.semanticRoutingEnabled`. `UserDefaults.bool(forKey:)` is false when that key is unset, and the master AI switch (`AIPreferences.isEnabled`) also defaults off. Routing runs only when both are on, the query is 4…`CommandPaletteCatalog.maximumQueryCharacters` characters, and it does not start with `=` or `>`.

Expansion does not call the router. The production caller is the command palette: `InlineSearchPanel.controlTextDidChange` paints offline rows in `refreshHits()` and only then calls `scheduleRouting()`. That method returns immediately when the gate is closed. When the gate is open it still returns immediately, and the model work happens on a task that first sleeps `PaletteToolRouter.debounceMilliseconds` (250) and then may run for up to `timeoutSeconds` (8). A late answer is dropped unless the search field still holds the same query. Routing can add one row. It does not hold the palette's first paint, and it is not on the expansion path.

Default-on would start that model session for every paused palette query of four or more characters. On this machine a cold call sits on the 8 second deadline and returns nothing. One later sample did return a sanitized row before the deadline, and the run after that returned nothing again (numbers below). That spends battery and holds the routing latch for a search the offline ranker has already answered, which fights the product promise that expansion never waits on a model and that the palette does not either.

Measured 2026-10-14 on an Apple M5 Pro (Mac17,8, 64 GB), macOS 27.0.1 (26A434), Xcode 27.0 (27A266a), Swift 6.4. Debug build via `./Scripts/test.sh`, not a release build. Min of 7 interleaved samples after one warmup, 40 snippets, query `format this note`:

| Path | Minimum |
| --- | --- |
| `CommandPaletteCatalog.buildRows`, routing flag off | 0.0260 ms |
| `CommandPaletteCatalog.buildRows`, routing flag on | 0.0298 ms |
| `PaletteToolRouter.route`, flag off, stub engine | 0.0006 ms, engine not called |

`buildRows` does not read the flag (`routedResult` is an argument the panel fills in later). The 0.004 ms gap is noise on a small library, not a cost of turning routing on. These are not release-build ceilings.

`foundationModelsEngine()` was non-nil (the general model reported available and supported the current locale). The router deadline is 8 seconds. The latch returns nil when that deadline wins, and every `route` call is also capped at 60 seconds inside the latch, so a longer `timeout:` cannot wait out a slow session. These calls used `route(query: "date next friday")` unless noted. Debug build, same machine and date.

First on-path samples, each returned nil: 8143.5 ms (warmup), 8084.3 ms, and 8098.0 ms. They sit on the deadline. They are the cutoff, not a finished tool answer.

A second run called the engine closure directly, outside `route`, with a 180 second probe limit. It finished in 123255.8 ms and failed. The recorded error starts `ToolCallError(tool: ExpanderEngine.PaletteToolRouter.RunMacroTool(name: "runMacro", ...` and the log truncated the rest at 180 characters. That is a completed tool failure, not a date and not a latency for a successful answer. After it, the product `route` path returned nil at 8144.7 ms (warmup), then a sanitized row at 3032.4 ms and 2299.3 ms. The test printed `text` for those two rows and did not record the row string. Minimum of the two non-nil samples is 2299.3 ms.

A third run, which prints the row string, did not reproduce that. The direct engine call was still unfinished at the 180 second probe limit (180072.0 ms). The three product `route` calls then returned nil at 8075.2 ms, 8130.4 ms, and 8131.6 ms. No row text exists for this run.

The 2299.3 ms sample is one warm sanitized row after a two-minute failed call. It is not a reliable model time, and it is not a reason to turn routing on by default. Re-run with `DEVTYPE_MEASURE_ROUTING=1 ./Scripts/test.sh --filter testLiveRoutingRoundTripWhenRequested`. A skip of that test is not a pass.

## Benchmark regression gate

DevType splits performance verification into two tiers powered by the shared `BenchmarkTestSupport` target (`Tests/BenchmarkTestSupport/BenchmarkGate.swift`):

1. **Tier 1 — Always-on algorithmic & relative CI checks (`DEVTYPE_BENCH` unset).** Every pull request and local `./Scripts/test.sh` run executes hardware-independent growth-curve (`CLOCK_THREAD_CPUTIME_ID` via `BenchmarkGate.growthMinimums`) and interleaved thread-CPU A/B checks (`BenchmarkGate.interleavedThreadCPU`) across all seven benchmarked subsystems (`AuditBenchmarkTests`, `PaletteSearchBenchmarkTests`, `SelectionMonitorBenchmarkTests`, `TriggerConflictTests`, `VoiceStreamingBenchmarkTests`, `FollowThroughBenchmarkTests`, and `SnippetStoreAsyncMutationTests`), plus `BenchmarkGateSelfTests` and `TriggerPrefixScanTests`. Because these measure thread CPU scaling ratios or interleaved A/B speedups rather than raw wall-clock ceilings, they catch O(n²) and cache-bypass regressions without flaking on shared macOS CI VMs.
2. **Tier 2 — Baseline-tracked release benchmarks (`DEVTYPE_BENCH=1`).** All eleven suites live in the release-clean `DevTypeBenchmarkTests` target and emit structured `DEVTYPE_BENCH_RESULT <json>` metrics in pure release mode via `BenchmarkGate.recordMetric`. `Scripts/run-benchmarks.sh` sets `DEVTYPE_BENCH=1 DEVTYPE_BENCH_ONLY=1` (no `-DDEBUG`), supports `--tier pr` (5 deterministic hot-path suites) and `--tier full` (all 10 required suites), fails closed on any skipped test or missing suite, and writes a JSON report. `Scripts/check-benchmark-baseline.py` compares that report against the committed baseline (`docs/benchmarks/release-baseline.json` locally or `docs/benchmarks/hosted-macos-26-baseline.json` in CI) using per-metric calibrated noise floors and relative thresholds.

```sh
# Run all release benchmark suites and compare against the committed baseline
./Scripts/run-benchmarks.sh --tier full --output .build/benchmark-report.json
python3 ./Scripts/check-benchmark-baseline.py \
  --baseline docs/benchmarks/release-baseline.json \
  --current .build/benchmark-report.json \
  --strict-new

# Or run the fast 5-suite PR tier
./Scripts/run-benchmarks.sh --tier pr --output .build/benchmark-report-pr.json

# Or run the full local CI pipeline including Tier 2 benchmarks
DEVTYPE_BENCH=1 ./Scripts/ci-local.sh

# Live on-device AI transform latency (macOS 26+ with Apple Intelligence available; skips on unavailable/deferred model)
DEVTYPE_BENCH=1 DEVTYPE_BENCH_ONLY=1 swift test -c release -Xswiftc -enable-testing --filter 'AITransformBenchmarkTests'
```

`Tests/DevTypeBenchmarkTests/AITransformBenchmarkTests.swift` uses `BenchmarkGate.requireBenchMode()` and `BenchmarkGate.verdict` to measure cold versus prewarmed single-shot streaming TTFT and total duration, plus multi-line proofread amplification via `AIDiagnosticsStore.shared.recentTransformRuns()`. It stays outside the deterministic CPU filter in `Scripts/run-benchmarks.sh` / `Scripts/ci-local.sh` because it requires a live Apple Intelligence model and skips cleanly when the model is unavailable or deferred by macOS.

Because `Package.swift` isolates release benchmarks into `DevTypeBenchmarkTests` when `DEVTYPE_BENCH_ONLY=1` is set, `Scripts/run-benchmarks.sh` compiles pure release binaries without `-Xswiftc -DDEBUG` and without modifying `#if DEBUG` unit tests in `ExpanderEngineTests` and `DevTypeAppTests`.

**Where each tier runs in CI.** `.github/workflows/ci.yml` strips `DEVTYPE_BENCH` in the `test` job (macOS 15 and Xcode 27) so every PR runs Tier 1 algorithmic checks cleanly without wall-clock flake. On `xcode-27`, `benchmark-pr` runs a blocking paired base-versus-head gate (`--tier pr --compare-base-ref "${{ github.event.pull_request.base.sha }}"`, no label required, 25-minute timeout, bounded single paired retry) comparing head against a temporary base git worktree on the same runner while enforcing absolute ceilings and empirical noise floors from `docs/benchmarks/hosted-macos-26-baseline.json`. The full `benchmark` job (`--tier full` on pushes to `main`, `workflow_call` from `.github/workflows/release.yml`, `workflow_dispatch`, and PRs carrying the `run-benchmarks` label) remains advisory (`continue-on-error: true`) until `.github/workflows/calibrate-benchmarks.yml` lands recorded hosted measurements with full provenance and zero provisional rows.

**Updating the committed baseline.** Baseline updates must be explicit, reviewed commits — never automatic bot commits to `main`. Trigger `.github/workflows/calibrate-benchmarks.yml` (or run `Scripts/calibrate-benchmark-baseline.py` locally) to collect N clean pure-release samples, compute median `baseline_ms` and empirical `noise_floor_ms`, and open a reviewable pull request updating `docs/benchmarks/hosted-macos-26-baseline.json` (never auto-merged). Verify with `python3 ./Scripts/test-benchmark-tooling.py` and `python3 ./Scripts/verify-doc-claims.py`.

## Productivity release stress checks

`DEVTYPE_STRESS_ROUNDS=20 ./Scripts/stress-productivity.sh` builds once, then repeats the real search, text/macro, erasure, input, selection/cache, clipboard, command-key and voice delivery suites. Source-app restoration tests inject focus transitions without activating another application; clipboard tests use private pasteboards and injected copy events. The round count must be 1–100. It exits on the first failed command and verifies that every round has a nonzero XCTest selection with no skips or failures; a final success line is emitted only after every round passes. Empty filters, missing summaries and skipped tests fail the run. `python3 Scripts/test-stress-productivity.py` verifies the runner contract and is included in release fixtures.

Run sanitizer configurations sequentially because they share SwiftPM's build directory:

```sh
./Scripts/test.sh --sanitize thread --filter 'Productivity|StructuredSnippetSearch|VoiceQueuedDelivery|VoiceDeliveryIntegrity|VoiceCaptureRace|SessionWatchdog|SingleFlight'
./Scripts/test.sh --sanitize address --filter 'Productivity|StructuredSnippetSearch|MacroStructured|EraseUndoStress|ExpansionFuzz|InputBufferBoundary'
./Scripts/test.sh --sanitize thread --filter 'Selection|Clipboard|HID|SourceAppDelivery'
./Scripts/test.sh --sanitize address --filter 'Selection|Clipboard|HID|SourceAppDelivery'
DEVTYPE_SKIP_AUTO_CERT=1 DEVTYPE_REQUIRE_FOUNDATION_MODELS=1 DEVTYPE_BENCH=1 ./Scripts/ci-local.sh
```

For cache clients, supply `libraryID` together with `revision` only when both identify the exact groups passed. Filtering or modifying a snapshot requires its own identity/revision or the default content fingerprint. Existing calls remain source-compatible. See the [1.0 audit](audits/2026-09-10-productivity-release.md) for observed results and platform/distribution gates.

Selection hardening regressions include extreme UTF-16 ranges, non-finite cache ages, reentrant/concurrent consumption, incomplete multi-range reads, deadline exhaustion, permission revocation during a command chord, clipboard ownership loss and delayed source-app activation. Multi-range fallback accepts at most 64 complete pieces and 200,000 aggregate characters including separators. Source restoration polls at 20 ms intervals for at most 25 waits. These finite tests and limits do not qualify every editor, keyboard layout, OS or native IPC stall; see the [selection delivery audit](audits/2026-09-10-selection-delivery-hardening.md) for evidence and remaining gates.

## Repository configuration & agent settings

`.claude/settings.json` is tracked in the repository with `"attribution": { "commit": "", "pr": "", "sessionUrl": false }` to suppress automated commit co-authorship trailers and session URLs across Claude Code versions (including older versions < 2.1.281). `.gitignore` allows `.claude/settings.json` while ignoring other machine-local `.claude/*` files such as `.claude/settings.local.json`.

`.gitignore` also ignores internal working reports (build reports, wave reports, audit reports, branch and release reports), GitPulse local state and task board definitions (`.gitpulse/`, `tasks/`, `*.tasks.json`), git worktrees (`.worktrees/`), benchmark caches (`.bench-cache/`), and agent plan scratchpads (`AI_PLAN.md`, `PLAN.md`), while keeping issue templates and tracked documentation safe.

## Documentation and website changes

The website is static HTML, CSS, and JavaScript under `docs/`, with no package manager or build step. Follow [Website maintenance](WEBSITE.md) for local serving, browser checks, and the hosting boundary. Check Markdown links and source-backed claims when changing guides. Historical audit results should retain their original date and scope. Documentation-only edits do not establish a new app test, signing, or release result.
