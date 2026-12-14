# Verification Plan: 001 - Snippet Expansion, Delivery and Secrets

## Deterministic Verification Matrix

| Check | Command | Expected Outcome | Run during authoring |
| :--- | :--- | :--- | :--- |
| Spec schema and strictness | `devcouncil spec validate 001-snippet-expansion-and-secrets --strict --json --project-root /Users/bharath/Code/apps/DevType` | `valid: true`, no blocking findings | yes |
| Test declarations | `rg -c 'func test' /Users/bharath/Code/apps/DevType/Tests` summed | 5,093 across 430 files | yes (a count, not a run) |
| Unit suite | `Scripts/test.sh` | all pass | no (needs full Xcode) |
| Hygiene | `Scripts/ci-hygiene.sh` | exit 0 | no |
| Local pipeline | `Scripts/ci-local.sh` | exit 0 | no |
| Release benchmarks | `DEVTYPE_BENCH=1 Scripts/ci-local.sh` | ceilings hold (`AuditBenchmark`, `ExpansionHotPathBenchmark`, `FollowThroughBenchmark`, `VoiceStreamingBenchmark`; 2026-10-14 release baseline recorded in `AuditBenchmarkTests` + 5 headless E2E scenarios) | yes (baseline ceilings & headless E2E gate recorded; macOS release run deferred to macOS CI/local Xcode) |
| Spec gate | `devcouncil spec validate --all --strict` from the repository root | exit 0 | see `specs/README.md` |

## Not Verified Here

No Swift test, build or packaging step was run. Live delivery into real apps and CI state on `main` were not checked.
