# Agent Instructions for DevType

This file documents the repository's local verification workflow and guardrails for coding agents and contributors. For full architectural details and contributor standards, see [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Local Git Hooks

Enable the repository's native `.githooks/pre-commit` hook in local Git config right after cloning:

```bash
./Scripts/install-hooks.sh
./Scripts/install-hooks.sh --check
```

`install-hooks.sh` sets `git config --local core.hooksPath .githooks` (never modifying global Git config) and ensures `.githooks/pre-commit` is executable.

On every commit, `.githooks/pre-commit` inspects staged files (`git diff --cached --name-only --diff-filter=ACMR`) and runs only the applicable fast checks:

- `bash -n` on staged `Scripts/*.sh`, `.githooks/*`, and `ci:local`
- `plutil -lint` on staged `.plist`, `.entitlements`, and `.strings` files (when `plutil` is available on macOS)
- `grep -c 'case ko' Sources/ExpanderEngine/Localization/LocalizationManager.swift` when `LocalizationManager.swift` is staged
- `./Scripts/ci-release-fixtures.sh` when staged files modify `Scripts/` or `.githooks/`

Swift builds and XCTest suites intentionally stay out of the pre-commit hook so commits remain fast.

## Local Verification Commands

These commands match `.github/workflows/ci.yml`:

```bash
# 1. Fast repository hygiene (shell syntax, plists, release fixtures, localization fast-fail)
./Scripts/ci-hygiene.sh

# 2. Headless SwiftPM unit test suite (ExpanderEngineTests, DevTypeAppTests, DevTypeCLITests)
./Scripts/test.sh

# 3. Full local CI pipeline (hygiene, unit tests, debug + release builds, packaging, bundle checks)
./Scripts/ci-local.sh
```

## Core Guardrails

- **Zero external dependencies for tooling**: scripts use only standard macOS/POSIX tools (`git`, `bash`, `plutil`, `python3`).
- **Zero telemetry & offline by default**: never add analytics, telemetry, or default-on network calls.
- **Fail-closed security**: preserve `NSSecureTextField` / Secure Event Input protection and never expose secret snippet values in logs, exports, or CLI output.
- **Clean commit messages**: keep commit messages concise and focused without automated co-authorship or agent trailers.
