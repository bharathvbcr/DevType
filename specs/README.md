# DevType Specifications

7-layer specifications in the DevCouncil format (`devcouncil spec`), describing DevType as it ships plus the evidence gaps the repository itself records (`docs/DEVELOPMENT.md`, `docs/VOICE_DICTATION.md`). DevType has no repo-local constitution; each `plan.md` judges the spec against the applicable articles of DevCouncil's `constitution.md` and marks the rest N/A. `docs/VOICE_ENGINE_REDESIGN_PLAN.md` is a historical record and is not used as a source of current behaviour.

## Active Specifications

| ID | Title | Scope | State | Entry |
| :--- | :--- | :--- | :--- | :--- |
| `001` | Snippet Expansion, Delivery and Secrets | Event tap and matching, secure-input fail-closed, injection and delivery verification, macros, secrets and clipboard, import and export, library recovery, `devtype-cli` | Shipped; benchmark and live Safari evidence open | [`001-snippet-expansion-and-secrets/spec.md`](001-snippet-expansion-and-secrets/spec.md) |
| `002` | Voice Dictation and AI Actions | Dictation sessions, four recognition routes, loopback and consent boundaries, correction pipeline, selection-gated AI actions, live-typing reconciliation | Shipped; live dictation evidence open | [`002-voice-dictation-and-ai-actions/spec.md`](002-voice-dictation-and-ai-actions/spec.md) |

## Validation

The gate runs `devcouncil spec validate --all --strict` from the repository root and is step 0b of `Scripts/ci-local.sh`. It needs the `devcouncil` binary on `PATH` and fails loudly without it. It is deliberately not in `Scripts/ci-hygiene.sh`, which GitHub Actions also runs, because hosted runners do not carry the binary. If your `devcouncil` predates `--all`, validate each spec instead:

```bash
devcouncil spec validate 001-snippet-expansion-and-secrets --strict
devcouncil spec validate 002-voice-dictation-and-ai-actions --strict
```
