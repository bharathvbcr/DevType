import Foundation
import XCTest
@testable import ExpanderEngine

/// Unified JSON evaluation suite for DevType's three non-transform Apple Intelligence pipelines:
/// palette tool routing, voice transcript correction, and snippet content tagging.
///
/// - Deterministic corpus schema/decoding and statistics tests always run in `./Scripts/test.sh`.
/// - Live model evaluation (`testLiveAIEvaluationSuite`) is opt-in behind `DEVTYPE_AI_EVAL=1`
///   and explicitly throws `XCTSkip` when unset or when on-device Apple Intelligence assets
///   are unavailable.
final class AIEvaluationSuiteTests: XCTestCase {

    // MARK: - Corpus Schemas

    struct PaletteFixtureSnippet: Codable, Equatable, Sendable {
        let group: String
        let title: String
        let triggerKeyword: String
        let replacementText: String
        let tags: [String]
    }

    struct PaletteRoutingCase: Codable, Equatable, Sendable {
        let id: String
        let category: String
        let query: String
        let expectedTool: String?
        let expectNonEmptyResult: Bool
        let expectedSubstring: String?
    }

    struct PaletteRoutingCorpus: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let feature: String
        let passThreshold: Double
        let fixtureSnippets: [PaletteFixtureSnippet]
        let cases: [PaletteRoutingCase]
    }

    struct VoiceCorrectionCase: Codable, Equatable, Sendable {
        let id: String
        let category: String
        let rawTranscript: String
        let localeIdentifier: String
        let tone: String
        let expectedProtectedSpans: [String]
        let expectExactWords: Bool
        let repeatCount: Int
    }

    struct VoiceCorrectionCorpus: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let feature: String
        let passThreshold: Double
        let cases: [VoiceCorrectionCase]
    }

    struct SnippetTaggingCase: Codable, Equatable, Sendable {
        let id: String
        let category: String
        let title: String
        let body: String
        let isSecret: Bool
        let existingTags: [String]
        let groupNames: [String]
        let expectSuggestion: Bool
        let expectedAnyTags: [String]
        let expectedGroup: String?
    }

    struct SnippetTaggingCorpus: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let feature: String
        let passThreshold: Double
        let cases: [SnippetTaggingCase]
    }

    // MARK: - Report Schema

    struct CaseOutcome: Codable, Equatable, Sendable {
        let id: String
        let category: String
        let passed: Bool
        let degraded: Bool
        let latencyMs: Double
        let detail: String
    }

    struct FeatureSummary: Codable, Equatable, Sendable {
        let feature: String
        let totalCases: Int
        let passedCases: Int
        let degradedCases: Int
        let passRate: Double
        let degradationRate: Double
        let passThreshold: Double
        let p50LatencyMs: Double
        let p95LatencyMs: Double
        let cases: [CaseOutcome]
    }

    struct EvaluationReport: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let generatedAtISO8601: String
        let features: [FeatureSummary]
    }

    // MARK: - Helpers

    private var evalsDir: URL {
        get throws {
            let root = try XCTUnwrap(Bundle.module.resourceURL, "Missing Bundle.module resourceURL")
            return root.appendingPathComponent("Fixtures/AIEvals", isDirectory: true)
        }
    }

    private func loadCorpus<T: Decodable>(_ filename: String, as type: T.Type) throws -> T {
        let url = try evalsDir.appendingPathComponent(filename)
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clamped = min(max(p, 0), 1)
        let index = Int(ceil(clamped * Double(sorted.count))) - 1
        return sorted[max(0, min(index, sorted.count - 1))]
    }

    static func summarize(
        feature: String,
        threshold: Double,
        outcomes: [CaseOutcome]
    ) -> FeatureSummary {
        let total = outcomes.count
        let passed = outcomes.filter(\.passed).count
        let degraded = outcomes.filter(\.degraded).count
        let latencies = outcomes.map(\.latencyMs)
        let passRate = total > 0 ? Double(passed) / Double(total) : 0
        let degradationRate = total > 0 ? Double(degraded) / Double(total) : 0
        return FeatureSummary(
            feature: feature,
            totalCases: total,
            passedCases: passed,
            degradedCases: degraded,
            passRate: passRate,
            degradationRate: degradationRate,
            passThreshold: threshold,
            p50LatencyMs: percentile(latencies, p: 0.50),
            p95LatencyMs: percentile(latencies, p: 0.95),
            cases: outcomes
        )
    }

    private final class ToolCallRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []

        func record(_ name: String) {
            lock.lock()
            names.append(name)
            lock.unlock()
        }

        var calls: [String] {
            lock.lock()
            defer { lock.unlock() }
            return names
        }
    }

    // MARK: - Deterministic Contract Tests (always run in CI)

    func testAllAIEvalCorporaDecodeAndMeetSchemaContracts() throws {
        let palette = try loadCorpus("palette-routing.json", as: PaletteRoutingCorpus.self)
        XCTAssertGreaterThanOrEqual(palette.schemaVersion, 1)
        XCTAssertEqual(palette.feature, "paletteRouting")
        XCTAssertGreaterThan(palette.passThreshold, 0)
        XCTAssertLessThanOrEqual(palette.passThreshold, 1)
        XCTAssertFalse(palette.fixtureSnippets.isEmpty)
        XCTAssertFalse(palette.cases.isEmpty)
        XCTAssertEqual(Set(palette.cases.map(\.id)).count, palette.cases.count, "Duplicate palette case IDs")
        let paletteCategories = Set(palette.cases.map(\.category))
        XCTAssertTrue(
            paletteCategories.isSuperset(of: ["resolveDate", "runMacro", "findSnippet", "proseRefusal"]),
            "Palette corpus must cover all required categories"
        )
        for item in palette.cases {
            XCTAssertFalse(item.id.isEmpty)
            XCTAssertFalse(item.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        let voice = try loadCorpus("voice-correction.json", as: VoiceCorrectionCorpus.self)
        XCTAssertGreaterThanOrEqual(voice.schemaVersion, 1)
        XCTAssertEqual(voice.feature, "voiceCorrection")
        XCTAssertGreaterThan(voice.passThreshold, 0)
        XCTAssertLessThanOrEqual(voice.passThreshold, 1)
        XCTAssertFalse(voice.cases.isEmpty)
        XCTAssertEqual(Set(voice.cases.map(\.id)).count, voice.cases.count, "Duplicate voice case IDs")
        let voiceCategories = Set(voice.cases.map(\.category))
        XCTAssertTrue(
            voiceCategories.isSuperset(of: [
                "shortSpeech",
                "unpunctuatedDictation",
                "protectedSpans",
                "verbatimPolicy",
                "multiChunk"
            ]),
            "Voice corpus must cover all required categories"
        )
        for item in voice.cases {
            XCTAssertFalse(item.id.isEmpty)
            XCTAssertFalse(item.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertNotNil(CorrectionTone(rawValue: item.tone), "Unknown tone \(item.tone)")
            XCTAssertGreaterThanOrEqual(item.repeatCount, 1)
        }

        let tagging = try loadCorpus("snippet-tagging.json", as: SnippetTaggingCorpus.self)
        XCTAssertGreaterThanOrEqual(tagging.schemaVersion, 1)
        XCTAssertEqual(tagging.feature, "snippetTagging")
        XCTAssertGreaterThan(tagging.passThreshold, 0)
        XCTAssertLessThanOrEqual(tagging.passThreshold, 1)
        XCTAssertFalse(tagging.cases.isEmpty)
        XCTAssertEqual(Set(tagging.cases.map(\.id)).count, tagging.cases.count, "Duplicate tagging case IDs")
        let taggingCategories = Set(tagging.cases.map(\.category))
        XCTAssertTrue(
            taggingCategories.isSuperset(of: ["topicTags", "existingGroup", "shortBody", "secretRefusal"]),
            "Snippet tagging corpus must cover all required categories"
        )
        for item in tagging.cases {
            XCTAssertFalse(item.id.isEmpty)
            XCTAssertFalse(item.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func testPercentileAndReportSerialization() throws {
        XCTAssertEqual(Self.percentile([], p: 0.50), 0)
        XCTAssertEqual(Self.percentile([10, 20, 30, 40, 50], p: 0.50), 30)
        XCTAssertEqual(Self.percentile([10, 20, 30, 40, 50], p: 0.95), 50)

        let outcomes = [
            CaseOutcome(id: "c1", category: "resolveDate", passed: true, degraded: false, latencyMs: 120, detail: "ok"),
            CaseOutcome(id: "c2", category: "proseRefusal", passed: false, degraded: true, latencyMs: 450, detail: "timeout")
        ]
        let summary = Self.summarize(feature: "paletteRouting", threshold: 0.75, outcomes: outcomes)
        XCTAssertEqual(summary.totalCases, 2)
        XCTAssertEqual(summary.passedCases, 1)
        XCTAssertEqual(summary.degradedCases, 1)
        XCTAssertEqual(summary.passRate, 0.5, accuracy: 0.0_001)
        XCTAssertEqual(summary.degradationRate, 0.5, accuracy: 0.0_001)
        XCTAssertEqual(summary.p50LatencyMs, 120)
        XCTAssertEqual(summary.p95LatencyMs, 450)

        let report = EvaluationReport(
            schemaVersion: 1,
            generatedAtISO8601: "2026-01-01T00:00:00Z",
            features: [summary]
        )
        let data = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(EvaluationReport.self, from: data)
        XCTAssertEqual(decoded, report)
    }

    // MARK: - Opt-In Live Model Evaluation Suite (DEVTYPE_AI_EVAL=1)

    func testLiveAIEvaluationSuite() async throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_AI_EVAL"] == "1" else {
            throw XCTSkip("SKIPPED: set DEVTYPE_AI_EVAL=1 on Apple Silicon macOS 26+ to run live Apple Intelligence evaluations.")
        }

        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("SKIPPED: FoundationModels evaluation requires macOS 26 or later.")
        }

        let savedAI = AIPreferences.isEnabled
        let savedRouting = AIPreferences.isSemanticRoutingEnabled
        let savedTagging = SnippetTagSuggester.isEnabled
        defer {
            AIPreferences.isEnabled = savedAI
            AIPreferences.isSemanticRoutingEnabled = savedRouting
            SnippetTagSuggester.isEnabled = savedTagging
        }
        AIPreferences.isEnabled = true
        AIPreferences.isSemanticRoutingEnabled = true
        SnippetTagSuggester.isEnabled = true

        let paletteSummary = try await evaluatePaletteRouting()
        let voiceSummary = try await evaluateVoiceCorrection()
        let taggingSummary = try await evaluateSnippetTagging()

        let report = EvaluationReport(
            schemaVersion: 1,
            generatedAtISO8601: ISO8601DateFormatter().string(from: Date()),
            features: [paletteSummary, voiceSummary, taggingSummary]
        )

        let reportPath = ProcessInfo.processInfo.environment["DEVTYPE_AI_EVAL_REPORT_PATH"]
            ?? "/tmp/devtype-ai-eval-report.json"
        let reportURL = URL(fileURLWithPath: reportPath)
        try FileManager.default.createDirectory(
            at: reportURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: reportURL, options: .atomic)

        for summary in report.features {
            print(String(
                format: "AI_EVAL feature=%@ passed=%d/%d pass_rate=%.2f degradation_rate=%.2f p50_ms=%.1f p95_ms=%.1f",
                summary.feature,
                summary.passedCases,
                summary.totalCases,
                summary.passRate,
                summary.degradationRate,
                summary.p50LatencyMs,
                summary.p95LatencyMs
            ))
        }

        for summary in report.features {
            XCTAssertGreaterThanOrEqual(
                summary.passRate,
                summary.passThreshold,
                "\(summary.feature) pass rate \(summary.passRate) fell below threshold \(summary.passThreshold)"
            )
        }
        #else
        throw XCTSkip("SKIPPED: this toolchain cannot import FoundationModels.")
        #endif
    }

    #if canImport(FoundationModels)

    @available(macOS 26.0, *)
    private func evaluatePaletteRouting() async throws -> FeatureSummary {
        let corpus = try loadCorpus("palette-routing.json", as: PaletteRoutingCorpus.self)
        let groups = buildFixtureGroups(corpus.fixtureSnippets)

        // Probe availability once up front.
        guard PaletteToolRouter.foundationModelsEngine(groupsProvider: { groups }) != nil else {
            throw XCTSkip("SKIPPED: Apple Intelligence general model is unavailable or unsupported for current locale.")
        }

        var outcomes: [CaseOutcome] = []
        for item in corpus.cases {
            let recorder = ToolCallRecorder()
            let engine = PaletteToolRouter.foundationModelsEngine(
                groupsProvider: { groups },
                onToolCalled: { toolName in recorder.record(toolName) }
            )
            let startNs = DispatchTime.now().uptimeNanoseconds
            let routed = await PaletteToolRouter.route(query: item.query, engine: engine)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            let calledTools = recorder.calls

            let passed: Bool
            let degraded: Bool
            let detail: String

            if let expectedTool = item.expectedTool {
                let toolMatched = calledTools.contains(expectedTool)
                let textMatched: Bool
                if let expectedSubstring = item.expectedSubstring {
                    textMatched = routed?.text.localizedCaseInsensitiveContains(expectedSubstring) ?? false
                } else {
                    textMatched = !(routed?.text.isEmpty ?? true)
                }
                passed = toolMatched && (!item.expectNonEmptyResult || textMatched)
                degraded = routed == nil
                detail = "tools=\(calledTools.joined(separator: ",")) result=\(routed?.text ?? "nil")"
            } else {
                passed = routed == nil
                degraded = !calledTools.isEmpty
                detail = "tools=\(calledTools.joined(separator: ",")) result=\(routed?.text ?? "nil")"
            }

            outcomes.append(CaseOutcome(
                id: item.id,
                category: item.category,
                passed: passed,
                degraded: degraded,
                latencyMs: elapsedMs,
                detail: detail
            ))
        }

        return Self.summarize(
            feature: corpus.feature,
            threshold: corpus.passThreshold,
            outcomes: outcomes
        )
    }

    @available(macOS 26.0, *)
    private func evaluateVoiceCorrection() async throws -> FeatureSummary {
        let corpus = try loadCorpus("voice-correction.json", as: VoiceCorrectionCorpus.self)
        let corrector = FoundationLanguageModelCorrector()
        let readiness = await corrector.probe()
        guard case .ready = readiness else {
            throw XCTSkip("SKIPPED: FoundationLanguageModelCorrector is not ready (\(readiness)).")
        }

        var outcomes: [CaseOutcome] = []
        for item in corpus.cases {
            let transcript = Array(repeating: item.rawTranscript, count: max(1, item.repeatCount))
                .joined(separator: " ")
            let tone = CorrectionTone(rawValue: item.tone) ?? .standard
            let policy = CorrectionPolicy(tone: tone)
            let spans = ProtectedSpanExtractor.extract(from: transcript, dictionaryTerms: [])
            let request = CorrectionRequest(
                sessionID: VoiceSessionID(),
                generation: SessionGeneration(rawValue: 1),
                rawTranscript: transcript,
                locale: Locale(identifier: item.localeIdentifier),
                policy: policy,
                protectedSpans: spans,
                deadline: Date().addingTimeInterval(30),
                privacyRoute: .onDeviceOnly
            )

            let candidate = try await corrector.correct(request)
            let raw = RawTranscript(
                text: transcript,
                localeIdentifier: item.localeIdentifier,
                providerID: "eval",
                modelVersion: "1"
            )
            let validation = CorrectionValidator.validate(
                candidate: candidate,
                raw: raw,
                policy: policy,
                protectedSpans: spans
            )

            let accepted: Bool
            if case .accepted = validation {
                accepted = true
            } else {
                accepted = false
            }

            let spansPreserved = item.expectedProtectedSpans.allSatisfy { expected in
                candidate.text.localizedCaseInsensitiveContains(expected)
            }
            let exactWordsOK = !item.expectExactWords
                || CorrectionValidator.contentWords(candidate.text) == CorrectionValidator.contentWords(transcript)
            let passed = accepted && spansPreserved && exactWordsOK && candidate.latencyMs > 0
            let degraded = candidate.isDegraded || !accepted || candidate.providerID != corrector.descriptor.id

            outcomes.append(CaseOutcome(
                id: item.id,
                category: item.category,
                passed: passed,
                degraded: degraded,
                latencyMs: candidate.latencyMs,
                detail: "provider=\(candidate.providerID) chunks=\(candidate.totalChunks) fallback=\(candidate.fallbackChunks) accepted=\(accepted)"
            ))
        }

        return Self.summarize(
            feature: corpus.feature,
            threshold: corpus.passThreshold,
            outcomes: outcomes
        )
    }

    @available(macOS 26.0, *)
    private func evaluateSnippetTagging() async throws -> FeatureSummary {
        let corpus = try loadCorpus("snippet-tagging.json", as: SnippetTaggingCorpus.self)
        guard let engine = SnippetTagSuggester.foundationModelsEngine() else {
            throw XCTSkip("SKIPPED: Apple Intelligence contentTagging model is unavailable or unsupported for current locale.")
        }

        var outcomes: [CaseOutcome] = []
        for item in corpus.cases {
            let result = await SnippetTagSuggester.suggestWithTelemetry(
                title: item.title,
                body: item.body,
                isSecret: item.isSecret,
                existingTags: item.existingTags,
                groupNames: item.groupNames,
                engine: engine
            )

            let passed: Bool
            let degraded: Bool
            if item.expectSuggestion {
                let hasTag = !result.suggestion.tags.isEmpty
                let tagMatches = item.expectedAnyTags.isEmpty || result.suggestion.tags.contains { tag in
                    item.expectedAnyTags.contains { expected in
                        tag.localizedCaseInsensitiveContains(expected)
                            || expected.localizedCaseInsensitiveContains(tag)
                    }
                }
                let groupMatches = item.expectedGroup == nil || result.suggestion.groupName == item.expectedGroup
                passed = result.outcome == .tagged && hasTag && tagMatches && groupMatches
                degraded = result.outcome == .timedOut || result.outcome == .failed
            } else {
                passed = result.suggestion.isEmpty
                degraded = result.outcome == .timedOut || result.outcome == .failed
            }

            outcomes.append(CaseOutcome(
                id: item.id,
                category: item.category,
                passed: passed,
                degraded: degraded,
                latencyMs: result.latencyMs,
                detail: "outcome=\(result.outcome.rawValue) tags=\(result.suggestion.tags.joined(separator: ",")) group=\(result.suggestion.groupName ?? "nil")"
            ))
        }

        return Self.summarize(
            feature: corpus.feature,
            threshold: corpus.passThreshold,
            outcomes: outcomes
        )
    }

    private func buildFixtureGroups(_ fixtures: [PaletteFixtureSnippet]) -> [SnippetGroup] {
        var grouped: [String: [SnippetModel]] = [:]
        var order: [String] = []
        for item in fixtures {
            if grouped[item.group] == nil {
                order.append(item.group)
                grouped[item.group] = []
            }
            var snippet = SnippetModel(
                title: item.title,
                triggerKeyword: item.triggerKeyword,
                replacementText: item.replacementText
            )
            snippet.tags = item.tags
            grouped[item.group]?.append(snippet)
        }
        return order.map { name in
            SnippetGroup(name: name, snippets: grouped[name] ?? [])
        }
    }

    #endif
}
