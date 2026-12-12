#!/usr/bin/env bash
# Hermetic regression tests for Scripts/install-hooks.sh and .githooks/pre-commit.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-install-hooks.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# Isolate global Git config so tests never read or alter the host environment.
export GIT_CONFIG_GLOBAL="${TMP_ROOT}/global.gitconfig"
git config --file "${GIT_CONFIG_GLOBAL}" core.hooksPath "/custom/global/hooks"

# shellcheck source=Scripts/lib-shell-test-harness.sh
source "${ROOT}/Scripts/lib-shell-test-harness.sh"
harness_subject "${ROOT}/Scripts/install-hooks.sh" "${TMP_ROOT}"

REPO="${TMP_ROOT}/repo"
mkdir -p "${REPO}/.githooks" "${REPO}/Scripts" "${REPO}/Resources" "${REPO}/Sources/ExpanderEngine/Localization"
cp "${ROOT}/.githooks/pre-commit" "${REPO}/.githooks/pre-commit"
chmod +x "${REPO}/.githooks/pre-commit"

# Stub ci-release-fixtures.sh inside the temporary repo to avoid recursion and
# allow asserting whether the pre-commit hook invoked it.
FIXTURE_MARKER="${TMP_ROOT}/fixtures-ran"
cat > "${REPO}/Scripts/ci-release-fixtures.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
touch "${FIXTURE_MARKER}"
# Record the Git environment the hook hands to the fixtures. The real fixtures
# create throwaway repositories and commit in them; an inherited GIT_INDEX_FILE,
# GIT_DIR or GIT_WORK_TREE would point those commits at the caller's repository.
printf '%s|%s|%s\n' "\${GIT_INDEX_FILE-unset}" "\${GIT_DIR-unset}" "\${GIT_WORK_TREE-unset}" > "${FIXTURE_MARKER}.env"
EOF
chmod +x "${REPO}/Scripts/ci-release-fixtures.sh"

git -C "${REPO}" init -q
git -C "${REPO}" config user.email test@example.com
git -C "${REPO}" config user.name "DevType Hook Test"
git -C "${REPO}" config commit.gpgsign false
printf '# Fixture repo\n' > "${REPO}/README.md"
git -C "${REPO}" add README.md .githooks/pre-commit Scripts/ci-release-fixtures.sh
git -C "${REPO}" commit -q -m 'test: initial fixture commit'

# 1. Installer and --check behavior
expect_fail "--check fails before installation" --check "${REPO}"
expect_ok "install-hooks.sh configures local core.hooksPath" "${REPO}"
expect_ok "--check passes after installation" --check "${REPO}"
expect_ok "install-hooks.sh is idempotent" "${REPO}"
expect_ok "--check still passes after second run" --check "${REPO}"

# Verify global core.hooksPath was NOT overwritten
global_hooks="$(git config --file "${GIT_CONFIG_GLOBAL}" --get core.hooksPath)"
if [[ "${global_hooks}" == "/custom/global/hooks" ]]; then
  echo "ok: global core.hooksPath preserved"
  PASS=$((PASS + 1))
else
  echo "FAIL: global core.hooksPath was modified to '${global_hooks}'" >&2
  FAIL=$((FAIL + 1))
fi

# Non-executable hook fails --check and is repaired by install-hooks.sh
chmod -x "${REPO}/.githooks/pre-commit"
expect_fail "--check fails when pre-commit is not executable" --check "${REPO}"
expect_ok "install-hooks.sh restores executable bit" "${REPO}"
expect_ok "--check passes after restoring executable bit" --check "${REPO}"

# Unexpected local hooksPath fails --check
git -C "${REPO}" config --local core.hooksPath ".other-hooks"
expect_fail "--check fails when local core.hooksPath differs" --check "${REPO}"
expect_ok "install-hooks.sh resets local core.hooksPath to .githooks" "${REPO}"

# Unknown flag rejected
expect_fail "unknown flag rejected" --bogus-flag "${REPO}"

# 2. Pre-commit hook end-to-end tests via real git commit
run_commit() {
  local msg="$1"
  git -C "${REPO}" commit -q -m "${msg}"
}
harness_subject run_commit "${TMP_ROOT}"

# Clean Markdown commit succeeds and does NOT run release fixtures
rm -f "${FIXTURE_MARKER}"
printf 'Update docs\n' >> "${REPO}/README.md"
git -C "${REPO}" add README.md
expect_ok "clean Markdown commit succeeds" "docs: update readme"
if [[ ! -f "${FIXTURE_MARKER}" ]]; then
  echo "ok: clean Markdown commit skips release fixtures"
  PASS=$((PASS + 1))
else
  echo "FAIL: release fixtures should not run for Markdown-only commits" >&2
  FAIL=$((FAIL + 1))
fi

# Broken shell script in Scripts/ is rejected
cat > "${REPO}/Scripts/broken.sh" <<'EOF'
#!/usr/bin/env bash
if true; then
  echo "missing fi"
EOF
git -C "${REPO}" add Scripts/broken.sh
expect_fail "broken shell script in Scripts/ rejected" "chore: add broken script"

# Valid shell script in Scripts/ succeeds and DOES run release fixtures
rm -f "${FIXTURE_MARKER}"
cat > "${REPO}/Scripts/broken.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "valid"
EOF
git -C "${REPO}" add Scripts/broken.sh
expect_ok "valid shell script in Scripts/ succeeds" "chore: add valid script"
if [[ -f "${FIXTURE_MARKER}" ]]; then
  echo "ok: Scripts/ commit triggers release fixtures"
  PASS=$((PASS + 1))
else
  echo "FAIL: release fixtures did not run for Scripts/ commit" >&2
  FAIL=$((FAIL + 1))
fi
fixture_env="$(cat "${FIXTURE_MARKER}.env" 2>/dev/null || echo missing)"
if [[ "${fixture_env}" == "unset|unset|unset" ]]; then
  echo "ok: release fixtures run without the commit's GIT_INDEX_FILE/GIT_DIR/GIT_WORK_TREE"
  PASS=$((PASS + 1))
else
  echo "FAIL: release fixtures inherited Git repository environment: ${fixture_env}" >&2
  FAIL=$((FAIL + 1))
fi

# Malformed .plist and .strings rejected when plutil is available (stubbed on PATH)
STUB_BIN="${TMP_ROOT}/bin"
mkdir -p "${STUB_BIN}"
cat > "${STUB_BIN}/plutil" <<'EOF'
#!/usr/bin/env bash
# Stub plutil: fail files containing INVALID_PLIST_MARKER, succeed otherwise.
if [[ "${1:-}" == "-lint" && -f "${2:-}" ]]; then
  if grep -q "INVALID_PLIST_MARKER" "$2"; then
    echo "$2: invalid property list" >&2
    exit 1
  fi
  echo "$2: OK"
  exit 0
fi
exit 1
EOF
chmod +x "${STUB_BIN}/plutil"

run_commit_with_stub_plutil() {
  local msg="$1"
  PATH="${STUB_BIN}:${PATH}" git -C "${REPO}" commit -q -m "${msg}"
}
harness_subject run_commit_with_stub_plutil "${TMP_ROOT}"

printf 'INVALID_PLIST_MARKER\n' > "${REPO}/Resources/Info.plist"
git -C "${REPO}" add Resources/Info.plist
expect_fail "malformed .plist rejected when plutil fails" "chore: broken plist"

printf '<plist version="1.0"><dict/></plist>\n' > "${REPO}/Resources/Info.plist"
git -C "${REPO}" add Resources/Info.plist
expect_ok "valid .plist accepted" "chore: valid plist"

printf 'INVALID_PLIST_MARKER\n' > "${REPO}/Resources/Localizable.strings"
git -C "${REPO}" add Resources/Localizable.strings
expect_fail "malformed .strings rejected when plutil fails" "chore: broken strings"

printf '"hello" = "world";\n' > "${REPO}/Resources/Localizable.strings"
git -C "${REPO}" add Resources/Localizable.strings
expect_ok "valid .strings accepted" "chore: valid strings"

# Korean enum parity check on LocalizationManager.swift
harness_subject run_commit "${TMP_ROOT}"

cat > "${REPO}/Sources/ExpanderEngine/Localization/LocalizationManager.swift" <<'EOF'
enum AppLanguage: String {
    case en
    case ja
}
EOF
git -C "${REPO}" add Sources/ExpanderEngine/Localization/LocalizationManager.swift
expect_fail "LocalizationManager.swift without case ko rejected" "feat: drop ko"

cat > "${REPO}/Sources/ExpanderEngine/Localization/LocalizationManager.swift" <<'EOF'
enum AppLanguage: String {
    case en
    case ja
    case ko
}
EOF
git -C "${REPO}" add Sources/ExpanderEngine/Localization/LocalizationManager.swift
expect_ok "LocalizationManager.swift with case ko accepted" "feat: keep ko"

harness_summary "install hooks"
