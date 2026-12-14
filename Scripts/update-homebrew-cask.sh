#!/usr/bin/env bash
# Update Casks/devtype.rb with the verified release version and SHA-256 digest
# after Scripts/publish-release.sh verifies the public GitHub Release.
#
# Usage:
#   Scripts/update-homebrew-cask.sh <vMAJOR.MINOR.PATCH> <dist-dir> [cask-path]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "error: $*" >&2; exit 1; }

usage() {
  echo "usage: $0 <vMAJOR.MINOR.PATCH> <dist-dir> [cask-path]" >&2
  exit 64
}

[[ $# -eq 2 || $# -eq 3 ]] || usage
TAG="$1"
DIST="$2"
CASK_PATH="${3:-${ROOT}/Casks/devtype.rb}"

[[ "${TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || die "release tag '${TAG}' is not strict SemVer vMAJOR.MINOR.PATCH"
VERSION="${TAG#v}"
[[ -f "${CASK_PATH}" ]] || die "Homebrew Cask file not found: ${CASK_PATH}"

SELECTION="$("${ROOT}/Scripts/select-release-dmg.sh" "${DIST}" "${VERSION}")"
LOCAL_DMG="$(sed -n 's/^dmg_path=//p' <<<"${SELECTION}")"
EXPECTED_DMG="DevType-${VERSION}.dmg"
LOCAL_CHECKSUM="$(dirname "${LOCAL_DMG}")/${EXPECTED_DMG}.sha256"
[[ -s "${LOCAL_CHECKSUM}" ]] || die "checksum file is missing or empty: ${LOCAL_CHECKSUM}"

compute_sha256() {
  local file_path="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file_path}" | awk '{print tolower($1)}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file_path}" | awk '{print tolower($1)}'
  else
    die "neither shasum nor sha256sum is available"
  fi
}

ACTUAL_SHA256="$(compute_sha256 "${LOCAL_DMG}")"

python3 - "${LOCAL_CHECKSUM}" "${EXPECTED_DMG}" "${ACTUAL_SHA256}" "${VERSION}" "${CASK_PATH}" <<'PY'
import pathlib
import re
import sys

checksum_path, expected_dmg, actual_sha256, version, cask_path = sys.argv[1:]

raw = pathlib.Path(checksum_path).read_text(encoding="utf-8")
lines = [line.strip() for line in raw.splitlines() if line.strip()]
if len(lines) != 1:
    sys.exit(f"error: expected 1 checksum line in {checksum_path}, found {len(lines)}")

match = re.match(r"^([0-9a-fA-F]{64})\s+\*?(.+)$", lines[0])
if not match:
    sys.exit(f"error: malformed SHA-256 checksum line in {checksum_path}")

expected_sha256 = match.group(1).lower()
checksum_file = match.group(2).strip()
if checksum_file != expected_dmg:
    sys.exit(
        f"error: checksum filename '{checksum_file}' does not match expected '{expected_dmg}'"
    )
if expected_sha256 != actual_sha256:
    sys.exit(
        f"error: DMG SHA-256 ({actual_sha256}) does not match {checksum_path} ({expected_sha256})"
    )

cask_file = pathlib.Path(cask_path)
content = cask_file.read_text(encoding="utf-8")

updated, version_count = re.subn(
    r'^(\s*version\s+)"[^"]*"(\s*)$',
    rf'\1"{version}"\2',
    content,
    count=1,
    flags=re.MULTILINE,
)
if version_count != 1:
    sys.exit(f"error: could not locate version stanza in {cask_path}")

updated, sha_count = re.subn(
    r'^(\s*sha256\s+)(?::no_check|"[0-9a-fA-F]{64}")(\s*)$',
    rf'\1"{expected_sha256}"\2',
    updated,
    count=1,
    flags=re.MULTILINE,
)
if sha_count != 1:
    sys.exit(f"error: could not locate sha256 stanza in {cask_path}")

tmp_path = cask_file.with_suffix(cask_file.suffix + ".tmp")
tmp_path.write_text(updated, encoding="utf-8")
tmp_path.replace(cask_file)
print(f"updated {cask_path}: version={version} sha256={expected_sha256}")
PY
