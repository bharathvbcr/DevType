#!/usr/bin/env bash
# Opt-in live local LLM evaluation & latency benchmark runner for Apple Silicon / macOS 14+.
#
# Validates that the target endpoint is strictly loopback (matching LocalEndpointSecurity),
# verifies server readiness, builds and executes `AIEvalHarness --backend local` against
# `corpus.v1.json` and `Eval/local-baseline.json`, writes JSON + Markdown scorecards, and
# records a live latency summary JSON (p50/p95/max/mean trial latency).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

SWIFT_BIN="${DEVTYPE_SWIFT_BIN:-swift}"
BACKEND="local"
ENDPOINT="${DEVTYPE_LOCAL_AI_ENDPOINT:-http://127.0.0.1:11434/api/chat}"
MODEL="${DEVTYPE_LOCAL_AI_MODEL:-llama3.2:3b}"
BASELINE="${ROOT}/Eval/local-baseline.json"
TRIALS="${DEVTYPE_LOCAL_AI_TRIALS:-1}"
KIND_FILTER=""
JSON_OUT="${ROOT}/.build/local-ai-eval-scorecard.json"
MARKDOWN_OUT="${ROOT}/.build/local-ai-eval-scorecard.md"
LATENCY_OUT="${ROOT}/.build/local-ai-latency-summary.json"
SKIP_JUDGE=1

usage() {
  cat <<'EOF'
Usage: ./Scripts/run-local-ai-eval.sh [options]

Options:
  --backend <local|router>   Backend mode for AIEvalHarness (default: local)
  --endpoint <url>           Loopback Ollama/OpenAI endpoint URL (default: http://127.0.0.1:11434/api/chat)
  --model <name>             Pinned local model identifier (default: llama3.2:3b)
  --baseline <path>          Committed local baseline JSON (default: Eval/local-baseline.json)
  --trials <n>               Number of trials per corpus case (default: 1)
  --kind <rawValue>          Optional single AITransformKind filter
  --json-out <path>          Destination JSON scorecard path (default: .build/local-ai-eval-scorecard.json)
  --markdown-out <path>      Destination Markdown scorecard path (default: .build/local-ai-eval-scorecard.md)
  --latency-out <path>       Destination live latency summary JSON path (default: .build/local-ai-latency-summary.json)
  --with-judge               Enable Apple Intelligence subjective judge when available (default: skipped)
  --skip-judge               Disable subjective judge scoring (default)
  -h, --help                 Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend)
      if [[ $# -lt 2 ]]; then
        echo "error: --backend requires an argument (local or router)" >&2
        exit 2
      fi
      BACKEND="$2"
      shift 2
      ;;
    --backend=*)
      BACKEND="${1#--backend=}"
      shift
      ;;
    --endpoint)
      if [[ $# -lt 2 ]]; then
        echo "error: --endpoint requires a URL argument" >&2
        exit 2
      fi
      ENDPOINT="$2"
      shift 2
      ;;
    --endpoint=*)
      ENDPOINT="${1#--endpoint=}"
      shift
      ;;
    --model)
      if [[ $# -lt 2 ]]; then
        echo "error: --model requires a model name" >&2
        exit 2
      fi
      MODEL="$2"
      shift 2
      ;;
    --model=*)
      MODEL="${1#--model=}"
      shift
      ;;
    --baseline)
      if [[ $# -lt 2 ]]; then
        echo "error: --baseline requires a path argument" >&2
        exit 2
      fi
      BASELINE="$2"
      shift 2
      ;;
    --baseline=*)
      BASELINE="${1#--baseline=}"
      shift
      ;;
    --trials)
      if [[ $# -lt 2 ]]; then
        echo "error: --trials requires an integer argument" >&2
        exit 2
      fi
      TRIALS="$2"
      shift 2
      ;;
    --trials=*)
      TRIALS="${1#--trials=}"
      shift
      ;;
    --kind)
      if [[ $# -lt 2 ]]; then
        echo "error: --kind requires an AITransformKind raw value" >&2
        exit 2
      fi
      KIND_FILTER="$2"
      shift 2
      ;;
    --kind=*)
      KIND_FILTER="${1#--kind=}"
      shift
      ;;
    --json-out)
      if [[ $# -lt 2 ]]; then
        echo "error: --json-out requires a path argument" >&2
        exit 2
      fi
      JSON_OUT="$2"
      shift 2
      ;;
    --json-out=*)
      JSON_OUT="${1#--json-out=}"
      shift
      ;;
    --markdown-out)
      if [[ $# -lt 2 ]]; then
        echo "error: --markdown-out requires a path argument" >&2
        exit 2
      fi
      MARKDOWN_OUT="$2"
      shift 2
      ;;
    --markdown-out=*)
      MARKDOWN_OUT="${1#--markdown-out=}"
      shift
      ;;
    --latency-out)
      if [[ $# -lt 2 ]]; then
        echo "error: --latency-out requires a path argument" >&2
        exit 2
      fi
      LATENCY_OUT="$2"
      shift 2
      ;;
    --latency-out=*)
      LATENCY_OUT="${1#--latency-out=}"
      shift
      ;;
    --with-judge)
      SKIP_JUDGE=0
      shift
      ;;
    --skip-judge)
      SKIP_JUDGE=1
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

if [[ "${BACKEND}" != "local" && "${BACKEND}" != "router" ]]; then
  echo "error: --backend must be 'local' or 'router' (got '${BACKEND}')" >&2
  exit 2
fi

if [[ ! -f "${BASELINE}" ]]; then
  echo "error: baseline JSON not found at '${BASELINE}'" >&2
  exit 2
fi

# Enforce LocalEndpointSecurity loopback invariant and derive the readiness URL before
# any network call is attempted.
READINESS_URL="$(python3 - "${ENDPOINT}" <<'PY'
import sys
from urllib.parse import urlparse, urlunparse

raw = sys.argv[1].strip()
parsed = urlparse(raw)

if parsed.scheme not in ("http", "https"):
    sys.exit(f"error: endpoint must use http or https scheme (got '{parsed.scheme}')")
if parsed.username is not None or parsed.password is not None:
    sys.exit("error: endpoint must not contain embedded credentials")

host = (parsed.hostname or "").lower()
if host not in ("127.0.0.1", "localhost", "::1"):
    sys.exit(
        f"error: endpoint host '{host}' violates LocalEndpointSecurity loopback policy "
        "(allowed: 127.0.0.1, localhost, [::1])"
    )

parts = [segment for segment in parsed.path.split("/") if segment]
if parts[-2:] in (["api", "chat"], ["api", "generate"]):
    readiness_parts = parts[:-1] + ["tags"]
elif parts[-3:] == ["v1", "chat", "completions"]:
    readiness_parts = parts[:-2] + ["models"]
else:
    sys.exit(
        f"error: unsupported local LLM endpoint path '{parsed.path}' "
        "(expected /api/chat, /api/generate, or /v1/chat/completions)"
    )

readiness_path = "/" + "/".join(readiness_parts)
print(urlunparse((parsed.scheme, parsed.netloc, readiness_path, "", parsed.query, "")))
PY
)"

echo "==> Checking loopback local LLM readiness at ${READINESS_URL}"
PROBE_START_NS="$(python3 -c 'import time; print(time.monotonic_ns())')"
if ! curl --fail --silent --show-error --max-time 5 --max-redirs 0 "${READINESS_URL}" >/dev/null; then
  echo "error: local LLM server is not reachable at ${READINESS_URL}" >&2
  echo "hint: start your pinned loopback server (e.g. 'ollama serve' with '${MODEL}') and retry." >&2
  exit 1
fi
PROBE_END_NS="$(python3 -c 'import time; print(time.monotonic_ns())')"
READINESS_MS="$(python3 - "${PROBE_START_NS}" "${PROBE_END_NS}" <<'PY'
import sys
delta_ms = max(0.0, (int(sys.argv[2]) - int(sys.argv[1])) / 1_000_000.0)
print(f"{delta_ms:.2f}")
PY
)"
echo "==> Readiness probe succeeded in ${READINESS_MS} ms"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

mkdir -p "$(dirname "${JSON_OUT}")" "$(dirname "${MARKDOWN_OUT}")" "$(dirname "${LATENCY_OUT}")"

echo "==> Building AIEvalHarness"
"${SWIFT_BIN}" build -c debug --product AIEvalHarness
HARNESS_BIN="$("${SWIFT_BIN}" build -c debug --show-bin-path)/AIEvalHarness"

ARGS=(
  --backend "${BACKEND}"
  --endpoint "${ENDPOINT}"
  --model "${MODEL}"
  --trials "${TRIALS}"
  --baseline "${BASELINE}"
  --json-out "${JSON_OUT}"
  --markdown-out "${MARKDOWN_OUT}"
)
if [[ "${SKIP_JUDGE}" -eq 1 ]]; then
  ARGS+=(--skip-judge)
fi
if [[ -n "${KIND_FILTER}" ]]; then
  ARGS+=(--kind "${KIND_FILTER}")
fi

echo "==> Running AIEvalHarness (${BACKEND}, model=${MODEL}, trials=${TRIALS})"
set +e
"${HARNESS_BIN}" "${ARGS[@]}"
HARNESS_STATUS=$?
set -e

if [[ -f "${JSON_OUT}" ]]; then
  python3 - "${JSON_OUT}" "${LATENCY_OUT}" "${READINESS_MS}" "${BACKEND}" "${MODEL}" <<'PY'
import json
import math
import pathlib
import sys

scorecard_path = pathlib.Path(sys.argv[1])
latency_path = pathlib.Path(sys.argv[2])
readiness_ms = float(sys.argv[3])
backend = sys.argv[4]
model = sys.argv[5]

scorecard = json.loads(scorecard_path.read_text(encoding="utf-8"))
trials = scorecard.get("trials", [])
latencies = sorted(
    float(trial["latencyMilliseconds"])
    for trial in trials
    if isinstance(trial.get("latencyMilliseconds"), (int, float))
)


def percentile(sorted_values: list[float], pct: float) -> float:
    if not sorted_values:
        return 0.0
    rank = max(0, min(len(sorted_values) - 1, math.ceil((pct / 100.0) * len(sorted_values)) - 1))
    return sorted_values[rank]


summary = {
    "schema_version": 1,
    "backend": backend,
    "model": model,
    "readiness_probe_ms": readiness_ms,
    "trial_count": len(latencies),
    "gate_passed": bool(scorecard.get("gate", {}).get("passed", False)),
    "latency_ms": {
        "mean": round(sum(latencies) / len(latencies), 2) if latencies else 0.0,
        "p50": round(percentile(latencies, 50.0), 2),
        "p95": round(percentile(latencies, 95.0), 2),
        "max": round(latencies[-1], 2) if latencies else 0.0,
    },
}
latency_path.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(
    f"==> Local AI latency summary (trials={summary['trial_count']}): "
    f"probe={readiness_ms:.2f}ms p50={summary['latency_ms']['p50']}ms "
    f"p95={summary['latency_ms']['p95']}ms max={summary['latency_ms']['max']}ms -> {latency_path}"
)
PY
fi

exit "${HARNESS_STATUS}"
