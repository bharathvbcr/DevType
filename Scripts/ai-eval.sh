#!/usr/bin/env bash
# Opt-in live Apple Intelligence evaluation harness.
# Runs the versioned JSON corpora for palette routing, voice correction, and snippet
# tagging on Apple Silicon macOS 26+ when DEVTYPE_AI_EVAL=1 is set, writes a
# machine-readable JSON report, and prints a concise summary table.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

REPORT_PATH="${DEVTYPE_AI_EVAL_REPORT_PATH:-${ROOT}/.build/ai-eval-report.json}"

usage() {
  cat <<'EOF'
Usage: DEVTYPE_AI_EVAL=1 ./Scripts/ai-eval.sh [--report <path>]

Options:
  --report <path>   Destination path for the JSON evaluation report
                    (default: .build/ai-eval-report.json or $DEVTYPE_AI_EVAL_REPORT_PATH).
  -h, --help        Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --report)
      if [[ $# -lt 2 ]]; then
        echo "error: --report requires a file path" >&2
        exit 2
      fi
      REPORT_PATH="$2"
      shift 2
      ;;
    --report=*)
      REPORT_PATH="${1#--report=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "${DEVTYPE_AI_EVAL:-}" != "1" ]]; then
  echo "SKIPPED: DEVTYPE_AI_EVAL=1 is not set, so live Apple Intelligence evaluations did NOT run."
  echo "Run DEVTYPE_AI_EVAL=1 ./Scripts/ai-eval.sh on Apple Silicon macOS 26+ with Apple Intelligence enabled."
  exit 0
fi

if [[ "${REPORT_PATH}" != /* ]]; then
  REPORT_PATH="${ROOT}/${REPORT_PATH}"
fi
mkdir -p "$(dirname "${REPORT_PATH}")"

echo "==> Running Apple Intelligence evaluation suite"
echo "    Report path: ${REPORT_PATH}"

test_ec=0
DEVTYPE_AI_EVAL=1 DEVTYPE_AI_EVAL_REPORT_PATH="${REPORT_PATH}" \
  "${ROOT}/Scripts/test.sh" --filter 'AIEvaluationSuiteTests/testLiveAIEvaluationSuite' || test_ec=$?

if [[ -f "${REPORT_PATH}" ]]; then
  echo ""
  echo "==> Apple Intelligence Evaluation Summary"
  python3 - "${REPORT_PATH}" <<'PY'
import json
import sys

report_path = sys.argv[1]
with open(report_path, "r", encoding="utf-8") as fh:
    report = json.load(fh)

header = f"{'Feature':<18} {'Passed':>9} {'Pass %':>8} {'Degraded %':>11} {'p50 ms':>9} {'p95 ms':>9}"
print(header)
print("-" * len(header))
for item in report.get("features", []):
    passed = f"{item['passedCases']}/{item['totalCases']}"
    pass_pct = f"{item['passRate'] * 100.0:.1f}%"
    deg_pct = f"{item['degradationRate'] * 100.0:.1f}%"
    p50 = f"{item['p50LatencyMs']:.1f}"
    p95 = f"{item['p95LatencyMs']:.1f}"
    print(f"{item['feature']:<18} {passed:>9} {pass_pct:>8} {deg_pct:>11} {p50:>9} {p95:>9}")
print(f"\nJSON report written to: {report_path}")
PY
else
  echo "  NOTE: No JSON report was produced (suite may have been skipped due to unavailable Apple Intelligence assets)."
fi

exit "${test_ec}"
