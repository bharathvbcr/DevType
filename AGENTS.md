# AGENTS.md

Repository instructions and CI reference for contributors and coding agents working on **DevType**.

## Core Invariants

- **Zero telemetry, always**: Never add analytics, crash reporting, or usage-tracking SDKs.
- **Offline by default**: Core expansion and deterministic tools work offline; any network path must be opt-in, off by default, and disclosed in the UI.
- **Fail-closed security**: Never capture or expand keystrokes during Secure Event Input, password fields (`NSSecureTextField`), or muted apps.
- **Secrets isolation**: Secret values stay encrypted via `SecretStore` (AES-GCM) and never appear in logs, exports, diagnostics, or `devtype-cli` output.
- **Thread & UI safety**: All AppKit UI operations run on `@MainActor`; `ExpanderEngine` shared state uses `UnfairLock` or Swift actors; risky AX/pasteboard calls go through `DevTypeSafety`.
- **Headless tests**: `Tests/ExpanderEngineTests/` must remain headless (no window server focus or real TCC prompts).
- **Commit messages**: Keep commits concise and focused without automated co-authorship or agent trailers.

## Local CI Commands

| Command | Purpose |
|---|---|
| `./Scripts/ci-local.sh` (or `./ci:local`) | Full local CI pipeline: stale module-cache preflight, optional DevCouncil spec gate (`Scripts/verify-specs.sh`), repo hygiene (`Scripts/ci-hygiene.sh`), SwiftPM unit tests, optional release benchmark gate, debug & release builds, `.app` packaging, and bundle verification. |
| `./Scripts/ci-hygiene.sh` | Shared repo hygiene run by both local CI and GitHub Actions: shell script syntax (`bash -n`), plist lint (`plutil -lint`), release/installer/spec fixtures (`Scripts/ci-release-fixtures.sh`), portable spec validation (`python3 Scripts/validate-specs.py`), and localization table parity. |
| `python3 Scripts/validate-specs.py` | Zero-dependency Python 3 structural validator for `specs/`. Verifies 7-layer artifacts (`spec.md`, `plan.md`, `tasks.md`, `data-model.md`, `research.md`, `quickstart.md`, `verification.md`, `contracts/`), non-empty markdown content/sections, and `specs/README.md` index parity. |
| `./Scripts/verify-specs.sh` | Step 0b DevCouncil specification gate. Runs `devcouncil spec validate --all --strict` automatically when `devcouncil` is on `PATH`, fails loudly when `DEVTYPE_REQUIRE_DEVCOUNCIL=1` is set and `devcouncil` is missing, and otherwise emits a loud `SKIPPED:` notice noting that baseline checks run in step 1. |
| `./Scripts/ci-release-fixtures.sh` | Hermetic fixture self-tests for signing, installer, release preflight/publication, stress runner, `verify-specs.sh`, and `validate-specs.py`. |
| `./Scripts/test.sh [-v]` | Authoritative serial SwiftPM test suite (`ExpanderEngineTests`, `DevTypeAppTests`, `DevTypeCLITests`). |
| `./Scripts/test.sh --coverage` | Runs the SwiftPM test suite and exports `coverage/lcov.info`. |
| `./Scripts/test-fast.sh` | Quick parallel test pass with serial re-run of failures (convenience check only; not a merge verdict). |

## Strict & Optional Environment Flags

| Flag | Effect |
|---|---|
| `DEVTYPE_REQUIRE_DEVCOUNCIL=1` | Makes step 0b (`Scripts/verify-specs.sh`) fail non-zero if `devcouncil` is not on `PATH` instead of skipping with a notice. |
| `DEVTYPE_BENCH=1` | Enables step 2b of `Scripts/ci-local.sh`, running the release-mode benchmark regression ceilings (`AuditBenchmark`, `BenchmarkGateSelfTests`, `FollowThroughBenchmark`, `VoiceStreamingBenchmark`). |
| `DEVTYPE_REQUIRE_FOUNDATION_MODELS=1` | Enforces weak linkage of `FoundationModels.framework` in `Scripts/verify-packaged-bundle.sh` (set by the `macos-26` CI packaging job and tagged releases). |
| `DEVTYPE_SKIP_AUTO_CERT=1` | Uses ad-hoc signing instead of searching the login keychain (used in headless CI). |
| `DEVTYPE_STRESS_ROUNDS=<1-100>` | Runs repeated stress rounds via `./Scripts/stress-productivity.sh`. |

## Hosted CI Parity (`.github/workflows/ci.yml`)

Hosted GitHub Actions runs with read-only permissions (`contents: read`) across three jobs:

- **`lint` (`Repo hygiene`, `macos-14`)**: Runs `./Scripts/ci-hygiene.sh`, executing the exact same shell syntax checks, plist lint, fixture self-tests (`Scripts/ci-release-fixtures.sh`), portable specification validator (`Scripts/validate-specs.py`), and localization parity checks as local CI.
- **`test` (`Build & test`, `macos-14` and `macos-26`)**: Builds and runs `env -u DEVTYPE_BENCH ./Scripts/test.sh` across both macOS 14 (Foundation Models stub path) and macOS 26 (real Foundation Models SDK).
- **`package` (`Package .app`, `macos-26`)**: Packages `.build/DevType.app` with `DEVTYPE_SKIP_AUTO_CERT=1` and verifies bundle identity with `DEVTYPE_REQUIRE_FOUNDATION_MODELS=1`.

Checks that remain local-only by design:
- Optional deep DevCouncil semantic validation (`Scripts/verify-specs.sh` when `devcouncil` is installed or `DEVTYPE_REQUIRE_DEVCOUNCIL=1`), because hosted runners do not carry the `devcouncil` binary.
- Release benchmark ceilings (`DEVTYPE_BENCH=1`), because hosted macOS VMs share CPU and throttle.
- Live Safari HID testing (`./Scripts/safari-harness.sh`), which drives an installed app in a real GUI session.
