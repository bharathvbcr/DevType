# Agent & Local Verification Guide

Use this file as the quick reference for local hygiene, static analysis, and CI verification commands in **DevType**.

## Prerequisites

Install the static analysis tools used by CI hygiene on macOS with Homebrew:

```bash
brew install shellcheck actionlint ruff
```

## Core Local Commands

- **Repo hygiene (shared by local and hosted CI):**
  ```bash
  ./Scripts/ci-hygiene.sh
  ```
  Runs `bash -n`, `shellcheck`, `python3 -m py_compile`, `ruff check`, `actionlint`, `plutil -lint`, release/publication fixtures (`./Scripts/ci-release-fixtures.sh`), and localization table parity checks.

- **Full local CI pipeline (hygiene, Swift unit tests, debug/release builds, packaging, bundle verification):**
  ```bash
  ./ci:local
  ```

- **AI evaluation unit tests (headless, runs on macOS 14 and macOS 26):**
  ```bash
  ./Scripts/test.sh --filter AIEvalCoreTests
  ```

- **Live 23-kind Apple Intelligence evaluation harness (Apple Silicon macOS 26+ with Apple Intelligence enabled):**
  ```bash
  swift run AIEvalHarness --trials 3 --baseline Eval/baseline.json \
    --json-out /tmp/ai-eval-scorecard.json --markdown-out /tmp/ai-eval-scorecard.md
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
