# DevType Specifications

7-layer specifications in the DevCouncil format (`devcouncil spec`), describing DevType as it ships plus the evidence gaps the repository itself records (`docs/DEVELOPMENT.md`, `docs/VOICE_DICTATION.md`). DevType has no repo-local constitution; each `plan.md` judges the spec against the applicable articles of DevCouncil's `constitution.md` and marks the rest N/A. `docs/VOICE_ENGINE_REDESIGN_PLAN.md` is a historical record and is not used as a source of current behaviour.

## Active Specifications

| ID | Title | Scope | State | Entry |
| :--- | :--- | :--- | :--- | :--- |
| `001` | Snippet Expansion, Delivery and Secrets | Event tap and matching, secure-input fail-closed, injection and delivery verification, macros, secrets and clipboard, import and export, library recovery, `devtype-cli` | Shipped; benchmark and live Safari evidence open | [`001-snippet-expansion-and-secrets/spec.md`](001-snippet-expansion-and-secrets/spec.md) |
| `002` | Voice Dictation and AI Actions | Dictation sessions, four recognition routes, loopback and consent boundaries, correction pipeline, selection-gated AI actions, live-typing reconciliation | Shipped; live dictation evidence open | [`002-voice-dictation-and-ai-actions/spec.md`](002-voice-dictation-and-ai-actions/spec.md) |

## Validation

Specification validation runs in two layers:

1. **Portable baseline validator (local CI and GitHub Actions):** `python3 Scripts/validate-specs.py` runs inside `Scripts/ci-hygiene.sh`, which is executed by both `./Scripts/ci-local.sh` (step 1) and the hosted `.github/workflows/ci.yml` `lint` job. It uses only the Python 3 standard library and verifies every specification directory contains the required 7-layer files (`spec.md`, `plan.md`, `tasks.md`, `data-model.md`, `research.md`, `quickstart.md`, `verification.md`, and a non-empty `contracts/` directory), non-empty markdown content without empty sections, and matching index entries in `specs/README.md`.
2. **Optional DevCouncil strict gate (local CI step 0b):** `./Scripts/verify-specs.sh` runs `devcouncil spec validate --all --strict` automatically when `devcouncil` is on `PATH`. If `devcouncil` is not installed, it prints a loud `SKIPPED:` notice stating that only the baseline structural checks will run, so contributors are not blocked. Maintainers who want a hard failure when `devcouncil` is missing can run `DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/ci-local.sh`.

```bash
# Portable structural check (also runs in GitHub Actions)
python3 Scripts/validate-specs.py

# Optional local DevCouncil gate (auto-detects devcouncil; enforce with DEVTYPE_REQUIRE_DEVCOUNCIL=1)
./Scripts/verify-specs.sh

# If your local devcouncil predates --all, validate each spec directly:
devcouncil spec validate 001-snippet-expansion-and-secrets --strict
devcouncil spec validate 002-voice-dictation-and-ai-actions --strict
```
