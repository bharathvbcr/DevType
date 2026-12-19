# DevType Benchmark Baselines & Runner Provisioning

DevType enforces a two-tier benchmark regression gate so pull requests get fast headless feedback while tagged releases verify real macOS WindowServer, Accessibility, Pasteboard, and HID latency.

## Tier 1: Headless Two-Tier Hosted & Local Gate

- **Target & build mode**: Dedicated release-clean SwiftPM test target `DevTypeBenchmarkTests` in `Package.swift` (depending on `TestWindowShield`). `Scripts/run-benchmarks.sh` sets `DEVTYPE_BENCH=1 DEVTYPE_BENCH_ONLY=1` and compiles pure release binaries without `-Xswiftc -DDEBUG`.
- **Markdown & Mermaid gate (advisory, every `pull_request`, `main` push, `workflow_call`, and `workflow_dispatch`)**: `.github/workflows/ci.yml` (`benchmark-markdown` job on GitHub-hosted `macos-26`, 15-minute timeout, `continue-on-error: true` until its hosted baselines are measured). Runs `Scripts/run-benchmark-gate.py --tier markdown` across all 6 `MarkdownCompilerBenchmarkTests` metrics (`markdown.single_doc_compile`, `markdown.large_doc_preview`, `markdown.large_doc_preview_html`, `markdown.docs_corpus_preview_41`, `markdown.docs_corpus_preview_html_42`, `markdown.webview_mermaid_preview_render`) with `--strict-new` and `--max-retries 1`, decoupled from provisional non-Markdown metrics in `benchmark-pr` and `benchmark`.
- **Fast PR gate (blocking, paired base-vs-head on every `pull_request`)**: `.github/workflows/ci.yml` (`benchmark-pr` job on GitHub-hosted `macos-26`, 25-minute timeout, no label required). Runs `Scripts/run-benchmark-gate.py --tier pr --compare-base-ref <base-sha>` across the 9 deterministic hot-path suites (`AuditBenchmarkTests`, `ExpansionHotPathBenchmarkTests`, `LibraryDirectoryBenchmarkTests`, `MarkdownCompilerBenchmarkTests`, `MultiSegmentExpansionBenchmarkTests`, `RTFDCompilerBenchmarkTests`, `SelectionMonitorBenchmarkTests`, `TriggerAliasScalingBenchmarkTests`, `TriggerConflictBenchmarkTests`) on both a temporary git worktree for the PR base SHA and the head checkout on the same runner, enforcing relative regressions against base plus `ceiling_ms` and `noise_floor_ms` from `docs/benchmarks/hosted-macos-26-baseline.json` with a bounded single paired retry (`--max-retries 1`) and publishing both base and head timings to `$GITHUB_STEP_SUMMARY`.
- **Full `main` & release gate (advisory until calibrated)**: `.github/workflows/ci.yml` (`benchmark` job on GitHub-hosted `macos-26`, 30-minute timeout). Runs on `push` to `main`, `workflow_call` from `.github/workflows/release.yml`, `workflow_dispatch`, and PRs labeled `run-benchmarks`, executing all 17 benchmark suites (16 required suites plus `AIMarkdownStripperTests`, 76 metrics total, via `Scripts/run-benchmark-gate.py --tier full`) against the static `docs/benchmarks/hosted-macos-26-baseline.json` with `--strict-new` and bounded single retry.
- **Local Apple Silicon gate**: `DEVTYPE_BENCH=1 ./Scripts/ci-local.sh` runs all 17 benchmark suites in pure release mode against `docs/benchmarks/release-baseline.json` (`--strict-new`).
- **Baselines & empirical noise floors**:
  - `docs/benchmarks/hosted-macos-26-baseline.json` — static ceilings, empirical `noise_floor_ms`, and `main`/release baseline for hosted `macos-26` runners (`--strict-new`).
  - `docs/benchmarks/release-baseline.json` — calibrated for local Apple Silicon pure-release builds with per-metric `noise_floor_ms` and provenance (`--strict-new`).
- **Calibration workflow**: `.github/workflows/calibrate-benchmarks.yml` (`workflow_dispatch` and weekly schedule) runs `Scripts/calibrate-benchmark-baseline.py` for N clean `macos-26` samples, computes median `baseline_ms` and empirical `noise_floor_ms`, records full provenance (`git_sha`, `xcode_version`, `macos_version`, `workflow_run_url`) for every baseline metric (76 today across 17 suites) and clears all `provisional` flags, and opens a reviewable pull request on `chore/calibrate-hosted-benchmarks` (never auto-merged to `main`). When `vars.BENCHMARK_CALIBRATION_APP_ID` and `secrets.BENCHMARK_CALIBRATION_APP_PRIVATE_KEY` are configured, the workflow mints a scoped GitHub App token (`contents: write`, `pull-requests: write`) so `pull_request` CI checks start automatically; otherwise it falls back to `GITHUB_TOKEN` with a warning (requiring Actions PR creation permission and a manual close/reopen or push to start CI).
- **Release-prep benchmark workflow**: `.github/workflows/prepare-release.yml` (`workflow_dispatch`, target `vMAJOR.MINOR.PATCH`) runs `Scripts/run-benchmark-gate.py --tier full` on `macos-26`, writes `docs/benchmarks/benchmark-report.json`, emits `docs/benchmarks/devtype-claims.json` via `Scripts/emit-devtype-claims.py --require-report`, verifies zero drift with `Scripts/verify-doc-claims.py --release-tag`, and opens a reviewable pull request on `chore/prepare-release-<tag>` (never auto-merged, separate from baseline calibration). Close and reopen the PR (or push a commit to its branch) to trigger `pull_request` CI before merging and tagging.
- **Published claims & parity enforcement**: `docs/benchmarks/devtype-claims.json` (generated by `Scripts/emit-devtype-claims.py`) and `Scripts/verify-doc-claims.py` (run in `Scripts/ci-hygiene.sh`) verify that `.github/workflows/ci.yml` matches this page: `benchmark-pr` must run blocking paired base-versus-head comparison (`--compare-base-ref`) without `continue-on-error: true` or opt-in label gating; while the full `benchmark` job and the `benchmark-markdown` job are documented as advisory pending calibration, each must carry `continue-on-error: true`; once calibration lands and the full `benchmark` job is documented as blocking, it must run without `continue-on-error: true` against a baseline with full calibration provenance (`git_sha`, `xcode_version`, `macos_version`) and zero `provisional` rows.
- **Hosted status**: `benchmark-pr` is **blocking** via paired base-vs-head comparison on the same `macos-26` runner. Until `calibrate-benchmarks.yml` lands recorded hosted `macos-26` measurements (clearing the 28 provisional rows and populating full calibration provenance), the static-baseline `benchmark` and `benchmark-markdown` jobs publish their reports and step summaries with `continue-on-error: true`, while `DEVTYPE_BENCH=1 ./Scripts/ci-local.sh` enforces local release checks.

## Tier 2: Live macOS GUI Release Gate

- **Runner**: Dedicated isolated self-hosted runner labeled `[self-hosted, macOS, ARM64, devtype-gui-bench]` (`.github/workflows/baseline-benchmark.yml`).
- **Never run on GitHub-hosted runners**: `macos-14` and `macos-26` lack interactive WindowServer sessions and TCC grants.
- **Scenarios**: `BaselineBench` (`Scripts/baseline-bench.sh`) runs interleaved ABBA comparisons against macOS Text Replacement (`NSUserReplacementItems`) plus the five live end-to-end expansion scenarios (`s1_plain_text`, `s2_macro_heavy`, `s3_markdown_rtf`, `s4_large_library_2000`, `s5_back_to_back_hold_off`) across AppKit, Safari WebKit, and Chromium fields using real `CGEventTap`, `AXContextChecker`, `AXSettleRetry`, `NSPasteboard.general`, and `HIDKeyPoster`.
- **Stage telemetry & privacy**: Captures `ExpansionTrace.StageDurations` (`axGate`, `clipboardRead`, `macroRender`, `boardHoldOff`, `rtfdLoad`, `rtfCompile`, `erase`, `pasteHold`, `inlineKeyWait`, `postPaste`, `total`) and strips all snippet bodies, triggers, and clipboard contents from reports and `DEVTYPE_BENCH_RESULT` output.
- **Baseline**: `docs/benchmarks/live-expansion-baseline.json`, enforced with `Scripts/check-benchmark-baseline.py --strict-new` and published to `$GITHUB_STEP_SUMMARY`.

## Provisioning the Self-Hosted GUI Runner

1. Create a dedicated macOS user account on an ARM64 Mac with an active logged-in WindowServer session (auto-login or screen-unlocked dedicated session) and no personal data or clipboard secrets.
2. Register the GitHub Actions self-hosted runner with labels:
   `self-hosted,macOS,ARM64,devtype-gui-bench`
3. Export `DEVTYPE_ISOLATED_BENCH_RUNNER=1` in the runner service environment (`.env` in the runner directory). Both `Scripts/baseline-bench.sh --live` and `.github/workflows/baseline-benchmark.yml` fail closed without it.
4. Grant persistent **Accessibility** and **Input Monitoring** TCC permissions to the runner binary / `BaselineBench` (and Safari / Chromium Automation permissions for AppleScript DOM focus/read).
5. Validate locally on the runner before enabling releases:
   ```bash
   ./Scripts/baseline-bench.sh --dry-run
   DEVTYPE_ISOLATED_BENCH_RUNNER=1 ./Scripts/baseline-bench.sh --live \
     --output artifacts/macos-text-replacement-baseline.json \
     --markdown-output artifacts/BENCHMARKS.md
   python3 ./Scripts/check-benchmark-baseline.py \
     --baseline docs/benchmarks/live-expansion-baseline.json \
     --current artifacts/macos-text-replacement-baseline.json \
     --strict-new
   ```
6. Enable repository variable `BASELINE_BENCH_RUNNER=true` in GitHub Settings -> Secrets and variables -> Actions -> Variables so `.github/workflows/release.yml` requires `baseline-benchmark` to pass on every `v*.*.*` tag and attaches `macos-text-replacement-baseline.json` to the release provenance subjects.
