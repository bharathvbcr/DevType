#!/usr/bin/env bash
# Hermetic regression tests for inside-out Sparkle.framework signing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIGNER="${ROOT}/Scripts/sign-sparkle-framework.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-sign-sparkle.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

FAKE_BIN="${TMP_ROOT}/bin"
mkdir -p "${FAKE_BIN}"
LOG_FILE="${TMP_ROOT}/codesign.log"
cat <<'EOF' > "${FAKE_BIN}/codesign"
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CODESIGN_LOG_FILE}"
EOF
chmod +x "${FAKE_BIN}/codesign"

FW="${TMP_ROOT}/DevType.app/Contents/Frameworks/Sparkle.framework"
mkdir -p "${FW}/Versions/B/XPCServices/Downloader.xpc" \
         "${FW}/Versions/B/XPCServices/Installer.xpc" \
         "${FW}/Versions/B/Updater.app"
touch "${FW}/Versions/B/Autoupdate"
ln -s B "${FW}/Versions/Current"

# 1. Hardened runtime mode signs XPC services -> Autoupdate -> Updater.app -> Sparkle.framework
: > "${LOG_FILE}"
CODESIGN_LOG_FILE="${LOG_FILE}" PATH="${FAKE_BIN}:${PATH}" \
  "${SIGNER}" "${FW}" "Developer ID Application: Test (TEAMID)" 1

EXPECTED_ORDER=(
  "--force --sign Developer ID Application: Test (TEAMID) --options runtime --timestamp ${FW}/Versions/Current/XPCServices/Downloader.xpc"
  "--force --sign Developer ID Application: Test (TEAMID) --options runtime --timestamp ${FW}/Versions/Current/XPCServices/Installer.xpc"
  "--force --sign Developer ID Application: Test (TEAMID) --options runtime --timestamp ${FW}/Versions/Current/Autoupdate"
  "--force --sign Developer ID Application: Test (TEAMID) --options runtime --timestamp ${FW}/Versions/Current/Updater.app"
  "--force --sign Developer ID Application: Test (TEAMID) --options runtime --timestamp ${FW}"
)

ACTUAL=()
while IFS= read -r line; do
  ACTUAL+=("${line}")
done < "${LOG_FILE}"

if [[ "${#ACTUAL[@]}" -ne "${#EXPECTED_ORDER[@]}" ]]; then
  echo "FAIL: expected ${#EXPECTED_ORDER[@]} codesign calls, got ${#ACTUAL[@]}" >&2
  cat "${LOG_FILE}" >&2
  exit 1
fi
for i in "${!EXPECTED_ORDER[@]}"; do
  if [[ "${ACTUAL[$i]}" != "${EXPECTED_ORDER[$i]}" ]]; then
    echo "FAIL: call[${i}] mismatch" >&2
    echo "  got:  ${ACTUAL[$i]}" >&2
    echo "  want: ${EXPECTED_ORDER[$i]}" >&2
    exit 1
  fi
done
if grep -Fq -- '--deep' "${LOG_FILE}" || grep -Fq -- '--entitlements' "${LOG_FILE}"; then
  echo "FAIL: Sparkle signing must never pass --deep or main-app --entitlements" >&2
  exit 1
fi

# 2. Unhardened mode omits --options runtime --timestamp
: > "${LOG_FILE}"
CODESIGN_LOG_FILE="${LOG_FILE}" PATH="${FAKE_BIN}:${PATH}" \
  "${SIGNER}" "${FW}" "-" 0
if grep -Fq -- '--options runtime' "${LOG_FILE}" || grep -Fq -- '--timestamp' "${LOG_FILE}"; then
  echo "FAIL: unhardened mode unexpectedly passed runtime/timestamp flags" >&2
  exit 1
fi

echo "ok: Sparkle.framework inside-out signing order and flags verified"
