# Agent & Local Verification Guide

Use this file as the quick reference for local hygiene, static analysis, and CI verification commands in **DevType**.

## Prerequisites

Install the static analysis tools used by CI hygiene on macOS with Homebrew:

```bash
brew install shellcheck actionlint ruff
```

Install the pinned SwiftLint and SwiftFormat binaries declared in `Scripts/swift-lint-tools.env` (SHA-256 verified):

```bash
./Scripts/install-swift-lint-tools.sh
```

Binaries are installed to `~/.cache/devtype-swift-lint-tools/bin`. `./Scripts/ci-swift-lint.sh` resolves tools from that directory automatically when they are not on `PATH`; optionally add it to your shell `PATH` for direct `swiftlint` / `swiftformat` invocations:

```bash
export PATH="$HOME/.cache/devtype-swift-lint-tools/bin:$PATH"
```

Enable the repository-local Git hooks (`.githooks/pre-commit`) and verify installation:

```bash
./Scripts/install-hooks.sh
./Scripts/install-hooks.sh --check
```

`.githooks/pre-commit` runs fast staged-file checks on commit:
- `bash -n` on staged `Scripts/*.sh`, `.githooks/*`, and `ci:local`
- `plutil -lint` on staged `*.plist`, `*.entitlements`, and `*.strings` (when `plutil` is available)
- Korean locale enum parity (`case ko`) when `Sources/ExpanderEngine/Localization/LocalizationManager.swift` is staged
- `./Scripts/ci-release-fixtures.sh` whenever any `Scripts/*` or `.githooks/*` file is staged

## Core Local Commands

- **Repo hygiene (shared by local and hosted CI):**
  ```bash
  ./Scripts/ci-hygiene.sh
  ```
  Runs `bash -n`, `shellcheck`, `python3 -m py_compile`, `ruff check`, `actionlint`, `plutil -lint`, release/publication fixtures (`./Scripts/ci-release-fixtures.sh`), and localization table parity checks.

- **Swift lint & format (shared by local and hosted CI):**
  ```bash
  ./Scripts/ci-swift-lint.sh                  # strict SwiftLint + SwiftFormat --lint (respects baselines)
  ./Scripts/ci-swift-lint.sh --fix            # apply SwiftFormat and swiftlint --fix locally
  ./Scripts/ci-swift-lint.sh --no-baseline    # full-tree check ignoring baseline files
  ./Scripts/ci-swift-lint.sh Sources/Foo.swift # check or fix explicit paths
  ```

- **DevCouncil specification validation (local CI step 0b):**
  ```bash
  ./Scripts/verify-specs.sh
  ```
  Auto-detects `devcouncil` on `PATH` and runs `devcouncil spec validate --all --strict`. When `devcouncil` is absent, it prints an explicit `SKIPPED` notice and exits `0`; set `DEVTYPE_REQUIRE_DEVCOUNCIL=1` to fail loudly instead:
  ```bash
  DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/verify-specs.sh
  ```

- **Full local CI pipeline (specs, hygiene, Swift lint, Swift unit tests, debug/release builds, packaging, bundle verification):**
  ```bash
  ./ci:local
  ```
  `./ci:local` is a thin launcher for `./Scripts/ci-local.sh`.

## Optional Local CI Strict Flags

Pass these environment flags to `./ci:local` (or `./Scripts/ci-local.sh`) to opt into strict local gates that otherwise print an explicit `SKIPPED` notice:

- **`DEVTYPE_BENCH=1`**: Runs the release benchmark regression gate (`swift test -c release`) in step 2b:
  ```bash
  DEVTYPE_BENCH=1 ./ci:local
  ```
- **`DEVTYPE_REQUIRE_FOUNDATION_MODELS=1`**: Requires Foundation Models linkage when `./Scripts/verify-packaged-bundle.sh` validates `.build/DevType.app` in step 6 (matches the macOS 26 packaging job and tagged releases):
  ```bash
  DEVTYPE_REQUIRE_FOUNDATION_MODELS=1 ./ci:local
  ```
- **`DEVTYPE_REQUIRE_DEVCOUNCIL=1`**: Fails loudly in step 0b if `devcouncil` is missing from `PATH`:
  ```bash
  DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./ci:local
  ```

## Individual Static Analysis Checks

- **Shell syntax and ShellCheck (`Scripts/*.sh`, `Scripts/devtype`, `./ci:local`):**
  ```bash
  for f in Scripts/*.sh Scripts/devtype ./ci:local; do bash -n "$f"; done
  shellcheck -x -P SCRIPTDIR -P . Scripts/*.sh Scripts/devtype ./ci:local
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
