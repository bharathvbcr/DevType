#!/usr/bin/env bash
# Verify that a published GitHub release contains exactly the intended DMG and
# its companion SHA-256 checksum file.
# Asset names are read one per line from stdin (the shape emitted by gh --jq).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

if [[ $# -ne 2 ]]; then
  echo "usage: $0 DevType-MAJOR.MINOR.PATCH.dmg DevType-MAJOR.MINOR.PATCH.dmg.sha256" >&2
  exit 64
fi

EXPECTED_DMG="$1"
EXPECTED_CHECKSUM="$2"
[[ "${EXPECTED_DMG}" =~ ^DevType-[0-9]+\.[0-9]+\.[0-9]+\.dmg$ ]] \
  || die "expected DMG '${EXPECTED_DMG}' is not a strict DevType release DMG name"
[[ "${EXPECTED_CHECKSUM}" == "${EXPECTED_DMG}.sha256" ]] \
  || die "expected checksum '${EXPECTED_CHECKSUM}' must match '${EXPECTED_DMG}.sha256'"

# bash 3.2 (macOS system /bin/bash) has no mapfile or associative arrays.
ASSETS=()
while IFS= read -r asset || [[ -n "${asset}" ]]; do
  ASSETS+=("${asset}")
done

if [[ ${#ASSETS[@]} -eq 0 ]]; then
  die "published release has no assets; expected ${EXPECTED_DMG} and ${EXPECTED_CHECKSUM}"
fi

if [[ ${#ASSETS[@]} -ne 2 ]]; then
  {
    echo "error: published release must contain exactly two assets (${EXPECTED_DMG}, ${EXPECTED_CHECKSUM}); found ${#ASSETS[@]}:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi

if [[ ( "${ASSETS[0]}" == "${EXPECTED_DMG}" && "${ASSETS[1]}" == "${EXPECTED_CHECKSUM}" ) \
   || ( "${ASSETS[0]}" == "${EXPECTED_CHECKSUM}" && "${ASSETS[1]}" == "${EXPECTED_DMG}" ) ]]; then
  echo "verified published asset inventory: ${EXPECTED_DMG}, ${EXPECTED_CHECKSUM}"
else
  {
    echo "error: published assets do not match expected set (${EXPECTED_DMG}, ${EXPECTED_CHECKSUM}); found:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi
