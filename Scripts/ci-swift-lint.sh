#!/usr/bin/env bash
# Enforce Apple's built-in `swift format` (Xcode 16+ / Swift 6+) linting and
# formatting across DevType's Swift targets.
#
# Usage:
#   ./Scripts/ci-swift-lint.sh [--fix] [--changed-only] [--base <ref>] [--config <path>] [path ...]
#
# Modes:
#   (default)       Strict check: fails on any formatting drift or lint diagnostic.
#   --fix           Formats Swift files in place, then runs strict lint.
#   --changed-only  Checks only Swift files changed relative to --base (default: origin/main).
#
# Objective-C targets (Sources/DevTypeSafety, Tests/TestWindowShield,
# Tests/DevTypeSafetyOrderFrontTests) and non-Swift resources are excluded.
set -euo pipefail

ROOT="${DEVTYPE_SWIFT_LINT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "${ROOT}"

# Match Scripts/ci-local.sh: select full Xcode when DEVELOPER_DIR is unset.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

SWIFT_BIN="${SWIFT_BIN:-swift}"
CONFIG="${ROOT}/.swift-format"
FIX_MODE=0
CHANGED_ONLY=0
BASE_REF=""
EXPLICIT_PATHS=()

usage() {
  cat <<'EOF'
Usage: ./Scripts/ci-swift-lint.sh [options] [path ...]

Options:
  --fix             Format Swift files in place, then run strict lint.
  --changed-only    Only check Swift files changed against the base ref.
  --base <ref>      Git base ref for --changed-only (default: origin/main or main).
  --config <path>   Path to .swift-format JSON config (default: <repo>/.swift-format).
  -h, --help        Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fix)
      FIX_MODE=1
      shift
      ;;
    --changed-only)
      CHANGED_ONLY=1
      shift
      ;;
    --base)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --base requires a git ref argument" >&2
        exit 2
      fi
      BASE_REF="$2"
      shift 2
      ;;
    --config)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --config requires a file path argument" >&2
        exit 2
      fi
      CONFIG="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        EXPLICIT_PATHS+=("$1")
        shift
      done
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      EXPLICIT_PATHS+=("$1")
      shift
      ;;
  esac
done

if [[ ! -f "${CONFIG}" ]]; then
  echo "error: swift-format configuration not found at ${CONFIG}" >&2
  exit 1
fi

# Verify toolchain readiness (Xcode 16+ / Swift 6+ required for built-in `swift format`).
if ! command -v "${SWIFT_BIN}" >/dev/null 2>&1 && [[ ! -x "${SWIFT_BIN}" ]]; then
  echo "error: '${SWIFT_BIN}' was not found on PATH. Install Xcode 16 or newer (Swift 6+) and set DEVELOPER_DIR." >&2
  exit 1
fi

SWIFT_VERSION_OUT="$("${SWIFT_BIN}" --version 2>&1)" || {
  echo "error: '${SWIFT_BIN} --version' failed; ensure Xcode 16 or newer (Swift 6+) is selected." >&2
  exit 1
}

SWIFT_MAJOR="$(printf '%s\n' "${SWIFT_VERSION_OUT}" | sed -nE 's/.*Swift version ([0-9]+)\..*/\1/p' | head -n 1)"
if [[ -n "${SWIFT_MAJOR}" && "${SWIFT_MAJOR}" -lt 6 ]]; then
  echo "error: Xcode 16 / Swift 6 or newer is required for built-in 'swift format' (found: ${SWIFT_VERSION_OUT%%$'\n'*})." >&2
  echo "hint: select full Xcode with DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer" >&2
  exit 1
fi

if ! SWIFT_FORMAT_VERSION="$("${SWIFT_BIN}" format --version 2>&1)"; then
  echo "error: '${SWIFT_BIN} format --version' failed. Built-in 'swift format' requires Xcode 16 or newer (Swift 6+)." >&2
  echo "hint: select full Xcode with DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer" >&2
  if [[ -n "${SWIFT_FORMAT_VERSION}" ]]; then
    echo "details: ${SWIFT_FORMAT_VERSION}" >&2
  fi
  exit 1
fi

# Objective-C targets excluded from Swift formatting and linting (Package.swift:L55-L149).
is_excluded_path() {
  local p="$1"
  p="${p#./}"
  case "${p}" in
    Sources/DevTypeSafety|Sources/DevTypeSafety/*) return 0 ;;
    Tests/TestWindowShield|Tests/TestWindowShield/*) return 0 ;;
    Tests/DevTypeSafetyOrderFrontTests|Tests/DevTypeSafetyOrderFrontTests/*) return 0 ;;
    Tests/Fixtures|Tests/Fixtures/*) return 0 ;;
  esac
  return 1
}

TARGETS=()

if [[ ${#EXPLICIT_PATHS[@]} -gt 0 ]]; then
  for p in "${EXPLICIT_PATHS[@]}"; do
    if is_excluded_path "${p}"; then
      continue
    fi
    if [[ ! -e "${p}" ]]; then
      echo "error: target path does not exist: ${p}" >&2
      exit 1
    fi
    TARGETS+=("${p}")
  done
elif [[ "${CHANGED_ONLY}" -eq 1 ]]; then
  if [[ -z "${BASE_REF}" ]]; then
    if git rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
      BASE_REF="origin/main"
    elif git rev-parse --verify --quiet main >/dev/null 2>&1; then
      BASE_REF="main"
    else
      echo "error: --changed-only could not resolve origin/main or main; pass --base <ref>" >&2
      exit 1
    fi
  elif ! git rev-parse --verify --quiet "${BASE_REF}" >/dev/null 2>&1; then
    echo "error: git base ref '${BASE_REF}' does not exist" >&2
    exit 1
  fi

  CHANGED_LIST="$(
    {
      git diff --name-only --diff-filter=ACMRTUXB "${BASE_REF}...HEAD" 2>/dev/null || true
      git diff --name-only --diff-filter=ACMRTUXB 2>/dev/null || true
      git diff --cached --name-only --diff-filter=ACMRTUXB 2>/dev/null || true
      git ls-files --others --exclude-standard 2>/dev/null || true
    } | sort -u
  )"

  while IFS= read -r rel; do
    [[ -z "${rel}" ]] && continue
    [[ "${rel}" != *.swift ]] && continue
    is_excluded_path "${rel}" && continue
    [[ -f "${rel}" ]] || continue
    TARGETS+=("${rel}")
  done <<< "${CHANGED_LIST}"

  if [[ ${#TARGETS[@]} -eq 0 ]]; then
    echo "==> Swift lint & format (--changed-only vs ${BASE_REF}): no changed Swift files"
    exit 0
  fi
else
  # Full-repository mode: all Swift targets under Sources/ and Tests/ plus Package.swift,
  # explicitly excluding the 3 Objective-C targets and non-Swift fixture directories.
  if [[ -d "Sources" ]]; then
    for dir in Sources/*; do
      [[ -d "${dir}" ]] || continue
      is_excluded_path "${dir}" && continue
      TARGETS+=("${dir}")
    done
  fi
  if [[ -d "Tests" ]]; then
    for dir in Tests/*; do
      [[ -d "${dir}" ]] || continue
      is_excluded_path "${dir}" && continue
      TARGETS+=("${dir}")
    done
  fi
  if [[ -f "Package.swift" ]]; then
    TARGETS+=("Package.swift")
  fi
fi

if [[ ${#TARGETS[@]} -eq 0 ]]; then
  echo "error: no Swift targets found to lint or format" >&2
  exit 1
fi

# Collect individual .swift files from TARGETS for non-destructive format diff checking.
SWIFT_FILES=()
for target in "${TARGETS[@]}"; do
  if [[ -f "${target}" ]]; then
    if [[ "${target}" == *.swift ]]; then
      SWIFT_FILES+=("${target}")
    fi
  elif [[ -d "${target}" ]]; then
    while IFS= read -r -d '' swift_file; do
      is_excluded_path "${swift_file}" && continue
      SWIFT_FILES+=("${swift_file}")
    done < <(find "${target}" -type f -name '*.swift' -print0 | LC_ALL=C sort -z)
  fi
done

if [[ ${#SWIFT_FILES[@]} -eq 0 ]]; then
  echo "==> Swift lint & format: no .swift files in selected targets"
  exit 0
fi

echo "==> Swift lint & format (swift format ${SWIFT_FORMAT_VERSION})"

if [[ "${FIX_MODE}" -eq 1 ]]; then
  echo "==> Formatting ${#SWIFT_FILES[@]} Swift file(s) in place"
  "${SWIFT_BIN}" format format --in-place --recursive --configuration "${CONFIG}" "${TARGETS[@]}"
  echo "==> Linting ${#SWIFT_FILES[@]} Swift file(s) (strict)"
  "${SWIFT_BIN}" format lint --strict --recursive --configuration "${CONFIG}" "${TARGETS[@]}"
  echo "==> Swift lint & format (--fix) passed"
  exit 0
fi

STATUS=0

# 1. Non-destructive formatting compliance check via temporary mirror.
TMP_FMT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-swift-format.XXXXXX")"
trap 'rm -rf "${TMP_FMT}"' EXIT

MIRROR_FILES=()
idx=0
for orig in "${SWIFT_FILES[@]}"; do
  slot="$(printf '%05d' "${idx}")"
  base="$(basename "${orig}")"
  dest_dir="${TMP_FMT}/${slot}"
  mkdir -p "${dest_dir}"
  cp "${orig}" "${dest_dir}/${base}"
  MIRROR_FILES+=("${dest_dir}/${base}")
  idx=$((idx + 1))
done

echo "==> Checking Swift formatting (${#SWIFT_FILES[@]} file(s))"
if ! "${SWIFT_BIN}" format format --in-place --recursive --configuration "${CONFIG}" "${TMP_FMT}"; then
  echo "error: 'swift format format' failed" >&2
  STATUS=1
else
  UNFORMATTED=0
  idx=0
  while [[ ${idx} -lt ${#SWIFT_FILES[@]} ]]; do
    orig="${SWIFT_FILES[${idx}]}"
    formatted="${MIRROR_FILES[${idx}]}"
    if ! cmp -s "${orig}" "${formatted}"; then
      if [[ "${UNFORMATTED}" -eq 0 ]]; then
        echo "error: Swift formatting violations detected:" >&2
      fi
      echo "  - ${orig}" >&2
      diff -u --label "${orig}" --label "${orig} (formatted)" "${orig}" "${formatted}" >&2 || true
      UNFORMATTED=$((UNFORMATTED + 1))
    fi
    idx=$((idx + 1))
  done

  if [[ "${UNFORMATTED}" -gt 0 ]]; then
    echo "error: ${UNFORMATTED} Swift file(s) need formatting. Run './Scripts/ci-swift-lint.sh --fix' to format in place." >&2
    STATUS=1
  fi
fi

# 2. Strict lint check.
echo "==> Checking Swift lint rules (${#SWIFT_FILES[@]} file(s), strict)"
if ! "${SWIFT_BIN}" format lint --strict --recursive --configuration "${CONFIG}" "${TARGETS[@]}"; then
  echo "error: Swift lint violations detected." >&2
  STATUS=1
fi

if [[ "${STATUS}" -ne 0 ]]; then
  exit "${STATUS}"
fi

echo "==> Swift lint & format passed"
