import Foundation

public enum BaselineBenchCommand: Equatable, Sendable {
    case help
    case dryRun
    case live
    case verifyReport(String)
    case dictationDryRun
    case dictationABBA
    case verifyDictationReport(String)
}

public struct BaselineBenchOptions: Equatable, Sendable {
    public static let defaultTrigger = ";dtbench"
    public static let defaultExpansion = "[[DT-BENCH-OK-9M2K]]"
    public static let defaultVirtualAudioDevice = "BlackHole 2ch"

    public var command: BaselineBenchCommand = .help
    public var trigger: String = BaselineBenchOptions.defaultTrigger
    public var expansion: String = BaselineBenchOptions.defaultExpansion
    public var rounds: Int = 5
    public var warmupRounds: Int = 1
    public var seed: UInt64?
    public var surfaces: [BenchmarkSurfaceID] = BenchmarkSurfaceID.allCases
    public var outputPath: String?
    public var markdownOutputPath: String?
    public var releaseTag: String?
    public var repoPath: String?
    public var thresholds: GateThresholds = .default
    public var dictationThresholds: DictationThresholds = .default
    public var audioDeviceName: String = BaselineBenchOptions.defaultVirtualAudioDevice
    public var voiceCorpusPath: String?

    public struct ParseError: Error, Equatable, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    public static let usage = """
    DevType macOS baseline benchmark gate (Text Replacement & Dictation ABBA).
    Runs interleaved ABBA HID tests against NSUserReplacementItems across AppKit,
    Safari WebKit, and Chromium-class fields, or interleaved ABBA dictation tests
    against macOS built-in Dictation over virtual audio routing on an isolated
    self-hosted macOS GUI runner.

    usage: Scripts/baseline-bench.sh <command> [options]

    commands
      --live                          Run the live interleaved ABBA Text Replacement benchmark and enforce gate thresholds.
      --dry-run                       Run preflight and ABBA plan validation without posting HID events or mutating defaults.
      --verify-report PATH            Re-evaluate Text Replacement regression-gate thresholds against an existing JSON report.
      --dictation-abba                Run the live interleaved ABBA dictation comparison (DevType vs Apple built-in Dictation).
      --dictation-dry-run             Validate dictation corpus, virtual audio device, and ABBA schedule without live audio injection.
      --verify-dictation-report PATH  Re-evaluate dictation ABBA regression-gate thresholds against an existing JSON report.
      --help, -h                      Print this help text.

    options
      --rounds N                Measured ABBA rounds per surface/clip (default 5, range 1..50).
      --warmup N                Warmup ABBA rounds per surface/clip (default 1, range 0..10).
      --seed N                  Deterministic RNG seed for typing-rhythm jitter.
      --trigger T               Benchmark trigger string (default \(BaselineBenchOptions.defaultTrigger)).
      --expansion E             Benchmark replacement text (default \(BaselineBenchOptions.defaultExpansion)).
      --surfaces LIST           Comma-separated surfaces: appkit,safari-webkit,chromium (default all).
      --audio-device NAME       Virtual audio input device for dictation ABBA mode (default \(BaselineBenchOptions.defaultVirtualAudioDevice)).
      --voice-corpus PATH       Optional path to voice evaluation manifest.json (defaults to bundled VoiceEvalCore corpus).
      --output PATH             Write verified JSON report to PATH.
      --markdown-output PATH    Write Markdown summary to PATH.
      --release-tag TAG         Optional release tag stamped into the JSON report (e.g. v1.5.0).
      --min-delivery-rate R     Minimum DevType delivery rate in [0, 1] (default 0.99).
      --max-p95-ratio R         Maximum DevType/macOS p95 latency ratio (default 2.0).
      --max-rss-overhead-mb M   Maximum RSS overhead in MB above baseline daemon (default 120.0).
      --repo PATH               Checkout root path.
    """

    public static func parse(_ arguments: [String]) throws -> BaselineBenchOptions {
        var options = BaselineBenchOptions()
        var index = 0

        func nextValue(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else {
                throw ParseError("\(flag) requires a value")
            }
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                options.command = .help
            case "--live":
                options.command = .live
            case "--dry-run":
                options.command = .dryRun
            case "--verify-report":
                options.command = .verifyReport(try nextValue(arg))
            case "--dictation-abba":
                options.command = .dictationABBA
            case "--dictation-dry-run":
                options.command = .dictationDryRun
            case "--verify-dictation-report":
                options.command = .verifyDictationReport(try nextValue(arg))
            case "--audio-device":
                let value = try nextValue(arg)
                guard !value.isEmpty else { throw ParseError("--audio-device must not be empty") }
                options.audioDeviceName = value
            case "--voice-corpus":
                let value = try nextValue(arg)
                guard !value.isEmpty else { throw ParseError("--voice-corpus must not be empty") }
                options.voiceCorpusPath = value
            case "--rounds":
                guard let value = Int(try nextValue(arg)), (1...50).contains(value) else {
                    throw ParseError("--rounds must be an integer between 1 and 50")
                }
                options.rounds = value
            case "--warmup":
                guard let value = Int(try nextValue(arg)), (0...10).contains(value) else {
                    throw ParseError("--warmup must be an integer between 0 and 10")
                }
                options.warmupRounds = value
            case "--seed":
                guard let value = UInt64(try nextValue(arg)) else {
                    throw ParseError("--seed must be a non-negative integer")
                }
                options.seed = value
            case "--trigger":
                let value = try nextValue(arg)
                guard !value.isEmpty else { throw ParseError("--trigger must not be empty") }
                options.trigger = value
            case "--expansion":
                let value = try nextValue(arg)
                guard !value.isEmpty else { throw ParseError("--expansion must not be empty") }
                options.expansion = value
            case "--surfaces":
                let raw = try nextValue(arg)
                let parts = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
                guard !parts.isEmpty else { throw ParseError("--surfaces must list at least one surface") }
                var parsed: [BenchmarkSurfaceID] = []
                for part in parts {
                    guard let surface = BenchmarkSurfaceID(rawValue: part) else {
                        throw ParseError("unknown surface '\(part)'; expected appkit, safari-webkit, or chromium")
                    }
                    if !parsed.contains(surface) { parsed.append(surface) }
                }
                options.surfaces = parsed
            case "--output":
                options.outputPath = try nextValue(arg)
            case "--markdown-output":
                options.markdownOutputPath = try nextValue(arg)
            case "--release-tag":
                options.releaseTag = try nextValue(arg)
            case "--min-delivery-rate":
                guard let value = Double(try nextValue(arg)), value >= 0.0, value <= 1.0 else {
                    throw ParseError("--min-delivery-rate must be between 0.0 and 1.0")
                }
                options.thresholds.minDevTypeDeliveryRate = value
            case "--max-p95-ratio":
                guard let value = Double(try nextValue(arg)), value > 0.0 else {
                    throw ParseError("--max-p95-ratio must be a positive number")
                }
                options.thresholds.maxP95LatencyRatio = value
            case "--max-rss-overhead-mb":
                guard let value = Double(try nextValue(arg)), value > 0.0 else {
                    throw ParseError("--max-rss-overhead-mb must be a positive number")
                }
                options.thresholds.maxRssOverheadMB = value
            case "--repo":
                options.repoPath = try nextValue(arg)
            default:
                throw ParseError("unknown argument \(arg)")
            }
            index += 1
        }
        return options
    }
}
