#!/usr/bin/env bash
# Repo hygiene shared by GitHub Actions and Scripts/ci-local.sh.
# Shell, Python, and workflow static analysis, plists, publication fixtures,
# and the localization fast-fail.
# The Swift suite is a separate job; this script does not compile it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

HYGIENE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/devtype-ci-hygiene.XXXXXX")"
trap 'rm -rf "${HYGIENE_TMP}"' EXIT

require_tool() {
  local tool="$1"
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "error: ${tool} is not installed (install with: brew install shellcheck actionlint)" >&2
    exit 1
  fi
}

resolve_ruff() {
  if [[ -n "${RUFF_BIN:-}" ]]; then
    if [[ ! -x "${RUFF_BIN}" ]]; then
      echo "error: RUFF_BIN='${RUFF_BIN}' is not executable" >&2
      exit 1
    fi
    printf '%s\n' "${RUFF_BIN}"
    return 0
  fi

  local cached="${HOME}/.cache/devtype-ruff-tool/bin/ruff"
  if [[ -x "${cached}" ]]; then
    printf '%s\n' "${cached}"
  elif command -v ruff >/dev/null 2>&1; then
    command -v ruff
  else
    echo "error: ruff is not installed (install pinned ruff with: ./Scripts/install-ruff.sh)" >&2
    exit 1
  fi
}

SHELL_SCRIPTS=(Scripts/*.sh)
if [[ -f "Scripts/devtype" ]]; then
  SHELL_SCRIPTS+=("Scripts/devtype")
fi
if [[ -d ".githooks" ]]; then
  for f in .githooks/*; do
    [[ -f "${f}" ]] && SHELL_SCRIPTS+=("${f}")
  done
fi
if [[ -f "./ci:local" ]]; then
  SHELL_SCRIPTS+=("./ci:local")
fi

echo "==> Shell script syntax"
for f in "${SHELL_SCRIPTS[@]}"; do
  bash -n "${f}" || { echo "error: syntax check failed for ${f}" >&2; exit 1; }
done

echo "==> Shell static analysis (shellcheck)"
require_tool shellcheck
shellcheck -x -P SCRIPTDIR -P . "${SHELL_SCRIPTS[@]}"

PYTHON_SCRIPTS=(Scripts/*.py)
echo "==> Python syntax (py_compile)"
PYTHONPYCACHEPREFIX="${HYGIENE_TMP}/pycache" python3 -m py_compile "${PYTHON_SCRIPTS[@]}"

echo "==> Python static analysis (ruff)"
RUFF_CMD="$(resolve_ruff)"
"${RUFF_CMD}" check --no-cache "${PYTHON_SCRIPTS[@]}"

echo "==> GitHub workflow linting (actionlint)"
require_tool actionlint
actionlint

echo "==> Property lists"
plutil -lint Resources/Info.plist
plutil -lint Resources/DevType.entitlements
plutil -lint Resources/DevType.release.entitlements
plutil -lint Resources/XPC/DevTypeLLMWorker-Info.plist
plutil -lint Resources/XPC/DevTypeLLMWorker.entitlements
for f in Resources/*.lproj/InfoPlist.strings; do
  plutil -lint "$f"
done

echo "==> Release, installer, and publication fixtures"
./Scripts/ci-release-fixtures.sh

echo "==> Doc claims, benchmark CI parity, and capability contract"
if [[ "${GITHUB_REF_TYPE:-}" == "tag" && "${GITHUB_REF_NAME:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  python3 "${ROOT}/Scripts/verify-doc-claims.py" --release-tag "${GITHUB_REF_NAME}"
  echo "==> Release documentation, capability manifest, and Homebrew Cask parity"
  ./Scripts/verify-release-docs.sh --tag "${GITHUB_REF_NAME}" --check-cask-parity
else
  python3 "${ROOT}/Scripts/verify-doc-claims.py"
  echo "==> Release documentation, capability manifest, and Homebrew Cask parity"
  ./Scripts/verify-release-docs.sh --check-cask-parity
fi

echo "==> Generated documentation parity"
python3 "${ROOT}/Scripts/sync-docs-from-capabilities.py" --check

echo "==> Localization table parity"
# LocalizationParityTests is the real assertion. This fails the hygiene job
# before that suite when Korean is dropped from the language enum or a
# strings file is not a property list. A missing key falls back to English;
# a mismatched format specifier crashes String(format:).
grep -c 'case ko' Sources/ExpanderEngine/Localization/LocalizationManager.swift >/dev/null
for f in Sources/ExpanderEngine/Localization/Resources/*.lproj/*.strings; do
  plutil -lint "$f"
done

echo "==> Hygiene passed"
