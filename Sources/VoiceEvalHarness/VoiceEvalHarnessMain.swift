import ExpanderEngine
import Foundation
import VoiceEvalCore

@main
struct VoiceEvalHarnessMain {
    static func main() async {
        let exitCode = await run(arguments: Array(CommandLine.arguments.dropFirst()))
        Foundation.exit(exitCode)
    }

    static func run(arguments: [String]) async -> Int32 {
        let options: VoiceEvalCLIOptions
        do {
            options = try VoiceEvalCLIOptions.parse(arguments)
        } catch {
            writeStdErr("error: \(error.localizedDescription)\n\n\(VoiceEvalCLIOptions.usageText)\n")
            return 2
        }

        if options.showHelp {
            print(VoiceEvalCLIOptions.usageText)
            return 0
        }

        // Enforce strict .onDeviceOnly privacy routing with zero paid cloud API spend.
        guard options.privacyRoute == .onDeviceOnly else {
            writeStdErr("error: VoiceEvalHarness enforces .onDeviceOnly privacy routing.\n")
            return 2
        }

        let corpus: VoiceEvalCorpus
        let baseline: VoiceEvalBaseline?
        do {
            if let corpusPath = options.corpusPath {
                corpus = try VoiceEvalCorpus.load(manifestURL: URL(fileURLWithPath: corpusPath))
            } else {
                corpus = try VoiceEvalCorpus.loadBundledDefault()
            }
            try corpus.validate(minimumClips: VoiceEvalCorpus.minimumClipCount, verifyDigests: true)

            if let baselinePath = options.baselinePath {
                let loaded = try VoiceEvalBaseline.load(from: URL(fileURLWithPath: baselinePath))
                try loaded.validate(forbidProvisional: !options.allowProvisionalBaseline)
                baseline = loaded
            } else {
                baseline = nil
            }
        } catch {
            writeStdErr("error: failed to load voice evaluation configuration: \(error.localizedDescription)\n")
            return 2
        }

        let clips: [VoiceEvalClip]
        if let filter = options.categoryFilter {
            clips = corpus.manifest.clips.filter { $0.category == filter }
        } else {
            clips = corpus.manifest.clips
        }

        let recognizers = makeRecognizers(for: options.provider)
        let corrector: TranscriptCorrector? = options.corrector == .deterministic
            ? DeterministicCorrector()
            : nil

        if options.dryRun {
            print("VoiceEvalHarness DRY RUN")
            print("  corpus:    v\(corpus.manifest.corpusVersion) (\(clips.count) clips, license \(corpus.manifest.license))")
            print("  privacy:   \(options.privacyRoute.rawValue)")
            print("  corrector: \(options.corrector.rawValue)")
            for recognizer in recognizers {
                let readiness = await recognizer.probe()
                print("  provider:  \(recognizer.descriptor.id) -> ready=\(readiness.isReady)")
            }
            return 0
        }

        let reliability = VoiceEvalFaultInjection.runSuite(corpus: corpus)
        var providerResults: [VoiceProviderEvalResult] = []
        var allPassed = true

        for recognizer in recognizers {
            guard options.privacyRoute.permits(recognizer.descriptor.privacyRoute) else {
                writeStdErr("error: provider \(recognizer.descriptor.id) violates .onDeviceOnly route\n")
                return 2
            }

            let readiness = await recognizer.probe()
            guard readiness.isReady else {
                writeStdErr("note: skipping \(recognizer.descriptor.id) (not ready on this host)\n")
                continue
            }

            let result = await evaluateProvider(
                recognizer: recognizer,
                corrector: corrector,
                clips: clips,
                corpus: corpus,
                calibrateSamples: options.calibrateSamples,
                reliability: reliability,
                baseline: baseline
            )
            if let verdict = result.gateVerdict, !verdict.passed {
                allPassed = false
            }
            providerResults.append(result)
        }

        if providerResults.isEmpty {
            writeStdErr(
                "error: no local SpeechRecognizer adapter was ready on this host "
                    + "(install a local Whisper model or grant macOS Speech Recognition permission)\n"
            )
            return 1
        }

        let provenance = currentProvenance(sampleCount: options.calibrateSamples)
        let report = VoiceEvalReport(
            generatedAt: provenance.measuredAt,
            corpusVersion: corpus.manifest.corpusVersion,
            privacyRoute: options.privacyRoute,
            provenance: provenance,
            providers: providerResults,
            reliability: reliability,
            passed: allPassed
        )

        let markdown = VoiceEvalMarkdownRenderer.render(report)
        print(markdown)

        do {
            if let jsonOutPath = options.jsonOutPath {
                let data = try report.encodeJSON()
                try writeFileAtomically(data, to: jsonOutPath)
            }
            if let markdownOutPath = options.markdownOutPath {
                let data = Data(markdown.utf8)
                try writeFileAtomically(data, to: markdownOutPath)
            }
            if let writeBaselinePath = options.writeBaselinePath, let primary = providerResults.first {
                let calibrated = buildCalibratedBaseline(
                    corpusVersion: corpus.manifest.corpusVersion,
                    provenance: provenance,
                    providerResult: primary
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(calibrated)
                try writeFileAtomically(data, to: writeBaselinePath)
            }
        } catch {
            writeStdErr("error: failed to write voice eval artifacts: \(error.localizedDescription)\n")
            return 1
        }

        return allPassed ? 0 : 2
    }

    private static func makeRecognizers(for selection: VoiceEvalProviderSelection) -> [SpeechRecognizer] {
        switch selection {
        case .whisper:
            return [InProcessWhisperAdapter()]
        case .appleAnalyzer:
            return [AppleSpeechAnalyzerAdapter()]
        case .appleLegacy:
            return [LegacyAppleSpeechAdapter()]
        case .allLocal:
            return [
                InProcessWhisperAdapter(),
                AppleSpeechAnalyzerAdapter(),
                LegacyAppleSpeechAdapter()
            ]
        }
    }

    private static func evaluateProvider(
        recognizer: SpeechRecognizer,
        corrector: TranscriptCorrector?,
        clips: [VoiceEvalClip],
        corpus: VoiceEvalCorpus,
        calibrateSamples: Int,
        reliability: VoiceReliabilitySummary,
        baseline: VoiceEvalBaseline?
    ) async -> VoiceProviderEvalResult {
        var latestScores: [ClipScore] = []
        var traces: [VoiceFinishLatencyTrace] = []

        let speechProviderEnum = VoiceFinishLatencyTrace.provider(forID: recognizer.descriptor.id)
        let correctionProviderEnum = VoiceFinishLatencyTrace.provider(forID: corrector?.descriptor.id)

        for samplePass in 0..<calibrateSamples {
            var passScores: [ClipScore] = []
            for clip in clips {
                let sessionID = VoiceSessionID()
                let generation = SessionGeneration(rawValue: UInt64(samplePass + 1))
                let artifact = clip.audioArtifact(baseDirectory: corpus.baseDirectory)
                let vocab = clip.vocabularySnapshot
                let locale = Locale(identifier: clip.locale)

                let totalStart = ContinuousClock.now
                let recStart = ContinuousClock.now
                let request = SpeechRequest(
                    sessionID: sessionID,
                    generation: generation,
                    audio: artifact,
                    locale: locale,
                    dictationLanguage: .locale(clip.locale),
                    vocabulary: vocab,
                    tone: clip.category == .technical ? .code : .neutral,
                    verbatim: false,
                    deadline: Date().addingTimeInterval(30.0),
                    privacyRoute: .onDeviceOnly
                )

                var rawTranscript = RawTranscript(
                    text: "",
                    localeIdentifier: clip.locale,
                    confidence: nil,
                    providerID: recognizer.descriptor.id,
                    modelVersion: recognizer.descriptor.modelVersion,
                    latencyMs: 0,
                    audioSHA256: clip.sha256,
                    isFinal: true
                )

                do {
                    for try await event in recognizer.transcribe(request) {
                        if case .completed(let completion) = event {
                            rawTranscript = completion.rawTranscript
                        }
                    }
                } catch {
                    // Preserve empty raw transcript on recognition failure so WER/FN captures it.
                }
                let recognitionMs = elapsedMs(since: recStart)

                let corrStart = ContinuousClock.now
                let finalText: String
                if let corrector {
                    let finalTranscript = await CorrectionPipeline.execute(
                        rawTranscript: rawTranscript,
                        corrector: corrector,
                        policy: CorrectionPolicy(
                            tone: clip.category == .technical ? .code : .standard
                        ),
                        vocabulary: vocab,
                        dictationLanguage: .locale(clip.locale),
                        deadline: Date().addingTimeInterval(10.0),
                        privacyRoute: .onDeviceOnly,
                        sessionID: sessionID,
                        generation: generation
                    )
                    finalText = finalTranscript.text
                } else {
                    finalText = rawTranscript.text
                }
                let correctionMs = elapsedMs(since: corrStart)
                let totalMs = elapsedMs(since: totalStart)

                let trace = VoiceFinishLatencyTrace(
                    speechProvider: speechProviderEnum,
                    correctionProvider: correctionProviderEnum,
                    audioFinalizeMs: 0.0,
                    flacEncodeMs: 0.0,
                    recognitionMs: recognitionMs,
                    correctionMs: correctionMs,
                    diffMs: 0.0,
                    deliveryMs: 0.0,
                    totalStopToInsertMs: totalMs
                )
                traces.append(trace)

                passScores.append(VoiceEvalMetrics.score(
                    clip: clip,
                    rawHypothesis: rawTranscript.text,
                    finalHypothesis: finalText
                ))
            }
            latestScores = passScores
        }

        let latencySummary = VoiceStageLatencySummary.from(traces: traces)
        let aggregateQuality = VoiceEvalMetrics.aggregate(latestScores)

        let verdict: VoiceGateVerdict?
        if let baseline {
            let measuredLatencies: [String: Double] = [
                "voice.recognition_ms": latencySummary.recognitionMs.median,
                "voice.correction_ms": latencySummary.correctionMs.median,
                "voice.stop_to_text_ms": latencySummary.totalStopToInsertMs.median
            ]
            verdict = VoiceEvalRegressionGate.evaluate(
                quality: aggregateQuality,
                reliability: reliability,
                measuredLatenciesMs: measuredLatencies,
                baseline: baseline
            )
        } else {
            verdict = nil
        }

        return VoiceProviderEvalResult(
            speechProvider: speechProviderEnum,
            correctionProvider: correctionProviderEnum,
            privacyRoute: .onDeviceOnly,
            clipScores: latestScores,
            stageLatency: latencySummary,
            gateVerdict: verdict
        )
    }

    private static func buildCalibratedBaseline(
        corpusVersion: String,
        provenance: VoiceBaselineCalibration,
        providerResult: VoiceProviderEvalResult
    ) -> VoiceEvalBaseline {
        let shortSHA = String(provenance.gitSHA.prefix(12))
        let rec = providerResult.stageLatency.recognitionMs
        let corr = providerResult.stageLatency.correctionMs
        let total = providerResult.stageLatency.totalStopToInsertMs

        func provenanceLine(_ floor: EmpiricalNoiseFloor) -> String {
            "Measured \(provenance.measuredAt) on \(provenance.hardwareModel) (\(provenance.macosVersion)) "
                + "in pure release mode (N=\(floor.sampleCount), median=\(floor.median) ms, "
                + "range=\(floor.min)-\(floor.max) ms, sha=\(shortSHA))"
        }

        return VoiceEvalBaseline(
            schemaVersion: 1,
            corpusVersion: corpusVersion,
            defaultMaxRegressionFactor: 2.0,
            calibration: provenance,
            thresholds: .default,
            latencyMetrics: [
                "voice.recognition_ms": VoiceMetricBaseline(
                    baseline: rec.median,
                    ceiling: max(rec.median * 3.0, 2_000.0),
                    noiseFloor: rec.noiseFloor,
                    provenance: provenanceLine(rec)
                ),
                "voice.correction_ms": VoiceMetricBaseline(
                    baseline: corr.median,
                    ceiling: max(corr.median * 3.0, 150.0),
                    noiseFloor: corr.noiseFloor,
                    provenance: provenanceLine(corr)
                ),
                "voice.stop_to_text_ms": VoiceMetricBaseline(
                    baseline: total.median,
                    ceiling: max(total.median * 3.0, 2_500.0),
                    noiseFloor: total.noiseFloor,
                    provenance: provenanceLine(total)
                )
            ]
        )
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: ContinuousClock.now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds) / 1e18
        return max(0.0, (seconds + attoseconds) * 1_000.0)
    }

    private static func currentProvenance(sampleCount: Int) -> VoiceBaselineCalibration {
        let formatter = ISO8601DateFormatter()
        let measuredAt = formatter.string(from: Date())
        let gitSHA = runCommand("/usr/bin/git", ["rev-parse", "HEAD"]) ?? String(repeating: "0", count: 40)
        let product = runCommand("/usr/bin/sw_vers", ["-productVersion"]) ?? "unknown"
        let hardware = runCommand("/usr/sbin/sysctl", ["-n", "hw.model"]) ?? "unknown"
        return VoiceBaselineCalibration(
            method: "median_and_empirical_noise_floor",
            pureRelease: true,
            sampleCount: sampleCount,
            runner: "local-apple-silicon",
            gitSHA: gitSHA,
            macosVersion: "macOS \(product)",
            hardwareModel: hardware,
            measuredAt: measuredAt,
            provisional: false
        )
    }

    private static func runCommand(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let text = (String(bytes: data, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            return nil
        }
    }

    private static func writeFileAtomically(_ data: Data, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private static func writeStdErr(_ message: String) {
        if let data = message.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
