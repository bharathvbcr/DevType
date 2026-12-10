# DevType Agent & Contributor Guide

This file documents the canonical local and CI commands for linting, formatting, building, and testing **DevType**. All commands mirror `.github/workflows/ci.yml` and `Scripts/ci-local.sh` with zero external binary installers beyond full Xcode.

## SwiftPM Target Layout

`Package.swift` defines 15 targets:
- **12 Swift targets** (linted and formatted):
  - Source targets: `ExpanderEngine`, `DevTypeAppCore`, `DevTypeApp`, `SafariHarnessCore`, `SafariHarness`, `DevTypeCLI`, `DevTypeCLIApp`
  - Test & support targets: `SourceTreeTestSupport`, `ExpanderEngineTests`, `DevTypeAppTests`, `SafariHarnessCoreTests`, `DevTypeCLITests`
- **3 Objective-C targets** (explicitly excluded from Swift linting and formatting):
  - `DevTypeSafety` (`Sources/DevTypeSafety`)
  - `TestWindowShield` (`Tests/TestWindowShield`)
  - `DevTypeSafetyOrderFrontTests` (`Tests/DevTypeSafetyOrderFrontTests`)

## Swift Linting & Formatting (SwiftPM Command Plugins)

`Package.swift` and `Package.resolved` pin `SwiftLintPlugins` (`0.65.1`) and `swift-format` (`600.0.0`) as **command plugins** only. They are never attached as build-tool plugins and are never linked into shipped product targets (`ExpanderEngine`, `DevTypeAppCore`, `DevTypeApp`, `DevTypeCLI`, `DevTypeCLIApp`).

### Recommended Wrapper (Local & CI Parity)

```bash
# Read-only strict lint and format verification (exits non-zero on any warning or diff)
./Scripts/ci-swift-lint.sh

# Auto-fix SwiftLint violations and format all 12 Swift targets in place
# (passes --allow-writing-to-package-directory only in --fix mode)
./Scripts/ci-swift-lint.sh --fix

# Optional: write/refresh .swiftlint-baseline.json during phased rollout
./Scripts/ci-swift-lint.sh --write-baseline
```

### Direct `swift package plugin` Invocations

```bash
# Strict read-only SwiftLint check
swift package plugin swiftlint lint --strict --config .swiftlint.yml

# Strict read-only swift-format lint across all 12 Swift targets
swift package plugin lint-source-code --swift-format-configuration .swift-format \
  --target ExpanderEngine --target DevTypeAppCore --target DevTypeApp \
  --target SafariHarnessCore --target SafariHarness --target DevTypeCLI \
  --target DevTypeCLIApp --target SourceTreeTestSupport \
  --target ExpanderEngineTests --target DevTypeAppTests \
  --target SafariHarnessCoreTests --target DevTypeCLITests

# In-place SwiftLint autocorrect (explicit write permission)
swift package plugin --allow-writing-to-package-directory \
  swiftlint lint --fix --config .swiftlint.yml

# In-place swift-format formatting across all 12 Swift targets (explicit write permission)
swift package plugin --allow-writing-to-package-directory \
  format-source-code --swift-format-configuration .swift-format \
  --target ExpanderEngine --target DevTypeAppCore --target DevTypeApp \
  --target SafariHarnessCore --target SafariHarness --target DevTypeCLI \
  --target DevTypeCLIApp --target SourceTreeTestSupport \
  --target ExpanderEngineTests --target DevTypeAppTests \
  --target SafariHarnessCoreTests --target DevTypeCLITests
```

### Configuration & Phased Rollout

- `.swiftlint.yml` and `.swift-format` at the repository root match DevType's 4-space indentation and exclude the 3 Objective-C targets.
- For phased rollout across legacy files, if `.swiftlint-baseline.json` exists at the repository root, `Scripts/ci-swift-lint.sh` automatically passes `--baseline .swiftlint-baseline.json` so CI blocks any newly introduced violation immediately while legacy violations are burned down in dedicated baseline/cleanup commits.

## Hygiene, Build & Test Commands

```bash
# Repo hygiene (shell syntax, plists, release fixtures, localization parity)
./Scripts/ci-hygiene.sh

# Headless unit test suite
./Scripts/test.sh

# Full local CI pipeline (hygiene + Swift lint/format + unit tests + debug/release builds + packaging)
./Scripts/ci-local.sh
```

## Guardrails

- **No build-tool plugins on targets**: Keep `SwiftLintPlugins` and `swift-format` as command plugins so `swift build`, `swift test`, and `Scripts/package-app.sh` are not slowed down or disrupted.
- **No plugin dependencies in shipped products**: `DevType.app` and `devtype-cli` must ship zero additional runtime code.
- **Strict mode in CI**: Never bypass plugins or suppress warnings in `.github/workflows/ci.yml` or `Scripts/ci-swift-lint.sh`.
- **Zero telemetry**: Never add analytics, crash-reporting, or network-accessing telemetry packages.
- **Cache isolation**: Hosted CI restores `.build` via `.github/actions/swift-build-cache` keyed by runner label, Xcode version, and `Package.resolved` hash. First plugin runs after a `Package.resolved` update compile `swift-format` into `.build` and warm the cache for subsequent runs.
