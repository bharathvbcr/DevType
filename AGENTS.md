# AGENTS.md

Repository guidance for coding agents and automated contributors working in **DevType**.

## Local Guardrails & Verification

### Pre-commit Hooks

DevType uses the [`pre-commit`](https://pre-commit.com/) framework (`.pre-commit-config.yaml`) to catch shell syntax errors, malformed `.plist`/`.entitlements`/`.strings` files, localization enum regressions, invalid YAML, merge conflict markers, and whitespace/EOF issues before committing.

```bash
# One-time setup after cloning
pre-commit install

# Run all pre-commit checks across the repository
pre-commit run --all-files
```

- **Network note**: The first `pre-commit` run downloads external hook environments (`pre-commit-hooks`, pinned to an immutable 40-character Git commit SHA) over the network, which differs from DevType's otherwise offline-by-default developer toolchain.
- **Offline / no-Python fallback**: If `pre-commit` is unavailable in your environment, run `./Scripts/ci-hygiene.sh` directly — it runs DevType's shell, property list, release fixture, and localization checks without requiring Python or `pre-commit`.

### Required Verification Commands

Run these checks from the repository root before committing or opening a pull request:

```bash
# 1. Repo hygiene (use ./Scripts/ci-hygiene.sh if pre-commit is unavailable)
pre-commit run --all-files
./Scripts/ci-hygiene.sh

# 2. Headless SwiftPM unit test suite
./Scripts/test.sh

# 3. Full local CI pipeline (hygiene, unit tests, debug + release builds, packaging, bundle verification)
./Scripts/ci-local.sh
```

Swift builds and XCTest suites are intentionally excluded from `.pre-commit-config.yaml` to keep commits fast; always run `./Scripts/test.sh` (and `./Scripts/ci-local.sh` when preparing a PR) explicitly.

## Core Invariants & Conventions

- **Zero telemetry & offline by default**: Never add analytics, crash reporting, or usage-tracking SDKs. Any network path must be opt-in and off by default.
- **Fail-closed security**: Preserve password-field (`NSSecureTextField`), Secure Event Input, and muted-app protections. Never log or expose secret snippet values.
- **Thread safety**: AppKit UI operations must execute on `@MainActor`. Shared mutable state in `ExpanderEngine` must remain properly synchronized.
- **Commit messages**: Keep commit messages concise and focused without automated co-authorship or agent trailers (see `CONTRIBUTING.md`).

For full setup, architecture, and testing details, see [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).
