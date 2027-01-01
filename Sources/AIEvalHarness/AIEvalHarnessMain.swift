import AIEvalCore
import ExpanderEngine
import Foundation
import LocalLLMWorkerXPC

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

        let resolved: ResolvedExecution
        switch await resolveExecution(options: options) {
        case .success(let value):
            resolved = value
        case .failure(let failure):
            writeStdErr("error: \(failure.message)\n")
            return failure.exitCode
        }

        let runner = EvalRunner(executor: resolved.executor, judge: resolved.judge)
        let backoffNs = UInt64(options.deferralBackoffMilliseconds) * 1_000_000
        let config = EvalRunnerConfiguration(
            trials: options.trials,
            maxDeferralRetries: options.maxDeferralRetries,
            deferralBackoffNanoseconds: backoffNs,
            judgeEnabled: !options.skipJudge && resolved.judge != nil,
            kindFilter: options.kindFilter,
            maxRequests: options.maxRequests,
            maxTokensBudget: options.maxTokensBudget
        )
        let metadata = EvalRunMetadata.current(
            backend: resolved.backendLabel,
            model: resolved.modelLabel
        )

        let piiCorpus: EvalCorpus?
        let shouldRunPIICorpus = !options.skipPIICorpus
            && (options.piiCorpusPath != nil || options.backend == .cloud || options.backend == .cloudReplay)
        if shouldRunPIICorpus {
            do {
                let loaded: EvalCorpus
                if let piiCorpusPath = options.piiCorpusPath {
                    loaded = try EvalCorpus.load(from: URL(fileURLWithPath: piiCorpusPath))
                } else {
                    loaded = try EvalCorpus.loadBundledPIIPlaceholderCorpus()
                }
                try loaded.validate(requireAllKinds: false)
                piiCorpus = loaded
            } catch {
                writeStdErr("error: failed to load PII placeholder-integrity corpus: \(error.localizedDescription)\n")
                return 2
            }
        } else {
            piiCorpus = nil
        }

        do {
            // Non-transform pipelines (palette routing, voice correction, snippet tagging)
            // depend on Apple Foundation Models, so they run only for --backend apple.
            // Streaming latency benchmarks run for all backends (apple, local, embedded, router, cloud, cloud-replay).
            var pipelineSummaries: [PipelineScoreSummary] = []
            var latencyBenchmarks: [StreamingLatencyMetricResult] = []
            let runsAppleOnlyPipelines = options.backend == .apple && options.kindFilter == nil
            if options.backend != .apple && options.kindFilter == nil && !options.skipPipelines {
                writeStdErr(
                    "note: --backend \(options.backend.rawValue) skips the Apple-only non-transform pipeline suites.\n"
                )
            }
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *), runsAppleOnlyPipelines, !options.skipPipelines {
                let savedAIEnabled = AIPreferences.isEnabled
                let savedSemanticRouting = AIPreferences.isSemanticRoutingEnabled
                let savedTaggingEnabled = SnippetTagSuggester.isEnabled
                AIPreferences.isEnabled = true
                AIPreferences.isSemanticRoutingEnabled = true
                SnippetTagSuggester.isEnabled = true
                defer {
                    AIPreferences.isEnabled = savedAIEnabled
                    AIPreferences.isSemanticRoutingEnabled = savedSemanticRouting
                    SnippetTagSuggester.isEnabled = savedTaggingEnabled
                }

                let paletteCorpus = try PaletteRoutingCorpus.loadBundledDefault()
                let voiceCorpus = try VoiceCorrectionCorpus.loadBundledDefault()
                let taggingCorpus = try SnippetTaggingCorpus.loadBundledDefault()
                let pipelineRunner = NonTransformEvalRunner(
                    paletteExecutor: LivePaletteRoutingExecutor(),
                    voiceExecutor: LiveVoiceCorrectionExecutor(),
                    taggingExecutor: LiveSnippetTaggingExecutor()
                )
                pipelineSummaries = await pipelineRunner.runAll(
                    paletteCorpus: paletteCorpus,
                    voiceCorpus: voiceCorpus,
                    taggingCorpus: taggingCorpus,
                    baseline: baseline,
                    maxDeferralRetries: options.maxDeferralRetries,
                    deferralBackoffNanoseconds: backoffNs
                )
            }
            #endif

            if options.kindFilter == nil && !options.skipLatencyBenchmarks {
                let latencyRunner = StreamingLatencyBenchmarkRunner(
                    executor: resolved.streamingBenchmarkExecutor
                )
                latencyBenchmarks = await latencyRunner.run(
                    baseline: baseline,
                    maxDeferralRetries: options.maxDeferralRetries,
                    deferralBackoffNanoseconds: backoffNs
                )
                for metric in latencyBenchmarks {
                    print(metric.formatBenchResultLine())
                }
            }

            let scorecard = try await runner.run(
                corpus: corpus,
                baseline: baseline,
                configuration: config,
                pipelineSummaries: pipelineSummaries,
                latencyBenchmarks: latencyBenchmarks,
                piiCorpus: piiCorpus,
                metadata: metadata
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
    }

    private struct ResolvedExecution {
        let executor: any AITransformExecutor
        let streamingBenchmarkExecutor: any AIStreamingBenchmarkExecutor
        let judge: (any AISubjectiveJudge)?
        let backendLabel: String
        let modelLabel: String?
    }

    private struct ResolutionFailure: Error {
        let exitCode: Int32
        let message: String
    }

    private static func resolveExecution(
        options: EvalCLIOptions
    ) async -> Result<ResolvedExecution, ResolutionFailure> {
        switch options.backend {
        case .apple:
            #if canImport(FoundationModels)
            guard #available(macOS 26.0, *) else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "AIEvalHarness --backend apple requires macOS 26.0 or later with Apple Intelligence enabled."
                ))
            }
            guard case .available = AITextTransformSupport.appleAvailability else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "Apple Foundation Models unavailable: \(AITextTransformSupport.appleAvailability)"
                ))
            }
            let executor = LiveAITransformExecutor()
            let streamingBenchmarkExecutor = LiveAIStreamingBenchmarkExecutor()
            let judge: (any AISubjectiveJudge)? = options.skipJudge ? nil : OnDeviceJudge()
            return .success(ResolvedExecution(
                executor: executor,
                streamingBenchmarkExecutor: streamingBenchmarkExecutor,
                judge: judge,
                backendLabel: "apple",
                modelLabel: "apple-foundation-models"
            ))
            #else
            return .failure(ResolutionFailure(
                exitCode: 1,
                message: "AIEvalHarness --backend apple was compiled without FoundationModels (requires macOS 26 SDK)."
            ))
            #endif

        case .local:
            let route: LocalLLMEndpointRoute
            switch resolveValidatedLocalRoute(endpointOverride: options.endpoint) {
            case .success(let validated):
                route = validated
            case .failure(let failure):
                return .failure(failure)
            }
            let model = resolveLocalModel(override: options.model)
            let localBackend = LocalHTTPTransformBackend(
                endpointProvider: { route.endpointURL },
                modelProvider: { model }
            )
            let availability = await localBackend.availability()
            guard case .available = availability else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "Local LLM backend unavailable at \(route.endpointURL.absoluteString): \(availability)"
                ))
            }
            let judge = resolveOptionalAppleJudge(skipJudge: options.skipJudge)
            return .success(ResolvedExecution(
                executor: BackendAITransformExecutor(backend: localBackend),
                streamingBenchmarkExecutor: BackendAIStreamingBenchmarkExecutor(backend: localBackend),
                judge: judge,
                backendLabel: "local",
                modelLabel: model
            ))

        case .embedded:
            let preferredModelID = options.model?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedPreferredID = (preferredModelID?.isEmpty == false)
                ? preferredModelID
                : AIPreferences.selectedLocalModelID
            guard let installedModel = LocalModelStorageManager.shared.resolvedInstalledModel(
                preferredID: resolvedPreferredID
            ) else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "Embedded local LLM backend unavailable: no verified curated GGUF model is installed in LocalModelStorageManager."
                ))
            }
            let embeddedBackend = EmbeddedLocalLLMBackend(
                storage: .shared,
                engine: XPCLocalLLMRuntimeEngine(),
                selectedModelIDProvider: { installedModel.id }
            )
            let availability = await embeddedBackend.availability()
            guard case .available = availability else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "Embedded local LLM backend unavailable for model '\(installedModel.id)': \(availability)"
                ))
            }
            let judge = resolveOptionalAppleJudge(skipJudge: options.skipJudge)
            return .success(ResolvedExecution(
                executor: BackendAITransformExecutor(backend: embeddedBackend),
                streamingBenchmarkExecutor: BackendAIStreamingBenchmarkExecutor(backend: embeddedBackend),
                judge: judge,
                backendLabel: "embedded",
                modelLabel: installedModel.id
            ))

        case .router:
            let route: LocalLLMEndpointRoute
            switch resolveValidatedLocalRoute(endpointOverride: options.endpoint) {
            case .success(let validated):
                route = validated
            case .failure(let failure):
                return .failure(failure)
            }
            let model = resolveLocalModel(override: options.model)
            let localBackend = LocalHTTPTransformBackend(
                endpointProvider: { route.endpointURL },
                modelProvider: { model }
            )
            let embeddedBackend = EmbeddedLocalLLMBackend(
                storage: .shared,
                engine: XPCLocalLLMRuntimeEngine(),
                selectedModelIDProvider: { AIPreferences.selectedLocalModelID }
            )
            let appleBackend = makeOptionalAppleBackend()
            let router = AITransformRouter(
                appleBackend: appleBackend,
                embeddedBackend: embeddedBackend,
                localBackend: localBackend,
                providerModeProvider: { .automatic },
                endpointProvider: { route.endpointURL },
                isEnabledProvider: { true }
            )
            let availability = await router.refreshedAvailability()
            guard case .available = availability else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "AITransformRouter unavailable (endpoint \(route.endpointURL.absoluteString)): \(availability)"
                ))
            }
            let judge = resolveOptionalAppleJudge(skipJudge: options.skipJudge)
            return .success(ResolvedExecution(
                executor: BackendAITransformExecutor(backend: router),
                streamingBenchmarkExecutor: BackendAIStreamingBenchmarkExecutor(backend: router),
                judge: judge,
                backendLabel: "router",
                modelLabel: model
            ))

        case .cloud:
            guard let provider = options.cloudProvider else {
                return .failure(ResolutionFailure(
                    exitCode: 2,
                    message: EvalCLIOptionsError.missingProvider.localizedDescription
                ))
            }
            let model = resolveCloudModel(provider: provider, override: options.model)
            guard let apiKey = resolveCloudAPIKey(for: provider) else {
                let envNames = cloudAPIKeyEnvironmentVariables(for: provider).joined(separator: " or ")
                return .failure(ResolutionFailure(
                    exitCode: 2,
                    message: "Missing API key for --backend cloud --provider \(provider.rawValue): set \(envNames)."
                ))
            }
            let cloudBackend = CloudHTTPTransformBackend(
                providerSelection: { provider },
                modelProvider: { _ in model },
                apiKeyStateProvider: { requestedProvider in
                    requestedProvider == provider ? .available(apiKey) : .missing
                },
                uploadAuthorized: { true }
            )
            let router = AITransformRouter(
                appleBackend: nil,
                embeddedBackend: nil,
                cloudBackend: cloudBackend,
                cloudAvailabilityProvider: { cloudBackend.synchronousAvailability() },
                providerModeProvider: { .cloudProvider },
                isEnabledProvider: { true }
            )
            let availability = await router.refreshedAvailability()
            guard case .available = availability else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "Cloud AI backend unavailable for provider '\(provider.rawValue)': \(availability)"
                ))
            }
            let judge = resolveOptionalAppleJudge(skipJudge: options.skipJudge)
            return .success(ResolvedExecution(
                executor: BackendAITransformExecutor(backend: router, preferStreaming: true),
                streamingBenchmarkExecutor: BackendAIStreamingBenchmarkExecutor(backend: router),
                judge: judge,
                backendLabel: "cloud:\(provider.rawValue)",
                modelLabel: model
            ))

        case .cloudReplay:
            let provider = options.cloudProvider ?? .openai
            let cassette: CloudReplayCassette
            do {
                let dirURL = options.cassetteDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
                cassette = try CloudReplayCassette.load(for: provider, directory: dirURL)
                try CloudCassetteSanitizer.validate(cassette)
            } catch {
                return .failure(ResolutionFailure(
                    exitCode: 2,
                    message: "Failed to load/validate cloud replay cassette for '\(provider.rawValue)': \(error.localizedDescription)"
                ))
            }

            let model = resolveCloudModel(
                provider: provider,
                override: options.model ?? cassette.model
            )
            CloudCassetteReplayStore.shared.install([cassette])
            let replaySession = CloudEndpointSecurity.makeSession(
                protocolClasses: [CloudCassetteReplayURLProtocol.self]
            )
            let cloudBackend = CloudHTTPTransformBackend(
                providerSelection: { provider },
                modelProvider: { _ in model },
                apiKeyStateProvider: { requestedProvider in
                    // Synthetic offline token; CloudCassetteReplayURLProtocol fails closed without network egress.
                    requestedProvider == provider ? .available("replay-offline-fixture-token") : .missing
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
            let availability = await router.refreshedAvailability()
            guard case .available = availability else {
                return .failure(ResolutionFailure(
                    exitCode: 1,
                    message: "Cloud replay backend unavailable for provider '\(provider.rawValue)': \(availability)"
                ))
            }
            let judge = resolveOptionalAppleJudge(skipJudge: options.skipJudge)
            return .success(ResolvedExecution(
                executor: BackendAITransformExecutor(backend: router, preferStreaming: true),
                streamingBenchmarkExecutor: BackendAIStreamingBenchmarkExecutor(backend: router),
                judge: judge,
                backendLabel: "cloud-replay:\(provider.rawValue)",
                modelLabel: model
            ))
        }
    }

    private static func resolveCloudModel(provider: CloudAIProvider, override: String?) -> String {
        if let raw = override?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        return provider.defaultModel
    }

    private static func cloudAPIKeyEnvironmentVariables(for provider: CloudAIProvider) -> [String] {
        switch provider {
        case .openai:
            return ["OPENAI_API_KEY"]
        case .anthropic:
            return ["ANTHROPIC_API_KEY"]
        case .gemini:
            return ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
        case .openrouter:
            return ["OPENROUTER_API_KEY"]
        }
    }

    private static func resolveCloudAPIKey(
        for provider: CloudAIProvider,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        for variable in cloudAPIKeyEnvironmentVariables(for: provider) {
            if let value = environment[variable]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func resolveValidatedLocalRoute(
        endpointOverride: String?
    ) -> Result<LocalLLMEndpointRoute, ResolutionFailure> {
        let endpointURL: URL
        if let raw = endpointOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let parsed = URL(string: raw) else {
                return .failure(ResolutionFailure(
                    exitCode: 2,
                    message: "Invalid --endpoint URL: '\(raw)'"
                ))
            }
            endpointURL = parsed
        } else {
            endpointURL = VoicePreferences.localLLMEndpoint
        }

        do {
            // Enforces LocalEndpointSecurity loopback validation and supported API paths.
            let route = try LocalLLMEndpointRoute.resolve(endpointURL)
            return .success(route)
        } catch {
            return .failure(ResolutionFailure(
                exitCode: 2,
                message: "Local endpoint failed LocalEndpointSecurity/route validation ('\(endpointURL.absoluteString)'): \(error)"
            ))
        }
    }

    private static func resolveLocalModel(override: String?) -> String {
        if let raw = override?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        return AIPreferences.effectiveLocalModel
    }

    private static func makeOptionalAppleBackend() -> (any AITransformBackend)? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return AppleFoundationModelsBackend(transformer: .shared)
        }
        #endif
        return nil
    }

    private static func resolveOptionalAppleJudge(skipJudge: Bool) -> (any AISubjectiveJudge)? {
        guard !skipJudge else { return nil }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), case .available = AITextTransformSupport.appleAvailability {
            return OnDeviceJudge()
        }
        #endif
        return nil
    }

    private static func writeStdErr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
