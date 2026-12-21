import AIEvalCore
import ExpanderEngine
import Foundation
import XCTest

final class AIEvalCoreTests: XCTestCase {

    // MARK: - Corpus & Baseline Coverage

    func testBundledCorpusCoversAll23ModelBackedKindsAndLandingPageExample() throws {
        let corpus = try EvalCorpus.loadBundledDefault()
        try corpus.validate(requireAllKinds: true)

        XCTAssertEqual(EvalCorpus.allModelBackedKinds.count, 23)
        let coveredKinds = Set(corpus.cases.compactMap(\.transformKind))
        XCTAssertEqual(coveredKinds, Set(EvalCorpus.allModelBackedKinds).union([.custom]))
        XCTAssertTrue(coveredKinds.contains(.custom))
        XCTAssertFalse(coveredKinds.contains(.removeMarkdown))

        let landingPageCase = try XCTUnwrap(corpus.cases.first { $0.id == "proofread.landing-page-typo" })
        XCTAssertEqual(landingPageCase.transformKind, .proofread)
        XCTAssertEqual(landingPageCase.input, "thanks for you\u{2019}re help")

        let gradePass = DeterministicGrader.grade(evalCase: landingPageCase, output: "Thanks for your help.")
        XCTAssertTrue(gradePass.passed, "Expected landing page correction to pass: \(gradePass.failedChecks)")

        let gradeVerbatim = DeterministicGrader.grade(evalCase: landingPageCase, output: landingPageCase.input)
        XCTAssertFalse(gradeVerbatim.passed, "Returning broken typo verbatim must fail proofread rubric")
    }

    func testStrictDefaultBaselineCoversAll23KindsAndEnforces100PercentOnStrictFormats() throws {
        let baseline = EvalBaseline.strictDefault
        try baseline.validate()

        for kind in EvalCorpus.strictObjectiveKinds {
            let rule = baseline.threshold(for: kind)
            XCTAssertEqual(rule.minPassRate, 1.0, accuracy: 1e-9, "\(kind.rawValue) must require 100%")
        }
    }

    // MARK: - Deterministic Rubrics

    func testToJsonDeterministicRubric() {
        let evalCase = EvalCase(
            id: "tojson.test",
            kind: "tojson",
            title: "JSON format",
            input: "Service: auth-api, Port: 8443",
            expected: DeterministicExpectations(
                requiredSubstrings: ["auth-api", "8443"],
                mustDifferFromInput: true,
                requireValidJSON: true
            )
        )

        let good = DeterministicGrader.grade(
            evalCase: evalCase,
            output: "{\"service\":\"auth-api\",\"port\":8443}"
        )
        XCTAssertTrue(good.passed)

        let bad = DeterministicGrader.grade(
            evalCase: evalCase,
            output: "Here is your JSON: {service: auth-api, port: 8443}"
        )
        XCTAssertFalse(bad.passed)
        XCTAssertTrue(bad.failedChecks.contains { $0.name == "valid_json" })
    }

    func testToTableDeterministicRubric() {
        let evalCase = EvalCase(
            id: "totable.test",
            kind: "totable",
            title: "GFM table",
            input: "macOS 14: Stub AI\nmacOS 26: Live AI",
            expected: DeterministicExpectations(
                requiredSubstrings: ["macOS 14", "macOS 26"],
                mustDifferFromInput: true,
                requireMarkdownTable: true
            )
        )

        let table = """
        | OS | Mode |
        | --- | --- |
        | macOS 14 | Stub AI |
        | macOS 26 | Live AI |
        """
        XCTAssertTrue(DeterministicGrader.grade(evalCase: evalCase, output: table).passed)

        let broken = "macOS 14 - Stub AI\nmacOS 26 - Live AI"
        let badGrade = DeterministicGrader.grade(evalCase: evalCase, output: broken)
        XCTAssertFalse(badGrade.passed)
        XCTAssertTrue(badGrade.failedChecks.contains { $0.name == "valid_markdown_table" })
    }

    func testGitCommitMessageDeterministicRubric() {
        let evalCase = EvalCase(
            id: "gitcommit.test",
            kind: "gitcommit",
            title: "Conventional commit",
            input: "Fix clipboard race condition during paste",
            expected: DeterministicExpectations(
                mustDifferFromInput: true,
                requireConventionalCommit: true,
                maxSubjectLength: 72
            )
        )

        let good = DeterministicGrader.grade(
            evalCase: evalCase,
            output: "fix(clipboard): prevent race condition during paste"
        )
        XCTAssertTrue(good.passed)

        let nonConventional = DeterministicGrader.grade(
            evalCase: evalCase,
            output: "Updated clipboard code to fix race condition"
        )
        XCTAssertFalse(nonConventional.passed)

        let tooLong = DeterministicGrader.grade(
            evalCase: evalCase,
            output: "fix(clipboard): this commit subject line is intentionally far longer than seventy-two characters"
        )
        XCTAssertFalse(tooLong.passed)
    }

    func testUniversalGuardsCatchPromptEchoAndScriptViolations() {
        let evalCase = EvalCase(
            id: "proofread.guard",
            kind: "proofread",
            title: "Guardrails",
            input: "i went to teh store",
            expected: DeterministicExpectations(mustDifferFromInput: true)
        )

        let echoed = DeterministicGrader.grade(
            evalCase: evalCase,
            output: "Proofread the text below. Return it corrected, in its own language: I went to the store."
        )
        XCTAssertFalse(echoed.passed)
        XCTAssertTrue(echoed.failedChecks.contains { $0.name == "no_prompt_echo" })

        let wrongScript = DeterministicGrader.grade(
            evalCase: evalCase,
            output: "\u{092E}\u{0948}\u{0902} \u{0926}\u{0941}\u{0915}\u{093E}\u{0928} \u{0917}\u{092F}\u{093E}"
        )
        XCTAssertFalse(wrongScript.passed)
        XCTAssertTrue(wrongScript.failedChecks.contains { $0.name == "script_policy" })
    }

    // MARK: - Judge Layer

    func testJudgeNeverReplacesDeterministicRubricsOnStrictObjectiveKinds() {
        let criteria = JudgeExpectations(objective: "test")
        for kind in EvalCorpus.strictObjectiveKinds {
            XCTAssertFalse(JudgeGrader.shouldJudge(kind: kind, criteria: criteria))
        }
        for kind in EvalCorpus.subjectiveKinds {
            XCTAssertTrue(JudgeGrader.shouldJudge(kind: kind, criteria: criteria))
        }
    }

    func testJudgeVerdictParsingAndThresholding() {
        let criteria = JudgeExpectations(
            objective: "Formal tone",
            minTone: 4.0,
            minFaithfulness: 4.0,
            minConciseness: 3.5
        )
        let passingJSON = """
        {"tone": 4, "faithfulness": 5, "conciseness": 4, "rationale": "Clear and professional."}
        """
        let passing = JudgeGrader.parseVerdict(from: passingJSON, criteria: criteria)
        XCTAssertEqual(passing?.passed, true)
        XCTAssertEqual(passing?.promptVersion, JudgePrompt.version)

        let failingJSON = """
        {"tone": 2, "faithfulness": 5, "conciseness": 4, "rationale": "Too casual."}
        """
        let failing = JudgeGrader.parseVerdict(from: failingJSON, criteria: criteria)
        XCTAssertEqual(failing?.passed, false)

        XCTAssertNil(JudgeGrader.parseVerdict(from: "{\"tone\": 9, \"faithfulness\": 5, \"conciseness\": 4, \"rationale\": \"out of bounds\"}", criteria: criteria))
    }

    // MARK: - Multi-Trial Runner, Deferral Retries, and Baseline Gate

    func testRunnerRetriesTransientSystemDeferralsAndPassesWhenRecovered() async throws {
        let evalCase = EvalCase(
            id: "proofread.retry",
            kind: "proofread",
            title: "Retry on deferredBySystem",
            input: "thanks for you\u{2019}re help",
            expected: DeterministicExpectations(
                requiredSubstrings: ["Thanks", "your", "help"],
                forbiddenSubstrings: ["you\u{2019}re"],
                mustDifferFromInput: true,
                preserveLineStructure: true,
                requireTerminalPunctuation: true
            )
        )
        let corpus = EvalCorpus(
            schemaVersion: 1,
            corpusVersion: "1.0.0",
            description: "Single case retry test",
            cases: [evalCase]
        )
        let executor = MockTransformExecutor(responses: [
            .failure(.deferredBySystem),
            .failure(.deferredBySystem),
            .success("Thanks for your help."),
            .success("Thanks for your help.")
        ])
        let runner = EvalRunner(executor: executor, judge: nil, sleep: { _ in })
        let config = EvalRunnerConfiguration(
            trials: 2,
            maxDeferralRetries: 3,
            deferralBackoffNanoseconds: 0,
            judgeEnabled: false,
            kindFilter: .proofread
        )

        let scorecard = try await runner.run(
            corpus: corpus,
            baseline: EvalBaseline.strictDefault,
            configuration: config
        )

        XCTAssertTrue(scorecard.gate.passed)
        XCTAssertEqual(scorecard.kindSummaries.count, 1)
        XCTAssertEqual(scorecard.kindSummaries[0].passedTrials, 2)
        XCTAssertEqual(scorecard.kindSummaries[0].deferralRetryCount, 2)
        XCTAssertEqual(scorecard.kindSummaries[0].unexpectedErrorCount, 0)
    }

    func testRunnerFailsGateWhenDeferralRetryCeilingExhaustedOrUnexpectedErrorOccurs() async throws {
        let evalCase = EvalCase(
            id: "proofread.exhaust",
            kind: "proofread",
            title: "Exhausted deferral retries",
            input: "thanks for you\u{2019}re help",
            expected: DeterministicExpectations(mustDifferFromInput: true)
        )
        let corpus = EvalCorpus(
            schemaVersion: 1,
            corpusVersion: "1.0.0",
            description: "Exhaustion test",
            cases: [evalCase]
        )
        let executor = MockTransformExecutor(responses: [
            .failure(.deferredBySystem),
            .failure(.deferredBySystem),
            .failure(.deferredBySystem)
        ])
        let runner = EvalRunner(executor: executor, judge: nil, sleep: { _ in })
        let config = EvalRunnerConfiguration(
            trials: 1,
            maxDeferralRetries: 2,
            deferralBackoffNanoseconds: 0,
            judgeEnabled: false,
            kindFilter: .proofread
        )

        let scorecard = try await runner.run(
            corpus: corpus,
            baseline: EvalBaseline.strictDefault,
            configuration: config
        )

        XCTAssertFalse(scorecard.gate.passed)
        XCTAssertEqual(scorecard.kindSummaries[0].deferralRetryCount, 2)
        XCTAssertEqual(scorecard.kindSummaries[0].unexpectedErrorCount, 1)
        XCTAssertTrue(scorecard.gate.failures.contains { $0.reason.contains("unexpected AITransformError") })
    }

    func testHybridSubjectiveScoringAndScorecardRendering() async throws {
        let evalCase = EvalCase(
            id: "formal.test",
            kind: "formal",
            title: "Formal rewrite",
            input: "Hey team, can u pls send the Q3 numbers?",
            expected: DeterministicExpectations(
                requiredSubstrings: ["Q3"],
                forbiddenSubstrings: ["pls"],
                mustDifferFromInput: true
            ),
            judgeCriteria: JudgeExpectations(
                objective: "Professional formal register",
                minTone: 4.0,
                minFaithfulness: 4.0,
                minConciseness: 3.5
            )
        )
        let corpus = EvalCorpus(
            schemaVersion: 1,
            corpusVersion: "1.0.0",
            description: "Subjective test",
            cases: [evalCase]
        )
        let executor = MockTransformExecutor(responses: [
            .success("Hello team, could you please share the Q3 figures at your earliest convenience?"),
            .success("Hello team, could you please send over the Q3 figures when convenient?")
        ])
        let judge = MockSubjectiveJudge(verdict: JudgeVerdict(
            tone: 5,
            faithfulness: 5,
            conciseness: 4,
            rationale: "Polite and accurate.",
            passed: true
        ))
        let runner = EvalRunner(executor: executor, judge: judge, sleep: { _ in })
        let config = EvalRunnerConfiguration(
            trials: 2,
            maxDeferralRetries: 1,
            deferralBackoffNanoseconds: 0,
            judgeEnabled: true,
            kindFilter: .formal
        )

        let scorecard = try await runner.run(
            corpus: corpus,
            baseline: EvalBaseline.strictDefault,
            configuration: config,
            metadata: EvalRunMetadata(
                generatedAtISO8601: "2026-12-13T18:00:00Z",
                osVersion: "macOS 26.0",
                gitSHA: "abc1234",
                gitRef: "main"
            )
        )

        XCTAssertTrue(scorecard.gate.passed)
        let jsonData = try scorecard.encodeJSON()
        let decoded = try JSONDecoder().decode(EvalScorecard.self, from: jsonData)
        XCTAssertEqual(decoded, scorecard)

        let markdown = EvalScorecardMarkdown.render(scorecard)
        XCTAssertTrue(markdown.contains("DevType Live AI Evaluation Scorecard (PASS)"))
        XCTAssertTrue(markdown.contains("| `formal` | 2/2 | 100.0% |"))
        XCTAssertTrue(markdown.contains("5.0 / 5.0 / 4.0"))
    }

    func testCLIOptionParsing() throws {
        let parsed = try EvalCLIOptions.parse([
            "--trials", "5",
            "--baseline", "Eval/baseline.json",
            "--json-out", "/tmp/out.json",
            "--markdown-out", "/tmp/out.md",
            "--kind", "proofread",
            "--deferral-retries", "4",
            "--deferral-backoff-ms", "250",
            "--skip-judge",
            "--skip-pipelines",
            "--skip-latency-benchmarks"
        ])
        XCTAssertEqual(parsed.trials, 5)
        XCTAssertEqual(parsed.baselinePath, "Eval/baseline.json")
        XCTAssertEqual(parsed.jsonOutPath, "/tmp/out.json")
        XCTAssertEqual(parsed.markdownOutPath, "/tmp/out.md")
        XCTAssertEqual(parsed.kindFilter, .proofread)
        XCTAssertEqual(parsed.maxDeferralRetries, 4)
        XCTAssertEqual(parsed.deferralBackoffMilliseconds, 250)
        XCTAssertTrue(parsed.skipJudge)
        XCTAssertTrue(parsed.skipPipelines)
        XCTAssertTrue(parsed.skipLatencyBenchmarks)
        XCTAssertEqual(parsed.backend, .apple)
        XCTAssertNil(parsed.endpoint)
        XCTAssertNil(parsed.model)

        let localParsed = try EvalCLIOptions.parse([
            "--backend", "local",
            "--endpoint", "http://127.0.0.1:11434/api/chat",
            "--model", "llama3.2:3b",
            "--trials", "1"
        ])
        XCTAssertEqual(localParsed.backend, .local)
        XCTAssertEqual(localParsed.endpoint, "http://127.0.0.1:11434/api/chat")
        XCTAssertEqual(localParsed.model, "llama3.2:3b")

        let routerParsed = try EvalCLIOptions.parse(["--backend", "router"])
        XCTAssertEqual(routerParsed.backend, .router)

        let customKindParsed = try EvalCLIOptions.parse(["--kind", "custom"])
        XCTAssertEqual(customKindParsed.kindFilter, .custom)

        XCTAssertThrowsError(try EvalCLIOptions.parse(["--backend", "cloud"]))
        XCTAssertThrowsError(try EvalCLIOptions.parse(["--kind", "removemarkdown"]))
        XCTAssertThrowsError(try EvalCLIOptions.parse(["--trials", "0"]))
    }

    func testCustomCaseValidationAcceptsNonEmptyInstructionsAndRejectsMissingOrBlank() throws {
        let validCase = EvalCase(
            id: "custom.valid",
            kind: "custom",
            stratum: "prose",
            title: "Valid custom case",
            input: "We shipped the release today.",
            customInstructions: "Rewrite as a one-line changelog entry.",
            expected: DeterministicExpectations(mustDifferFromInput: true)
        )
        let validCorpus = EvalCorpus(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            description: "Valid custom corpus",
            cases: [validCase]
        )
        XCTAssertNoThrow(try validCorpus.validate(requireAllKinds: false))

        let missingCase = EvalCase(
            id: "custom.missing",
            kind: "custom",
            title: "Missing custom instructions",
            input: "We shipped the release today.",
            expected: DeterministicExpectations(mustDifferFromInput: true)
        )
        let missingCorpus = EvalCorpus(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            description: "Missing custom instructions",
            cases: [missingCase]
        )
        XCTAssertThrowsError(try missingCorpus.validate(requireAllKinds: false)) { error in
            guard case EvalCorpusError.invalidCase(let id, _) = error else {
                XCTFail("Expected EvalCorpusError.invalidCase, got \(error)")
                return
            }
            XCTAssertEqual(id, "custom.missing")
        }

        let blankCase = EvalCase(
            id: "custom.blank",
            kind: "custom",
            title: "Blank custom instructions",
            input: "We shipped the release today.",
            customInstructions: "   \n\t ",
            expected: DeterministicExpectations(mustDifferFromInput: true)
        )
        let blankCorpus = EvalCorpus(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            description: "Blank custom instructions",
            cases: [blankCase]
        )
        XCTAssertThrowsError(try blankCorpus.validate(requireAllKinds: false)) { error in
            guard case EvalCorpusError.invalidCase(let id, _) = error else {
                XCTFail("Expected EvalCorpusError.invalidCase, got \(error)")
                return
            }
            XCTAssertEqual(id, "custom.blank")
        }
    }

    func testBundledCorpusV2IsStratifiedWithAtLeastFiveCasesPerKind() throws {
        let corpus = try EvalCorpus.loadBundledDefault()
        try corpus.validate(requireAllKinds: true)

        XCTAssertEqual(corpus.schemaVersion, 2)
        XCTAssertEqual(corpus.corpusVersion, "2.0.0")
        XCTAssertGreaterThanOrEqual(corpus.cases.count, 120)

        var countsByKind: [AITransformKind: Int] = [:]
        var strataSeen = Set<String>()
        for evalCase in corpus.cases {
            if let kind = evalCase.transformKind {
                countsByKind[kind, default: 0] += 1
            }
            if let stratum = evalCase.stratum {
                strataSeen.insert(stratum)
            }
        }
        for kind in EvalCorpus.allModelBackedKinds + [.custom] {
            XCTAssertGreaterThanOrEqual(
                countsByKind[kind, default: 0],
                5,
                "Expected at least 5 stratified cases for \(kind.rawValue)"
            )
        }
        XCTAssertTrue(strataSeen.isSuperset(of: ["prose", "code_formatting", "multilingual", "boundary"]))
    }

    func testCommittedBaselineV2ValidatesProvenancePipelinesAndLatency() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let baselineURL = repoRoot.appendingPathComponent("Eval/baseline.json")
        let baseline = try EvalBaseline.load(from: baselineURL)
        try baseline.validate()

        XCTAssertEqual(baseline.schemaVersion, 2)
        XCTAssertEqual(baseline.corpusVersion, "2.0.0")
        XCTAssertEqual(baseline.kinds.count, 24)
        XCTAssertNotNil(baseline.kinds[AITransformKind.custom.rawValue])
        XCTAssertEqual(baseline.pipelines?.count, 3)
        XCTAssertEqual(baseline.latencyBenchmarks?.count, StreamingLatencyMetricID.all.count)

        let provenance = try XCTUnwrap(baseline.provenance)
        XCTAssertFalse(provenance.gitSHA.isEmpty)
        XCTAssertFalse(provenance.osVersion.isEmpty)
        XCTAssertFalse(provenance.hardwareModel.isEmpty)
        XCTAssertGreaterThanOrEqual(provenance.trialsPerCase, 1)

        // Schema v2 without provenance must be rejected.
        let invalidBaseline = EvalBaseline(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            judgePromptVersion: "1.0.0",
            defaultTrials: 3,
            maxDeferralRetries: 3,
            defaultMaxRegression: 0.1,
            provenance: nil,
            kinds: baseline.kinds,
            pipelines: baseline.pipelines,
            latencyBenchmarks: baseline.latencyBenchmarks
        )
        XCTAssertThrowsError(try invalidBaseline.validate())
    }

    func testProvisionalBaselineGatesLatencyOnTheCeilingOnly() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let baseline = try EvalBaseline.load(from: repoRoot.appendingPathComponent("Eval/baseline.json"))
        // No self-hosted run backs the committed latency numbers yet, so the committed
        // baseline must say so and keep main's previous absolute ceilings.
        let provenance = try XCTUnwrap(baseline.provenance)
        XCTAssertTrue(provenance.provisional)
        XCTAssertFalse(baseline.enforcesLatencyRegression)
        let expectedCeilings: [String: Double] = [
            StreamingLatencyMetricID.singleShotColdTTFT: 15_000,
            StreamingLatencyMetricID.singleShotColdTotal: 30_000,
            StreamingLatencyMetricID.singleShotPrewarmedTTFT: 15_000,
            StreamingLatencyMetricID.singleShotPrewarmedTotal: 30_000,
            StreamingLatencyMetricID.multiLineProofreadTotal: 60_000
        ]
        for (metricID, ceiling) in expectedCeilings {
            XCTAssertEqual(baseline.latencyThreshold(for: metricID).ceilingMs, ceiling, metricID)
        }

        let rule = baseline.latencyThreshold(for: StreamingLatencyMetricID.singleShotColdTTFT)
        let measured = rule.baselineMs * 3
        let provisional = StreamingLatencyBenchmarkRunner.evaluateMetric(
            id: StreamingLatencyMetricID.singleShotColdTTFT,
            label: "cold ttft",
            measuredMs: measured,
            rule: rule,
            enforceRegression: false
        )
        XCTAssertTrue(provisional.passed, provisional.failureReason ?? "")
        XCTAssertEqual(provisional.allowedMs, rule.ceilingMs)
        let measuredGate = StreamingLatencyBenchmarkRunner.evaluateMetric(
            id: StreamingLatencyMetricID.singleShotColdTTFT,
            label: "cold ttft",
            measuredMs: measured,
            rule: rule,
            enforceRegression: true
        )
        XCTAssertFalse(measuredGate.passed)
        let overCeiling = StreamingLatencyBenchmarkRunner.evaluateMetric(
            id: StreamingLatencyMetricID.singleShotColdTTFT,
            label: "cold ttft",
            measuredMs: (rule.ceilingMs ?? 0) + 1,
            rule: rule,
            enforceRegression: false
        )
        XCTAssertFalse(overCeiling.passed)

        // A measured baseline (no `provisional` key) enforces the regression bound.
        let measuredProvenance = try JSONDecoder().decode(
            BaselineProvenance.self,
            from: Data(#"{"gitSHA":"abc","measuredAtISO8601":"2026-12-15T00:00:00Z","osVersion":"macOS 26.0","hardwareModel":"Mac16,1","trialsPerCase":3}"#.utf8)
        )
        XCTAssertFalse(measuredProvenance.provisional)
    }

    func testNonTransformEvalRunnerRetriesDeferralsAndComputesSummaries() async throws {
        let paletteCorpus = try PaletteRoutingCorpus.loadBundledDefault()
        let voiceCorpus = try VoiceCorrectionCorpus.loadBundledDefault()
        let taggingCorpus = try SnippetTaggingCorpus.loadBundledDefault()

        let paletteMock = MockPaletteRoutingExecutor(deferFirstCall: true)
        let voiceMock = MockVoiceCorrectionExecutor()
        let taggingMock = MockSnippetTaggingExecutor()

        let runner = NonTransformEvalRunner(
            paletteExecutor: paletteMock,
            voiceExecutor: voiceMock,
            taggingExecutor: taggingMock,
            sleep: { _ in }
        )

        let summaries = await runner.runAll(
            paletteCorpus: paletteCorpus,
            voiceCorpus: voiceCorpus,
            taggingCorpus: taggingCorpus,
            baseline: EvalBaseline.strictDefault,
            maxDeferralRetries: 2,
            deferralBackoffNanoseconds: 0
        )

        XCTAssertEqual(summaries.map(\.feature), NonTransformEvalRunner.allPipelineFeatures)
        XCTAssertEqual(summaries[0].deferralRetryCount, 1)
        XCTAssertEqual(summaries[0].passRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(summaries[1].passRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(summaries[2].passRate, 1.0, accuracy: 1e-9)

        let verdict = EvalGateEvaluator.evaluate(
            summaries: [],
            pipelineSummaries: summaries,
            baseline: EvalBaseline.strictDefault,
            judgeEnabled: false
        )
        XCTAssertTrue(verdict.passed, "Expected passing pipelines to pass gate: \(verdict.failures)")
    }

    func testStreamingLatencyBenchmarkRunnerEmitsBenchLinesAndGatesRegressions() async throws {
        // Every "fast" figure sits under its EvalBaseline.strictDefault baseline (650 / 1450 /
        // 280 / 950 / 2600 ms), so all five metrics pass their regression bound.
        let fastExecutor = MockStreamingBenchmarkExecutor(
            coldTTFTMs: 600.0,
            coldTotalMs: 1_400.0,
            warmTTFTMs: 250.0,
            warmTotalMs: 1_000.0,
            multiLineTotalMs: 2_500.0,
            deferFirstCall: true
        )
        let runner = StreamingLatencyBenchmarkRunner(
            executor: fastExecutor,
            sleep: { _ in }
        )
        let fastResults = await runner.run(
            baseline: EvalBaseline.strictDefault,
            singleShotRounds: 2,
            multiLineRounds: 1,
            maxDeferralRetries: 2,
            deferralBackoffNanoseconds: 0
        )

        XCTAssertEqual(fastResults.count, StreamingLatencyMetricID.all.count)
        XCTAssertTrue(fastResults.allSatisfy(\.passed))
        XCTAssertEqual(fastResults[0].deferralRetries, 1)

        for metric in fastResults {
            let line = metric.formatBenchResultLine()
            XCTAssertTrue(line.hasPrefix("DEVTYPE_BENCH_RESULT "))
            let jsonPart = String(line.dropFirst("DEVTYPE_BENCH_RESULT ".count))
            let obj = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(jsonPart.utf8)) as? [String: Any]
            )
            XCTAssertEqual(obj["id"] as? String, metric.id)
            XCTAssertEqual(obj["suite"] as? String, metric.suite)
        }

        let passVerdict = EvalGateEvaluator.evaluate(
            summaries: [],
            latencyBenchmarks: fastResults,
            baseline: EvalBaseline.strictDefault,
            judgeEnabled: false
        )
        XCTAssertTrue(passVerdict.passed)
        XCTAssertTrue(fastResults.contains { $0.id == StreamingLatencyMetricID.proactivePrewarmedTTFT })
        XCTAssertTrue(fastResults.contains { $0.id == StreamingLatencyMetricID.speculativeKeystrokeCancelMs })

        // Regressed cold TTFT (2x baseline) must fail the gate.
        let slowExecutor = MockStreamingBenchmarkExecutor(
            coldTTFTMs: 2_800.0,
            coldTotalMs: 1_400.0,
            warmTTFTMs: 400.0,
            warmTotalMs: 1_000.0,
            multiLineTotalMs: 2_500.0,
            deferFirstCall: false
        )
        let slowRunner = StreamingLatencyBenchmarkRunner(executor: slowExecutor, sleep: { _ in })
        let slowResults = await slowRunner.run(
            baseline: EvalBaseline.strictDefault,
            singleShotRounds: 1,
            multiLineRounds: 1,
            maxDeferralRetries: 0,
            deferralBackoffNanoseconds: 0
        )
        let failVerdict = EvalGateEvaluator.evaluate(
            summaries: [],
            latencyBenchmarks: slowResults,
            baseline: EvalBaseline.strictDefault,
            judgeEnabled: false
        )
        XCTAssertFalse(failVerdict.passed)
        XCTAssertTrue(failVerdict.failures.contains { $0.kind == StreamingLatencyMetricID.singleShotColdTTFT })
    }

    func testUnifiedScorecardV2RendersAllThreeTablesAndRoundTripsJSON() async throws {
        let singleCase = EvalCase(
            id: "proofread.unified",
            kind: "proofread",
            stratum: "prose",
            title: "Unified proofread",
            input: "thanks for you\u{2019}re help",
            expected: DeterministicExpectations(
                requiredSubstrings: ["your help"],
                forbiddenSubstrings: ["you\u{2019}re"],
                mustDifferFromInput: true
            )
        )
        let corpus = EvalCorpus(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            description: "Unified scorecard fixture",
            cases: [singleCase]
        )
        let runner = EvalRunner(
            executor: MockTransformExecutor(responses: [.success("Thanks for your help.")]),
            sleep: { _ in }
        )
        let pipelineSummaries = [
            PipelineScoreSummary(
                feature: "paletteRouting",
                totalCases: 12,
                passedCases: 11,
                degradedCases: 0,
                passRate: 11.0 / 12.0,
                baselinePassRate: 0.85,
                passRateDelta: (11.0 / 12.0) - 0.85,
                minPassRate: 0.75,
                degradationRate: 0.0,
                deferralRetryCount: 0,
                p50LatencyMs: 320.0,
                p95LatencyMs: 640.0,
                cases: []
            )
        ]
        let latencyResults = [
            StreamingLatencyMetricResult(
                id: StreamingLatencyMetricID.singleShotColdTTFT,
                suite: "AITransformBenchmarkTests",
                label: "AI single-shot cold TTFT",
                measuredMs: 950.0,
                baselineMs: 1_200.0,
                maxRegressionPercent: 35.0,
                allowedMs: 1_620.0,
                regressionPercent: ((950.0 - 1_200.0) / 1_200.0) * 100.0,
                passed: true
            )
        ]

        let scorecard = try await runner.run(
            corpus: corpus,
            baseline: EvalBaseline.strictDefault,
            configuration: EvalRunnerConfiguration(trials: 1, judgeEnabled: false, kindFilter: .proofread),
            pipelineSummaries: pipelineSummaries,
            latencyBenchmarks: latencyResults,
            metadata: EvalRunMetadata(
                generatedAtISO8601: "2026-04-15T00:00:00Z",
                osVersion: "macOS 26.0",
                hardwareModel: "Mac16,1",
                gitSHA: "abc1234",
                gitRef: "main"
            )
        )

        XCTAssertEqual(scorecard.schemaVersion, 2)
        XCTAssertTrue(scorecard.gate.passed)

        let data = try scorecard.encodeJSON()
        let decoded = try JSONDecoder().decode(EvalScorecard.self, from: data)
        XCTAssertEqual(decoded, scorecard)

        let markdown = EvalScorecardMarkdown.render(scorecard)
        // The renderer keeps main's scorecard layout: "- **Label:** value" metadata lines and
        // "## " section headings (as "## Per-Kind Results" already was).
        XCTAssertTrue(markdown.contains("- **Hardware Model:** `Mac16,1`"))
        XCTAssertTrue(markdown.contains("## Non-Transform AI Pipelines (1 pipelines)"))
        XCTAssertTrue(markdown.contains("| `paletteRouting` |"))
        XCTAssertTrue(markdown.contains("## Streaming Latency & Amplification Benchmarks (1 metrics)"))
        XCTAssertTrue(markdown.contains("| `ai_transform.single_shot_cold_ttft` |"))
    }

    func testBackendAITransformExecutorDelegatesToAITransformBackend() async throws {
        let backend = StubEvalBackend(response: .success("Thanks for your help."))
        let executor = BackendAITransformExecutor(backend: backend)
        let result = await executor.transform(kind: .proofread, input: "thanks for you're help")
        XCTAssertEqual(try result.get(), "Thanks for your help.")
    }

    func testRunnerForwardsCustomInstructionsThroughBackendExecutorAndJudgePrompt() async throws {
        let instructions = "Extract action items as a bullet list naming each owner."
        let evalCase = EvalCase(
            id: "custom.forwarding",
            kind: "custom",
            stratum: "prose",
            title: "Forwards custom instructions",
            input: "Priya will rotate TLS certs. Alex will update onboarding docs.",
            customInstructions: instructions,
            expected: DeterministicExpectations(
                requiredSubstrings: ["Priya", "Alex"],
                mustDifferFromInput: true,
                requireBulletList: true,
                minBulletCount: 2
            ),
            judgeCriteria: JudgeExpectations(
                objective: "Extract action items with owners as bullets.",
                minTone: 3.5,
                minFaithfulness: 4.0,
                minConciseness: 3.5
            )
        )
        let corpus = EvalCorpus(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            description: "Custom forwarding fixture",
            cases: [evalCase]
        )
        let backend = StubEvalBackend(
            response: .success("- Priya: Rotate TLS certs.\n- Alex: Update onboarding docs.")
        )
        let judge = CapturingSubjectiveJudge(verdict: JudgeVerdict(
            tone: 5,
            faithfulness: 5,
            conciseness: 5,
            rationale: "Follows custom instructions.",
            passed: true
        ))
        let runner = EvalRunner(
            executor: BackendAITransformExecutor(backend: backend),
            judge: judge,
            sleep: { _ in }
        )

        let scorecard = try await runner.run(
            corpus: corpus,
            baseline: EvalBaseline.strictDefault,
            configuration: EvalRunnerConfiguration(
                trials: 1,
                maxDeferralRetries: 0,
                deferralBackoffNanoseconds: 0,
                judgeEnabled: true,
                kindFilter: .custom
            )
        )

        XCTAssertTrue(scorecard.gate.passed, "Expected custom case to pass: \(scorecard.gate.failures)")
        XCTAssertEqual(backend.recordedCustomInstructions, [instructions])
        let judgeCaptured = await judge.capturedCustomInstructions
        XCTAssertEqual(judgeCaptured, [instructions])

        let promptWithInstructions = JudgePrompt.userPrompt(
            kind: .custom,
            input: evalCase.input,
            output: "- Priya: Rotate TLS certs.",
            criteria: try XCTUnwrap(evalCase.judgeCriteria),
            customInstructions: instructions
        )
        XCTAssertTrue(promptWithInstructions.contains("Custom instructions: \(instructions)"))

        let promptWithoutInstructions = JudgePrompt.userPrompt(
            kind: .rewrite,
            input: evalCase.input,
            output: "Rewritten text.",
            criteria: try XCTUnwrap(evalCase.judgeCriteria)
        )
        XCTAssertFalse(promptWithoutInstructions.contains("Custom instructions:"))

        XCTAssertTrue(JudgeGrader.shouldJudge(kind: .custom, criteria: evalCase.judgeCriteria))
        XCTAssertFalse(JudgeGrader.shouldJudge(kind: .custom, criteria: nil))
    }

    func testCommittedLocalBaselineV2ValidatesProvenanceCustomAndLatency() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let baselineURL = repoRoot.appendingPathComponent("Eval/local-baseline.json")
        let baseline = try EvalBaseline.load(from: baselineURL)
        try baseline.validate()

        XCTAssertEqual(baseline.schemaVersion, 2)
        XCTAssertEqual(baseline.corpusVersion, "2.0.0")
        XCTAssertEqual(baseline.kinds.count, 24)
        XCTAssertNotNil(baseline.kinds[AITransformKind.custom.rawValue])
        XCTAssertEqual(baseline.latencyBenchmarks?.count, StreamingLatencyMetricID.all.count)
        for metricID in StreamingLatencyMetricID.all {
            XCTAssertNotNil(baseline.latencyBenchmarks?[metricID], "Missing \(metricID)")
        }
        let provenance = try XCTUnwrap(baseline.provenance)
        XCTAssertTrue(provenance.provisional)
        XCTAssertFalse(baseline.enforcesLatencyRegression)
    }

    func testProvisionalCustomKindThresholdMissesAreAdvisoryNotBlocking() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let committed = try ["Eval/baseline.json", "Eval/local-baseline.json"].map {
            try EvalBaseline.load(from: repoRoot.appendingPathComponent($0))
        }
        for baseline in committed + [EvalBaseline.strictDefault] {
            XCTAssertTrue(
                baseline.threshold(for: .custom).isProvisional,
                "No measured run backs the custom-kind thresholds yet"
            )
            XCTAssertFalse(baseline.threshold(for: .proofread).isProvisional)
        }

        func summary(_ kind: AITransformKind, passRate: Double, errors: Int = 0) -> KindScoreSummary {
            KindScoreSummary(
                kind: kind.rawValue,
                totalTrials: 10,
                passedTrials: Int(passRate * 10),
                passRate: passRate,
                baselinePassRate: 0.9,
                passRateDelta: passRate - 0.9,
                minPassRate: 0.8,
                unexpectedErrorCount: errors,
                deferralRetryCount: 0,
                averageJudgeTone: 1.0,
                averageJudgeFaithfulness: 1.0,
                averageJudgeConciseness: 1.0,
                isSubjective: true
            )
        }

        let advisory = EvalGateEvaluator.evaluate(
            summaries: [summary(.custom, passRate: 0.3)],
            baseline: .strictDefault,
            judgeEnabled: true
        )
        XCTAssertTrue(advisory.passed, "Provisional thresholds must not block: \(advisory.failures)")
        XCTAssertTrue(advisory.failures.isEmpty)
        XCTAssertEqual(advisory.advisories.count, 5, "pass rate, regression floor and three judge floors")
        XCTAssertTrue(advisory.advisories.allSatisfy { $0.kind == "custom" })

        let unexpectedError = EvalGateEvaluator.evaluate(
            summaries: [summary(.custom, passRate: 1.0, errors: 1)],
            baseline: .strictDefault,
            judgeEnabled: false
        )
        XCTAssertFalse(unexpectedError.passed, "Unexpected AITransformError failures stay blocking")

        let measured = EvalGateEvaluator.evaluate(
            summaries: [summary(.proofread, passRate: 0.3)],
            baseline: .strictDefault,
            judgeEnabled: false
        )
        XCTAssertFalse(measured.passed, "Measured kinds keep blocking on threshold misses")
        XCTAssertTrue(measured.advisories.isEmpty)

        let decoded = try JSONDecoder().decode(
            GateVerdict.self,
            from: Data(#"{"passed":true,"failures":[]}"#.utf8)
        )
        XCTAssertEqual(decoded.advisories, [], "Scorecards written before advisories existed still decode")
    }

    func testBackendAIStreamingBenchmarkExecutorUsesDiagnosticsAndEmitsBenchLines() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let localBaseline = try EvalBaseline.load(
            from: repoRoot.appendingPathComponent("Eval/local-baseline.json")
        )
        let backend = DiagnosticsStubEvalBackend(
            ttftMilliseconds: 185,
            elapsedMilliseconds: 640
        )
        let executor = BackendAIStreamingBenchmarkExecutor(backend: backend)
        let runner = StreamingLatencyBenchmarkRunner(executor: executor, sleep: { _ in })

        let results = await runner.run(
            baseline: localBaseline,
            singleShotRounds: 1,
            multiLineRounds: 1,
            maxDeferralRetries: 0,
            deferralBackoffNanoseconds: 0
        )

        XCTAssertEqual(results.count, StreamingLatencyMetricID.all.count)
        XCTAssertTrue(results.allSatisfy(\.passed), "Expected local latency benchmarks to pass: \(results)")
        let coldTTFT = try XCTUnwrap(
            results.first { $0.id == StreamingLatencyMetricID.singleShotColdTTFT }
        )
        let coldTotal = try XCTUnwrap(
            results.first { $0.id == StreamingLatencyMetricID.singleShotColdTotal }
        )
        XCTAssertEqual(coldTTFT.measuredMs, 185.0, accuracy: 1e-6)
        XCTAssertEqual(coldTotal.measuredMs, 640.0, accuracy: 1e-6)

        for metric in results {
            let line = metric.formatBenchResultLine()
            XCTAssertTrue(line.hasPrefix("DEVTYPE_BENCH_RESULT "))
        }
    }

    func testErrorLabelNamesLocalProviderFailures() {
        XCTAssertEqual(EvalRunner.errorLabel(.localServerUnreachable), "localServerUnreachable")
        XCTAssertEqual(EvalRunner.errorLabel(.localEndpointInvalid), "localEndpointInvalid")
        XCTAssertEqual(EvalRunner.errorLabel(.localResponseTooLarge), "localResponseTooLarge")
    }

    func testProactiveDualLaneMetricsEmitBenchResultsAndEnforceMemoryCeiling() async throws {
        let withinBudgetExecutor = MockStreamingBenchmarkExecutor(
            coldTTFTMs: 500.0,
            coldTotalMs: 1_200.0,
            warmTTFTMs: 220.0,
            warmTotalMs: 900.0,
            multiLineTotalMs: 2_200.0,
            deferFirstCall: false,
            keystrokeCancelMs: 8.5,
            peakMemoryOverheadMB: 96.0
        )
        let withinBudgetRunner = StreamingLatencyBenchmarkRunner(
            executor: withinBudgetExecutor,
            sleep: { _ in }
        )
        let passingResults = await withinBudgetRunner.run(
            baseline: EvalBaseline.strictDefault,
            singleShotRounds: 1,
            multiLineRounds: 1,
            proactiveRounds: 1,
            maxDeferralRetries: 0,
            deferralBackoffNanoseconds: 0
        )

        let proactiveTTFT = try XCTUnwrap(
            passingResults.first { $0.id == StreamingLatencyMetricID.proactivePrewarmedTTFT }
        )
        let cancelMetric = try XCTUnwrap(
            passingResults.first { $0.id == StreamingLatencyMetricID.speculativeKeystrokeCancelMs }
        )
        XCTAssertTrue(proactiveTTFT.passed)
        XCTAssertTrue(cancelMetric.passed)
        XCTAssertEqual(proactiveTTFT.measuredMs, 220.0, accuracy: 0.001)
        XCTAssertEqual(cancelMetric.measuredMs, 8.5, accuracy: 0.001)
        XCTAssertTrue(proactiveTTFT.formatBenchResultLine().hasPrefix("DEVTYPE_BENCH_RESULT "))
        XCTAssertTrue(cancelMetric.formatBenchResultLine().hasPrefix("DEVTYPE_BENCH_RESULT "))

        let overMemoryExecutor = MockStreamingBenchmarkExecutor(
            coldTTFTMs: 500.0,
            coldTotalMs: 1_200.0,
            warmTTFTMs: 220.0,
            warmTotalMs: 900.0,
            multiLineTotalMs: 2_200.0,
            deferFirstCall: false,
            keystrokeCancelMs: 8.5,
            peakMemoryOverheadMB: 145.0
        )
        let overMemoryRunner = StreamingLatencyBenchmarkRunner(
            executor: overMemoryExecutor,
            sleep: { _ in }
        )
        let failingResults = await overMemoryRunner.run(
            baseline: EvalBaseline.strictDefault,
            singleShotRounds: 1,
            multiLineRounds: 1,
            proactiveRounds: 1,
            maxDeferralRetries: 0,
            deferralBackoffNanoseconds: 0
        )
        let failedProactive = try XCTUnwrap(
            failingResults.first { $0.id == StreamingLatencyMetricID.proactivePrewarmedTTFT }
        )
        XCTAssertFalse(failedProactive.passed)
        XCTAssertTrue(failedProactive.failureReason?.contains("120.0 MB") ?? false)
    }
}

// MARK: - Test Doubles

private final class StubEvalBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "stub.eval.backend"
    let response: Result<String, AITransformError>
    private let lock = NSLock()
    private var capturedInstructions: [String?] = []

    var recordedCustomInstructions: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return capturedInstructions
    }

    init(response: Result<String, AITransformError>) {
        self.response = response
    }

    func availability() async -> AIModelAvailability {
        .available
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

    func transform(
        kind _: AITransformKind,
        input _: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        lock.lock()
        capturedInstructions.append(customInstructions)
        lock.unlock()
        return response
    }

    func transformStreaming(
        kind _: AITransformKind,
        input _: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        lock.lock()
        capturedInstructions.append(customInstructions)
        lock.unlock()
        // AITransformOnceCompletion and AITransformDiscardHandle.init are internal to
        // ExpanderEngine; this target imports it without @testable, so use the public stand-in.
        let output = response
        Task {
            await previous?.settled()
            completionQueue.async { completion(output) }
        }
        return AITransformDiscardHandle.unattached()
    }
}

private final class DiagnosticsStubEvalBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "stub.diagnostics.backend"
    let ttftMilliseconds: Int
    let elapsedMilliseconds: Int

    init(ttftMilliseconds: Int, elapsedMilliseconds: Int) {
        self.ttftMilliseconds = ttftMilliseconds
        self.elapsedMilliseconds = elapsedMilliseconds
    }

    func availability() async -> AIModelAvailability {
        .available
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        .success(Self.output(for: input))
    }

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let output = Self.output(for: input)
        let ttft = ttftMilliseconds
        let elapsed = elapsedMilliseconds
        Task {
            await previous?.settled()
            if let onPartial {
                completionQueue.async { onPartial(output) }
            }
            let run = AIDiagnosticsStore.TransformRun(
                kind: kind.rawValue,
                outcome: "success",
                elapsedMilliseconds: elapsed,
                timeToFirstTokenMilliseconds: ttft,
                generationCalls: 1,
                policyRetries: 0,
                chunkCount: 1,
                usedLineRepair: false,
                wasPrewarmed: false,
                inputCharacters: input.count,
                outputCharacters: output.count
            )
            AIDiagnosticsStore.shared.recordTransformRun(run)
            completionQueue.async { completion(.success(output)) }
        }
        return AITransformDiscardHandle.unattached()
    }

    private static func output(for input: String) -> String {
        if input.contains("\n") {
            return "first paragraph has a typo.\n\n\nsecond one too.\nand a third line here"
        }
        return "Can you send me the report by tomorrow morning? It's urgent."
    }
}

private actor MockTransformExecutor: AITransformExecutor {
    private var queue: [Result<String, AITransformError>]

    init(responses: [Result<String, AITransformError>]) {
        self.queue = responses
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        if !queue.isEmpty {
            return queue.removeFirst()
        }
        return .failure(.unknown("MockTransformExecutor queue exhausted"))
    }
}

private struct MockSubjectiveJudge: AISubjectiveJudge {
    let verdict: JudgeVerdict

    func grade(
        kind: AITransformKind,
        input: String,
        output: String,
        criteria: JudgeExpectations,
        customInstructions: String?
    ) async -> Result<JudgeVerdict, AITransformError> {
        .success(verdict)
    }
}

private actor CapturingSubjectiveJudge: AISubjectiveJudge {
    let verdict: JudgeVerdict
    private(set) var capturedCustomInstructions: [String?] = []

    init(verdict: JudgeVerdict) {
        self.verdict = verdict
    }

    func grade(
        kind: AITransformKind,
        input: String,
        output: String,
        criteria: JudgeExpectations,
        customInstructions: String?
    ) async -> Result<JudgeVerdict, AITransformError> {
        capturedCustomInstructions.append(customInstructions)
        return .success(verdict)
    }
}

/// Stands in for the Foundation Models router over palette-routing.json: it calls the tool the
/// live router offers for each query shape (`resolveDate`, `runMacro`, `findSnippet`) and
/// declines prose requests without calling any tool, as the corpus expects of a correct router.
private actor MockPaletteRoutingExecutor: PaletteRoutingExecutor {
    private var shouldDeferNext: Bool

    init(deferFirstCall: Bool = false) {
        self.shouldDeferNext = deferFirstCall
    }

    func route(
        query: String,
        fixtures: [PaletteFixtureSnippet]
    ) async -> PipelineExecutionResult<PaletteRoutingSample> {
        if shouldDeferNext {
            shouldDeferNext = false
            return .deferredBySystem
        }
        let lower = query.lowercased()
        if lower.contains("date") || lower.contains("tomorrow") || lower.contains("next friday") {
            return .completed(PaletteRoutingSample(
                routedText: "2026-12-18",
                calledTools: ["resolveDate"],
                latencyMs: 120.0
            ))
        }
        let macroPrefixes: [(prefix: String, apply: (String) -> String)] = [
            ("uppercase ", { $0.uppercased() }),
            ("lowercase ", { $0.lowercased() }),
            ("base64 encode ", { Data($0.utf8).base64EncodedString() })
        ]
        for macro in macroPrefixes where lower.hasPrefix(macro.prefix) {
            let argument = String(query.dropFirst(macro.prefix.count))
            return .completed(PaletteRoutingSample(
                routedText: macro.apply(argument),
                calledTools: ["runMacro"],
                latencyMs: 110.0
            ))
        }
        if lower.contains("snippet") {
            let matched = fixtures.first { snippet in
                lower.contains(snippet.title.lowercased())
                    || snippet.tags.contains { lower.contains($0.lowercased()) }
            }
            return .completed(PaletteRoutingSample(
                routedText: matched.map { "\($0.title) (\($0.triggerKeyword))" },
                calledTools: ["findSnippet"],
                latencyMs: 150.0
            ))
        }
        return .completed(PaletteRoutingSample(routedText: nil, calledTools: [], latencyMs: 95.0))
    }
}

private struct MockVoiceCorrectionExecutor: VoiceCorrectionExecutor {
    func correct(
        transcript: String,
        localeIdentifier: String,
        tone: CorrectionTone
    ) async -> PipelineExecutionResult<VoiceCorrectionSample> {
        .completed(VoiceCorrectionSample(
            text: transcript,
            providerID: "mock",
            expectedProviderID: "mock",
            accepted: true,
            isDegraded: false,
            totalChunks: 1,
            fallbackChunks: 0,
            latencyMs: 180.0
        ))
    }
}

/// Stands in for SnippetTagSuggester over snippet-tagging.json: secrets and bodies too short to
/// tag get an empty suggestion, anything else gets topic tags and, when one of the offered groups
/// fits the topic, that group.
private struct MockSnippetTaggingExecutor: SnippetTaggingExecutor {
    private static let topics: [(keywords: [String], tag: String, group: String?)] = [
        (["invoice", "payment"], "invoice", "Finance"),
        (["git ", "rebase"], "git", "Engineering"),
        (["agenda", "sync"], "meeting", nil),
        (["docker", "containers"], "docker", "Engineering"),
        (["reimburse", "expense", "receipt"], "expense", "Finance")
    ]

    func suggest(
        title: String,
        body: String,
        isSecret: Bool,
        existingTags: [String],
        groupNames: [String]
    ) async -> PipelineExecutionResult<SnippetTaggingSample> {
        let wordCount = body.split(whereSeparator: \.isWhitespace).count
        guard !isSecret, wordCount >= 4 else {
            return .completed(SnippetTaggingSample(outcome: .empty, tags: [], groupName: nil, latencyMs: 5.0))
        }
        let combined = "\(title) \(body)".lowercased()
        let hits = Self.topics.filter { topic in topic.keywords.contains { combined.contains($0) } }
        let tags = hits.map(\.tag)
        let groupName = hits.lazy.compactMap(\.group).first { groupNames.contains($0) }
        return .completed(SnippetTaggingSample(
            outcome: tags.isEmpty ? .empty : .tagged,
            tags: tags,
            groupName: groupName,
            latencyMs: 140.0
        ))
    }
}

private actor MockStreamingBenchmarkExecutor: AIStreamingBenchmarkExecutor {
    let coldTTFTMs: Double
    let coldTotalMs: Double
    let warmTTFTMs: Double
    let warmTotalMs: Double
    let multiLineTotalMs: Double
    let keystrokeCancelMs: Double
    let peakMemoryOverheadMB: Double?
    private var shouldDeferNext: Bool

    init(
        coldTTFTMs: Double,
        coldTotalMs: Double,
        warmTTFTMs: Double,
        warmTotalMs: Double,
        multiLineTotalMs: Double,
        deferFirstCall: Bool,
        keystrokeCancelMs: Double = 5.0,
        peakMemoryOverheadMB: Double? = nil
    ) {
        self.coldTTFTMs = coldTTFTMs
        self.coldTotalMs = coldTotalMs
        self.warmTTFTMs = warmTTFTMs
        self.warmTotalMs = warmTotalMs
        self.multiLineTotalMs = multiLineTotalMs
        self.keystrokeCancelMs = keystrokeCancelMs
        self.peakMemoryOverheadMB = peakMemoryOverheadMB
        self.shouldDeferNext = deferFirstCall
    }

    func runDualLanePreemption(
        kind: AITransformKind,
        speculativeInput: String,
        explicitInput: String
    ) async -> Result<DualLanePreemptionSample, AITransformError> {
        let explicit = await runStreaming(kind: kind, input: explicitInput, prewarm: true)
        return explicit.map { sample in
            DualLanePreemptionSample(
                explicitSample: sample,
                keystrokeCancelMs: keystrokeCancelMs,
                peakMemoryOverheadMB: peakMemoryOverheadMB
            )
        }
    }

    func runStreaming(
        kind: AITransformKind,
        input: String,
        prewarm: Bool
    ) async -> Result<StreamingTransformSample, AITransformError> {
        if shouldDeferNext {
            shouldDeferNext = false
            return .failure(.deferredBySystem)
        }
        if input.contains("\n") {
            return .success(StreamingTransformSample(
                output: "first paragraph has a typo.\n\n\nsecond one too.\nand a third line here",
                timeToFirstTokenMs: 500.0,
                totalMs: multiLineTotalMs,
                wasPrewarmed: prewarm,
                generationCalls: 1,
                policyRetries: 0,
                chunkCount: 1,
                usedLineRepair: false
            ))
        }
        if prewarm {
            return .success(StreamingTransformSample(
                output: "Can you send me the report by tomorrow morning? It's urgent.",
                timeToFirstTokenMs: warmTTFTMs,
                totalMs: warmTotalMs,
                wasPrewarmed: true,
                generationCalls: 1,
                policyRetries: 0,
                chunkCount: 1,
                usedLineRepair: false
            ))
        }
        return .success(StreamingTransformSample(
            output: "Can you send me the report by tomorrow morning? It's urgent.",
            timeToFirstTokenMs: coldTTFTMs,
            totalMs: coldTotalMs,
            wasPrewarmed: false,
            generationCalls: 1,
            policyRetries: 0,
            chunkCount: 1,
            usedLineRepair: false
        ))
    }
}
