#!/usr/bin/env bash
# Compile asset catalogs that SwiftPM copied into its resource bundles uncompiled.
#
# SwiftPM's older `native` build system, the only one before Xcode 26, copies `.xcassets` as
# plain files. AppKit reads colours only from a compiled Assets.car, and only when the bundle
# has a CFBundleIdentifier, which that build system does not write either. Without both, tests
# that load Colors.xcassets fail on the macOS 15 (Xcode 16.4) CI job. Xcode 27's SwiftPM leaves
# no raw catalog in a bundle, only its Assets.car, so its bundles are left alone.
#
# A raw catalog is compiled again even beside an Assets.car. With a restored .build, SwiftPM
# copies the catalog and its own Info.plist over the ones prepared last time, so that Assets.car
# can be out of date and the identifier is gone.
#
# Release packaging does not call this: package-app.sh requires the build itself to compile it.
#
# Usage: compile-asset-catalogs.sh <swiftpm-bin-dir>
set -euo pipefail

if [[ "$#" -ne 1 || ! -d "${1:-}" ]]; then
  echo "usage: $0 <swiftpm-bin-dir>" >&2
  exit 2
fi

found=0
while IFS= read -r -d '' catalog; do
  resources="$(dirname "${catalog}")"
  found=$((found + 1))
  rm -f "${resources}/Assets.car"
  xcrun actool "${catalog}" \
    --compile "${resources}" \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --output-format human-readable-text \
    --warnings --errors >&2
  if [[ ! -s "${resources}/Assets.car" ]]; then
    echo "error: actool produced no Assets.car for ${catalog}" >&2
    exit 1
  fi
  # `native` bundles are flat: Info.plist, when there is one, sits beside the resources.
  plist="${resources}/Info.plist"
  if ! /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${plist}" >/dev/null 2>&1; then
    name="$(basename "${resources}" .bundle)"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string ${name//_/.}.resources" "${plist}" >/dev/null
  fi
  echo "compiled: ${catalog}"
done < <(find "${1%/}/" -path '*.bundle/*' -name '*.xcassets' -type d -prune -print0)

if [[ "${found}" -eq 0 && -z "$(find "${1%/}/" -path '*.bundle/*' -name Assets.car -print -quit)" ]]; then
  echo "error: no asset catalog, raw or compiled, in any bundle under $1" >&2
  exit 1
fi
