# DevType Agent & Contributor Guide

This file documents the exact local validation commands that match hosted GitHub Actions CI (`.github/workflows/ci.yml`). Run these commands before opening or updating a pull request.

## Toolchain Requirements

- **macOS 14.0+** (macOS 26+ for on-device Apple Foundation Models paths).
- **Full Xcode 16 or newer (Swift 6+)** is required for Apple's built-in `swift format` tool used by `./Scripts/ci-swift-lint.sh`.
- Scripts automatically select `/Applications/Xcode.app/Contents/Developer` when `DEVELOPER_DIR` is unset.

## Local CI & Validation Commands

```bash
# 1. Swift lint & format check (strict mode, matches CI `lint` job)
./Scripts/ci-swift-lint.sh

# Auto-format Swift files in place, then re-run strict lint
./Scripts/ci-swift-lint.sh --fix

# Incremental rollout check against origin/main (or pass --base <ref>)
./Scripts/ci-swift-lint.sh --changed-only

# 2. Repository hygiene (shell syntax, plists, release fixtures, localization parity)
./Scripts/ci-hygiene.sh

# 3. Headless SwiftPM unit tests
./Scripts/test.sh

# 4. Full local CI pipeline (hygiene, Swift lint & format, tests, debug/release builds, packaging)
./Scripts/ci-local.sh
```

## Configuration & Scope

- Root Swift formatting and lint configuration lives in `.swift-format` (4-space indentation, 120-character line length, built-in lint rules).
- `./Scripts/ci-swift-lint.sh` checks all Swift targets under `Sources/` and `Tests/` plus `Package.swift`, and excludes the Objective-C targets (`Sources/DevTypeSafety`, `Tests/TestWindowShield`, `Tests/DevTypeSafetyOrderFrontTests`) and non-Swift resources (`.strings`, plists).
- Do not add third-party linter or formatter packages to `Package.swift` (`Yams` remains the sole SwiftPM dependency).

## Core Invariants

- **Zero telemetry**: never add analytics, crash reporting, or background network telemetry.
- **Fail-closed security**: never capture or expand keystrokes in `NSSecureTextField`, Secure Event Input locks, or muted apps; never expose secret snippet values in logs, exports, or CLI output.
- **AppKit thread safety**: all AppKit UI operations execute on `@MainActor`; event tap callbacks stay non-blocking.
- **Commit hygiene**: keep commit messages concise without automated co-authorship or agent trailers.
