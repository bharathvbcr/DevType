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
        XCTAssertEqual(coveredKinds, Set(EvalCorpus.allModelBackedKinds))
        XCTAssertFalse(coveredKinds.contains(.custom))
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
            "--skip-judge"
        ])
        XCTAssertEqual(parsed.trials, 5)
        XCTAssertEqual(parsed.baselinePath, "Eval/baseline.json")
        XCTAssertEqual(parsed.jsonOutPath, "/tmp/out.json")
        XCTAssertEqual(parsed.markdownOutPath, "/tmp/out.md")
        XCTAssertEqual(parsed.kindFilter, .proofread)
        XCTAssertEqual(parsed.maxDeferralRetries, 4)
        XCTAssertEqual(parsed.deferralBackoffMilliseconds, 250)
        XCTAssertTrue(parsed.skipJudge)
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

        XCTAssertThrowsError(try EvalCLIOptions.parse(["--backend", "cloud"]))
        XCTAssertThrowsError(try EvalCLIOptions.parse(["--kind", "removemarkdown"]))
        XCTAssertThrowsError(try EvalCLIOptions.parse(["--trials", "0"]))
    }

    func testBackendAITransformExecutorDelegatesToAITransformBackend() async throws {
        let backend = StubEvalBackend(response: .success("Thanks for your help."))
        let executor = BackendAITransformExecutor(backend: backend)
        let result = await executor.transform(kind: .proofread, input: "thanks for you're help")
        XCTAssertEqual(try result.get(), "Thanks for your help.")
    }

    func testErrorLabelNamesLocalProviderFailures() {
        XCTAssertEqual(EvalRunner.errorLabel(.localServerUnreachable), "localServerUnreachable")
        XCTAssertEqual(EvalRunner.errorLabel(.localEndpointInvalid), "localEndpointInvalid")
        XCTAssertEqual(EvalRunner.errorLabel(.localResponseTooLarge), "localResponseTooLarge")
    }
}

// MARK: - Test Doubles

private final class StubEvalBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "stub.eval.backend"
    let response: Result<String, AITransformError>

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
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        response
    }

    func transformStreaming(
        kind _: AITransformKind,
        input _: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let output = response
        let task = Task {
            await previous?.settled()
            once.complete(output)
        }
        handle.attach(task)
        return handle
    }
}

private actor MockTransformExecutor: AITransformExecutor {
    private var queue: [Result<String, AITransformError>]

    init(responses: [Result<String, AITransformError>]) {
        self.queue = responses
    }

    func transform(kind: AITransformKind, input: String) async -> Result<String, AITransformError> {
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
        criteria: JudgeExpectations
    ) async -> Result<JudgeVerdict, AITransformError> {
        .success(verdict)
    }
}
