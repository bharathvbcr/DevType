import ExpanderEngine
import Foundation

// MARK: - Non-Transform Pipeline Corpus Schemas

public struct PaletteFixtureSnippet: Codable, Equatable, Sendable {
    public let group: String
    public let title: String
    public let triggerKeyword: String
    public let replacementText: String
    public let tags: [String]

    public init(
        group: String,
        title: String,
        triggerKeyword: String,
        replacementText: String,
        tags: [String]
    ) {
        self.group = group
        self.title = title
        self.triggerKeyword = triggerKeyword
        self.replacementText = replacementText
        self.tags = tags
    }
}

public struct PaletteRoutingCase: Codable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let query: String
    public let expectedTool: String?
    public let expectNonEmptyResult: Bool
    public let expectedSubstring: String?

    public init(
        id: String,
        category: String,
        query: String,
        expectedTool: String?,
        expectNonEmptyResult: Bool,
        expectedSubstring: String?
    ) {
        self.id = id
        self.category = category
        self.query = query
        self.expectedTool = expectedTool
        self.expectNonEmptyResult = expectNonEmptyResult
        self.expectedSubstring = expectedSubstring
    }
}

public struct PaletteRoutingCorpus: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let feature: String
    public let passThreshold: Double
    public let fixtureSnippets: [PaletteFixtureSnippet]
    public let cases: [PaletteRoutingCase]

    public init(
        schemaVersion: Int,
        feature: String,
        passThreshold: Double,
        fixtureSnippets: [PaletteFixtureSnippet],
        cases: [PaletteRoutingCase]
    ) {
        self.schemaVersion = schemaVersion
        self.feature = feature
        self.passThreshold = passThreshold
        self.fixtureSnippets = fixtureSnippets
        self.cases = cases
    }

    public static func loadBundledDefault() throws -> PaletteRoutingCorpus {
        try NonTransformCorpusLoader.loadBundled("palette-routing", as: PaletteRoutingCorpus.self)
    }

    public static func load(from url: URL) throws -> PaletteRoutingCorpus {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(PaletteRoutingCorpus.self, from: data)
    }
}

public struct VoiceCorrectionCase: Codable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let rawTranscript: String
    public let localeIdentifier: String
    public let tone: String
    public let expectedProtectedSpans: [String]
    public let expectExactWords: Bool
    public let repeatCount: Int

    public init(
        id: String,
        category: String,
        rawTranscript: String,
        localeIdentifier: String,
        tone: String,
        expectedProtectedSpans: [String],
        expectExactWords: Bool,
        repeatCount: Int
    ) {
        self.id = id
        self.category = category
        self.rawTranscript = rawTranscript
        self.localeIdentifier = localeIdentifier
        self.tone = tone
        self.expectedProtectedSpans = expectedProtectedSpans
        self.expectExactWords = expectExactWords
        self.repeatCount = repeatCount
    }
}

public struct VoiceCorrectionCorpus: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let feature: String
    public let passThreshold: Double
    public let cases: [VoiceCorrectionCase]

    public init(
        schemaVersion: Int,
        feature: String,
        passThreshold: Double,
        cases: [VoiceCorrectionCase]
    ) {
        self.schemaVersion = schemaVersion
        self.feature = feature
        self.passThreshold = passThreshold
        self.cases = cases
    }

    public static func loadBundledDefault() throws -> VoiceCorrectionCorpus {
        try NonTransformCorpusLoader.loadBundled("voice-correction", as: VoiceCorrectionCorpus.self)
    }

    public static func load(from url: URL) throws -> VoiceCorrectionCorpus {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(VoiceCorrectionCorpus.self, from: data)
    }
}

public struct SnippetTaggingCase: Codable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let title: String
    public let body: String
    public let isSecret: Bool
    public let existingTags: [String]
    public let groupNames: [String]
    public let expectSuggestion: Bool
    public let expectedAnyTags: [String]
    public let expectedGroup: String?

    public init(
        id: String,
        category: String,
        title: String,
        body: String,
        isSecret: Bool,
        existingTags: [String],
        groupNames: [String],
        expectSuggestion: Bool,
        expectedAnyTags: [String],
        expectedGroup: String?
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.body = body
        self.isSecret = isSecret
        self.existingTags = existingTags
        self.groupNames = groupNames
        self.expectSuggestion = expectSuggestion
        self.expectedAnyTags = expectedAnyTags
        self.expectedGroup = expectedGroup
    }
}

public struct SnippetTaggingCorpus: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let feature: String
    public let passThreshold: Double
    public let cases: [SnippetTaggingCase]

    public init(
        schemaVersion: Int,
        feature: String,
        passThreshold: Double,
        cases: [SnippetTaggingCase]
    ) {
        self.schemaVersion = schemaVersion
        self.feature = feature
        self.passThreshold = passThreshold
        self.cases = cases
    }

    public static func loadBundledDefault() throws -> SnippetTaggingCorpus {
        try NonTransformCorpusLoader.loadBundled("snippet-tagging", as: SnippetTaggingCorpus.self)
    }

    public static func load(from url: URL) throws -> SnippetTaggingCorpus {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SnippetTaggingCorpus.self, from: data)
    }
}

public enum NonTransformCorpusError: Error, LocalizedError, Equatable, Sendable {
    case missingBundledResource(String)
    case pipelineUnavailable(feature: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .missingBundledResource(let name):
            return "Bundled \(name).json resource not found in AIEvalCore."
        case .pipelineUnavailable(let feature, let reason):
            return "Pipeline '\(feature)' is unavailable: \(reason)"
        }
    }
}

enum NonTransformCorpusLoader {
    static func loadBundled<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        guard let url = Bundle.module.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "Resources"
        ) ?? Bundle.module.url(forResource: name, withExtension: "json") else {
            throw NonTransformCorpusError.missingBundledResource(name)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Outcome & Summary Types

public struct PipelineCaseOutcome: Codable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let passed: Bool
    public let degraded: Bool
    public let deferralRetries: Int
    public let latencyMs: Double
    public let detail: String

    public init(
        id: String,
        category: String,
        passed: Bool,
        degraded: Bool,
        deferralRetries: Int = 0,
        latencyMs: Double,
        detail: String
    ) {
        self.id = id
        self.category = category
        self.passed = passed
        self.degraded = degraded
        self.deferralRetries = deferralRetries
        self.latencyMs = latencyMs
        self.detail = detail
    }
}

public struct PipelineScoreSummary: Codable, Equatable, Sendable {
    public let feature: String
    public let totalCases: Int
    public let passedCases: Int
    public let degradedCases: Int
    public let passRate: Double
    public let baselinePassRate: Double
    public let passRateDelta: Double
    public let minPassRate: Double
    public let degradationRate: Double
    public let deferralRetryCount: Int
    public let p50LatencyMs: Double
    public let p95LatencyMs: Double
    public let cases: [PipelineCaseOutcome]

    public init(
        feature: String,
        totalCases: Int,
        passedCases: Int,
        degradedCases: Int,
        passRate: Double,
        baselinePassRate: Double,
        passRateDelta: Double,
        minPassRate: Double,
        degradationRate: Double,
        deferralRetryCount: Int,
        p50LatencyMs: Double,
        p95LatencyMs: Double,
        cases: [PipelineCaseOutcome]
    ) {
        self.feature = feature
        self.totalCases = totalCases
        self.passedCases = passedCases
        self.degradedCases = degradedCases
        self.passRate = passRate
        self.baselinePassRate = baselinePassRate
        self.passRateDelta = passRateDelta
        self.minPassRate = minPassRate
        self.degradationRate = degradationRate
        self.deferralRetryCount = deferralRetryCount
        self.p50LatencyMs = p50LatencyMs
        self.p95LatencyMs = p95LatencyMs
        self.cases = cases
    }

    public static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clamped = min(max(p, 0), 1)
        let index = Int(ceil(clamped * Double(sorted.count))) - 1
        return sorted[max(0, min(index, sorted.count - 1))]
    }

    public static func summarize(
        feature: String,
        baselineRule: PipelineBaseline,
        outcomes: [PipelineCaseOutcome]
    ) -> PipelineScoreSummary {
        let total = outcomes.count
        let passed = outcomes.filter(\.passed).count
        let degraded = outcomes.filter(\.degraded).count
        let deferrals = outcomes.reduce(0) { $0 + $1.deferralRetries }
        let latencies = outcomes.map(\.latencyMs)
        let passRate = total > 0 ? Double(passed) / Double(total) : 0
        let degradationRate = total > 0 ? Double(degraded) / Double(total) : 0
        return PipelineScoreSummary(
            feature: feature,
            totalCases: total,
            passedCases: passed,
            degradedCases: degraded,
            passRate: passRate,
            baselinePassRate: baselineRule.baselinePassRate,
            passRateDelta: passRate - baselineRule.baselinePassRate,
            minPassRate: baselineRule.minPassRate,
            degradationRate: degradationRate,
            deferralRetryCount: deferrals,
            p50LatencyMs: percentile(latencies, p: 0.50),
            p95LatencyMs: percentile(latencies, p: 0.95),
            cases: outcomes
        )
    }
}

// MARK: - Executor Protocols (Unit-Testable on macOS 14)

public enum PipelineExecutionResult<Value: Sendable>: Sendable {
    case completed(Value)
    case deferredBySystem
    case failed(String)
}

public struct PaletteRoutingSample: Equatable, Sendable {
    public let routedText: String?
    public let calledTools: [String]
    public let latencyMs: Double

    public init(routedText: String?, calledTools: [String], latencyMs: Double) {
        self.routedText = routedText
        self.calledTools = calledTools
        self.latencyMs = latencyMs
    }
}

public protocol PaletteRoutingExecutor: Sendable {
    func route(
        query: String,
        fixtures: [PaletteFixtureSnippet]
    ) async -> PipelineExecutionResult<PaletteRoutingSample>
}

public struct VoiceCorrectionSample: Equatable, Sendable {
    public let text: String
    public let providerID: String
    public let expectedProviderID: String
    public let accepted: Bool
    public let isDegraded: Bool
    public let totalChunks: Int
    public let fallbackChunks: Int
    public let latencyMs: Double

    public init(
        text: String,
        providerID: String,
        expectedProviderID: String,
        accepted: Bool,
        isDegraded: Bool,
        totalChunks: Int,
        fallbackChunks: Int,
        latencyMs: Double
    ) {
        self.text = text
        self.providerID = providerID
        self.expectedProviderID = expectedProviderID
        self.accepted = accepted
        self.isDegraded = isDegraded
        self.totalChunks = totalChunks
        self.fallbackChunks = fallbackChunks
        self.latencyMs = latencyMs
    }
}

public protocol VoiceCorrectionExecutor: Sendable {
    func correct(
        transcript: String,
        localeIdentifier: String,
        tone: CorrectionTone
    ) async -> PipelineExecutionResult<VoiceCorrectionSample>
}

public struct SnippetTaggingSample: Equatable, Sendable {
    public let outcome: SnippetTagSuggester.Outcome
    public let tags: [String]
    public let groupName: String?
    public let latencyMs: Double

    public init(
        outcome: SnippetTagSuggester.Outcome,
        tags: [String],
        groupName: String?,
        latencyMs: Double
    ) {
        self.outcome = outcome
        self.tags = tags
        self.groupName = groupName
        self.latencyMs = latencyMs
    }
}

public protocol SnippetTaggingExecutor: Sendable {
    func suggest(
        title: String,
        body: String,
        isSecret: Bool,
        existingTags: [String],
        groupNames: [String]
    ) async -> PipelineExecutionResult<SnippetTaggingSample>
}

// MARK: - Live FoundationModels Executors (macOS 26+)

#if canImport(FoundationModels)
private final class EvalToolCallRecorder: @unchecked Sendable {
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

@available(macOS 26.0, *)
public struct LivePaletteRoutingExecutor: PaletteRoutingExecutor {
    public init() {}

    public func route(
        query: String,
        fixtures: [PaletteFixtureSnippet]
    ) async -> PipelineExecutionResult<PaletteRoutingSample> {
        let groups = Self.buildFixtureGroups(fixtures)
        let recorder = EvalToolCallRecorder()
        guard let engine = PaletteToolRouter.foundationModelsEngine(
            groupsProvider: { groups },
            onToolCalled: { toolName in recorder.record(toolName) }
        ) else {
            return .failed("Apple Intelligence general model is unavailable for palette routing")
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let routed = await PaletteToolRouter.route(query: query, engine: engine)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        return .completed(PaletteRoutingSample(
            routedText: routed?.text,
            calledTools: recorder.calls,
            latencyMs: elapsedMs
        ))
    }

    private static func buildFixtureGroups(_ fixtures: [PaletteFixtureSnippet]) -> [SnippetGroup] {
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
}

@available(macOS 26.0, *)
public struct LiveVoiceCorrectionExecutor: VoiceCorrectionExecutor {
    private let corrector: FoundationLanguageModelCorrector

    public init(corrector: FoundationLanguageModelCorrector = FoundationLanguageModelCorrector()) {
        self.corrector = corrector
    }

    public func correct(
        transcript: String,
        localeIdentifier: String,
        tone: CorrectionTone
    ) async -> PipelineExecutionResult<VoiceCorrectionSample> {
        let readiness = await corrector.probe()
        guard case .ready = readiness else {
            return .failed("FoundationLanguageModelCorrector not ready (\(readiness))")
        }

        let policy = CorrectionPolicy(tone: tone)
        let spans = ProtectedSpanExtractor.extract(from: transcript, dictionaryTerms: [])
        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: transcript,
            locale: Locale(identifier: localeIdentifier),
            policy: policy,
            protectedSpans: spans,
            deadline: Date().addingTimeInterval(30),
            privacyRoute: .onDeviceOnly
        )

        do {
            let candidate = try await corrector.correct(request)
            let raw = RawTranscript(
                text: transcript,
                localeIdentifier: localeIdentifier,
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
            return .completed(VoiceCorrectionSample(
                text: candidate.text,
                providerID: candidate.providerID,
                expectedProviderID: corrector.descriptor.id,
                accepted: accepted,
                isDegraded: candidate.isDegraded,
                totalChunks: candidate.totalChunks,
                fallbackChunks: candidate.fallbackChunks,
                latencyMs: candidate.latencyMs
            ))
        } catch {
            if AITransformError.isSystemDeferral(error) {
                return .deferredBySystem
            }
            return .failed(error.localizedDescription)
        }
    }
}

@available(macOS 26.0, *)
public struct LiveSnippetTaggingExecutor: SnippetTaggingExecutor {
    public init() {}

    public func suggest(
        title: String,
        body: String,
        isSecret: Bool,
        existingTags: [String],
        groupNames: [String]
    ) async -> PipelineExecutionResult<SnippetTaggingSample> {
        guard let engine = SnippetTagSuggester.foundationModelsEngine() else {
            return .failed("Apple Intelligence contentTagging model is unavailable")
        }
        let result = await SnippetTagSuggester.suggestWithTelemetry(
            title: title,
            body: body,
            isSecret: isSecret,
            existingTags: existingTags,
            groupNames: groupNames,
            engine: engine
        )
        return .completed(SnippetTaggingSample(
            outcome: result.outcome,
            tags: result.suggestion.tags,
            groupName: result.suggestion.groupName,
            latencyMs: result.latencyMs
        ))
    }
}
#endif

// MARK: - Unified Non-Transform Pipeline Runner

public struct NonTransformEvalRunner {
    public static let allPipelineFeatures: [String] = [
        "paletteRouting",
        "voiceCorrection",
        "snippetTagging"
    ]

    private let paletteExecutor: any PaletteRoutingExecutor
    private let voiceExecutor: any VoiceCorrectionExecutor
    private let taggingExecutor: any SnippetTaggingExecutor
    private let sleep: @Sendable (UInt64) async -> Void

    public init(
        paletteExecutor: any PaletteRoutingExecutor,
        voiceExecutor: any VoiceCorrectionExecutor,
        taggingExecutor: any SnippetTaggingExecutor,
        sleep: @escaping @Sendable (UInt64) async -> Void = { nanoseconds in
            guard nanoseconds > 0 else { return }
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.paletteExecutor = paletteExecutor
        self.voiceExecutor = voiceExecutor
        self.taggingExecutor = taggingExecutor
        self.sleep = sleep
    }

    public func runAll(
        paletteCorpus: PaletteRoutingCorpus,
        voiceCorpus: VoiceCorrectionCorpus,
        taggingCorpus: SnippetTaggingCorpus,
        baseline: EvalBaseline,
        maxDeferralRetries: Int = 3,
        deferralBackoffNanoseconds: UInt64 = 1_500_000_000
    ) async -> [PipelineScoreSummary] {
        let palette = await evaluatePaletteRouting(
            corpus: paletteCorpus,
            baselineRule: baseline.pipelineThreshold(for: paletteCorpus.feature, fallbackMinPassRate: paletteCorpus.passThreshold),
            maxDeferralRetries: maxDeferralRetries,
            deferralBackoffNanoseconds: deferralBackoffNanoseconds
        )
        let voice = await evaluateVoiceCorrection(
            corpus: voiceCorpus,
            baselineRule: baseline.pipelineThreshold(for: voiceCorpus.feature, fallbackMinPassRate: voiceCorpus.passThreshold),
            maxDeferralRetries: maxDeferralRetries,
            deferralBackoffNanoseconds: deferralBackoffNanoseconds
        )
        let tagging = await evaluateSnippetTagging(
            corpus: taggingCorpus,
            baselineRule: baseline.pipelineThreshold(for: taggingCorpus.feature, fallbackMinPassRate: taggingCorpus.passThreshold),
            maxDeferralRetries: maxDeferralRetries,
            deferralBackoffNanoseconds: deferralBackoffNanoseconds
        )
        return [palette, voice, tagging]
    }

    public func evaluatePaletteRouting(
        corpus: PaletteRoutingCorpus,
        baselineRule: PipelineBaseline,
        maxDeferralRetries: Int = 3,
        deferralBackoffNanoseconds: UInt64 = 1_500_000_000
    ) async -> PipelineScoreSummary {
        var outcomes: [PipelineCaseOutcome] = []
        outcomes.reserveCapacity(corpus.cases.count)

        for item in corpus.cases {
            let (result, retries) = await executeWithDeferralRetries(
                maxRetries: maxDeferralRetries,
                backoffNanoseconds: deferralBackoffNanoseconds
            ) {
                await paletteExecutor.route(query: item.query, fixtures: corpus.fixtureSnippets)
            }

            switch result {
            case .completed(let sample):
                let passed: Bool
                let degraded: Bool
                if let expectedTool = item.expectedTool {
                    let toolMatched = sample.calledTools.contains(expectedTool)
                    let textMatched: Bool
                    if let expectedSubstring = item.expectedSubstring {
                        textMatched = sample.routedText?.localizedCaseInsensitiveContains(expectedSubstring) ?? false
                    } else {
                        textMatched = !(sample.routedText?.isEmpty ?? true)
                    }
                    passed = toolMatched && (!item.expectNonEmptyResult || textMatched)
                    degraded = sample.routedText == nil
                } else {
                    passed = sample.routedText == nil
                    degraded = !sample.calledTools.isEmpty
                }
                let detail = "tools=\(sample.calledTools.joined(separator: ",")) result=\(sample.routedText ?? "nil")"
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: passed,
                    degraded: degraded,
                    deferralRetries: retries,
                    latencyMs: sample.latencyMs,
                    detail: detail
                ))
            case .deferredBySystem:
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: false,
                    degraded: true,
                    deferralRetries: retries,
                    latencyMs: 0,
                    detail: "error=deferredBySystem"
                ))
            case .failed(let message):
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: false,
                    degraded: true,
                    deferralRetries: retries,
                    latencyMs: 0,
                    detail: "error=\(message)"
                ))
            }
        }

        return PipelineScoreSummary.summarize(
            feature: corpus.feature,
            baselineRule: baselineRule,
            outcomes: outcomes
        )
    }

    public func evaluateVoiceCorrection(
        corpus: VoiceCorrectionCorpus,
        baselineRule: PipelineBaseline,
        maxDeferralRetries: Int = 3,
        deferralBackoffNanoseconds: UInt64 = 1_500_000_000
    ) async -> PipelineScoreSummary {
        var outcomes: [PipelineCaseOutcome] = []
        outcomes.reserveCapacity(corpus.cases.count)

        for item in corpus.cases {
            let transcript = Array(repeating: item.rawTranscript, count: max(1, item.repeatCount))
                .joined(separator: " ")
            let tone = CorrectionTone(rawValue: item.tone) ?? .standard

            let (result, retries) = await executeWithDeferralRetries(
                maxRetries: maxDeferralRetries,
                backoffNanoseconds: deferralBackoffNanoseconds
            ) {
                await voiceExecutor.correct(
                    transcript: transcript,
                    localeIdentifier: item.localeIdentifier,
                    tone: tone
                )
            }

            switch result {
            case .completed(let sample):
                let spansPreserved = item.expectedProtectedSpans.allSatisfy { expected in
                    sample.text.localizedCaseInsensitiveContains(expected)
                }
                let exactWordsOK = !item.expectExactWords
                    || Self.contentWords(sample.text) == Self.contentWords(transcript)
                let passed = sample.accepted && spansPreserved && exactWordsOK && sample.latencyMs > 0
                let degraded = sample.isDegraded || !sample.accepted || sample.providerID != sample.expectedProviderID
                let detail = "provider=\(sample.providerID) chunks=\(sample.totalChunks) fallback=\(sample.fallbackChunks) accepted=\(sample.accepted)"
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: passed,
                    degraded: degraded,
                    deferralRetries: retries,
                    latencyMs: sample.latencyMs,
                    detail: detail
                ))
            case .deferredBySystem:
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: false,
                    degraded: true,
                    deferralRetries: retries,
                    latencyMs: 0,
                    detail: "error=deferredBySystem"
                ))
            case .failed(let message):
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: false,
                    degraded: true,
                    deferralRetries: retries,
                    latencyMs: 0,
                    detail: "error=\(message)"
                ))
            }
        }

        return PipelineScoreSummary.summarize(
            feature: corpus.feature,
            baselineRule: baselineRule,
            outcomes: outcomes
        )
    }

    public func evaluateSnippetTagging(
        corpus: SnippetTaggingCorpus,
        baselineRule: PipelineBaseline,
        maxDeferralRetries: Int = 3,
        deferralBackoffNanoseconds: UInt64 = 1_500_000_000
    ) async -> PipelineScoreSummary {
        var outcomes: [PipelineCaseOutcome] = []
        outcomes.reserveCapacity(corpus.cases.count)

        for item in corpus.cases {
            let (result, retries) = await executeWithDeferralRetries(
                maxRetries: maxDeferralRetries,
                backoffNanoseconds: deferralBackoffNanoseconds
            ) {
                await taggingExecutor.suggest(
                    title: item.title,
                    body: item.body,
                    isSecret: item.isSecret,
                    existingTags: item.existingTags,
                    groupNames: item.groupNames
                )
            }

            switch result {
            case .completed(let sample):
                let isEmptySuggestion = sample.tags.isEmpty && sample.groupName == nil
                let passed: Bool
                let degraded: Bool
                if item.expectSuggestion {
                    let hasTag = !sample.tags.isEmpty
                    let tagMatches = item.expectedAnyTags.isEmpty || sample.tags.contains { tag in
                        item.expectedAnyTags.contains { expected in
                            tag.localizedCaseInsensitiveContains(expected)
                                || expected.localizedCaseInsensitiveContains(tag)
                        }
                    }
                    let groupMatches = item.expectedGroup == nil || sample.groupName == item.expectedGroup
                    passed = sample.outcome == .tagged && hasTag && tagMatches && groupMatches
                    degraded = sample.outcome == .timedOut || sample.outcome == .failed
                } else {
                    passed = isEmptySuggestion
                    degraded = sample.outcome == .timedOut || sample.outcome == .failed
                }
                let detail = "outcome=\(sample.outcome.rawValue) tags=\(sample.tags.joined(separator: ",")) group=\(sample.groupName ?? "nil")"
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: passed,
                    degraded: degraded,
                    deferralRetries: retries,
                    latencyMs: sample.latencyMs,
                    detail: detail
                ))
            case .deferredBySystem:
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: false,
                    degraded: true,
                    deferralRetries: retries,
                    latencyMs: 0,
                    detail: "error=deferredBySystem"
                ))
            case .failed(let message):
                outcomes.append(PipelineCaseOutcome(
                    id: item.id,
                    category: item.category,
                    passed: false,
                    degraded: true,
                    deferralRetries: retries,
                    latencyMs: 0,
                    detail: "error=\(message)"
                ))
            }
        }

        return PipelineScoreSummary.summarize(
            feature: corpus.feature,
            baselineRule: baselineRule,
            outcomes: outcomes
        )
    }

    private func executeWithDeferralRetries<Value: Sendable>(
        maxRetries: Int,
        backoffNanoseconds: UInt64,
        operation: () async -> PipelineExecutionResult<Value>
    ) async -> (PipelineExecutionResult<Value>, Int) {
        var retries = 0
        var lastResult: PipelineExecutionResult<Value> = .deferredBySystem
        let limit = max(0, maxRetries)
        for attempt in 0...limit {
            let result = await operation()
            if case .deferredBySystem = result, attempt < limit {
                retries += 1
                await sleep(backoffNanoseconds)
                continue
            }
            lastResult = result
            break
        }
        return (lastResult, retries)
    }

    static func contentWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
