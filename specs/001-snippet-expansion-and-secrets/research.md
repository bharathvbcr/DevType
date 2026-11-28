# Technical Research & Alternatives

## 1. Options Evaluated

- **Typed triggers for secrets versus deliberate copy.** Typed triggers cannot work where secrets matter, because Secure Event Input withholds keystrokes from every event tap and registered hotkey in a password field, and are dangerous elsewhere because they fire in chats and shared documents; so secrets are copied from the menu, a search palette or a mouse action (`SECRETS.md`).
- **Whole-library backup versus shared export.** The user-facing export reads snippets only; the whole-library backup carries secret metadata so a restore does not drop secrets; neither carries a value (`SECRETS.md`).
- **CLI naming.** The binary is `devtype-cli` because packaging searches for a product path ending in `DevType` and the default macOS volume is case-insensitive (`docs/ARCHITECTURE.md`).
- **Objective-C trampolines.** AppKit exceptions and legacy keychain calls are contained in `DevTypeSafety` so an exception does not unwind through Swift frames; it is deliberately not a wrapper around Accessibility or pasteboard calls (`docs/ARCHITECTURE.md`).
- **Event timestamp calibration.** On Apple silicon `CGEvent.timestamp` is in mach ticks, so `InputClock` calibrates on the first real event (`docs/ARCHITECTURE.md`).

## 2. Benchmarks & Memory Impact

- Release ceilings live in `Tests/ExpanderEngineTests/AuditBenchmarkTests.swift` (cases include `testP1ConflictDetection`, `testP3MatcherKeystroke`, `testP4SearchPerKeystroke`) and are roughly ten times the release numbers per `Scripts/ci-local.sh`. They run only under `DEVTYPE_BENCH=1` in a release configuration; hosted runners stay out because shared cores throttle.
- This specification quotes no timing figure and did not run the gate.

## 3. Navigation Evidence

- DevMap: this checkout carries `.devcouncil/` with a repo map; `docs/UNWIRED_INVENTORY.md` records that the graph's unwired and unreachable lists were unreliable for Swift (wrong entry roots, an ambiguous-only dead-symbol tier and a high false-positive rate on `enum`-as-namespace calls). Paths and symbols here were therefore confirmed with `rg` and direct reads. That is a recorded gap, not a graph confirmation.
- Waylode Insights MCP tools were not available to this authoring session; `git status --porcelain` was clean and `git worktree list` showed one worktree (`main`) before the specification files were added.
- `BRANCH_REPORT.md`, `IMPROVEMENTS.md` and `AI_PLAN.md` are gitignored working notes (`.gitignore`); nothing here relies on them.

## 4. Unverified

- **No test was run** during authoring (no `swift test`, no `Scripts/ci-local.sh`); the 5,093 figure counts `func test` declarations.
- **Live delivery** into real applications (the Safari harness, secure-field behaviour in third-party apps) was not exercised.
- **Latest CI state** on `main` was not checked.
- **Keychain behaviour** on a given machine and the AES-GCM archive layout were read from `SECRETS.md` and `docs/ARCHITECTURE.md`, not re-derived from source.
- **Poll interval of 350 ms** for secure-input status is stated in `docs/ARCHITECTURE.md` and was not re-read in source.
