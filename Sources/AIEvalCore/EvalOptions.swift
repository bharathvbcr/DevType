import ExpanderEngine
import Foundation

/// Execution backend selected via `AIEvalHarness --backend`.
public enum EvalBackendKind: String, Codable, Equatable, Sendable, CaseIterable {
    case apple
    case local
    case embedded
    case router
    case cloud
    case cloudReplay = "cloud-replay"
}

/// Parsed CLI options for `AIEvalHarness`.
public struct EvalCLIOptions: Equatable, Sendable {
    public var backend: EvalBackendKind
    public var cloudProvider: CloudAIProvider?
    public var endpoint: String?
    public var model: String?
    public var cassetteDirectory: String?
    public var trials: Int
    public var corpusPath: String?
    public var piiCorpusPath: String?
    public var skipPIICorpus: Bool
    public var baselinePath: String?
    public var jsonOutPath: String?
    public var markdownOutPath: String?
    public var kindFilter: AITransformKind?
    public var maxDeferralRetries: Int
    public var deferralBackoffMilliseconds: Int
    public var maxRequests: Int?
    public var maxTokensBudget: Int?
    public var skipJudge: Bool
    public var skipPipelines: Bool
    public var skipLatencyBenchmarks: Bool
    public var showHelp: Bool

    public init(
        backend: EvalBackendKind = .apple,
        cloudProvider: CloudAIProvider? = nil,
        endpoint: String? = nil,
        model: String? = nil,
        cassetteDirectory: String? = nil,
        trials: Int = 3,
        corpusPath: String? = nil,
        piiCorpusPath: String? = nil,
        skipPIICorpus: Bool = false,
        baselinePath: String? = nil,
        jsonOutPath: String? = nil,
        markdownOutPath: String? = nil,
        kindFilter: AITransformKind? = nil,
        maxDeferralRetries: Int = 3,
        deferralBackoffMilliseconds: Int = 1_500,
        maxRequests: Int? = nil,
        maxTokensBudget: Int? = nil,
        skipJudge: Bool = false,
        skipPipelines: Bool = false,
        skipLatencyBenchmarks: Bool = false,
        showHelp: Bool = false
    ) {
        self.backend = backend
        self.cloudProvider = cloudProvider
        self.endpoint = endpoint
        self.model = model
        self.cassetteDirectory = cassetteDirectory
        self.trials = trials
        self.corpusPath = corpusPath
        self.piiCorpusPath = piiCorpusPath
        self.skipPIICorpus = skipPIICorpus
        self.baselinePath = baselinePath
        self.jsonOutPath = jsonOutPath
        self.markdownOutPath = markdownOutPath
        self.kindFilter = kindFilter
        self.maxDeferralRetries = maxDeferralRetries
        self.deferralBackoffMilliseconds = deferralBackoffMilliseconds
        self.maxRequests = maxRequests
        self.maxTokensBudget = maxTokensBudget
        self.skipJudge = skipJudge
        self.skipPipelines = skipPipelines
        self.skipLatencyBenchmarks = skipLatencyBenchmarks
        self.showHelp = showHelp
    }

    public static let usageText = """
    Usage: AIEvalHarness [options]

    Options:
      --backend MODE             Transform backend: apple, local, embedded, router, cloud, or cloud-replay (default: apple)
      --provider NAME            Cloud provider: openai, anthropic, gemini, or openrouter (required for --backend cloud)
      --endpoint URL             Loopback Ollama/OpenAI endpoint URL for --backend local|router
      --model NAME               Model identifier override for --backend local|embedded|router|cloud|cloud-replay
      --cassette-dir PATH        Directory containing sanitized SSE replay cassettes for --backend cloud-replay
      --trials N                 Number of trials per corpus case (default: 3)
      --corpus PATH              Path to corpus JSON (default: bundled corpus.v2.json)
      --pii-corpus PATH          Path to PII placeholder-integrity corpus JSON (default: bundled pii-placeholder-corpus.v1.json)
      --skip-pii-corpus          Skip PII placeholder-integrity corpus on --backend cloud|cloud-replay
      --baseline PATH            Path to committed baseline JSON (default: strict built-in defaults)
      --json-out PATH            Write machine-readable JSON scorecard to PATH
      --markdown-out PATH        Write human-readable Markdown scorecard to PATH
      --kind RAW_VALUE           Filter evaluation to a single AITransformKind raw value
      --deferral-retries N       Max automatic retries on transient deferrals/rate limits (default: 3)
      --deferral-backoff-ms MS   Delay in milliseconds between transient retries (default: 1500)
      --max-requests N           Hard per-run request cap, internal retries included (latency benchmarks are not counted)
      --max-tokens-budget N      Hard per-run estimated token cap (latency benchmarks are not counted)
      --skip-judge               Disable subjective judge scoring (deterministic rubrics only)
      --skip-pipelines           Skip non-transform AI pipelines (palette routing, voice correction, snippet tagging; --backend apple only)
      --skip-latency-benchmarks  Skip streaming latency and multi-line amplification benchmarks
      -h, --help                 Show this help message
    """

    public static func parse(_ arguments: [String]) throws -> EvalCLIOptions {
        var options = EvalCLIOptions()
        var index = 0

        func nextValue(for flag: String) throws -> String {
            guard index + 1 < arguments.count else {
                throw EvalCLIOptionsError.missingValue(flag)
            }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "-h", "--help":
                options.showHelp = true
            case "--backend":
                let raw = try nextValue(for: arg)
                let normalized = raw.lowercased()
                if normalized == "cloudreplay" || normalized == "cloud_replay" {
                    options.backend = .cloudReplay
                } else if let parsedBackend = EvalBackendKind(rawValue: normalized) {
                    options.backend = parsedBackend
                } else {
                    throw EvalCLIOptionsError.invalidBackend(raw)
                }
            case "--provider":
                let raw = try nextValue(for: arg)
                guard let parsedProvider = CloudAIProvider(rawValue: raw.lowercased()) else {
                    throw EvalCLIOptionsError.invalidProvider(raw)
                }
                options.cloudProvider = parsedProvider
            case "--endpoint":
                options.endpoint = try nextValue(for: arg)
            case "--model":
                options.model = try nextValue(for: arg)
            case "--cassette-dir":
                options.cassetteDirectory = try nextValue(for: arg)
            case "--trials":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 1 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.trials = value
            case "--corpus":
                options.corpusPath = try nextValue(for: arg)
            case "--pii-corpus":
                options.piiCorpusPath = try nextValue(for: arg)
            case "--skip-pii-corpus":
                options.skipPIICorpus = true
            case "--baseline":
                options.baselinePath = try nextValue(for: arg)
            case "--json-out":
                options.jsonOutPath = try nextValue(for: arg)
            case "--markdown-out":
                options.markdownOutPath = try nextValue(for: arg)
            case "--kind":
                let raw = try nextValue(for: arg)
                guard let kind = AITransformKind.named(raw), kind.requiresModel else {
                    throw EvalCLIOptionsError.invalidKind(raw)
                }
                options.kindFilter = kind
            case "--deferral-retries":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 0 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.maxDeferralRetries = value
            case "--deferral-backoff-ms":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 0 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.deferralBackoffMilliseconds = value
            case "--max-requests":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 1 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.maxRequests = value
            case "--max-tokens-budget":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 1 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.maxTokensBudget = value
            case "--skip-judge":
                options.skipJudge = true
            case "--skip-pipelines":
                options.skipPipelines = true
            case "--skip-latency-benchmarks":
                options.skipLatencyBenchmarks = true
            default:
                throw EvalCLIOptionsError.unknownFlag(arg)
            }
            index += 1
        }

        if options.backend == .cloud, options.cloudProvider == nil, !options.showHelp {
            throw EvalCLIOptionsError.missingProvider
        }
        return options
    }
}

public enum EvalCLIOptionsError: Error, LocalizedError, Equatable, Sendable {
    case unknownFlag(String)
    case missingValue(String)
    case invalidInteger(flag: String, value: String)
    case invalidKind(String)
    case invalidBackend(String)
    case invalidProvider(String)
    case missingProvider

    public var errorDescription: String? {
        switch self {
        case .unknownFlag(let flag):
            return "Unknown option: \(flag)"
        case .missingValue(let flag):
            return "Missing value for option: \(flag)"
        case .invalidInteger(let flag, let value):
            return "Invalid integer '\(value)' for option \(flag)"
        case .invalidKind(let raw):
            return "Unknown or non-model AITransformKind: '\(raw)'"
        case .invalidBackend(let raw):
            let allowed = EvalBackendKind.allCases.map(\.rawValue).joined(separator: ", ")
            return "Invalid backend '\(raw)'. Expected one of: \(allowed)"
        case .invalidProvider(let raw):
            let allowed = CloudAIProvider.allCases.map(\.rawValue).joined(separator: ", ")
            return "Invalid cloud provider '\(raw)'. Expected one of: \(allowed)"
        case .missingProvider:
            return "--backend cloud makes paid requests and needs an explicit --provider"
        }
    }
}
