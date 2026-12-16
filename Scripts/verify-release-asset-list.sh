#!/usr/bin/env bash
# Verify that a published GitHub release contains exactly the intended DMG,
# its companion SHA-256 checksum file, checksummed contract assets
# (devtype-claims.json + .sha256, devtype-capabilities.json + .sha256), and any
# optional verified release artifacts (--with-benchmark-report for
# benchmark-report.json + .sha256, --with-benchmark for
# macos-text-replacement-baseline.json, --with-resource-soak for
# resource-soak-report.json, --with-ai-eval-scorecard for ai-eval-scorecard.json).
# Asset names are read one per line from stdin (the shape emitted by gh --jq).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

WITH_BENCHMARK=0
WITH_BENCHMARK_REPORT=0
WITH_RESOURCE_SOAK=0
WITH_AI_EVAL_SCORECARD=0
if [[ $# -lt 1 ]]; then
  echo "usage: $0 DevType-MAJOR.MINOR.PATCH.dmg [--with-benchmark] [--with-benchmark-report] [--with-resource-soak] [--with-ai-eval-scorecard]" >&2
  exit 64
fi

EXPECTED="$1"
shift
while (( $# > 0 )); do
  case "$1" in
    --with-benchmark)
      WITH_BENCHMARK=1
      shift
      ;;
    --with-benchmark-report)
      WITH_BENCHMARK_REPORT=1
      shift
      ;;
    --with-resource-soak)
      WITH_RESOURCE_SOAK=1
      shift
      ;;
    --with-ai-eval-scorecard)
      WITH_AI_EVAL_SCORECARD=1
      shift
      ;;
    *)
      echo "usage: $0 DevType-MAJOR.MINOR.PATCH.dmg [--with-benchmark] [--with-benchmark-report] [--with-resource-soak] [--with-ai-eval-scorecard]" >&2
      exit 64
      ;;
  esac
done

[[ "${EXPECTED}" =~ ^DevType-[0-9]+\.[0-9]+\.[0-9]+\.dmg$ ]] \
  || die "expected asset '${EXPECTED}' is not a strict DevType release DMG name"
EXPECTED_CHECKSUM="${EXPECTED}.sha256"
EXPECTED_CLAIMS="devtype-claims.json"
EXPECTED_CLAIMS_CHECKSUM="${EXPECTED_CLAIMS}.sha256"
EXPECTED_CAPABILITIES="devtype-capabilities.json"
EXPECTED_CAPABILITIES_CHECKSUM="${EXPECTED_CAPABILITIES}.sha256"
EXPECTED_BENCHMARK_REPORT="benchmark-report.json"
EXPECTED_BENCHMARK_REPORT_CHECKSUM="${EXPECTED_BENCHMARK_REPORT}.sha256"
EXPECTED_BENCHMARK="macos-text-replacement-baseline.json"
EXPECTED_RESOURCE_SOAK="resource-soak-report.json"
EXPECTED_AI_EVAL_SCORECARD="ai-eval-scorecard.json"

# bash 3.2 (system /bin/bash) has no mapfile — collect via read loop.
ASSETS=()
while IFS= read -r asset || [[ -n "${asset}" ]]; do
  ASSETS+=("${asset}")
done

EXPECTED_LIST=(
  "${EXPECTED}"
  "${EXPECTED_CHECKSUM}"
  "${EXPECTED_CLAIMS}"
  "${EXPECTED_CLAIMS_CHECKSUM}"
  "${EXPECTED_CAPABILITIES}"
  "${EXPECTED_CAPABILITIES_CHECKSUM}"
)
if [[ "${WITH_BENCHMARK_REPORT}" -eq 1 ]]; then
  EXPECTED_LIST+=("${EXPECTED_BENCHMARK_REPORT}" "${EXPECTED_BENCHMARK_REPORT_CHECKSUM}")
fi
if [[ "${WITH_BENCHMARK}" -eq 1 ]]; then
  EXPECTED_LIST+=("${EXPECTED_BENCHMARK}")
fi
if [[ "${WITH_RESOURCE_SOAK}" -eq 1 ]]; then
  EXPECTED_LIST+=("${EXPECTED_RESOURCE_SOAK}")
fi
if [[ "${WITH_AI_EVAL_SCORECARD}" -eq 1 ]]; then
  EXPECTED_LIST+=("${EXPECTED_AI_EVAL_SCORECARD}")
fi

if [[ ${#ASSETS[@]} -eq 0 ]]; then
  die "published release has no assets; expected ${EXPECTED_LIST[*]}"
fi

if [[ ${#ASSETS[@]} -ne ${#EXPECTED_LIST[@]} ]]; then
  {
    echo "error: published release must contain exactly ${#EXPECTED_LIST[@]} assets (${EXPECTED_LIST[*]}); found ${#ASSETS[@]}:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi

for required in "${EXPECTED_LIST[@]}"; do
  count=0
  for actual in "${ASSETS[@]}"; do
    if [[ "${actual}" == "${required}" ]]; then
      count=$((count + 1))
    fi
  done
  if [[ "${count}" -ne 1 ]]; then
    {
      echo "error: published assets do not match required inventory (${EXPECTED_LIST[*]}); found:"
      printf '  %q\n' "${ASSETS[@]}"
    } >&2
    exit 1
  fi
done

JOINED_EXPECTED=""
for item in "${EXPECTED_LIST[@]}"; do
  if [[ -n "${JOINED_EXPECTED}" ]]; then
    JOINED_EXPECTED+=", ${item}"
  else
    JOINED_EXPECTED="${item}"
  fi
done
echo "verified published asset inventory: ${JOINED_EXPECTED}"
