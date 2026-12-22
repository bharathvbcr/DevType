#!/usr/bin/env bash
# The files Scripts/verify-release-docs.sh and release-preflight.sh read, copied into a
# throwaway repository. Shared by test-verify-release-docs.sh and
# test-update-homebrew-cask.sh so a new input cannot be added to one fixture and missed
# in the other. Source it; do not execute it.

# seed_release_docs_fixture <repo-root> <dest>: replaces <dest>.
seed_release_docs_fixture() {
  local ROOT="$1" dest="$2"
  rm -rf "${dest}"
  mkdir -p "${dest}/Sources/DevTypeAppCore" \
           "${dest}/Sources/ExpanderEngine/Models" \
           "${dest}/Sources/ExpanderEngine/Sync" \
           "${dest}/Sources/ExpanderEngine/Matching" \
           "${dest}/Sources/ExpanderEngine/AI" \
           "${dest}/Sources/ExpanderEngine/Updates" \
           "${dest}/.github/workflows" \
           "${dest}/docs/releases" \
           "${dest}/docs/benchmarks"

  cp "${ROOT}/docs/capabilities.json" "${dest}/docs/capabilities.json"
  cp "${ROOT}/Sources/ExpanderEngine/Models/AppMuteStore.swift" \
     "${dest}/Sources/ExpanderEngine/Models/AppMuteStore.swift"
  cp "${ROOT}/Sources/ExpanderEngine/Models/AppRuleStore.swift" \
     "${dest}/Sources/ExpanderEngine/Models/AppRuleStore.swift"
  cp "${ROOT}/Sources/ExpanderEngine/Models/SnippetModel.swift" \
     "${dest}/Sources/ExpanderEngine/Models/SnippetModel.swift"
  cp "${ROOT}/Sources/ExpanderEngine/Models/SecretSyncVault.swift" \
     "${dest}/Sources/ExpanderEngine/Models/SecretSyncVault.swift"
  cp "${ROOT}/Sources/ExpanderEngine/Models/SnippetStore+Relocation.swift" \
     "${dest}/Sources/ExpanderEngine/Models/SnippetStore+Relocation.swift"
  cp "${ROOT}/Sources/DevTypeAppCore/PreferencesWindowController.swift" \
     "${dest}/Sources/DevTypeAppCore/PreferencesWindowController.swift"
  cp "${ROOT}/Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift" \
     "${dest}/Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift"
  cp "${ROOT}/Sources/DevTypeAppCore/ShortcutRecorder.swift" \
     "${dest}/Sources/DevTypeAppCore/ShortcutRecorder.swift"
  cp "${ROOT}/Sources/DevTypeAppCore/PermissionOnboardingController.swift" \
     "${dest}/Sources/DevTypeAppCore/PermissionOnboardingController.swift"
  cp "${ROOT}/Sources/DevTypeAppCore/LibraryExporter.swift" \
     "${dest}/Sources/DevTypeAppCore/LibraryExporter.swift"
  cp "${ROOT}/Sources/ExpanderEngine/Sync/SnippetImporter.swift" \
     "${dest}/Sources/ExpanderEngine/Sync/SnippetImporter.swift"
  cp "${ROOT}/Sources/ExpanderEngine/Matching/ParameterizedTrigger.swift" \
     "${dest}/Sources/ExpanderEngine/Matching/ParameterizedTrigger.swift"
  cp "${ROOT}/Sources/ExpanderEngine/Updates/UpdatePreferences.swift" \
     "${dest}/Sources/ExpanderEngine/Updates/UpdatePreferences.swift"
  cp "${ROOT}/.github/workflows/release.yml" \
     "${dest}/.github/workflows/release.yml"
  cp "${ROOT}/README.md" "${dest}/README.md"
  cp "${ROOT}/SECURITY.md" "${dest}/SECURITY.md"
  cp "${ROOT}/SUPPORT.md" "${dest}/SUPPORT.md"
  cp "${ROOT}/CHANGELOG.md" "${dest}/CHANGELOG.md"
  cp "${ROOT}/docs/README.md" "${dest}/docs/README.md"
  cp "${ROOT}/docs/USER_GUIDE.md" "${dest}/docs/USER_GUIDE.md"
  cp "${ROOT}/docs/PERMISSIONS_GUIDE.md" "${dest}/docs/PERMISSIONS_GUIDE.md"
  cp "${ROOT}/docs/MACRO_REFERENCE.md" "${dest}/docs/MACRO_REFERENCE.md"
  cp "${ROOT}/docs/index.html" "${dest}/docs/index.html"
  # release-preflight.sh also runs verify-doc-claims.py (#252) against the same tag.
  cp "${ROOT}/docs/benchmarks/devtype-claims.json" "${dest}/docs/benchmarks/devtype-claims.json"
  cp "${ROOT}/Sources/ExpanderEngine/AI/AITransformKind.swift" \
     "${dest}/Sources/ExpanderEngine/AI/AITransformKind.swift"
}
