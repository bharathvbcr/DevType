import AIEvalCore
import ExpanderEngine
import Foundation

@main
struct AIEvalHarnessMain {
    static func main() async {
        let exitCode = await run(arguments: Array(CommandLine.arguments.dropFirst()))
        Foundation.exit(exitCode)
    }

    static func run(arguments: [String]) async -> Int32 {
        let options: EvalCLIOptions
        do {
            options = try EvalCLIOptions.parse(arguments)
        } catch {
            writeStdErr("error: \(error.localizedDescription)\n\n\(EvalCLIOptions.usageText)\n")
            return 2
        }

        if options.showHelp {
            print(EvalCLIOptions.usageText)
            return 0
        }

        let corpus: EvalCorpus
        let baseline: EvalBaseline
        do {
            if let corpusPath = options.corpusPath {
                corpus = try EvalCorpus.load(from: URL(fileURLWithPath: corpusPath))
            } else {
                corpus = try EvalCorpus.loadBundledDefault()
            }
            try corpus.validate(requireAllKinds: options.kindFilter == nil)

            if let baselinePath = options.baselinePath {
                baseline = try EvalBaseline.load(from: URL(fileURLWithPath: baselinePath))
                try baseline.validate()
            } else {
                baseline = EvalBaseline.strictDefault
            }
        } catch {
            writeStdErr("error: failed to load evaluation configuration: \(error.localizedDescription)\n")
            return 2
        }

#if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            writeStdErr("error: AIEvalHarness requires macOS 26.0 or later with Apple Intelligence enabled.\n")
            return 1
        }
        guard case .available = AITextTransformSupport.availability else {
            writeStdErr("error: Apple Foundation Models unavailable: \(AITextTransformSupport.availability)\n")
            return 1
        }

        let executor = LiveAITransformExecutor()
        let judge: (any AISubjectiveJudge)? = options.skipJudge ? nil : OnDeviceJudge()
        let runner = EvalRunner(executor: executor, judge: judge)
        let config = EvalRunnerConfiguration(
            trials: options.trials,
            maxDeferralRetries: options.maxDeferralRetries,
            deferralBackoffNanoseconds: UInt64(options.deferralBackoffMilliseconds) * 1_000_000,
            judgeEnabled: !options.skipJudge,
            kindFilter: options.kindFilter
        )

        do {
            let scorecard = try await runner.run(
                corpus: corpus,
                baseline: baseline,
                configuration: config
            )
            let markdown = EvalScorecardMarkdown.render(scorecard)
            print(markdown)

            if let jsonOutPath = options.jsonOutPath {
                let url = URL(fileURLWithPath: jsonOutPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try scorecard.encodeJSON()
                try data.write(to: url, options: .atomic)
            }

            if let markdownOutPath = options.markdownOutPath {
                let url = URL(fileURLWithPath: markdownOutPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try markdown.write(to: url, atomically: true, encoding: .utf8)
            }

            return scorecard.gate.passed ? 0 : 1
        } catch {
            writeStdErr("error: evaluation run aborted: \(error.localizedDescription)\n")
            return 1
        }
#else
        writeStdErr("error: AIEvalHarness was compiled without FoundationModels (requires macOS 26 SDK).\n")
        return 1
#endif
    }

    private static func writeStdErr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
