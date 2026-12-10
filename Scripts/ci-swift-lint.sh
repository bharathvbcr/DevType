#!/usr/bin/env bash
# Runs pinned SwiftLint (--strict) and SwiftFormat (--lint) checks across DevType.
# Shared by .github/workflows/ci.yml and Scripts/ci-local.sh.
#
# Usage:
#   ./Scripts/ci-swift-lint.sh                  # strict lint + format check (with baselines if present)
#   ./Scripts/ci-swift-lint.sh --fix            # apply swiftformat and swiftlint --fix locally
#   ./Scripts/ci-swift-lint.sh --no-baseline    # run full-tree without baseline files
#   ./Scripts/ci-swift-lint.sh [path ...]       # check or fix explicit paths
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

# shellcheck source=Scripts/swift-lint-tools.env
source "${ROOT}/Scripts/swift-lint-tools.env"

MODE="lint"
USE_BASELINE="1"
TARGETS=()

usage() {
  cat <<'EOF'
Usage: ./Scripts/ci-swift-lint.sh [--fix] [--no-baseline] [path ...]

Options:
  --fix          Run swiftformat and swiftlint --fix locally instead of lint-only checks.
  --no-baseline  Ignore .swiftlint-baseline.json and .swiftformat-baseline (full-tree check).
  -h, --help     Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fix)
      MODE="fix"
      shift
      ;;
    --no-baseline)
      USE_BASELINE="0"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        TARGETS+=("$1")
        shift
      done
      ;;
    -*)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
    *)
      TARGETS+=("$1")
      shift
      ;;
  esac
done

resolve_tool() {
  local override_var="$1"
  local tool_name="$2"
  local candidate="${!override_var:-}"
  if [[ -n "${candidate}" ]]; then
    if [[ ! -x "${candidate}" ]]; then
      echo "error: ${override_var}='${candidate}' is not executable" >&2
      exit 1
    fi
    printf '%s\n' "${candidate}"
    return 0
  fi

  local cached="${HOME}/.cache/devtype-swift-lint-tools/bin/${tool_name}"
  if command -v "${tool_name}" >/dev/null 2>&1; then
    command -v "${tool_name}"
  elif [[ -x "${cached}" ]]; then
    printf '%s\n' "${cached}"
  else
    echo "error: required tool '${tool_name}' is not installed or not on PATH." >&2
    echo "Install pinned tools with: ./Scripts/install-swift-lint-tools.sh" >&2
    echo "Then add \"\${HOME}/.cache/devtype-swift-lint-tools/bin\" to PATH." >&2
    exit 1
  fi
}

SWIFTLINT_CMD="$(resolve_tool SWIFTLINT_BIN swiftlint)"
SWIFTFORMAT_CMD="$(resolve_tool SWIFTFORMAT_BIN swiftformat)"

ACTUAL_SL_VERSION="$("${SWIFTLINT_CMD}" version | head -n 1 | tr -d '[:space:]')"
if [[ "${ACTUAL_SL_VERSION}" != "${SWIFTLINT_VERSION}" ]]; then
  echo "error: SwiftLint version mismatch: found '${ACTUAL_SL_VERSION}', expected '${SWIFTLINT_VERSION}' (${SWIFTLINT_CMD})" >&2
  echo "Run ./Scripts/install-swift-lint-tools.sh to install pinned versions." >&2
  exit 1
fi

ACTUAL_SF_VERSION="$("${SWIFTFORMAT_CMD}" --version | head -n 1 | tr -d '[:space:]')"
if [[ "${ACTUAL_SF_VERSION}" != "${SWIFTFORMAT_VERSION}" ]]; then
  echo "error: SwiftFormat version mismatch: found '${ACTUAL_SF_VERSION}', expected '${SWIFTFORMAT_VERSION}' (${SWIFTFORMAT_CMD})" >&2
  echo "Run ./Scripts/install-swift-lint-tools.sh to install pinned versions." >&2
  exit 1
fi

SL_CONFIG="${ROOT}/.swiftlint.yml"
SF_CONFIG="${ROOT}/.swiftformat"
SL_BASELINE="${ROOT}/.swiftlint-baseline.json"
SF_BASELINE="${ROOT}/.swiftformat-baseline"

if [[ ! -f "${SL_CONFIG}" ]]; then
  echo "error: missing ${SL_CONFIG}" >&2
  exit 1
fi
if [[ ! -f "${SF_CONFIG}" ]]; then
  echo "error: missing ${SF_CONFIG}" >&2
  exit 1
fi

SF_BASELINE_EXCLUDE=""
if [[ "${USE_BASELINE}" == "1" && "${#TARGETS[@]}" -eq 0 && -s "${SF_BASELINE}" ]]; then
  SF_BASELINE_EXCLUDE="$(awk 'NF && $0 !~ /^#/' "${SF_BASELINE}" | paste -sd, -)"
fi

if [[ "${MODE}" == "fix" ]]; then
  echo "==> SwiftFormat (${ACTUAL_SF_VERSION}) --fix"
  SF_ARGS=()
  if [[ "${#TARGETS[@]}" -gt 0 ]]; then
    SF_ARGS+=("${TARGETS[@]}")
  else
    SF_ARGS+=(Sources Tests Package.swift)
  fi
  SF_ARGS+=(--config "${SF_CONFIG}" --cache ignore)
  if [[ -n "${SF_BASELINE_EXCLUDE}" ]]; then
    SF_ARGS+=(--exclude "${SF_BASELINE_EXCLUDE}")
  fi
  "${SWIFTFORMAT_CMD}" "${SF_ARGS[@]}"

  echo "==> SwiftLint (${ACTUAL_SL_VERSION}) --fix"
  SL_ARGS=(lint --fix --config "${SL_CONFIG}" --cache-path "${ROOT}/.swiftlint-cache")
  if [[ "${USE_BASELINE}" == "1" && "${#TARGETS[@]}" -eq 0 && -f "${SL_BASELINE}" ]]; then
    SL_ARGS+=(--baseline "${SL_BASELINE}")
  fi
  if [[ "${#TARGETS[@]}" -gt 0 ]]; then
    SL_ARGS+=("${TARGETS[@]}")
  fi
  "${SWIFTLINT_CMD}" "${SL_ARGS[@]}"

  echo "==> Swift format & lint autofix complete"
  exit 0
fi

echo "==> SwiftLint (${ACTUAL_SL_VERSION}) --strict"
SL_ARGS=(lint --strict --quiet --config "${SL_CONFIG}" --cache-path "${ROOT}/.swiftlint-cache")
if [[ "${USE_BASELINE}" == "1" && "${#TARGETS[@]}" -eq 0 && -f "${SL_BASELINE}" ]]; then
  SL_ARGS+=(--baseline "${SL_BASELINE}")
fi
if [[ "${#TARGETS[@]}" -gt 0 ]]; then
  SL_ARGS+=("${TARGETS[@]}")
fi
"${SWIFTLINT_CMD}" "${SL_ARGS[@]}"

echo "==> SwiftFormat (${ACTUAL_SF_VERSION}) --lint"
SF_ARGS=()
if [[ "${#TARGETS[@]}" -gt 0 ]]; then
  SF_ARGS+=("${TARGETS[@]}")
else
  SF_ARGS+=(Sources Tests Package.swift)
fi
SF_ARGS+=(--lint --config "${SF_CONFIG}" --cache ignore)
if [[ -n "${SF_BASELINE_EXCLUDE}" ]]; then
  SF_ARGS+=(--exclude "${SF_BASELINE_EXCLUDE}")
fi
"${SWIFTFORMAT_CMD}" "${SF_ARGS[@]}"

echo "==> SwiftLint and SwiftFormat passed"
