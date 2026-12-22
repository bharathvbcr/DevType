# Agent & Local Verification Guide

Use this file as the quick reference for local hygiene, static analysis, and CI verification commands in **DevType**.

## Prerequisites

1. Install the static analysis tools used by CI hygiene on macOS with Homebrew, and install the pinned Ruff binary:

   ```bash
   brew install shellcheck actionlint
   ./Scripts/install-ruff.sh
   ```

   `./Scripts/install-ruff.sh` installs the SHA-256-verified Ruff release pinned in `Scripts/ruff-tool.env` and `ruff.toml` under `${HOME}/.cache/devtype-ruff-tool/bin`, which `./Scripts/ci-hygiene.sh` prefers over `PATH`.

2. Install the pinned `SwiftLint` and `SwiftFormat` binaries declared in `Scripts/swift-lint-tools.env` (downloaded and SHA-256-verified into `~/.cache/devtype-swift-lint-tools/bin`):

   ```bash
   ./Scripts/install-swift-lint-tools.sh
   ```

   `./Scripts/ci-swift-lint.sh` automatically falls back to `~/.cache/devtype-swift-lint-tools/bin` when `swiftlint` or `swiftformat` is not on `PATH`. If a different version is already installed on `PATH`, prepend `~/.cache/devtype-swift-lint-tools/bin` to `PATH` (or set `SWIFTLINT_BIN` / `SWIFTFORMAT_BIN`) so the pinned binaries are selected.

3. Enable repository-local Git hooks (recommended on a fresh checkout):

   ```bash
   ./Scripts/install-hooks.sh
   ```

## Core Local Commands

- **Repo hygiene (shared by local and hosted CI):**
  ```bash
  ./Scripts/ci-hygiene.sh
  ```
  Runs `bash -n`, `shellcheck`, `python3 -m py_compile`, `ruff check`, `actionlint`, `plutil -lint`, release/publication fixtures (`./Scripts/ci-release-fixtures.sh`), and localization table parity checks.

- **Swift lint and format (shared by local and hosted CI):**
  ```bash
  ./Scripts/ci-swift-lint.sh                          # strict lint + format check (with baselines if present)
  ./Scripts/ci-swift-lint.sh --fix                    # apply swiftformat and swiftlint --fix locally
  ./Scripts/ci-swift-lint.sh --no-baseline            # full-tree check ignoring baseline files
  ./Scripts/ci-swift-lint.sh Sources/ Tests/          # check or fix explicit paths
  ```
  Enforces pinned `SwiftLint --strict` (`.swiftlint.yml`) and `SwiftFormat --lint` (`.swiftformat`) versions from `Scripts/swift-lint-tools.env`.

- **Full local CI pipeline (stale module-cache purge, spec gate, hygiene, Swift lint, Swift unit tests, debug/release builds, packaging, bundle verification):**
  ```bash
  ./ci:local
  ```
  Optional strict flags for `./ci:local` (and `./Scripts/ci-local.sh`):
  - `DEVTYPE_BENCH=1 ./ci:local` — runs the release benchmark regression gate (step 2b; skipped with a `SKIPPED:` notice when unset).
  - `DEVTYPE_REQUIRE_FOUNDATION_MODELS=1 ./ci:local` — requires weak-linked `FoundationModels.framework` in `Scripts/verify-packaged-bundle.sh` (step 6), matching the `xcode-27` CI packaging job and tagged releases.
  - `DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./ci:local` — fails loudly if `devcouncil` is not on `PATH` during step 0b (`Scripts/verify-specs.sh`).

## Git Hooks

Configure and verify repository-local Git hooks (`core.hooksPath=.githooks`):

```bash
./Scripts/install-hooks.sh          # set local core.hooksPath=.githooks and ensure .githooks/pre-commit is executable
./Scripts/install-hooks.sh --check  # verify active hook configuration without modifying Git config
```

`.githooks/pre-commit` runs fast staged-file hygiene checks (intentionally excluding Swift compilation and XCTest suites):

- `bash -n` syntax checks on staged `Scripts/*.sh`, `.githooks/*`, and `ci:local`.
- `plutil -lint` on staged `*.plist`, `*.entitlements`, and `*.strings` (when `plutil` is available).
- Korean localization enum check (`case ko`) when `Sources/ExpanderEngine/Localization/LocalizationManager.swift` is staged.
- `./Scripts/ci-release-fixtures.sh` when staged files touch `Scripts/*` or `.githooks/*`.

## Specification Validation

Run DevCouncil specification validation directly (also invoked as local-only step 0b of `./ci:local`, outside `Scripts/ci-hygiene.sh`):

```bash
./Scripts/verify-specs.sh                             # runs `devcouncil spec validate --all --strict` when on PATH
DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/verify-specs.sh  # fail loudly instead of skipping when `devcouncil` is absent
```

When `devcouncil` is absent from `PATH` and `DEVTYPE_REQUIRE_DEVCOUNCIL` is not `1`, `./Scripts/verify-specs.sh` prints an explicit `SKIPPED:` notice and exits `0`.

- **AI evaluation unit tests (headless, runs on macOS 15 and Xcode 27):**
  ```bash
  ./Scripts/test.sh --filter AIEvalCoreTests
  ```

- **Live 23-kind Apple Intelligence evaluation harness (Apple Silicon macOS 26+ with Apple Intelligence enabled):**
  ```bash
  swift run AIEvalHarness --trials 3 --baseline Eval/baseline.json \
    --json-out /tmp/ai-eval-scorecard.json --markdown-out /tmp/ai-eval-scorecard.md
  ```

## Individual Static Analysis Checks

- **Shell syntax and ShellCheck (`Scripts/*.sh`, `Scripts/devtype`, `.githooks/*`, `./ci:local`):**
  ```bash
  for f in Scripts/*.sh Scripts/devtype .githooks/* ./ci:local; do bash -n "$f"; done
  shellcheck -x -P SCRIPTDIR -P . Scripts/*.sh Scripts/devtype .githooks/* ./ci:local
  ```

- **Python syntax check (without leaving `__pycache__` in the worktree):**
  ```bash
  PYTHONPYCACHEPREFIX="$(mktemp -d)" python3 -m py_compile Scripts/*.py
  ```

- **Python lint (`ruff`):**
  ```bash
  ruff check --no-cache Scripts/*.py
  ```

- **GitHub Actions workflow and composite action lint (`actionlint`):**
  ```bash
  actionlint
  ```

## Notes

- Keep the worktree clean after running `./Scripts/ci-hygiene.sh` (`git status` should report no untracked bytecode or cache files).
- Do not suppress `shellcheck` or `ruff` rules globally; fix the underlying defect or use a narrow, justified inline directive only when matching literal source text.
- See `docs/DEVELOPMENT.md` for full Swift testing, packaging, and release procedures.
