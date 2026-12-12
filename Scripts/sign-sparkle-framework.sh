#!/usr/bin/env bash
# Sign an embedded Sparkle.framework and its nested XPC services and helper apps
# strictly inside-out before signing the outer DevType.app bundle.
#
# Never uses --deep (Apple deprecates it and it mis-applies outer entitlements
# to nested Sparkle helpers). Hardened Runtime (--options runtime --timestamp)
# is applied when requested (e.g., Developer ID / notarized builds).
#
# Usage: sign-sparkle-framework.sh <path/to/Sparkle.framework> <sign-identity> <hardened:0|1>
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <Sparkle.framework> <sign-identity> <hardened:0|1>" >&2
  exit 64
fi

FRAMEWORK="$1"
SIGN_ARG="$2"
HARDENED="$3"

if [[ ! -d "${FRAMEWORK}" ]]; then
  echo "error: Sparkle.framework not found at ${FRAMEWORK}" >&2
  exit 1
fi

case "${HARDENED}" in
  0|1) ;;
  *)
    echo "error: hardened flag must be 0 or 1 (got '${HARDENED}')" >&2
    exit 1
    ;;
esac

CODESIGN_OPTS=(--force --sign "${SIGN_ARG}")
if [[ "${HARDENED}" == "1" ]]; then
  CODESIGN_OPTS+=(--options runtime --timestamp)
fi

sign_target() {
  local target="$1"
  codesign "${CODESIGN_OPTS[@]}" "${target}" >/dev/null
}

# Resolve active version directory (Sparkle 2 uses Versions/B, symlinked by Versions/Current).
VERSION_DIR="${FRAMEWORK}/Versions/Current"
if [[ ! -d "${VERSION_DIR}" ]]; then
  VERSION_DIR="${FRAMEWORK}/Versions/B"
fi
if [[ ! -d "${VERSION_DIR}" ]]; then
  echo "error: Sparkle.framework version directory not found in ${FRAMEWORK}" >&2
  exit 1
fi

# 1. Nested XPC services (Installer.xpc, Downloader.xpc, etc.) — sorted for determinism.
if [[ -d "${VERSION_DIR}/XPCServices" ]]; then
  while IFS= read -r xpc; do
    [[ -n "${xpc}" ]] || continue
    sign_target "${xpc}"
  done < <(find "${VERSION_DIR}/XPCServices" -mindepth 1 -maxdepth 1 -type d -name '*.xpc' | sort)
fi

# 2. Autoupdate helper binary.
if [[ -f "${VERSION_DIR}/Autoupdate" ]]; then
  sign_target "${VERSION_DIR}/Autoupdate"
fi

# 3. Updater.app helper bundle.
if [[ -d "${VERSION_DIR}/Updater.app" ]]; then
  sign_target "${VERSION_DIR}/Updater.app"
fi

# 4. Sparkle.framework itself.
sign_target "${FRAMEWORK}"
