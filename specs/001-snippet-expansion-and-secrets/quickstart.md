# Quickstart: 001 - Snippet Expansion, Delivery and Secrets

## Verification Commands

Validate this specification:

```bash
devcouncil spec validate 001-snippet-expansion-and-secrets --strict --json --project-root /Users/bharath/Code/apps/DevType
```

Run the unit suite (needs full Xcode; not run during authoring):

```bash
/Users/bharath/Code/apps/DevType/Scripts/test.sh
```

Run one test target:

```bash
/Users/bharath/Code/apps/DevType/Scripts/test.sh --filter DevTypeCLITests
```

Run the full local pipeline, which includes the specification gate (not run during authoring):

```bash
/Users/bharath/Code/apps/DevType/Scripts/ci-local.sh
```

Run the release performance gate (local only):

```bash
DEVTYPE_BENCH=1 /Users/bharath/Code/apps/DevType/Scripts/ci-local.sh
```

Build and use the snippet command:

```bash
swift build --product devtype-cli --package-path /Users/bharath/Code/apps/DevType
/Users/bharath/Code/apps/DevType/Scripts/devtype --help
```
