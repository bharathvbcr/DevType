# Implementation Plan: 001 - Snippet Expansion, Delivery and Secrets

## 1. Technical Context

- **Languages**: Swift (tools version 5.9, `.macOS(.v14)`) and a small Objective-C target (`Sources/DevTypeSafety`), declared in `Package.swift`. One external dependency: `Yams` (YAML for Espanso import and export).
- **Targets**: `ExpanderEngine` (library: `Engine`, `Matching`, `Macros`, `AI`, `Voice`, `Models`, `Permissions`, `Sync`, `Updates`, `Localization`, `Logging`, `Layout`, `Lappi`), `DevTypeSafety` (ObjC trampolines for AppKit exceptions and the legacy keychain), `DevTypeAppCore` (windows, controllers, panels), `DevTypeApp` (`main.swift` entry only), `DevTypeCLI` and `DevTypeCLIApp` (product `devtype-cli`), and tooling targets `SafariHarness` and `SafariHarnessCore`.
- **Persistence**: a single atomic library JSON document (schema 3 carries a top-level `secrets` collection beside snippet `groups`), secret values in `SecretStore` (AES-GCM archive with a Keychain key per `docs/ARCHITECTURE.md`), usage stats, backups and image attachments under the support directory (`Sources/ExpanderEngine/Models/`).
- **Input path**: `EventTapEngine` on `TapRunLoopThread` feeds `TypeAheadBuffer` and `AbbreviationMatcher`; `MacroParser` and `DynamicTemplateEngine` render; `TextInjectionPipeline` delivers through `AXTextWriter` or `HIDKeyPoster` and `PasteboardBroker`, and `DeliveryVerifier` checks the result.
- **Gates**: `Scripts/test.sh` (suite), `Scripts/ci-hygiene.sh` (script syntax, plists, release fixtures, localization parity; shared with GitHub Actions), `Scripts/ci-local.sh` (full local pipeline), and `.github/workflows/ci.yml` plus `release.yml`.

## 2. Constitution Check & Complexity Tracking

Judged against DevCouncil's `constitution.md`, which is DevCouncil-specific. DevType has no repo-local principles document equivalent to it (`docs/ARCHITECTURE.md` and `SECRETS.md` are design records), so no repo-local constitution was created.

| Article | Status | Compliance Details / Justification |
| :--- | :--- | :--- |
| **I: Library-First** | PASSED | The engine is the `ExpanderEngine` library product; the app and the CLI are thin consumers (`Package.swift`). |
| **II: CLI as First-Class Consumer** | PASSED | `devtype-cli` calls `SnippetStore` and `MacroRenderer` in process, with JSON output and documented exit codes (`docs/DEVELOPMENT.md`). It is not shipped inside the app bundle. |
| **III: Test-First** | PASSED | Adversarial and stress test files exist per subsystem (for example `SecretHardeningStressTests`, `NestedSnippetResolverAdversarialTests`). Test-before-code ordering was not re-verified. |
| **IV: Fail-Closed Gates** | PASSED | Secure input and muted apps pass through; unknown-schema libraries refuse writes and keep raw bytes; skipped benchmark gates are announced (`Scripts/ci-local.sh`). |
| **V: Single Source of Truth** | PASSED | `TextInjectionPipeline` is the canonical delivery owner reused by other features; `NestedSnippetResolver` is the one place secrets are dropped from nesting. |
| **VI: Memory & Allocator Symmetry** | N/A | Swift and Objective-C with ARC; no manual cross-allocator ownership. |
| **VII: Simplicity Limit (<= 3 modules)** | N/A | A DevCouncil module-count convention; the SwiftPM target split here is documented in `Package.swift` comments. |
| **VIII: Anti-Abstraction** | PASSED | The CLI reuses `SnippetStore` instead of a second expander; Objective-C is limited to what Swift cannot express. |
| **IX: Observability & Auditability** | PASSED | Injection telemetry and diagnostic logs exist (`Sources/ExpanderEngine/Engine/InjectTelemetryLog.swift`, `Sources/ExpanderEngine/Logging/`); secret values are excluded from diagnostics. Content of every log line was not audited here. |

## 3. Complexity Tracking

*None for shipped work.* The open tasks record evidence (benchmark and live Safari runs), not new modules.
