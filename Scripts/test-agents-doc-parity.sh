#!/usr/bin/env bash
# Fast documentation parity fixture verifying AGENTS.md stays aligned with active
# local/hosted CI gates and references only existing Scripts/ and .githooks/ paths.
#
# Usage:
#   ./Scripts/test-agents-doc-parity.sh                 # check repo AGENTS.md + negative self-tests
#   ./Scripts/test-agents-doc-parity.sh --agents-file F # check only the specified AGENTS.md file
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENTS_OVERRIDE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agents-file)
      if [[ $# -lt 2 ]]; then
        echo "error: --agents-file requires a path argument" >&2
        exit 2
      fi
      AGENTS_OVERRIDE="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--agents-file <path>]"
      exit 0
      ;;
    *)
      echo "error: unknown argument '$1'" >&2
      echo "Usage: $0 [--agents-file <path>]" >&2
      exit 2
      ;;
  esac
done

CI_LOCAL="${ROOT}/Scripts/ci-local.sh"
CI_YML="${ROOT}/.github/workflows/ci.yml"

for required_source in "${CI_LOCAL}" "${CI_YML}"; do
  if [[ ! -f "${required_source}" ]]; then
    echo "error: missing required parity source: ${required_source}" >&2
    exit 1
  fi
done

# Collect active local gate scripts from Scripts/ci-local.sh (steps 0b and 1)
# and hosted lint scripts from .github/workflows/ci.yml (lint job), plus setup/hook gates.
collect_required_refs() {
  local ci_local_gates
  local ci_yml_gates

  ci_local_gates="$(
    awk '/==> 0b\./,/==> 2\./' "${CI_LOCAL}" \
      | grep -v '^[[:space:]]*#' \
      | grep -oE 'Scripts/[A-Za-z0-9._-]+\.sh' || true
  )"
  if [[ -z "${ci_local_gates}" ]]; then
    echo "error: failed to extract active gate scripts from ${CI_LOCAL}" >&2
    return 1
  fi

  ci_yml_gates="$(
    awk '/^  lint:/ { in_lint=1; next } in_lint && /^  [A-Za-z0-9_-]+:/ { exit } in_lint { print }' "${CI_YML}" \
      | grep -v '^[[:space:]]*#' \
      | grep -oE 'Scripts/[A-Za-z0-9._-]+\.sh' || true
  )"
  if [[ -z "${ci_yml_gates}" ]]; then
    echo "error: failed to extract lint gate scripts from ${CI_YML}" >&2
    return 1
  fi

  {
    printf '%s\n' "${ci_local_gates}"
    printf '%s\n' "${ci_yml_gates}"
    printf '%s\n' \
      "Scripts/install-swift-lint-tools.sh" \
      "Scripts/install-hooks.sh" \
      ".githooks/pre-commit" \
      "./ci:local"
  } | sort -u
}

REQUIRED_REFS=()
while IFS= read -r _ref; do
  [[ -n "${_ref}" ]] && REQUIRED_REFS+=("${_ref}")
done < <(collect_required_refs)

check_agents_doc() {
  local agents_file="$1"
  local failures=0
  local ref
  local rel_path

  if [[ ! -s "${agents_file}" ]]; then
    echo "FAIL: AGENTS documentation file is missing or empty: ${agents_file}" >&2
    return 1
  fi

  for ref in "${REQUIRED_REFS[@]}"; do
    if ! grep -Fq "${ref}" "${agents_file}"; then
      echo "FAIL: ${agents_file} is missing required CI/setup reference '${ref}'" >&2
      echo "hint: document '${ref}' in AGENTS.md so clean-machine local verification matches CI" >&2
      failures=$((failures + 1))
    fi
  done

  while IFS= read -r rel_path; do
    [[ -n "${rel_path}" ]] || continue

    if [[ "${rel_path}" == *"*"* ]]; then
      if ! compgen -G "${ROOT}/${rel_path}" >/dev/null; then
        echo "FAIL: ${agents_file} references glob '${rel_path}' which matches no files in repository" >&2
        echo "hint: update or remove the stale path in AGENTS.md" >&2
        failures=$((failures + 1))
      fi
    else
      if [[ ! -e "${ROOT}/${rel_path}" ]]; then
        echo "FAIL: ${agents_file} references nonexistent path '${rel_path}'" >&2
        echo "hint: update or remove the stale path in AGENTS.md" >&2
        failures=$((failures + 1))
      fi
    fi
  done < <(
    { grep -oE '(\./)?(Scripts|\.githooks)/[A-Za-z0-9._*/-]*' "${agents_file}" || true; } \
      | sed 's|^\./||; s|[.,;:)]*$||' \
      | sort -u
  )

  [[ "${failures}" -eq 0 ]]
}

if [[ -n "${AGENTS_OVERRIDE}" ]]; then
  check_agents_doc "${AGENTS_OVERRIDE}"
  exit $?
fi

PASS=0
FAIL=0

pass() {
  echo "ok: $1"
  PASS=$((PASS + 1))
}

fail() {
  echo "FAIL: $1" >&2
  FAIL=$((FAIL + 1))
}

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-agents-doc-parity.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# 1. Verify the repository's AGENTS.md passes all parity checks.
if check_agents_doc "${ROOT}/AGENTS.md"; then
  pass "AGENTS.md covers all required CI/setup gates and valid script/hook paths"
else
  fail "AGENTS.md failed parity verification"
fi

# 2. Negative self-tests: dropping a required gate must fail with an actionable error.
for dropped_ref in \
  "Scripts/ci-swift-lint.sh" \
  "Scripts/install-swift-lint-tools.sh" \
  "Scripts/install-hooks.sh" \
  "Scripts/verify-specs.sh" \
  ".githooks/pre-commit"; do
  synthetic="${TMP_ROOT}/missing-$(printf '%s' "${dropped_ref}" | tr '/.' '__').md"
  grep -Fv "${dropped_ref}" "${ROOT}/AGENTS.md" > "${synthetic}"
  if check_agents_doc "${synthetic}" >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
    fail "dropping '${dropped_ref}' from AGENTS.md should fail parity check"
  elif grep -Fq "${dropped_ref}" "${TMP_ROOT}/err"; then
    pass "dropping '${dropped_ref}' fails loudly with actionable error"
  else
    fail "dropping '${dropped_ref}' did not name the missing reference in stderr"
  fi
done

# 3. Negative self-tests: stale Scripts/ or .githooks/ paths must fail with an actionable error.
for stale_path in "Scripts/nonexistent-gate.sh" ".githooks/nonexistent-hook"; do
  synthetic="${TMP_ROOT}/stale-$(printf '%s' "${stale_path}" | tr '/.' '__').md"
  cp "${ROOT}/AGENTS.md" "${synthetic}"
  printf '\n- Stale reference: ./%s\n' "${stale_path}" >> "${synthetic}"
  if check_agents_doc "${synthetic}" >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
    fail "nonexistent path '${stale_path}' in AGENTS.md should fail parity check"
  elif grep -Fq "${stale_path}" "${TMP_ROOT}/err"; then
    pass "nonexistent path '${stale_path}' fails loudly with actionable error"
  else
    fail "nonexistent path '${stale_path}' was not named in stderr"
  fi
done

echo "agents-doc-parity tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
