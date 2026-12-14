#!/usr/bin/env bash
# Run the ResourceMetrics.xctestplan via xcodebuild and export a structured
# JSON trend artifact for XCTMemoryMetric and XCTCPUMetric measurements.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

RESULT_BUNDLE="${ROOT}/.build/ResourceMetrics.xcresult"
TREND_JSON="${ROOT}/.build/resource-metrics-trend.json"
BASELINES_JSON="${ROOT}/Tests/ResourceMetricsBaselines.json"
ENFORCE_BASELINES=0

while (( $# > 0 )); do
  case "$1" in
    --result-bundle)
      RESULT_BUNDLE="$2"
      shift 2
      ;;
    --output)
      TREND_JSON="$2"
      shift 2
      ;;
    --enforce-baselines)
      ENFORCE_BASELINES=1
      shift
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

rm -rf "${RESULT_BUNDLE}"
mkdir -p "$(dirname "${RESULT_BUNDLE}")" "$(dirname "${TREND_JSON}")"

RAW_METRICS_JSON="$(mktemp "${TMPDIR:-/tmp}/devtype-xctmetrics.XXXXXX.json")"
trap 'rm -f "${RAW_METRICS_JSON:-}"' EXIT

echo "==> Running ResourceMetrics.xctestplan via xcodebuild"
XCODEBUILD_STATUS=0
xcodebuild test \
  -scheme DevType-Package \
  -destination 'platform=macOS' \
  -testPlan ResourceMetrics \
  -resultBundlePath "${RESULT_BUNDLE}" || XCODEBUILD_STATUS=$?

if [[ ! -d "${RESULT_BUNDLE}" ]]; then
  echo "error: expected result bundle not found at ${RESULT_BUNDLE}" >&2
  if [[ "${XCODEBUILD_STATUS}" -ne 0 ]]; then
    exit "${XCODEBUILD_STATUS}"
  fi
  exit 1
fi

echo "==> Exporting raw XCTMetric JSON from result bundle"
XCRESULT_STATUS=0
xcrun xcresulttool get test-results metrics --path "${RESULT_BUNDLE}" > "${RAW_METRICS_JSON}" || XCRESULT_STATUS=$?
if [[ "${XCRESULT_STATUS}" -ne 0 ]]; then
  if [[ "${XCODEBUILD_STATUS}" -ne 0 ]]; then
    exit "${XCODEBUILD_STATUS}"
  fi
  exit "${XCRESULT_STATUS}"
fi

EXTRACT_ARGS=(
  --input-json "${RAW_METRICS_JSON}"
  --output "${TREND_JSON}"
  --baselines "${BASELINES_JSON}"
)
if [[ "${ENFORCE_BASELINES}" -eq 1 ]]; then
  EXTRACT_ARGS+=(--enforce-baselines)
fi

echo "==> Extracting XCTMemoryMetric & XCTCPUMetric trend artifact"
EXTRACT_STATUS=0
python3 "${ROOT}/Scripts/extract-xctmetrics.py" "${EXTRACT_ARGS[@]}" || EXTRACT_STATUS=$?

if [[ "${XCODEBUILD_STATUS}" -ne 0 ]]; then
  exit "${XCODEBUILD_STATUS}"
fi
exit "${EXTRACT_STATUS}"
