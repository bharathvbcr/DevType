#!/usr/bin/env bash
# Local CI script mirroring .github/workflows/ci.yml
# Runs linting, syntax verification, unit tests, debug build, release build, and packaging.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "=========================================="
echo "==> DevType Local CI (ci:local)"
echo "=========================================="

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

echo "==> Toolchain check"
swift --version
xcodebuild -version

echo "==> 0. Stale module-cache preflight"
# A checkout moved between directories poisons SwiftPM's clang module cache.
# Hosted CI runs the same script after restoring .build.
"${ROOT}/Scripts/purge-stale-module-cache.sh"

# Scripts/test-agents-doc-parity.sh reads the commands between the "==> 0b." and "==> 2."
# step echoes to check AGENTS.md; renaming either echo fails that fixture closed.
echo "==> 0b. DevCouncil specification gate"
# Local only: hosted runners do not carry the devcouncil binary, so this is not in
# ci-hygiene.sh (which GitHub Actions also runs). verify-specs.sh auto-detects
# devcouncil on PATH, announces a SKIPPED notice when absent, and fails loudly
# when DEVTYPE_REQUIRE_DEVCOUNCIL=1 is set.
"${ROOT}/Scripts/verify-specs.sh"

echo "==> 1. Linting & Repo Hygiene"
"${ROOT}/Scripts/ci-hygiene.sh"
"${ROOT}/Scripts/ci-swift-lint.sh"

echo "==> 2. Running SwiftPM Unit Tests"
# Debug timings are not the gate. Step 2b is the release ceiling, and only when
# DEVTYPE_BENCH=1 was set for this script. Strip it here so a debug run cannot
# fail the suite on a wall-clock number the ceilings were not derived from.
env -u DEVTYPE_BENCH -u DEVTYPE_AI_EVAL "${ROOT}/Scripts/test.sh" -v

echo "==> 2b. Benchmark regression gate (release)"
# Tier 1 always-on algorithmic checks ran in step 2. Step 2b runs all eight DEVTYPE_BENCH=1
# release suites via Scripts/run-benchmarks.sh, emits a JSON report, and compares against
# docs/benchmarks/release-baseline.json (see docs/DEVELOPMENT.md "Benchmark regression gate").
if [[ "${DEVTYPE_BENCH:-}" == "1" ]]; then
  BENCH_REPORT="${ROOT}/.build/benchmark-report.json"
  "${ROOT}/Scripts/run-benchmarks.sh" --output "${BENCH_REPORT}"
  python3 "${ROOT}/Scripts/check-benchmark-baseline.py" \
    --baseline "${ROOT}/docs/benchmarks/release-baseline.json" \
    --current "${BENCH_REPORT}" \
    --strict-new
  python3 "${ROOT}/Scripts/emit-devtype-claims.py" --report "${BENCH_REPORT}"
else
  echo "  SKIPPED: DEVTYPE_BENCH=1 is not set, so the release benchmark gate did NOT run."
  echo "  Always-on algorithmic checks ran in step 2; the full release gate is DEVTYPE_BENCH=1 ./Scripts/ci-local.sh."
fi

echo "==> 2c. Apple Intelligence evaluation suite (opt-in)"
# Live Apple Intelligence evaluations require Apple Silicon macOS 26+ with on-device model
# assets enabled. Hosted CI skips them; local runs opt in with DEVTYPE_AI_EVAL=1.
if [[ "${DEVTYPE_AI_EVAL:-}" == "1" ]]; then
  "${ROOT}/Scripts/ai-eval.sh"
else
  echo "  SKIPPED: DEVTYPE_AI_EVAL=1 is not set, so live Apple Intelligence evaluations did NOT run."
  echo "  The opt-in AI evaluation gate is DEVTYPE_AI_EVAL=1 ./Scripts/ci-local.sh (or DEVTYPE_AI_EVAL=1 ./Scripts/ai-eval.sh)."
fi

echo "==> 3. Swift Build (debug)"
swift build -c debug -v

echo "==> 4. Swift Build (release)"
swift build -c release -v

echo "==> 5. Packaging .app bundle (release)"
"${ROOT}/Scripts/package-app.sh" release

echo "==> 6. Verifying bundle identity & version stamping"
# Foundation Models linkage stays off unless the caller set
# DEVTYPE_REQUIRE_FOUNDATION_MODELS=1. The xcode-27 packaging job and every
# tagged release set it; a local run on an older Xcode announces the skip.
"${ROOT}/Scripts/verify-packaged-bundle.sh" "${ROOT}/.build/DevType.app"

echo "=========================================="
echo "==> Local CI PASSED SUCCESSFULLY! ✓"
echo "=========================================="
