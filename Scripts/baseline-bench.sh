#!/usr/bin/env bash
# Live macOS built-in Text Replacement baseline benchmark gate.
#
# Builds and runs the BaselineBench SwiftPM executable against NSUserReplacementItems
# across AppKit, Safari WebKit, and Chromium-class fields using interleaved ABBA HID
# rounds. Never execute --live on GitHub-hosted headless runners; run only on an
# isolated self-hosted macOS GUI runner with pre-granted Accessibility and Input
# Monitoring permissions and DEVTYPE_ISOLATED_BENCH_RUNNER=1.
#
#   Scripts/baseline-bench.sh --dry-run
#   Scripts/baseline-bench.sh --live --output artifacts/macos-text-replacement-baseline.json
#   Scripts/baseline-bench.sh --verify-report artifacts/macos-text-replacement-baseline.json
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

for arg in "$@"; do
  if [[ "${arg}" == "--live" || "${arg}" == "--dictation-abba" ]]; then
    if [[ "${DEVTYPE_ISOLATED_BENCH_RUNNER:-0}" != "1" ]]; then
      echo "error: refusing to run live HID/pasteboard/dictation benchmarks without DEVTYPE_ISOLATED_BENCH_RUNNER=1 on a dedicated isolated macOS GUI runner" >&2
      exit 1
    fi
    break
  fi
done

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

BUILD_CONFIG="${DEVTYPE_BENCH_BUILD_CONFIG:-release}"
build_log="$(mktemp "${TMPDIR:-/tmp}/baseline-bench-build.XXXXXX")"
if ! swift build -c "${BUILD_CONFIG}" --product BaselineBench >"${build_log}" 2>&1; then
  cat "${build_log}" >&2
  rm -f "${build_log}"
  echo "error: swift build BaselineBench failed" >&2
  exit 1
fi
rm -f "${build_log}"

BIN="$(swift build -c "${BUILD_CONFIG}" --show-bin-path)/BaselineBench"
exec "${BIN}" --repo "${ROOT}" "$@"
