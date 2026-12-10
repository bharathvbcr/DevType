# AGENTS.md — DevType Contributor & Coding Agent Guide

This file documents the exact local verification, Swift linting, formatting, and CI parity commands for **DevType**.

## 1. Pinned Lint & Format Tooling

DevType enforces **SwiftLint** (`--strict`) and **SwiftFormat** (`--lint`) across all 12 Swift targets (`Sources`, `Tests`, and `Package.swift`). Exact tool versions and SHA-256 checksums are pinned in `Scripts/swift-lint-tools.env`:

- Config files: `.swiftlint.yml` and `.swiftformat`
- Baseline rollout files: `.swiftlint-baseline.json` and `.swiftformat-baseline`
- CI enforcement: `.github/workflows/ci.yml` (`lint` job) via `.github/actions/swift-lint-tools`

### Install Pinned Versions

Install the exact pinned, SHA-256-verified binaries (matching CI):

```bash
./Scripts/install-swift-lint-tools.sh
export PATH="${HOME}/.cache/devtype-swift-lint-tools/bin:${PATH}"
```

Verify installed versions match `Scripts/swift-lint-tools.env`:

```bash
source ./Scripts/swift-lint-tools.env
swiftlint version        # must equal SWIFTLINT_VERSION
swiftformat --version    # must equal SWIFTFORMAT_VERSION
```

## 2. Lint, Format & Local CI Parity Commands

Run these before opening or updating a pull request:

```bash
# Strict SwiftLint + SwiftFormat check (exact CI parity; fails if tools are missing or version-mismatched)
./Scripts/ci-swift-lint.sh

# Auto-format and auto-fix Swift lint violations locally
./Scripts/ci-swift-lint.sh --fix

# Check or fix specific files/directories
./Scripts/ci-swift-lint.sh Sources/ExpanderEngine/MyFile.swift
./Scripts/ci-swift-lint.sh --fix Sources/ExpanderEngine/MyFile.swift

# Repo hygiene (shell syntax, plists, release/lint self-test fixtures, localization parity)
./Scripts/ci-hygiene.sh

# Hermetic Swift lint gate self-test
./Scripts/test-ci-swift-lint.sh

# Full local CI pipeline (hygiene, Swift lint/format, unit tests, debug + release builds, packaging)
./Scripts/ci-local.sh
```

## 3. Baseline Rollout & Guardrails

- **New code is enforced strictly on day one**: any new SwiftLint warning, SwiftLint error, or SwiftFormat diff exits non-zero in CI.
- **Do not disable rules inline** (`// swiftlint:disable ...`) without a documented justification comment explaining why the rule cannot be satisfied safely.
- **Never mask tool exit codes** in scripts or CI workflows.
- **Keep `Package.swift` free of lint/format dependencies** so `swift build` and `swift test` times stay unchanged.
- **Keep `.swiftlint.yml` and `.swiftformat` aligned** so running `swiftformat` never introduces a `swiftlint` violation.
- **Burning down the baseline**: after cleaning a legacy file, remove its path from `.swiftformat-baseline` and regenerate `.swiftlint-baseline.json` with `swiftlint lint --strict --config .swiftlint.yml --write-baseline .swiftlint-baseline.json`. Once empty, delete the baseline file so `./Scripts/ci-swift-lint.sh` runs full-tree automatically.

## 4. Core Safety Standards (Enforced by Custom SwiftLint Rules)

See `CONTRIBUTING.md` for full details:
- **Zero telemetry**: `no_telemetry_imports` blocks analytics/crash-reporting SDK imports.
- **Secrets & unified logging**: `no_print_in_app_sources` requires `os.Logger` / `DevLogMirror` instead of `print()` in `ExpanderEngine`, `DevTypeAppCore`, and `DevTypeApp`.
- **Offline by default**: `no_urlsession_shared` requires explicit ephemeral `URLSessionConfiguration` instead of `URLSession.shared` in `Sources/`.
- **Avoid unsafe force operators**: `force_cast` (`as!`) and `force_try` (`try!`) are errors.
