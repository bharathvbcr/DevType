#!/usr/bin/env bash
# Configure repository-local Git hooks to use .githooks/.
# Usage:
#   ./Scripts/install-hooks.sh [repo-dir]
#   ./Scripts/install-hooks.sh --check [repo-dir]
set -euo pipefail

mode="install"
target_dir=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)
      mode="check"
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--check] [repo-dir]"
      exit 0
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      echo "Usage: $0 [--check] [repo-dir]" >&2
      exit 2
      ;;
    *)
      if [[ -n "${target_dir}" ]]; then
        echo "error: unexpected argument: $1" >&2
        echo "Usage: $0 [--check] [repo-dir]" >&2
        exit 2
      fi
      target_dir="$1"
      shift
      ;;
  esac
done

if [[ -n "${target_dir}" ]]; then
  REPO_ROOT="$(git -C "${target_dir}" rev-parse --show-toplevel 2>/dev/null)" || {
    echo "error: not a Git repository: ${target_dir}" >&2
    exit 1
  }
else
  REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "error: not inside a Git repository" >&2
    exit 1
  }
fi

HOOK_PATH=".githooks"
PRE_COMMIT="${REPO_ROOT}/${HOOK_PATH}/pre-commit"

if [[ "${mode}" == "check" ]]; then
  configured="$(git -C "${REPO_ROOT}" config --local --get core.hooksPath 2>/dev/null || true)"
  if [[ "${configured}" != "${HOOK_PATH}" ]]; then
    echo "error: local Git core.hooksPath is '${configured:-<unset>}', expected '${HOOK_PATH}'" >&2
    echo "hint: run ./Scripts/install-hooks.sh to enable repository hooks" >&2
    exit 1
  fi
  if [[ ! -f "${PRE_COMMIT}" ]]; then
    echo "error: missing pre-commit hook at ${PRE_COMMIT}" >&2
    exit 1
  fi
  if [[ ! -x "${PRE_COMMIT}" ]]; then
    echo "error: ${PRE_COMMIT} is not executable" >&2
    echo "hint: run ./Scripts/install-hooks.sh (or chmod +x .githooks/pre-commit)" >&2
    exit 1
  fi
  echo "ok: local Git hooks active (core.hooksPath=${HOOK_PATH}, pre-commit executable)"
  exit 0
fi

if [[ ! -f "${PRE_COMMIT}" ]]; then
  echo "error: missing pre-commit hook at ${PRE_COMMIT}" >&2
  exit 1
fi

if [[ ! -x "${PRE_COMMIT}" ]]; then
  chmod +x "${PRE_COMMIT}"
fi

if [[ ! -x "${PRE_COMMIT}" ]]; then
  echo "error: failed to ensure executable permissions on ${PRE_COMMIT}" >&2
  exit 1
fi

git -C "${REPO_ROOT}" config --local core.hooksPath "${HOOK_PATH}"

configured="$(git -C "${REPO_ROOT}" config --local --get core.hooksPath 2>/dev/null || true)"
if [[ "${configured}" != "${HOOK_PATH}" ]]; then
  echo "error: failed to set local core.hooksPath to ${HOOK_PATH}" >&2
  exit 1
fi

echo "Installed local Git hooks: core.hooksPath=${HOOK_PATH} (pre-commit executable)"
