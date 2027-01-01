#!/usr/bin/env bash
# Shared release benchmark runner for local CI (`DEVTYPE_BENCH=1 ./Scripts/ci-local.sh`)
# and hosted CI PR/main/release benchmark jobs.
#
# Runs DEVTYPE_BENCH-gated suites from the release-clean `DevTypeBenchmarkTests` target
# without `-DDEBUG`, fails closed if any test is skipped or no tests ran, verifies all
# required suites for the selected tier emitted metrics, and writes a JSON report.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

OUTPUT_PATH="${DEVTYPE_BENCH_OUTPUT:-${ROOT}/.build/benchmark-report.json}"
SWIFT_BIN="${DEVTYPE_SWIFT_BIN:-swift}"
TIER="full"
PR_FILTER='AppRulePacingBenchmarkTests|AuditBenchmarkTests|BrowserAXURLBenchmarkTests|CloudAITransformBenchmarkTests|DeadKeyTapBenchmarkTests|ExpansionHotPathBenchmarkTests|FillInMacroBenchmarkTests|LibraryDirectoryBenchmarkTests|MarkdownCompilerBenchmarkTests|MultiSegmentExpansionBenchmarkTests|PasteboardSnapshotBenchmarkTests|RTFDCompilerBenchmarkTests|SelectionMonitorBenchmarkTests|TriggerAliasScalingBenchmarkTests|TriggerConflictBenchmarkTests'
MARKDOWN_FILTER='MarkdownCompilerBenchmarkTests'
FULL_FILTER='AppRulePacingBenchmarkTests|AuditBenchmarkTests|BrowserAXURLBenchmarkTests|CloudAITransformBenchmarkTests|DeadKeyTapBenchmarkTests|ExpansionHotPathBenchmarkTests|FillInMacroBenchmarkTests|FollowThroughBenchmarkTests|LibraryDirectoryBenchmarkTests|LocalAITransformBenchmarkTests|MarkdownCompilerBenchmarkTests|MultiSegmentExpansionBenchmarkTests|PaletteSearchBenchmarkTests|PasteboardSnapshotBenchmarkTests|PostPasteActionCoordinatorBenchmarkTests|RTFDCompilerBenchmarkTests|SelectionMonitorBenchmarkTests|SnippetStoreAsyncMutationBenchmarkTests|TriggerAliasScalingBenchmarkTests|TriggerConflictBenchmarkTests|VoiceDictationFinishBenchmarkTests|VoiceStreamingBenchmarkTests|VoiceSynthesisBenchmarkTests|AIMarkdownStripperBenchmarkTests'
FILTER=""
CUSTOM_FILTER=0
INCLUDE_AI_BENCHMARKS="${DEVTYPE_INCLUDE_AI_BENCH:-0}"

usage() {
  cat <<'EOF'
Usage: ./Scripts/run-benchmarks.sh [--tier pr|markdown|full] [--output <path>] [--filter <regex>] [--include-ai-benchmarks]

Options:
  --tier <pr|markdown|full> Benchmark tier to run (default: full).
                            pr       = 15 deterministic hot-path suites for fast PR gating.
                            markdown = MarkdownCompilerBenchmarkTests only for the Markdown CI gate.
                            full     = all 24 suites (23 required suites + AIMarkdownStripperBenchmarkTests).
  --output <path>          Destination JSON report path (default: .build/benchmark-report.json).
  --filter <regex>         Override the SwiftPM --filter regex (disables tier completeness check).
  --include-ai-benchmarks  Include live Apple Intelligence AITransformBenchmarkTests (requires macOS 26+).
  -h, --help               Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tier)
      if [[ $# -lt 2 ]]; then
        echo "error: --tier requires 'pr', 'markdown', or 'full'" >&2
        exit 2
      fi
      TIER="$2"
      shift 2
      ;;
    --tier=*)
      TIER="${1#--tier=}"
      shift
      ;;
    --output)
      if [[ $# -lt 2 ]]; then
        echo "error: --output requires a path argument" >&2
        exit 2
      fi
      OUTPUT_PATH="$2"
      shift 2
      ;;
    --output=*)
      OUTPUT_PATH="${1#--output=}"
      shift
      ;;
    --filter)
      if [[ $# -lt 2 ]]; then
        echo "error: --filter requires a regex argument" >&2
        exit 2
      fi
      FILTER="$2"
      CUSTOM_FILTER=1
      shift 2
      ;;
    --filter=*)
      FILTER="${1#--filter=}"
      CUSTOM_FILTER=1
      shift
      ;;
    --include-ai-benchmarks)
      INCLUDE_AI_BENCHMARKS=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "${TIER}" in
  pr)
    if [[ "${CUSTOM_FILTER}" -eq 0 ]]; then
      FILTER="${PR_FILTER}"
    fi
    ;;
  markdown)
    if [[ "${CUSTOM_FILTER}" -eq 0 ]]; then
      FILTER="${MARKDOWN_FILTER}"
    fi
    ;;
  full)
    if [[ "${CUSTOM_FILTER}" -eq 0 ]]; then
      FILTER="${FULL_FILTER}"
    fi
    ;;
  *)
    echo "error: invalid --tier '${TIER}' (expected 'pr', 'markdown', or 'full')" >&2
    usage >&2
    exit 2
    ;;
esac

if [[ "${CUSTOM_FILTER}" -eq 0 && "${INCLUDE_AI_BENCHMARKS}" == "1" ]]; then
  FILTER="${FILTER}|AITransformBenchmarkTests"
fi

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

mkdir -p "$(dirname "${OUTPUT_PATH}")"

LOG_FILE="$(mktemp "${TMPDIR:-/tmp}/devtype-bench-run.XXXXXX")"
trap 'rm -f "${LOG_FILE}"' EXIT

echo "==> Running release benchmark suites (tier=${TIER}, DEVTYPE_BENCH=1, DEVTYPE_BENCH_ONLY=1)"
set +e
DEVTYPE_BENCH=1 DEVTYPE_BENCH_ONLY=1 "${SWIFT_BIN}" test -c release -Xswiftc -enable-testing --filter "${FILTER}" 2>&1 | tee "${LOG_FILE}"
SWIFT_STATUS=${PIPESTATUS[0]}
set -e

# A timing ceiling breach fails its XCTest. When those are the only failures the report is still
# written and this script exits 75, so run-benchmark-gate.py can evaluate every metric and retry the
# failing ones. Any other failure, or a crash, keeps its own status and writes no report.
CEILING_BREACHES=0
if [[ "${SWIFT_STATUS}" -ne 0 ]]; then
  echo "error: release benchmark swift test exited with status ${SWIFT_STATUS}" >&2
  FAILURE_LINES="$(grep -E '\.swift:[0-9]+: error: ' "${LOG_FILE}" || true)"
  if [[ "${SWIFT_STATUS}" -ne 1 || -z "${FAILURE_LINES}" ]] \
    || grep -qE 'Fatal error|unexpected signal' "${LOG_FILE}" \
    || grep -qvE '[0-9.]+ ms exceeds (baseline )?(ceiling )?[0-9.]+ ms' <<<"${FAILURE_LINES}"; then
    exit "${SWIFT_STATUS}"
  fi
  CEILING_BREACHES="$(wc -l <<<"${FAILURE_LINES}" | tr -d ' ')"
fi

GIT_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"

python3 - "${LOG_FILE}" "${OUTPUT_PATH}" "${GIT_SHA}" "${CUSTOM_FILTER}" "${INCLUDE_AI_BENCHMARKS}" "${TIER}" "${CEILING_BREACHES}" <<'PY'
import datetime
import json
import pathlib
import re
import sys

log_path = pathlib.Path(sys.argv[1])
output_path = pathlib.Path(sys.argv[2])
git_sha = sys.argv[3]
custom_filter = sys.argv[4] == "1"
include_ai_benchmarks = sys.argv[5] == "1"
tier = sys.argv[6]
ceiling_breaches = int(sys.argv[7])

output = log_path.read_text(errors="replace")

if "No matching test cases were run" in output:
    sys.exit("error: benchmark run matched zero test cases")

skipped_case = re.search(r"Test Case '([^']+)' skipped", output)
if skipped_case is not None:
    sys.exit(f"error: benchmark test was skipped: {skipped_case.group(1)}")

expected_outcome = "failed" if ceiling_breaches else "passed"
summary_matches = re.findall(
    rf"Test Suite 'Selected tests' {expected_outcome}[^\n]*\n\s*Executed ([0-9]+) tests?, with (?:([0-9]+) tests? skipped and )?([0-9]+) failures? \(([0-9]+) unexpected\)",
    output,
)
if not summary_matches:
    sys.exit(f"error: benchmark run did not produce a {expected_outcome} XCTest 'Selected tests' summary")

total_executed = 0
total_failures = 0
for executed_str, skipped_str, failures_str, unexpected_str in summary_matches:
    executed = int(executed_str)
    skipped = int(skipped_str) if skipped_str else 0
    failures = int(failures_str)
    unexpected = int(unexpected_str)
    if skipped > 0:
        sys.exit(f"error: benchmark run skipped {skipped} test(s); skips are rejected")
    total_failures += failures
    if unexpected > 0 or total_failures > ceiling_breaches:
        sys.exit(f"error: benchmark run reported {failures} failure(s) ({unexpected} unexpected)")
    total_executed += executed

if total_executed == 0:
    sys.exit("error: benchmark run executed 0 tests")

prefix = "DEVTYPE_BENCH_RESULT "
metrics = {}
suites_seen = set()

for line_no, raw_line in enumerate(output.splitlines(), start=1):
    idx = raw_line.find(prefix)
    if idx == -1:
        continue
    payload_str = raw_line[idx + len(prefix):].strip()
    try:
        payload = json.loads(payload_str)
    except json.JSONDecodeError as exc:
        sys.exit(f"error: malformed DEVTYPE_BENCH_RESULT JSON on log line {line_no}: {exc}")
    if not isinstance(payload, dict):
        sys.exit(f"error: DEVTYPE_BENCH_RESULT on log line {line_no} is not a JSON object")
    metric_id = payload.get("id")
    suite = payload.get("suite")
    measured_ms = payload.get("measured_ms")
    ceiling_ms = payload.get("ceiling_ms")
    if not isinstance(metric_id, str) or not metric_id:
        sys.exit(f"error: DEVTYPE_BENCH_RESULT on log line {line_no} missing string 'id'")
    if not isinstance(suite, str) or not suite:
        sys.exit(f"error: DEVTYPE_BENCH_RESULT on log line {line_no} missing string 'suite'")
    if not isinstance(measured_ms, (int, float)) or isinstance(measured_ms, bool):
        sys.exit(f"error: DEVTYPE_BENCH_RESULT on log line {line_no} missing numeric 'measured_ms'")
    if metric_id in metrics:
        sys.exit(f"error: duplicate benchmark metric id '{metric_id}'")
    entry = {
        "suite": suite,
        "measured_ms": float(measured_ms),
    }
    if ceiling_ms is not None:
        if not isinstance(ceiling_ms, (int, float)) or isinstance(ceiling_ms, bool):
            sys.exit(f"error: DEVTYPE_BENCH_RESULT on log line {line_no} has non-numeric 'ceiling_ms'")
        entry["ceiling_ms"] = float(ceiling_ms)
    label = payload.get("label")
    if label is not None:
        if not isinstance(label, str) or not label:
            sys.exit(f"error: DEVTYPE_BENCH_RESULT on log line {line_no} has an empty or non-string 'label'")
        entry["label"] = label
    for optional in ("comparison_ms", "speedup"):
        value = payload.get(optional)
        if value is None:
            continue
        if not isinstance(value, (int, float)) or isinstance(value, bool):
            sys.exit(f"error: DEVTYPE_BENCH_RESULT on log line {line_no} has non-numeric '{optional}'")
        entry[optional] = float(value)
    metrics[metric_id] = entry
    suites_seen.add(suite)

if not metrics:
    sys.exit("error: benchmark run emitted zero DEVTYPE_BENCH_RESULT metric lines")

# Every breach must be visible in the report, or the gate could evaluate it as a pass.
over_ceiling = [
    metric_id
    for metric_id, entry in metrics.items()
    if entry["measured_ms"] > entry.get("ceiling_ms", float("inf"))
]
if ceiling_breaches and not (ceiling_breaches == total_failures == len(over_ceiling)):
    sys.exit(
        f"error: {ceiling_breaches} ceiling failure(s) do not match {total_failures} XCTest failure(s) "
        f"and {len(over_ceiling)} metric(s) over their ceiling"
    )

pr_suites = {
    "AppRulePacingBenchmarkTests",
    "AuditBenchmarkTests",
    "BrowserAXURLBenchmarkTests",
    "CloudAITransformBenchmarkTests",
    "DeadKeyTapBenchmarkTests",
    "ExpansionHotPathBenchmarkTests",
    "FillInMacroBenchmarkTests",
    "LibraryDirectoryBenchmarkTests",
    "MarkdownCompilerBenchmarkTests",
    "MultiSegmentExpansionBenchmarkTests",
    "PasteboardSnapshotBenchmarkTests",
    "RTFDCompilerBenchmarkTests",
    "SelectionMonitorBenchmarkTests",
    "TriggerAliasScalingBenchmarkTests",
    "TriggerConflictTests",
}
full_suites = {
    "AppRulePacingBenchmarkTests",
    "AuditBenchmarkTests",
    "BrowserAXURLBenchmarkTests",
    "CloudAITransformBenchmarkTests",
    "DeadKeyTapBenchmarkTests",
    "ExpansionHotPathBenchmarkTests",
    "FillInMacroBenchmarkTests",
    "FollowThroughBenchmarkTests",
    "LibraryDirectoryBenchmarkTests",
    "LocalAITransformBenchmarkTests",
    "MarkdownCompilerBenchmarkTests",
    "MultiSegmentExpansionBenchmarkTests",
    "PaletteSearchBenchmarkTests",
    "PasteboardSnapshotBenchmarkTests",
    "PostPasteActionCoordinatorTests",
    "RTFDCompilerBenchmarkTests",
    "SelectionMonitorBenchmarkTests",
    "SnippetStoreAsyncMutationTests",
    "TriggerAliasScalingBenchmarkTests",
    "TriggerConflictTests",
    "VoiceDictationFinishBenchmarkTests",
    "VoiceStreamingBenchmarkTests",
    "VoiceSynthesisBenchmarkTests",
}
markdown_suites = {
    "MarkdownCompilerBenchmarkTests",
}
if tier == "pr":
    expected_suites = set(pr_suites)
elif tier == "markdown":
    expected_suites = set(markdown_suites)
else:
    expected_suites = set(full_suites)
if include_ai_benchmarks:
    expected_suites.add("AITransformBenchmarkTests")
if not custom_filter:
    missing_suites = sorted(expected_suites - suites_seen)
    if missing_suites:
        sys.exit(
            f"error: missing metrics from required {tier}-tier benchmark suite(s): {', '.join(missing_suites)}"
        )

report = {
    "schema_version": 1,
    "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
    "git_sha": git_sha,
    "configuration": "release",
    "tier": "custom" if custom_filter else tier,
    "executed_tests": total_executed,
    "suites": sorted(suites_seen),
    "metrics": dict(sorted(metrics.items())),
}

output_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(
    f"==> Recorded {len(metrics)} release benchmark metrics across {len(suites_seen)} suites "
    f"(tier={report['tier']}) -> {output_path}"
)
PY

if [[ "${CEILING_BREACHES}" -ne 0 ]]; then
  exit 75
fi
