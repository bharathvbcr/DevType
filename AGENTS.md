# AGENTS.md

Repository guide for coding agents and contributors working on **DevType** (macOS Swift/AppKit text expander and on-device AI assistant).

## Local Verification Commands

Run commands from the repository root:

| Command | Purpose |
|---|---|
| `./Scripts/ci-local.sh` (or `./ci:local`) | Full local CI pipeline: stale module-cache purge, DevCouncil spec gate (`Scripts/verify-specs.sh`), repo hygiene (`Scripts/ci-hygiene.sh`), SwiftPM unit tests, optional release benchmark gate, debug + release builds, `.app` packaging, and bundle verification. |
| `./Scripts/test.sh [-v]` | Headless SwiftPM unit test suite (`ExpanderEngineTests`, `DevTypeAppTests`, `DevTypeCLITests`). Pins `DEVELOPER_DIR` to full Xcode when available. |
| `./Scripts/ci-hygiene.sh` | Repo hygiene shared with hosted CI: `bash -n` on `Scripts/*.sh` and `./ci:local`, `plutil -lint` on plists/entitlements/strings, `./Scripts/ci-release-fixtures.sh`, and localization table parity. |
| `./Scripts/verify-specs.sh` | Step 0b DevCouncil specification gate. Auto-detects `devcouncil` on `PATH` and runs `devcouncil spec validate --all --strict`; skips with an explicit `SKIPPED:` notice when absent unless `DEVTYPE_REQUIRE_DEVCOUNCIL=1` is set. |
| `./Scripts/ci-release-fixtures.sh` | Fast hermetic shell and Python contract tests (signing, installer, DMG/release guards, capabilities, and `test-verify-specs.sh`). |

## Optional Strict Environment Flags

Local CI never skips optional gates silently; each unset flag announces a `SKIPPED:` or `notice:` banner. Set these flags to enforce strict checks locally or before releases:

| Variable | Effect when set to `1` | Default when unset |
|---|---|---|
| `DEVTYPE_REQUIRE_DEVCOUNCIL=1` | Fails step 0b (`Scripts/verify-specs.sh`) with a non-zero exit code if `devcouncil` is missing from `PATH`. | Auto-runs `devcouncil spec validate --all --strict` if `devcouncil` is on `PATH`; otherwise prints a loud `SKIPPED:` notice and continues. |
| `DEVTYPE_BENCH=1` | Runs the release-configuration benchmark regression gate in step 2b of `Scripts/ci-local.sh` (`AuditBenchmark`, `BenchmarkGateSelfTests`, `FollowThroughBenchmark`, `VoiceStreamingBenchmark`). Stripped during step 2 debug tests so debug timings cannot fail the suite. | Prints a `SKIPPED:` notice at step 2b and skips release benchmark timing assertions. |
| `DEVTYPE_REQUIRE_FOUNDATION_MODELS=1` | Enforces weak linkage of `FoundationModels.framework` in `Scripts/verify-release-capabilities.sh` (invoked by `Scripts/verify-packaged-bundle.sh`). | Prints a skip notice and exits 0. |

Full strict local run example:

```bash
DEVTYPE_REQUIRE_DEVCOUNCIL=1 DEVTYPE_BENCH=1 DEVTYPE_REQUIRE_FOUNDATION_MODELS=1 ./Scripts/ci-local.sh
```

## Parity with Hosted CI (`.github/workflows/ci.yml`)

Hosted GitHub Actions runs three jobs that correspond directly to local scripts:

- **`test` (`macos-14` and `macos-26`)**: Runs `swift build`, `env -u DEVTYPE_BENCH ./Scripts/test.sh`, and (on `macos-14`) `swift build -c release`. `macos-14` guards the `canImport(FoundationModels) == false` stub path; `macos-26` builds and tests the real Foundation Models path.
- **`package` (`macos-26`)**: Runs `DEVTYPE_SKIP_AUTO_CERT=1 ./Scripts/package-app.sh release` and `DEVTYPE_REQUIRE_FOUNDATION_MODELS=1 ./Scripts/verify-packaged-bundle.sh .build/DevType.app`.
- **`lint` (`macos-14`)**: Runs `./Scripts/ci-hygiene.sh` (syntax checks, plist lint, `./Scripts/ci-release-fixtures.sh`, and localization table parity).

Intentional local-only differences:
- **`devcouncil` specification validation (`Scripts/verify-specs.sh`)**: Local-only because GitHub-hosted macOS runners do not carry the `devcouncil` binary. Hosted CI still tests the gate contract via `Scripts/test-verify-specs.sh` inside `Scripts/ci-release-fixtures.sh`.
- **Release benchmark ceilings (`DEVTYPE_BENCH=1`)**: Local-only because shared hosted VMs throttle CPU and cause flaky wall-clock measurements. Structural benchmark tests (`BenchmarkGateSelfTests`, `TriggerPrefixScanTests`) run in hosted CI.

## Core Invariants & Conventions

- **Zero telemetry & offline by default**: Never add analytics, crash reporting, or background network calls. Opt-in network features must default off and be disclosed in UI.
- **Fail-closed security**: Preserve `SecureInputMonitor`, `NSSecureTextField` guards, and `SecretStore` isolation; never log or export secret values.
- **UI & concurrency**: AppKit UI runs on `@MainActor`; event tap callbacks must stay non-blocking; synchronize shared engine state appropriately.
- **Headless tests**: Keep `Tests/ExpanderEngineTests/` headless (no interactive TCC prompts or window server focus required).
- **Commits**: Use concise conventional prefixes (`feat:`, `fix:`, `docs:`, `test:`, `refactor:`, `perf:`) without automated co-authorship or agent trailers.
