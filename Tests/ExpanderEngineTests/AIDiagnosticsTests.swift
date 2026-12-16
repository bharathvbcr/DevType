import XCTest
@testable import ExpanderEngine

// MARK: - On-device AI diagnostics

/// Regression cover for the reporting gap that made a guardrail refusal unexplainable:
/// `mapGenerationError` discarded `GenerationError.Context.debugDescription`, nothing logged
/// the failure, and `DiagnosticReport` had no AI section — so the artifact users actually
/// paste said nothing about the model.
final class AIDiagnosticsTests: XCTestCase {

    private func makeISO() -> ISO8601DateFormatter {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso
    }

    // MARK: - Store

    func testEmptyStoreStillReportsStateRatherThanNothing() {
        let store = AIDiagnosticsStore()
        let lines = store.diagnosticLines(
            enabled: false,
            availability: "unavailable — appleIntelligenceNotEnabled",
            localeNote: "supported (en_US)",
            iso: makeISO()
        )
        let text = lines.joined(separator: "\n")

        // A quiet section must still answer "is it on, and is the model usable?".
        XCTAssertTrue(text.contains("Enabled: false"))
        XCTAssertTrue(text.contains("appleIntelligenceNotEnabled"))
        XCTAssertTrue(text.contains("Last failure: (none)"))
        XCTAssertTrue(text.contains("Last success: (none)"))
        XCTAssertTrue(text.contains("Transform timing: (none this session)"))
        XCTAssertTrue(text.contains("Selection reads: (none this session)"))
    }

    // MARK: - Transform timing runs

    func testTransformRunRingIsBoundedAndResetClearsHistory() {
        let store = AIDiagnosticsStore()
        let total = AIDiagnosticsStore.capacity + 15
        for index in 0..<total {
            store.recordTransformRun(
                AIDiagnosticsStore.TransformRun(
                    at: Date(timeIntervalSince1970: TimeInterval(index)),
                    kind: "proofread",
                    outcome: "success",
                    elapsedMilliseconds: 100 + index,
                    timeToFirstTokenMilliseconds: 40 + index,
                    generationCalls: 1,
                    policyRetries: 0,
                    chunkCount: 1,
                    usedLineRepair: false,
                    wasPrewarmed: index.isMultiple(of: 2),
                    inputCharacters: 50,
                    outputCharacters: 48
                )
            )
        }

        let runs = store.recentTransformRuns()
        XCTAssertEqual(runs.count, AIDiagnosticsStore.capacity)
        XCTAssertEqual(
            runs.last?.elapsedMilliseconds,
            100 + total - 1,
            "The transform run ring must keep the newest entries, not the oldest."
        )

        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")
        XCTAssertTrue(
            report.contains("Transform timing: \(total) runs (retained \(AIDiagnosticsStore.capacity)/\(AIDiagnosticsStore.capacity); dropped 15)"),
            report
        )

        store.reset()
        XCTAssertTrue(store.recentTransformRuns().isEmpty)
        let afterReset = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")
        XCTAssertTrue(afterReset.contains("Transform timing: (none this session)"), afterReset)
    }

    func testTransformRunSanitizesFreeFormLabelsAndRetainsZeroUserText() {
        let store = AIDiagnosticsStore()
        let secret = "my bank password is hunter2"
        let attackerControlled = "private-user-content/\(secret)"

        store.recordTransformRun(
            AIDiagnosticsStore.TransformRun(
                at: Date(timeIntervalSince1970: 1_700_000_000),
                kind: attackerControlled,
                outcome: attackerControlled,
                elapsedMilliseconds: -50,
                timeToFirstTokenMilliseconds: -10,
                generationCalls: -1,
                policyRetries: -2,
                chunkCount: -3,
                usedLineRepair: false,
                wasPrewarmed: false,
                inputCharacters: secret.count,
                outputCharacters: 0
            )
        )

        let stored = store.recentTransformRuns().last
        XCTAssertEqual(stored?.kind, "unknown")
        XCTAssertEqual(stored?.outcome, "unknown")
        XCTAssertEqual(stored?.elapsedMilliseconds, 0)
        XCTAssertEqual(stored?.timeToFirstTokenMilliseconds, 0)
        XCTAssertEqual(stored?.generationCalls, 0)
        XCTAssertEqual(stored?.policyRetries, 0)
        XCTAssertEqual(stored?.chunkCount, 0)

        let mirror = Mirror(reflecting: AIDiagnosticsStore.TransformRun(
            kind: "proofread",
            outcome: "success",
            elapsedMilliseconds: 120,
            inputCharacters: secret.count,
            outputCharacters: 12
        ))
        let fields = Set(mirror.children.compactMap(\.label))
        XCTAssertFalse(fields.contains("input"))
        XCTAssertFalse(fields.contains("output"))
        XCTAssertFalse(fields.contains("text"))
        XCTAssertTrue(fields.contains("inputCharacters"))
        XCTAssertTrue(fields.contains("outputCharacters"))

        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")
        XCTAssertFalse(report.contains(secret))
        XCTAssertFalse(report.contains("hunter2"))
        XCTAssertFalse(report.contains("private-user-content"))
        XCTAssertTrue(report.contains("inChars=\(secret.count)"), report)
    }

    func testTransformRunDiagnosticLinesSurfaceTTFTDurationRetriesAndLineRepair() {
        let store = AIDiagnosticsStore()
        store.recordTransformRun(
            AIDiagnosticsStore.TransformRun(
                at: Date(timeIntervalSince1970: 1_700_000_100),
                kind: "proofread",
                outcome: "success",
                elapsedMilliseconds: 1_250,
                timeToFirstTokenMilliseconds: 320,
                generationCalls: 1,
                policyRetries: 0,
                chunkCount: 1,
                usedLineRepair: false,
                wasPrewarmed: true,
                inputCharacters: 80,
                outputCharacters: 78
            )
        )
        store.recordTransformRun(
            AIDiagnosticsStore.TransformRun(
                at: Date(timeIntervalSince1970: 1_700_000_200),
                kind: "proofread",
                outcome: "success",
                elapsedMilliseconds: 4_200,
                timeToFirstTokenMilliseconds: 910,
                generationCalls: 5,
                policyRetries: 2,
                chunkCount: 3,
                usedLineRepair: true,
                wasPrewarmed: false,
                inputCharacters: 140,
                outputCharacters: 136
            )
        )

        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertTrue(report.contains("Transform timing: 2 runs"), report)
        XCTAssertTrue(report.contains("elapsedMs=4200"), report)
        XCTAssertTrue(report.contains("ttftMs=910"), report)
        XCTAssertTrue(report.contains("calls=5"), report)
        XCTAssertTrue(report.contains("retries=2"), report)
        XCTAssertTrue(report.contains("chunks=3"), report)
        XCTAssertTrue(report.contains("lineRepair=true"), report)
        XCTAssertTrue(report.contains("prewarmed=false"), report)
        XCTAssertTrue(report.contains("policyRetries=2"), report)
        XCTAssertTrue(report.contains("lineRepairs=1"), report)
        XCTAssertTrue(report.contains("prewarmed=1/2"), report)
        XCTAssertTrue(report.contains("ttftMs=p50:910/max:910"), report)
    }

    func testTransformRunNilTTFTAndDiscardedOutcomeDoNotCountAsFailures() {
        let store = AIDiagnosticsStore()
        store.recordTransformRun(
            AIDiagnosticsStore.TransformRun(
                at: Date(timeIntervalSince1970: 1_700_000_300),
                kind: "rewrite",
                outcome: "discarded",
                elapsedMilliseconds: 640,
                timeToFirstTokenMilliseconds: nil,
                generationCalls: 1,
                policyRetries: 0,
                chunkCount: 1,
                usedLineRepair: false,
                wasPrewarmed: false,
                inputCharacters: 95,
                outputCharacters: 0
            )
        )

        XCTAssertTrue(store.recentFailures().isEmpty)
        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")
        XCTAssertTrue(report.contains("0 succeeded, 0 failed"), report)
        XCTAssertTrue(report.contains("outcome=discarded elapsedMs=640 calls=1"), report)
        XCTAssertTrue(report.contains("ttftMs=n/a"), report)
        XCTAssertFalse(report.contains("ttftMs=0"), report)
    }

    // MARK: - Availability probes

    func testAvailabilityProbeRingSanitizesFreeFormLabelsAndRendersSummary() {
        let store = AIDiagnosticsStore()
        let leakedURL = "http://127.0.0.1:11434/secret-token-path"
        store.recordAvailabilityProbe(
            AIDiagnosticsStore.AvailabilityProbe(
                at: Date(timeIntervalSince1970: 1_700_000_400),
                outcome: leakedURL,
                elapsedMilliseconds: -25,
                hitInteractiveBudget: false,
                coalesced: false,
                interactiveBudgetMilliseconds: -10
            )
        )
        store.recordAvailabilityProbe(
            AIDiagnosticsStore.AvailabilityProbe(
                at: Date(timeIntervalSince1970: 1_700_000_401),
                outcome: "budgetExceeded",
                elapsedMilliseconds: 405,
                hitInteractiveBudget: true,
                coalesced: true,
                interactiveBudgetMilliseconds: 400
            )
        )

        let probes = store.recentAvailabilityProbes()
        XCTAssertEqual(probes.count, 2)
        XCTAssertEqual(probes[0].outcome, "unknown")
        XCTAssertEqual(probes[0].elapsedMilliseconds, 0)
        XCTAssertEqual(probes[0].interactiveBudgetMilliseconds, 0)
        XCTAssertEqual(probes[1].outcome, "budgetExceeded")
        XCTAssertEqual(probes[1].elapsedMilliseconds, 405)
        XCTAssertEqual(probes[1].interactiveBudgetMilliseconds, 400)

        let report = store.diagnosticLines(
            enabled: true,
            availability: "unavailable",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")
        XCTAssertFalse(report.contains(leakedURL))
        XCTAssertFalse(report.contains("secret-token-path"))
        XCTAssertTrue(report.contains("Availability probes: 2"), report)
        XCTAssertTrue(report.contains("outcome=budgetExceeded elapsedMs=405 budgetMs=400 hitBudget=true coalesced=true"), report)
        XCTAssertTrue(report.contains("budgetExceeded=1 coalesced=1/2"), report)

        store.reset()
        XCTAssertTrue(store.recentAvailabilityProbes().isEmpty)
    }

    // MARK: - Selection reads

    /// "Prompt Enhance says nothing is selected" was unfalsifiable from a diagnostic report:
    /// nothing recorded whether the read died on Accessibility, Secure Input, a mute, a missing
    /// focused element, or a genuinely empty selection.
    func testSelectionReadOutcomeReachesTheReport() {
        let store = AIDiagnosticsStore()
        store.recordSelectionRead(
            outcome: "secureInput",
            bundleID: "com.google.Chrome",
            candidateCount: 0,
            characters: 0
        )
        let text = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertTrue(text.contains("outcome=secureInput"))
        XCTAssertTrue(text.contains("app=com.google.Chrome"))
        XCTAssertTrue(text.contains("axCandidates=0"))
    }

    /// One failed read is noise; the same failure in the same app every time is the bug report.
    func testSelectionReadBreakdownSeparatesOneOffFromAlways() {
        let store = AIDiagnosticsStore()
        for _ in 0..<4 {
            store.recordSelectionRead(
                outcome: "emptySelection",
                bundleID: "com.microsoft.VSCode",
                candidateCount: 1,
                characters: 0
            )
        }
        store.recordSelectionRead(
            outcome: "live",
            bundleID: "com.apple.TextEdit",
            candidateCount: 2,
            characters: 42
        )
        let text = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertTrue(text.contains("Selection reads: 5"))
        XCTAssertTrue(text.contains("emptySelection=4"))
        XCTAssertTrue(text.contains("live=1"))
        XCTAssertTrue(text.contains("chars=42"), "The last read is spelled out in full.")
    }

    /// **Privacy:** the store records how much was selected, never what. A diagnostic report is
    /// pasted into issue trackers and chat.
    func testSelectionReadNeverStoresTheSelectedText() {
        let store = AIDiagnosticsStore()
        let secret = "my bank password is hunter2"
        store.recordSelectionRead(
            outcome: "live",
            bundleID: "com.apple.Safari",
            candidateCount: 1,
            characters: secret.count
        )
        let text = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertTrue(text.contains("chars=\(secret.count)"))
    }

    func testSelectionReadRingIsBounded() {
        let store = AIDiagnosticsStore()
        for index in 0..<(AIDiagnosticsStore.capacity + 25) {
            store.recordSelectionRead(
                outcome: "live",
                bundleID: "app.\(index)",
                candidateCount: 1,
                characters: index
            )
        }
        let reads = store.recentSelectionReads()
        XCTAssertEqual(reads.count, AIDiagnosticsStore.capacity)
        XCTAssertEqual(
            reads.last?.characters,
            AIDiagnosticsStore.capacity + 24,
            "The ring must keep the newest entries, not the oldest."
        )

        store.reset()
        XCTAssertTrue(store.recentSelectionReads().isEmpty)
    }

    func testCappedAIRingsReportObservedAndRetainedCountsTruthfully() {
        let store = AIDiagnosticsStore()
        let total = AIDiagnosticsStore.capacity + 31
        for index in 0..<total {
            store.recordFailure(kind: "proofread", error: "refusal", detail: "detail")
            store.recordSelectionRead(
                outcome: "emptySelection",
                bundleID: "com.example.\(index)",
                candidateCount: 1,
                characters: 0
            )
        }

        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertTrue(
            report.contains("\(total) failed (retained \(AIDiagnosticsStore.capacity)/\(AIDiagnosticsStore.capacity)"),
            report
        )
        XCTAssertTrue(
            report.contains("Selection reads: \(total) (retained \(AIDiagnosticsStore.capacity)/\(AIDiagnosticsStore.capacity)"),
            report
        )
    }

    /// Provider error prose is not a trustworthy diagnostics payload: frameworks may echo the
    /// selected text, prompt, endpoint body, or a local path. Preserve correlation/size evidence
    /// without copying the prose into the report users paste into support channels.
    func testGuardrailFailureDetailReachesTheReportAsContentFreeShape() {
        let store = AIDiagnosticsStore()
        let detail = "PRIVATE selected text /Users/person/document.txt bearer-token"
        store.recordFailure(
            kind: "promptenhance",
            error: "guardrailViolation",
            detail: detail
        )

        let text = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertTrue(text.contains("kind=promptenhance"), "Transform kind must be reported.")
        XCTAssertTrue(text.contains("error=guardrailViolation"))
        XCTAssertFalse(text.contains(detail))
        XCTAssertFalse(text.contains("PRIVATE selected text"))
        XCTAssertFalse(text.contains("bearer-token"))
        XCTAssertTrue(text.contains("detailChars=61"), text)
        XCTAssertTrue(text.contains("detailHash="), text)
    }

    func testFailureBoundaryRejectsFreeFormKindAndErrorLabels() {
        let store = AIDiagnosticsStore()
        let attackerControlled = String(repeating: "private-user-content/", count: 1_000)

        store.recordFailure(
            kind: attackerControlled,
            error: attackerControlled,
            detail: attackerControlled
        )

        let failure = store.recentFailures().last
        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: makeISO()
        ).joined(separator: "\n")
        XCTAssertEqual(failure?.kind, "unknown")
        XCTAssertEqual(failure?.error, "unknown")
        XCTAssertLessThan(failure?.detail.utf8.count ?? .max, 160)
        XCTAssertFalse(report.contains(attackerControlled))
        XCTAssertFalse(report.contains("private-user-content"))
    }

    func testMissingDetailIsStatedRatherThanBlank() {
        let store = AIDiagnosticsStore()
        store.recordFailure(kind: "proofread", error: "rateLimited", detail: "")
        let text = store.diagnosticLines(
            enabled: true, availability: "available", localeNote: nil, iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertTrue(
            text.contains("(none provided)"),
            "An empty detail must read as explicitly absent, not as a blank line."
        )
    }

    /// One refusal is noise; the same error repeating is a reproducible bug.
    func testRepeatedErrorsAreAggregated() {
        let store = AIDiagnosticsStore()
        for _ in 0..<3 {
            store.recordFailure(kind: "condense", error: "guardrailViolation", detail: "d")
        }
        store.recordFailure(kind: "expand", error: "rateLimited", detail: "d")

        let text = store.diagnosticLines(
            enabled: true, availability: "available", localeNote: nil, iso: makeISO()
        ).joined(separator: "\n")

        XCTAssertTrue(text.contains("guardrailViolation=3"), "Expected aggregated counts.")
        XCTAssertTrue(text.contains("rateLimited=1"))
    }

    func testStoreIsBoundedAndKeepsMostRecent() {
        let store = AIDiagnosticsStore()
        for i in 0..<(AIDiagnosticsStore.capacity + 10) {
            store.recordFailure(
                kind: "k\(i)",
                error: "e",
                detail: "d",
                at: Date(timeIntervalSince1970: TimeInterval(i))
            )
        }
        let failures = store.recentFailures()

        XCTAssertEqual(failures.count, AIDiagnosticsStore.capacity, "Store must stay bounded.")
        XCTAssertEqual(failures.last?.kind, "unknown")
        XCTAssertEqual(
            failures.last?.at,
            Date(timeIntervalSince1970: TimeInterval(AIDiagnosticsStore.capacity + 9)),
            "Eviction must drop the oldest entries, not the newest."
        )
    }

    func testSuccessesAndFailuresAreCountedSeparately() {
        let store = AIDiagnosticsStore()
        store.recordSuccess(kind: "proofread")
        store.recordSuccess(kind: "rewrite")
        store.recordFailure(kind: "condense", error: "guardrailViolation", detail: "d")

        XCTAssertEqual(store.successes(), 2)
        XCTAssertEqual(store.recentFailures().count, 1)

        let text = store.diagnosticLines(
            enabled: true, availability: "available", localeNote: nil, iso: makeISO()
        ).joined(separator: "\n")
        XCTAssertTrue(text.contains("2 succeeded, 1 failed"))
        XCTAssertTrue(text.contains("Last success:"))
        XCTAssertTrue(text.contains("kind=rewrite"), "Last success should name the most recent kind.")
    }

    // MARK: - Report wiring

    /// Guards the actual gap: the section must reach `formatHeader`, not merely exist.
    func testFormatHeaderRendersTheAISection() {
        let store = AIDiagnosticsStore()
        store.recordFailure(
            kind: "promptenhance",
            error: "guardrailViolation",
            detail: "flagged by safety classifier"
        )
        let aiLines = store.diagnosticLines(
            enabled: true, availability: "available", localeNote: nil, iso: makeISO()
        )

        let context = DiagnosticReport.Context(
            bundleID: "com.devtype.app",
            appPath: "/Applications/DevType.app",
            executablePath: "/Applications/DevType.app/Contents/MacOS/DevType",
            cdHash: nil,
            designatedRequirement: nil,
            snapshot: PermissionSnapshot(
                canListenTap: true,
                canUseAX: true,
                canPostEvents: true
            ),
            tapRunning: true,
            engineEnabled: true,
            secureInputActive: false,
            displayStatus: "Active",
            lastInjectOutcome: nil,
            frontmostAppName: nil,
            frontmostBundleID: nil,
            frontmostPID: nil,
            mutedApps: [],
            expandGate: DiagnosticReport.ExpandGateSnapshot(
                canUseAX: true,
                axTrusted: true,
                focusedAvailable: true,
                isSecureField: false,
                hasIMEMarkedText: false,
                shouldBlockExpand: false,
                blockReason: "ok"
            ),
            siblingPaths: [],
            macOSVersion: "Version 26.0",
            appVersion: "test",
            aiLines: aiLines
        )

        let report = DiagnosticReport.formatHeader(context)
        XCTAssertTrue(report.contains("-- On-device AI --"), "Report must carry an AI section.")
        XCTAssertTrue(report.contains("guardrailViolation"))
        XCTAssertTrue(report.contains("detailChars=28"), report)
        XCTAssertTrue(report.contains("detailHash="), report)
        XCTAssertFalse(report.contains("flagged by safety classifier"))
    }

    /// A report built without AI lines must say so rather than render an empty heading.
    func testAbsentAILinesRenderExplicitPlaceholder() {
        let context = DiagnosticReport.Context(
            bundleID: "com.devtype.app",
            appPath: "/x", executablePath: "/x",
            cdHash: nil, designatedRequirement: nil,
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
            tapRunning: true, engineEnabled: true, secureInputActive: false,
            displayStatus: "Active", lastInjectOutcome: nil,
            frontmostAppName: nil, frontmostBundleID: nil, frontmostPID: nil,
            mutedApps: [],
            expandGate: DiagnosticReport.ExpandGateSnapshot(
                canUseAX: true, axTrusted: true, focusedAvailable: true,
                isSecureField: false, hasIMEMarkedText: false,
                shouldBlockExpand: false, blockReason: "ok"
            ),
            siblingPaths: [], macOSVersion: "Version 26.0", appVersion: "test"
        )
        let report = DiagnosticReport.formatHeader(context)
        XCTAssertTrue(report.contains("-- On-device AI --"))
        XCTAssertTrue(report.contains("(not captured)"))
    }

    /// Live capture must not trap or return an empty section on any host, including
    /// macOS 14 where FoundationModels is absent and the transformer is a stub.
    func testLiveCaptureProducesUsableLinesOnAnyHost() {
        let lines = DiagnosticReport.captureAILines(store: AIDiagnosticsStore(), enabled: false)
        XCTAssertFalse(lines.isEmpty)
        let text = lines.joined(separator: "\n")
        XCTAssertTrue(text.contains("Availability:"))
        XCTAssertTrue(text.contains("Enabled: false"))
    }
}
