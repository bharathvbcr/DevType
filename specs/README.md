# DevType Specifications

7-layer specifications in the DevCouncil format (`devcouncil spec`), describing DevType as it ships plus the evidence gaps the repository itself records (`docs/DEVELOPMENT.md`, `docs/VOICE_DICTATION.md`). DevType has no repo-local constitution; each `plan.md` judges the spec against the applicable articles of DevCouncil's `constitution.md` and marks the rest N/A. `docs/VOICE_ENGINE_REDESIGN_PLAN.md` is a historical record and is not used as a source of current behaviour.

## Active Specifications

| ID | Title | Scope | State | Entry |
| :--- | :--- | :--- | :--- | :--- |
| `001` | Snippet Expansion, Delivery and Secrets | Event tap and matching, secure-input fail-closed, injection and delivery verification, macros, secrets and clipboard, import and export, library recovery, `devtype-cli` | Shipped; benchmark and live Safari evidence open | [`001-snippet-expansion-and-secrets/spec.md`](001-snippet-expansion-and-secrets/spec.md) |
| `002` | Voice Dictation and AI Actions | Dictation sessions, four recognition routes, loopback and consent boundaries, correction pipeline, selection-gated AI actions, live-typing reconciliation | Shipped; live dictation evidence open | [`002-voice-dictation-and-ai-actions/spec.md`](002-voice-dictation-and-ai-actions/spec.md) |

## Validation

Step 0b of `Scripts/ci-local.sh` delegates to `Scripts/verify-specs.sh`, which runs `devcouncil spec validate --all --strict` from the repository root automatically whenever `devcouncil` is on `PATH` and propagates any non-zero exit code.

When `devcouncil` is absent from `PATH`:
- By default, `Scripts/verify-specs.sh` prints an explicit `SKIPPED:` notice and continues so contributors without `devcouncil` can still run `./Scripts/ci-local.sh` and `./ci:local`.
- With `DEVTYPE_REQUIRE_DEVCOUNCIL=1` (for strict maintainer and release checks), `Scripts/verify-specs.sh` fails loudly with a non-zero exit code:

```bash
DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/ci-local.sh
```

Specification validation is deliberately not in `Scripts/ci-hygiene.sh`, which GitHub Actions also runs, because hosted runners do not carry the `devcouncil` binary (hosted CI still verifies the gate contract via `Scripts/test-verify-specs.sh` inside `Scripts/ci-release-fixtures.sh`). If your `devcouncil` predates `--all`, validate each spec instead:

```bash
devcouncil spec validate 001-snippet-expansion-and-secrets --strict
devcouncil spec validate 002-voice-dictation-and-ai-actions --strict
```
