#!/usr/bin/env bash
# Verify that a published GitHub release contains exactly the intended DMG,
# its companion SHA-256 checksum file, and the signed Sparkle appcast.xml.
# Asset names are read one per line from stdin (the shape emitted by gh --jq).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

if [[ $# -ne 1 ]]; then
  echo "usage: $0 DevType-MAJOR.MINOR.PATCH.dmg" >&2
  exit 64
fi

EXPECTED="$1"
[[ "${EXPECTED}" =~ ^DevType-[0-9]+\.[0-9]+\.[0-9]+\.dmg$ ]] \
  || die "expected asset '${EXPECTED}' is not a strict DevType release DMG name"
EXPECTED_CHECKSUM="${EXPECTED}.sha256"
EXPECTED_APPCAST="appcast.xml"

# bash 3.2 (system /bin/bash) has no mapfile — collect via read loop.
ASSETS=()
while IFS= read -r asset || [[ -n "${asset}" ]]; do
  ASSETS+=("${asset}")
done

if [[ ${#ASSETS[@]} -eq 0 ]]; then
  die "published release has no assets; expected ${EXPECTED}, ${EXPECTED_CHECKSUM}, and ${EXPECTED_APPCAST}"
fi

if [[ ${#ASSETS[@]} -ne 3 ]]; then
  {
    echo "error: published release must contain exactly three assets (${EXPECTED}, ${EXPECTED_CHECKSUM}, and ${EXPECTED_APPCAST}); found ${#ASSETS[@]}:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi

SORTED_ACTUAL="$(printf '%s\n' "${ASSETS[@]}" | LC_ALL=C sort)"
SORTED_EXPECTED="$(printf '%s\n' "${EXPECTED}" "${EXPECTED_CHECKSUM}" "${EXPECTED_APPCAST}" | LC_ALL=C sort)"

if [[ "${SORTED_ACTUAL}" == "${SORTED_EXPECTED}" ]]; then
  echo "verified published asset inventory: ${EXPECTED}, ${EXPECTED_CHECKSUM}, ${EXPECTED_APPCAST}"
else
  {
    echo "error: published assets do not match required set (${EXPECTED}, ${EXPECTED_CHECKSUM}, ${EXPECTED_APPCAST}); found:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi
