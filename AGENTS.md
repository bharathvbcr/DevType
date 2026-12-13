# Agent & Local Verification Guide

Use this file as the quick reference for local hygiene, static analysis, and CI verification commands in **DevType**.

## Prerequisites

Install the static analysis tools used by CI hygiene on macOS with Homebrew, and install the pinned Ruff binary:

```bash
brew install shellcheck actionlint
./Scripts/install-ruff.sh
```

`./Scripts/install-ruff.sh` installs the SHA-256-verified Ruff release pinned in `Scripts/ruff-tool.env` and `ruff.toml` under `${HOME}/.cache/devtype-ruff-tool/bin`, which `./Scripts/ci-hygiene.sh` prefers over `PATH`.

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
