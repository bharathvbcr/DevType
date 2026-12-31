import AIEvalCore
import ExpanderEngine
import Foundation
import XCTest

final class CloudAIEvalTests: XCTestCase {
    override func tearDown() {
        CloudCassetteReplayStore.shared.reset()
        super.tearDown()
    }

    func testCLIOptionsParseCloudAndCloudReplayFlags() throws {
        let live = try EvalCLIOptions.parse([
            "--backend", "cloud",
            "--provider", "anthropic",
            "--model", "claude-3-5-haiku-latest",
            "--baseline", "Eval/cloud-anthropic-baseline.json",
            "--max-requests", "120",
            "--max-tokens-budget", "150000"
        ])
        XCTAssertEqual(live.backend, .cloud)
        XCTAssertEqual(live.cloudProvider, .anthropic)
        XCTAssertEqual(live.model, "claude-3-5-haiku-latest")
        XCTAssertEqual(live.baselinePath, "Eval/cloud-anthropic-baseline.json")
        XCTAssertEqual(live.maxRequests, 120)
        XCTAssertEqual(live.maxTokensBudget, 150_000)
        XCTAssertFalse(live.skipPIICorpus)

        let replay = try EvalCLIOptions.parse([
            "--backend", "cloud-replay",
            "--provider", "openrouter",
            "--cassette-dir", "/tmp/cassettes",
            "--pii-corpus", "/tmp/pii.json",
            "--skip-pii-corpus"
        ])
        XCTAssertEqual(replay.backend, .cloudReplay)
        XCTAssertEqual(replay.cloudProvider, .openrouter)
        XCTAssertEqual(replay.cassetteDirectory, "/tmp/cassettes")
        XCTAssertEqual(replay.piiCorpusPath, "/tmp/pii.json")
        XCTAssertTrue(replay.skipPIICorpus)

        XCTAssertThrowsError(
            try EvalCLIOptions.parse(["--backend", "cloud", "--provider", "unknown-vendor"])
        ) { error in
            XCTAssertEqual(error as? EvalCLIOptionsError, .invalidProvider("unknown-vendor"))
        }
        XCTAssertThrowsError(try EvalCLIOptions.parse(["--backend", "cloud"])) { error in
            XCTAssertEqual(error as? EvalCLIOptionsError, .missingProvider)
        }
    }

    func testAllBundledCloudCassettesLoadAndPassSanitizer() throws {
        let cassettes = try CloudReplayCassette.loadAllBundled()
        XCTAssertEqual(cassettes.count, CloudAIProvider.allCases.count)
        for provider in CloudAIProvider.allCases {
            let cassette = try XCTUnwrap(cassettes[provider], "Missing bundled cassette for \(provider.rawValue)")
            XCTAssertEqual(cassette.cloudProvider, provider)
            try CloudCassetteSanitizer.validate(cassette)
            let payloads = cassette.entries.flatMap(\.sseChunks)
                .flatMap { $0.components(separatedBy: "\n") }
                .filter { $0.hasPrefix("data: {") }
            XCTAssertFalse(payloads.isEmpty)
            for payload in payloads {
                XCTAssertNoThrow(
                    try JSONSerialization.jsonObject(with: Data(payload.dropFirst(6).utf8)),
                    "\(cassette.provider): \(payload)"
                )
            }
            XCTAssertFalse(cassette.entries.isEmpty)
        }
    }

    func testCloudCassetteSanitizerRejectsSecretsRawPIIAndUnsanitizedFlags() {
        let unsanitized = CloudReplayCassette(
            provider: "openai",
            model: "gpt-4o-mini",
            sanitized: false,
            recordedAt: "2026-12-29T00:00:00Z",
            entries: [
                CloudReplayEntry(
                    id: "entry-1",
                    kind: "proofread",
                    matchSubstring: "hello",
                    sseChunks: ["data: [DONE]\n\n"],
                    nonStreamingBody: "{}"
                )
            ]
        )
        XCTAssertThrowsError(try CloudCassetteSanitizer.validate(unsanitized)) { error in
            XCTAssertEqual(error as? CloudReplayCassetteError, .unsanitizedCassette("openai"))
        }

        let withRawPII = CloudReplayCassette(
            provider: "openai",
            model: "gpt-4o-mini",
            sanitized: true,
            recordedAt: "2026-12-29T00:00:00Z",
            entries: [
                CloudReplayEntry(
                    id: "entry-pii",
                    kind: "proofread",
                    matchSubstring: "hello",
                    sseChunks: ["data: contact alex.morgan@example.com\n\n"],
                    nonStreamingBody: "{}"
                )
            ]
        )
        XCTAssertThrowsError(try CloudCassetteSanitizer.validate(withRawPII)) { error in
            guard case .rawPIIDetected(let entryID, let count) = error as? CloudReplayCassetteError else {
                return XCTFail("Expected rawPIIDetected error, got \(error)")
            }
            XCTAssertEqual(entryID, "entry-pii")
            XCTAssertGreaterThan(count, 0)
        }

        let withBearerSecret = CloudReplayCassette(
            provider: "openai",
            model: "gpt-4o-mini",
            sanitized: true,
            recordedAt: "2026-12-29T00:00:00Z",
            entries: [
                CloudReplayEntry(
                    id: "entry-secret",
                    kind: "proofread",
                    matchSubstring: "hello",
                    sseChunks: ["Bearer sk-live-1234567890abcdef123456\n\n"],
                    nonStreamingBody: "{}"
                )
            ]
        )
        XCTAssertThrowsError(try CloudCassetteSanitizer.validate(withBearerSecret)) { error in
            guard case .secretDetected(let entryID, _) = error as? CloudReplayCassetteError else {
                return XCTFail("Expected secretDetected error, got \(error)")
            }
            XCTAssertEqual(entryID, "entry-secret")
        }
    }

    func testOfflineSSEReplayRoundTripsAllFourProvidersWithPIIPlaceholderIntegrity() async throws {
        let replaySession = CloudEndpointSecurity.makeSession(
            protocolClasses: [CloudCassetteReplayURLProtocol.self]
        )
        let input = "acount holder alex.morgan@example.com (phone +1 555-019-2834) verfied card 4111-1111-1111-1111 and tax ID 123-45-6789."

        for provider in CloudAIProvider.allCases {
            let cassette = try CloudReplayCassette.load(for: provider)
            CloudCassetteReplayStore.shared.install([cassette])

            let cloudBackend = CloudHTTPTransformBackend(
                providerSelection: { provider },
                modelProvider: { _ in cassette.model },
                apiKeyStateProvider: { requested in
                    requested == provider ? .available("replay-offline-fixture-token") : .missing
                },
                uploadAuthorized: { true },
                sessionProvider: { replaySession }
            )
            let router = AITransformRouter(
                appleBackend: nil,
                embeddedBackend: nil,
                cloudBackend: cloudBackend,
                cloudAvailabilityProvider: { cloudBackend.synchronousAvailability() },
                providerModeProvider: { .cloudProvider },
                isEnabledProvider: { true }
            )
            let executor = BackendAITransformExecutor(backend: router, preferStreaming: true)
            let outcome = await executor.transformWithDiagnostics(
                kind: .proofread,
                input: input,
                customInstructions: nil
            )
            let output = try outcome.result.get()
            XCTAssertTrue(output.contains("alex.morgan@example.com"), provider.rawValue)
            XCTAssertTrue(output.contains("+1 555-019-2834"), provider.rawValue)
            XCTAssertTrue(output.contains("4111-1111-1111-1111"), provider.rawValue)
            XCTAssertTrue(output.contains("123-45-6789"), provider.rawValue)
            XCTAssertFalse(output.contains("[[DT_"), provider.rawValue)
            XCTAssertEqual(outcome.routeMetadata?.placeholderIntegrityWarning, false, provider.rawValue)
            XCTAssertEqual(outcome.routeMetadata?.didFallbackToOnDevice, false, provider.rawValue)
            XCTAssertNotNil(outcome.transformRun, provider.rawValue)
        }
    }

    func testBundledPIICorpusAndDeterministicGraderEnforcePlaceholderIntegrity() throws {
        let piiCorpus = try EvalCorpus.loadBundledPIIPlaceholderCorpus()
        try piiCorpus.validate(requireAllKinds: false)
        XCTAssertGreaterThanOrEqual(piiCorpus.cases.count, 4)

        let firstCase = try XCTUnwrap(piiCorpus.cases.first)
        let cleanMetadata = AITransformRouteMetadata(
            locality: .cloud,
            redactedItemCount: 2,
            placeholderIntegrityWarning: false,
            didFallbackToOnDevice: false
        )
        let passing = DeterministicGrader.grade(
            evalCase: firstCase,
            output: "Please contact alex.morgan@example.com or call (555) 010-4821 for billing help.",
            routeMetadata: cleanMetadata
        )
        XCTAssertTrue(passing.passed, "Expected clean restored output to pass: \(passing.failedChecks)")

        let warningMetadata = AITransformRouteMetadata(
            locality: .cloud,
            redactedItemCount: 2,
            placeholderIntegrityWarning: true,
            didFallbackToOnDevice: false
        )
        let flagged = DeterministicGrader.grade(
            evalCase: firstCase,
            output: "Please contact alex.morgan@example.com or call (555) 010-4821 for billing help.",
            routeMetadata: warningMetadata
        )
        XCTAssertFalse(flagged.passed)
        XCTAssertTrue(flagged.failedChecks.contains { $0.name == "placeholder_integrity_warning" })

        let leakedPlaceholder = DeterministicGrader.grade(
            evalCase: firstCase,
            output: "Please contact [[DT_EMAIL_1]] or call (555) 010-4821 for billing help.",
            routeMetadata: cleanMetadata
        )
        XCTAssertFalse(leakedPlaceholder.passed)
        XCTAssertTrue(leakedPlaceholder.failedChecks.contains { $0.name == "no_unrestored_placeholders" })
        XCTAssertTrue(leakedPlaceholder.failedChecks.contains { $0.name == "exact_pii_restoration" })
    }

    func testCommittedCloudBaselinesValidateAcrossAllFourProviders() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        for provider in CloudAIProvider.allCases {
            let url = repoRoot.appendingPathComponent("Eval/cloud-\(provider.rawValue)-baseline.json")
            let baseline = try EvalBaseline.load(from: url)
            try baseline.validate()
            XCTAssertEqual(baseline.schemaVersion, 2, provider.rawValue)
            XCTAssertEqual(baseline.kinds.count, 24, provider.rawValue)
            XCTAssertEqual(baseline.latencyBenchmarks?.count, StreamingLatencyMetricID.all.count, provider.rawValue)
            let piiRule = try XCTUnwrap(baseline.placeholderIntegrity, "Missing placeholderIntegrity for \(provider.rawValue)")
            XCTAssertEqual(piiRule.minPassRate, 1.0, provider.rawValue)
            XCTAssertEqual(piiRule.maxWarnings, 0, provider.rawValue)
            XCTAssertEqual(baseline.provenance?.provisional, true, provider.rawValue)
        }
    }

    func testEvalRunnerEnforcesBudgetsRetriesTransientErrorsAndEmitsCloudDiagnostics() async throws {
        let evalCase = EvalCase(
            id: "proofread.cloud",
            kind: "proofread",
            stratum: "prose",
            title: "Cloud proofread",
            input: "thanks for you're help",
            expected: DeterministicExpectations(
                requiredSubstrings: ["your help"],
                forbiddenSubstrings: ["you're"],
                mustDifferFromInput: true
            )
        )
        let corpus = EvalCorpus(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            description: "Cloud test corpus",
            cases: [evalCase]
        )
        let piiCase = EvalCase(
            id: "pii.cloud",
            kind: "proofread",
            stratum: "pii_placeholder",
            title: "Cloud PII round-trip",
            input: "email alex.morgan@example.com for biling",
            expected: DeterministicExpectations(
                requiredSubstrings: ["alex.morgan@example.com", "billing"],
                forbiddenSubstrings: ["biling", "[[DT_"],
                mustDifferFromInput: true,
                requirePlaceholderIntegrity: true,
                expectedRestoredTokens: ["alex.morgan@example.com"]
            )
        )
        let piiCorpus = EvalCorpus(
            schemaVersion: 2,
            corpusVersion: "1.0.0-pii",
            description: "Cloud PII test corpus",
            cases: [piiCase]
        )

        let executor = CloudSequenceExecutor(outcomes: [
            AITransformExecutionOutcome(result: .failure(.rateLimited)),
            AITransformExecutionOutcome(
                result: .success("Thanks for your help."),
                routeMetadata: AITransformRouteMetadata(
                    locality: .cloud,
                    redactedItemCount: 0,
                    placeholderIntegrityWarning: false,
                    didFallbackToOnDevice: false
                ),
                transformRun: AIDiagnosticsStore.TransformRun(
                    kind: "proofread",
                    outcome: "success",
                    elapsedMilliseconds: 420,
                    timeToFirstTokenMilliseconds: 130,
                    generationCalls: 1,
                    policyRetries: 0,
                    chunkCount: 1
                )
            ),
            AITransformExecutionOutcome(
                result: .success("Email alex.morgan@example.com for billing."),
                routeMetadata: AITransformRouteMetadata(
                    locality: .cloud,
                    redactedItemCount: 1,
                    placeholderIntegrityWarning: false,
                    didFallbackToOnDevice: false
                ),
                transformRun: AIDiagnosticsStore.TransformRun(
                    kind: "proofread",
                    outcome: "success",
                    elapsedMilliseconds: 510,
                    timeToFirstTokenMilliseconds: 160,
                    generationCalls: 1,
                    policyRetries: 1,
                    chunkCount: 1
                )
            )
        ])

        let runner = EvalRunner(executor: executor, sleep: { _ in })
        let scorecard = try await runner.run(
            corpus: corpus,
            baseline: EvalBaseline.strictDefault,
            configuration: EvalRunnerConfiguration(
                trials: 1,
                maxDeferralRetries: 2,
                deferralBackoffNanoseconds: 0,
                judgeEnabled: false,
                kindFilter: .proofread,
                maxRequests: 10,
                maxTokensBudget: 10_000
            ),
            piiCorpus: piiCorpus,
            metadata: EvalRunMetadata(
                generatedAtISO8601: "2026-12-29T00:00:00Z",
                osVersion: "macOS 26.0",
                backend: "cloud:openai",
                model: "gpt-4o-mini"
            )
        )

        XCTAssertTrue(scorecard.gate.passed, "Expected cloud eval to pass: \(scorecard.gate.failures)")
        let pii = try XCTUnwrap(scorecard.placeholderIntegrity)
        XCTAssertEqual(pii.totalTrials, 1)
        XCTAssertEqual(pii.passedTrials, 1)
        XCTAssertEqual(pii.warningCount, 0)

        let diag = try XCTUnwrap(scorecard.cloudDiagnostics)
        XCTAssertEqual(diag.totalRequests, 3)
        XCTAssertEqual(diag.totalDeferralRetries, 1)
        XCTAssertEqual(diag.totalPolicyRetries, 1)
        XCTAssertEqual(diag.fallbackToOnDeviceCount, 0)
        XCTAssertEqual(diag.ttftMilliseconds?.sampleCount, 2)
        XCTAssertEqual(diag.totalLatencyMilliseconds?.sampleCount, 2)

        let markdown = EvalScorecardMarkdown.render(scorecard)
        XCTAssertTrue(markdown.contains("## PII Placeholder Integrity"))
        XCTAssertTrue(markdown.contains("## Cloud Diagnostics & Latency Summary"))

        // Hard request budget cap must throw rather than silently skip.
        let cappedExecutor = CloudSequenceExecutor(outcomes: [
            AITransformExecutionOutcome(result: .success("Thanks for your help.")),
            AITransformExecutionOutcome(result: .success("Thanks for your help."))
        ])
        let cappedRunner = EvalRunner(executor: cappedExecutor, sleep: { _ in })
        do {
            _ = try await cappedRunner.run(
                corpus: corpus,
                baseline: EvalBaseline.strictDefault,
                configuration: EvalRunnerConfiguration(
                    trials: 2,
                    maxDeferralRetries: 0,
                    deferralBackoffNanoseconds: 0,
                    judgeEnabled: false,
                    kindFilter: .proofread,
                    maxRequests: 1
                )
            )
            XCTFail("Expected requestBudgetExceeded error")
        } catch let error as EvalRunnerBudgetError {
            XCTAssertEqual(error, .requestBudgetExceeded(executed: 2, maxRequests: 1))
        }
    }

    /// The backend retries a transient HTTP failure on its own. Those calls are billed, so they count.
    func testRequestBudgetCountsRetriesMadeInsideTheBackend() async throws {
        let retried = AITransformExecutionOutcome(
            result: .success("Thanks for your help."),
            transformRun: AIDiagnosticsStore.TransformRun(
                kind: "proofread",
                outcome: "success",
                elapsedMilliseconds: 420,
                generationCalls: 2,
                policyRetries: 0,
                chunkCount: 1
            )
        )

        let withinBudget = try await runProofreadCase(outcomes: [retried], maxRequests: 2)
        XCTAssertEqual(withinBudget.cloudDiagnostics?.totalRequests, 2)

        do {
            _ = try await runProofreadCase(outcomes: [retried], maxRequests: 1)
            XCTFail("Expected requestBudgetExceeded error")
        } catch let error as EvalRunnerBudgetError {
            XCTAssertEqual(error, .requestBudgetExceeded(executed: 2, maxRequests: 1))
        }
    }

    func testPlaceholderGateHonorsMaxWarningsAndMarksScorecardRow() async throws {
        let summary = PlaceholderIntegritySummary(
            totalTrials: 4,
            passedTrials: 4,
            passRate: 1.0,
            warningCount: 1,
            unexpectedErrorCount: 0,
            deferralRetryCount: 0
        )
        func verdict(maxWarnings: Int) -> GateVerdict {
            EvalGateEvaluator.evaluate(
                summaries: [],
                placeholderIntegrity: summary,
                baseline: EvalBaseline(
                    kinds: [:],
                    placeholderIntegrity: PlaceholderIntegrityBaseline(maxWarnings: maxWarnings)
                ),
                judgeEnabled: false
            )
        }
        XCTAssertFalse(verdict(maxWarnings: 0).passed)
        XCTAssertTrue(verdict(maxWarnings: 1).passed)

        // One PII case whose restored output lost the address must fail the gate and its table row.
        let piiCase = EvalCase(
            id: "pii.lost",
            kind: "proofread",
            stratum: "pii_placeholder",
            title: "Lost placeholder",
            input: "email alex.morgan@example.com for biling",
            expected: DeterministicExpectations(
                requirePlaceholderIntegrity: true,
                expectedRestoredTokens: ["alex.morgan@example.com"]
            )
        )
        let scorecard = try await runProofreadCase(
            outcomes: [
                AITransformExecutionOutcome(result: .success("Thanks for your help.")),
                AITransformExecutionOutcome(result: .success("Email them for billing."))
            ],
            maxRequests: 2,
            piiCorpus: EvalCorpus(
                schemaVersion: 2,
                corpusVersion: "1.0.0-pii",
                description: "Lost placeholder corpus",
                cases: [piiCase]
            )
        )
        XCTAssertFalse(scorecard.gate.passed)
        XCTAssertTrue(
            EvalScorecardMarkdown.render(scorecard).contains("| 0/1 | 0.0% | 0 | 0 | 0 | FAIL |")
        )
    }

    private func runProofreadCase(
        outcomes: [AITransformExecutionOutcome],
        maxRequests: Int,
        piiCorpus: EvalCorpus? = nil
    ) async throws -> EvalScorecard {
        let evalCase = EvalCase(
            id: "proofread.cloud",
            kind: "proofread",
            stratum: "prose",
            title: "Cloud proofread",
            input: "thanks for you're help",
            expected: DeterministicExpectations(requiredSubstrings: ["your help"])
        )
        let runner = EvalRunner(executor: CloudSequenceExecutor(outcomes: outcomes), sleep: { _ in })
        return try await runner.run(
            corpus: EvalCorpus(
                schemaVersion: 2,
                corpusVersion: "2.0.0",
                description: "Cloud test corpus",
                cases: [evalCase]
            ),
            baseline: EvalBaseline.strictDefault,
            configuration: EvalRunnerConfiguration(
                trials: 1,
                maxDeferralRetries: 0,
                deferralBackoffNanoseconds: 0,
                judgeEnabled: false,
                kindFilter: .proofread,
                maxRequests: maxRequests
            ),
            piiCorpus: piiCorpus
        )
    }
}

private actor CloudSequenceExecutor: AITransformExecutor {
    private var queue: [AITransformExecutionOutcome]

    init(outcomes: [AITransformExecutionOutcome]) {
        queue = outcomes
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        let outcome = await transformWithDiagnostics(
            kind: kind,
            input: input,
            customInstructions: customInstructions
        )
        return outcome.result
    }

    func transformWithDiagnostics(
        kind _: AITransformKind,
        input _: String,
        customInstructions _: String?
    ) async -> AITransformExecutionOutcome {
        if queue.isEmpty {
            return AITransformExecutionOutcome(result: .failure(.unknown("exhausted")))
        }
        return queue.removeFirst()
    }
}
