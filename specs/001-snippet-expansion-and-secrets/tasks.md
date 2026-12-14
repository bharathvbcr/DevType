# Tasks: 001 - Snippet Expansion, Delivery and Secrets

## Phase 1: Matching and Event Tap (Shipped)
- [x] [T-001] [US1] Intercept keystrokes on a dedicated run-loop thread and pass through everything that is not a trigger prefix `Sources/ExpanderEngine/Engine/EventTapEngine.swift` `Sources/ExpanderEngine/Engine/TapRunLoopThread.swift` `Sources/ExpanderEngine/Engine/TypeAheadBuffer.swift`
- [x] [T-002] [P] [US1] Resolve triggers with a prefix index and deterministic shadowing rules `Sources/ExpanderEngine/Matching/AbbreviationMatcher.swift` `Sources/ExpanderEngine/Matching/TriggerPrefixIndex.swift` `Tests/ExpanderEngineTests/TriggerPrefixScanTests.swift` tests: Scripts/test.sh --filter TriggerPrefixScanTests
- [x] [T-003] [P] [US1] Reverse a recent expansion with Backspace `Sources/ExpanderEngine/Engine/ExpansionUndoPolicy.swift` `Tests/ExpanderEngineTests/UndoBackspaceReinjectTests.swift`
- [x] [T-004] [P] [US2] Yield the tap during secure input and in muted apps `Sources/ExpanderEngine/Engine/SecureInputMonitor.swift` `Sources/ExpanderEngine/Models/AppMuteStore.swift` `Tests/ExpanderEngineTests/SecureInputMonitorLifecycleTests.swift`

## Phase 2: Delivery (Shipped)
- [x] [T-005] [US3] Serialise delivery through one pipeline using accessibility writes or paste chords `Sources/ExpanderEngine/Engine/TextInjectionPipeline.swift` `Sources/ExpanderEngine/Engine/AXTextWriter.swift` `Sources/ExpanderEngine/Engine/HIDKeyPoster.swift` `Sources/ExpanderEngine/Engine/PasteboardBroker.swift`
- [x] [T-006] [P] [US3] Verify delivery and refuse to call an unconfirmable write a success `Sources/ExpanderEngine/Engine/DeliveryVerifier.swift` `Tests/ExpanderEngineTests/AXUnconfirmableDeliveryTests.swift` `Tests/ExpanderEngineTests/DeliveryVerifierTests.swift`
- [x] [T-007] [P] [US3] Hold the clipboard until restoring it is safe `Sources/ExpanderEngine/Engine/PasteboardBroker.swift` `Tests/ExpanderEngineTests/ClipboardResidencyTests.swift` tests: Scripts/test.sh --filter ClipboardResidencyTests

## Phase 3: Macros (Shipped)
- [x] [T-008] [US4] Parse and render the template grammar with bounded scanning `Sources/ExpanderEngine/Macros/MacroParser.swift` `Sources/ExpanderEngine/Macros/MacroRenderer.swift` `Tests/ExpanderEngineTests/MacroParserScanBoundTests.swift` `Tests/ExpanderEngineTests/MacroHardeningTests.swift`
- [x] [T-009] [P] [US4] Resolve nested snippets by eligibility and never resolve a secret `Sources/ExpanderEngine/Matching/NestedSnippetResolver.swift` `Tests/ExpanderEngineTests/NestedSnippetResolverAdversarialTests.swift` tests: Scripts/test.sh --filter NestedSnippetResolverAdversarialTests

## Phase 4: Secrets (Shipped)
- [x] [T-010] [US5] Keep secrets as independent value-free records with values in a separate store `Sources/ExpanderEngine/Models/SecretModel.swift` `Sources/ExpanderEngine/Models/SecretStore.swift` `Tests/ExpanderEngineTests/IndependentSecretTests.swift` `SECRETS.md`
- [x] [T-011] [P] [US5] Copy a secret deliberately with concealment markers and a bounded clear deadline `Sources/ExpanderEngine/Engine/SecretClipboard.swift` `Tests/ExpanderEngineTests/SecretClipboardWriteFailureTests.swift` tests: Scripts/test.sh --filter SecretClipboardWriteFailureTests
- [x] [T-012] [P] [US5] Serialise secret edits under an archive lock with compensation `Tests/ExpanderEngineTests/SecretArchiveLockTests.swift` `Tests/DevTypeAppTests/SecretEditConcurrencyTests.swift` `Tests/DevTypeAppTests/SecretMenuFlowArchiveLockTests.swift`
- [x] [T-013] [P] [US5] Route the status item to secret copy when a password field has focus `Tests/DevTypeAppTests/StatusItemInteractionTests.swift` `Tests/DevTypeAppTests/StatusItemPresentationTests.swift`

## Phase 5: Library, Import and Export (Shipped)
- [x] [T-014] [US6] Import TextExpander bundles and Espanso YAML inside their own directory `Sources/ExpanderEngine/Sync/EspansoImporter.swift` `Sources/ExpanderEngine/Sync/TEImporter.swift` `Sources/ExpanderEngine/Sync/BoundedYAML.swift` `Tests/ExpanderEngineTests/EspansoImportContainmentTests.swift`
- [x] [T-015] [P] [US6] Export to JSON, YAML, Espanso folder and CSV without secrets `Sources/ExpanderEngine/Sync/SnippetExporter.swift` `Tests/ExpanderEngineTests/EspansoImageExportAttackTests.swift`
- [x] [T-016] [P] [US6] Recover from conflicting, damaged or restored libraries `Sources/ExpanderEngine/Models/LibraryConflictRecovery.swift` `Sources/ExpanderEngine/Models/LibraryBackupStore.swift` `Tests/ExpanderEngineTests/LibraryConflictRecoveryTests.swift` `Tests/ExpanderEngineTests/LibraryRestoreRecoveryTests.swift`

## Phase 6: CLI (Shipped)
- [x] [T-017] [US7] Expose the library through an in-process command with JSON output and a secret-free in-memory backing store `Sources/DevTypeCLI` `Sources/DevTypeCLIApp/main.swift` `Scripts/devtype` `Tests/DevTypeCLITests/DevTypeCLITests.swift` tests: Scripts/test.sh --filter DevTypeCLITests

## Phase 7: Gates (Shipped)
- [x] [T-018] [US1] Run lint, suite, builds, packaging and bundle verification in one local pipeline `Scripts/ci-local.sh` `Scripts/ci-hygiene.sh` `Scripts/verify-packaged-bundle.sh`
- [x] [T-019] [P] [US1] Gate release performance ceilings behind an explicit opt-in that announces its skip `Tests/ExpanderEngineTests/AuditBenchmarkTests.swift` `Tests/ExpanderEngineTests/BenchmarkGate.swift` `Scripts/ci-local.sh`
- [x] [T-020] [P] [US1] Validate the specifications from the local pipeline only, not from hosted CI `Scripts/ci-local.sh` `specs/README.md`

## Phase 8: Open Work Recorded in the Repository
- [x] [T-021] [P] [US1] Record a run of the release benchmark gate (`DEVTYPE_BENCH=1`), which hosted CI never executes `Scripts/ci-local.sh` `docs/DEVELOPMENT.md` `Tests/ExpanderEngineTests/AuditBenchmarkTests.swift` `Tests/ExpanderEngineTests/ExpansionHotPathBenchmarkTests.swift` `docs/benchmarks/devtype-claims.json`
- [ ] [T-022] [P] [US3] Record a live Safari harness run against an installed build of the current commit, which is hand-launched and never runs in CI `Scripts/safari-harness.sh` `Sources/SafariHarness` `Sources/SafariHarnessCore` `docs/DEVELOPMENT.md`
