#!/usr/bin/env bash
# Release-mode resource soak driver for DevType.
#
# Builds and runs the ResourceSoak SwiftPM executable in release mode to measure:
#   1. Multi-minute steady-state idle CPU % and memory growth slope with
#      SecureInputMonitor, EventTapEngine, PermissionObserver, and DevLogMirror active.
#   2. Sustained headless expansion burst peak RSS and post-burst memory return.
#   3. Live managed whisper-server cold-start/idle child RSS (proc_pid_rusage) and
#      ResourceGovernor memory-pressure eviction reclamation (skipped cleanly when
#      whisper-cpp or verified GGML models are not installed).
#
# Usage:
#   ./Scripts/run-resource-soak.sh --duration 180
#   ./Scripts/run-resource-soak.sh --duration 180 --output .build/resource-soak-report.json --enforce-baselines
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

BUILD_CONFIG="${DEVTYPE_SOAK_BUILD_CONFIG:-release}"
OUTPUT_JSON="${ROOT}/.build/resource-soak-report.json"
BASELINE_JSON="${ROOT}/docs/benchmarks/resource-baseline.json"
ENFORCE_BASELINES=0
REQUIRE_WHISPER=0
MARKDOWN_SUMMARY=""
SOAK_ARGS=()

while (( $# > 0 )); do
  case "$1" in
    --output)
      OUTPUT_JSON="$2"
      shift 2
      ;;
    --baseline)
      BASELINE_JSON="$2"
      ENFORCE_BASELINES=1
      shift 2
      ;;
    --enforce-baselines)
      ENFORCE_BASELINES=1
      shift
      ;;
    --require-whisper)
      REQUIRE_WHISPER=1
      shift
      ;;
    --markdown-summary)
      MARKDOWN_SUMMARY="$2"
      shift 2
      ;;
    *)
      SOAK_ARGS+=("$1")
      shift
      ;;
  esac
done

mkdir -p "$(dirname "${OUTPUT_JSON}")"

build_log="$(mktemp "${TMPDIR:-/tmp}/resource-soak-build.XXXXXX")"
trap 'rm -f "${build_log:-}"' EXIT

echo "==> Building ResourceSoak (${BUILD_CONFIG})"
if ! swift build -c "${BUILD_CONFIG}" --product ResourceSoak >"${build_log}" 2>&1; then
  cat "${build_log}" >&2
  echo "error: swift build ResourceSoak failed" >&2
  exit 1
fi

BIN="$(swift build -c "${BUILD_CONFIG}" --show-bin-path)/ResourceSoak"
echo "==> Running ResourceSoak -> ${OUTPUT_JSON}"
if [[ ${#SOAK_ARGS[@]} -gt 0 ]]; then
  "${BIN}" --output "${OUTPUT_JSON}" "${SOAK_ARGS[@]}"
else
  "${BIN}" --output "${OUTPUT_JSON}"
fi

if [[ "${ENFORCE_BASELINES}" -eq 1 ]]; then
  CHECK_ARGS=(
    --baseline "${BASELINE_JSON}"
    --report "${OUTPUT_JSON}"
  )
  if [[ "${REQUIRE_WHISPER}" -eq 1 ]]; then
    CHECK_ARGS+=(--require-whisper)
  fi
  if [[ -n "${MARKDOWN_SUMMARY}" ]]; then
    CHECK_ARGS+=(--markdown-summary "${MARKDOWN_SUMMARY}")
  fi
  echo "==> Validating soak report against ${BASELINE_JSON}"
  python3 "${ROOT}/Scripts/check-resource-soak.py" "${CHECK_ARGS[@]}"
fi
