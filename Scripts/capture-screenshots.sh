#!/usr/bin/env bash
set -euo pipefail

# Capture live offscreen 2x Retina screenshots of DevType's real AppKit views.
# Uses isolated temp stores + InMemorySecretBackingStore (never touches user snippets/Keychain).
#
# Usage:
#   ./Scripts/capture-screenshots.sh [output_dir] [--dark|--light|--both] [--only <filter>]
#
# Examples:
#   ./Scripts/capture-screenshots.sh
#   ./Scripts/capture-screenshots.sh /path/to/captures
#   ./Scripts/capture-screenshots.sh /path/to/captures --both
#   ./Scripts/capture-screenshots.sh /path/to/captures --only vault,shell,palette

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR=""
APPEARANCE="${DEVTYPE_SCREENSHOT_APPEARANCE:-dark}"
FILTER="${DEVTYPE_SCREENSHOT_FILTER:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dark)
      APPEARANCE="dark"
      shift
      ;;
    --light)
      APPEARANCE="light"
      shift
      ;;
    --both)
      APPEARANCE="both"
      shift
      ;;
    --only)
      FILTER="${2:-}"
      shift 2
      ;;
    -h|--help)
      sed -n '4,14p' "$0"
      exit 0
      ;;
    *)
      if [[ -z "$OUT_DIR" ]]; then
        OUT_DIR="$1"
        shift
      else
        echo "Unknown argument: $1" >&2
        exit 2
      fi
      ;;
  esac
done

OUT_DIR="${OUT_DIR:-$ROOT_DIR/docs/assets/screenshots}"
mkdir -p "$OUT_DIR"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

SWIFT_EXTRA_ARGS=()
if [[ "${DEVTYPE_SWIFT_DISABLE_SANDBOX:-0}" == "1" ]]; then
  TMP_SPM="${TMPDIR:-/tmp}/devtype-spm"
  mkdir -p "$TMP_SPM/cache" "$TMP_SPM/config" "$TMP_SPM/security" "$TMP_SPM/module-cache"
  SWIFT_EXTRA_ARGS+=(
    --disable-sandbox
    --cache-path "$TMP_SPM/cache"
    --config-path "$TMP_SPM/config"
    --security-path "$TMP_SPM/security"
  )
  export CLANG_MODULE_CACHE_PATH="$TMP_SPM/module-cache"
fi

run_capture() {
  local mode="$1"
  local dest="$2"
  mkdir -p "$dest"
  echo "Capturing DevType live AppKit screenshots ($mode mode) into: $dest"
  (
    cd "$ROOT_DIR"
    DEVTYPE_CAPTURE_SCREENSHOTS=1 \
    DEVTYPE_SCREENSHOT_DIR="$dest" \
    DEVTYPE_SCREENSHOT_APPEARANCE="$mode" \
    DEVTYPE_SCREENSHOT_FILTER="$FILTER" \
      swift test ${SWIFT_EXTRA_ARGS[@]+"${SWIFT_EXTRA_ARGS[@]}"} --filter ScreenshotCaptureTests
  )
  echo ""
  echo "Captured screenshots ($mode):"
  for f in "$dest"/*.png; do
    [[ -e "$f" ]] || continue
    dims="$(sips -g pixelWidth -g pixelHeight "$f" 2>/dev/null | awk '/pixelWidth/{w=$2} /pixelHeight/{h=$2} END{printf "%sx%s", w, h}')"
    size="$(stat -f %z "$f" | awk '{printf "%.0fK", $1 / 1024}')"
    printf "  %-32s %11s  %6s\n" "$(basename "$f")" "$dims" "$size"
  done
}

if [[ "$APPEARANCE" == "both" ]]; then
  run_capture "dark" "$OUT_DIR/dark"
  echo ""
  run_capture "light" "$OUT_DIR/light"
else
  run_capture "$APPEARANCE" "$OUT_DIR"
fi
