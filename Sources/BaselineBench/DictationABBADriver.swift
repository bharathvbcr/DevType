import AppKit
import AVFoundation
import BaselineBenchCore
import Foundation
import SafariHarnessCore
import VoiceEvalCore

/// Live Tier 2 dictation ABBA runner comparing DevType dictation against macOS built-in Dictation
/// over a configured virtual audio input device (such as BlackHole 2ch) on an isolated self-hosted
/// Apple Silicon GUI runner.
enum DictationABBADriver {
    static func runDryRun(options: BaselineBenchOptions) -> Int32 {
        let corpus: VoiceEvalCorpus
        do {
            corpus = try loadCorpus(path: options.voiceCorpusPath)
        } catch {
            fputs("error: failed to load voice corpus: \(error)\n", stderr)
            return 1
        }

        let clipIDs = corpus.manifest.clips.map(\.id)
        let schedule = ABBAPlanner.scheduleDictation(
            clipIDs: clipIDs,
            warmupRounds: options.warmupRounds,
            measuredRounds: options.rounds
        )
        let env = SystemProbe.environmentMetadata(isolationLabel: "dictation-dry-run")
        let sha = SystemProbe.gitCommitSHA(repoPath: options.repoPath)
        let hasAudioDevice = virtualAudioDevicePresent(named: options.audioDeviceName)

        print("BaselineBench DICTATION ABBA DRY RUN")
        print("  commit:       \(sha)")
        print("  macOS:        \(env.macOSVersion)")
        print("  hardware:     \(env.hardwareModel) (\(env.chip))")
        print("  corpus:       v\(corpus.manifest.corpusVersion) (\(clipIDs.count) clips)")
        print("  audioDevice:  \(options.audioDeviceName) (present=\(hasAudioDevice))")
        print("  trials:       \(schedule.count) total (\(options.warmupRounds) warmup + \(options.rounds) measured ABBA rounds/clip)")
        print("  gui:          windowServer=\(SystemProbe.hasInteractiveWindowServer()) tcc=\(SystemProbe.hasAccessibilityAndPostAccess())")
        return 0
    }

    static func runVerifyReport(path: String, thresholds: DictationThresholds) -> Int32 {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            var report = try DictationABBAReport.decode(from: data)
            report.thresholds = thresholds
            let verdict = RegressionGate.evaluateDictation(report: report)
            if verdict.passed {
                print("BaselineBench verify-dictation-report: PASS (\(path))")
                return 0
            }
            fputs("BaselineBench verify-dictation-report: FAIL (\(path))\n", stderr)
            for violation in verdict.violations {
                fputs("  - \(violation)\n", stderr)
            }
            return 2
        } catch {
            fputs("error: could not verify dictation report at \(path): \(error)\n", stderr)
            return 1
        }
    }

    static func runLive(options: BaselineBenchOptions) -> Int32 {
        guard SystemProbe.hasInteractiveWindowServer() else {
            fputs("error: no interactive WindowServer session; live dictation ABBA benchmarks require a logged-in self-hosted macOS GUI runner\n", stderr)
            return 1
        }
        guard SystemProbe.hasAccessibilityAndPostAccess() else {
            fputs("error: Accessibility and Input Monitoring permissions are required for live dictation ABBA benchmarks\n", stderr)
            return 1
        }

        let manager = NSUserReplacementManager()
        let isolationLabel: String
        do {
            isolationLabel = try manager.requireIsolatedRunner()
        } catch {
            fputs("error: \(error)\n", stderr)
            return 1
        }

        guard virtualAudioDevicePresent(named: options.audioDeviceName) else {
            fputs(
                "error: virtual audio input device '\(options.audioDeviceName)' not found; "
                    + "install and route a virtual audio device (e.g. BlackHole 2ch) before running --dictation-abba\n",
                stderr
            )
            return 1
        }

        let corpus: VoiceEvalCorpus
        do {
            corpus = try loadCorpus(path: options.voiceCorpusPath)
        } catch {
            fputs("error: failed to load voice corpus: \(error)\n", stderr)
            return 1
        }

        let driver = AppKitSurfaceDriver()
        defer { driver.cleanup() }
        do {
            try driver.prepare()
        } catch {
            fputs("error: could not prepare AppKit dictation surface: \(error)\n", stderr)
            return 1
        }

        let clips = corpus.manifest.clips
        let schedule = ABBAPlanner.scheduleDictation(
            clipIDs: clips.map(\.id),
            warmupRounds: options.warmupRounds,
            measuredRounds: options.rounds
        )

        var comparisons: [DictationClipComparison] = []
        for clip in clips {
            let clipTrials = schedule.filter { $0.clipID == clip.id }
            let audioURL = corpus.baseDirectory.appendingPathComponent(clip.audioFile)

            var devAttempted = 0
            var devDelivered = 0
            var devWrongApp = 0
            var devLostText = 0
            var devLatencies: [Double] = []
            var devWERs: [Double] = []
            var devCERs: [Double] = []

            var appleAttempted = 0
            var appleDelivered = 0
            var appleWrongApp = 0
            var appleLostText = 0
            var appleLatencies: [Double] = []
            var appleWERs: [Double] = []
            var appleCERs: [Double] = []

            for trial in clipTrials {
                let outcome = executeTrial(
                    trial: trial,
                    clip: clip,
                    audioURL: audioURL,
                    driver: driver
                )
                guard !trial.isWarmup else { continue }
                switch trial.arm {
                case .devTypeDictation:
                    devAttempted += 1
                    if outcome.delivered {
                        devDelivered += 1
                        devLatencies.append(outcome.stopToTextMs)
                    } else if !clip.isSilentOrTooShort {
                        devLostText += 1
                    }
                    if outcome.wrongAppDetected {
                        devWrongApp += 1
                    }
                    devWERs.append(outcome.wer)
                    devCERs.append(outcome.cer)
                case .appleBuiltInDictation:
                    appleAttempted += 1
                    if outcome.delivered {
                        appleDelivered += 1
                        appleLatencies.append(outcome.stopToTextMs)
                    } else if !clip.isSilentOrTooShort {
                        appleLostText += 1
                    }
                    if outcome.wrongAppDetected {
                        appleWrongApp += 1
                    }
                    appleWERs.append(outcome.wer)
                    appleCERs.append(outcome.cer)
                }
            }

            let devDist = BenchmarkStatistics.distribution(from: devLatencies)
            let appleDist = BenchmarkStatistics.distribution(from: appleLatencies)
            let devFloor = EmpiricalNoiseFloor.compute(samples: devLatencies, minimumFloor: 1.0)
            let appleFloor = EmpiricalNoiseFloor.compute(samples: appleLatencies, minimumFloor: 1.0)
            let devWER = mean(devWERs)
            let devCER = mean(devCERs)
            let appleWER = mean(appleWERs)
            let appleCER = mean(appleCERs)
            let ratio = BenchmarkStatistics.p95Ratio(devTypeP95: devDist.p95, baselineP95: appleDist.p95)
            let werDelta = VoiceEvalMetrics.roundFour(devWER - appleWER)

            comparisons.append(DictationClipComparison(
                clipID: clip.id,
                category: clip.category,
                noiseBand: clip.noiseBand,
                devType: DictationArmMetrics(
                    attempted: devAttempted,
                    delivered: devDelivered,
                    deliveryRate: BenchmarkStatistics.deliveryRate(
                        delivered: devDelivered,
                        attempted: devAttempted
                    ),
                    wrongAppDeliveries: devWrongApp,
                    lostTextCount: devLostText,
                    stopToTextLatencyMs: devDist,
                    noiseFloorMs: devFloor.noiseFloor,
                    wer: devWER,
                    cer: devCER
                ),
                appleBuiltIn: DictationArmMetrics(
                    attempted: appleAttempted,
                    delivered: appleDelivered,
                    deliveryRate: BenchmarkStatistics.deliveryRate(
                        delivered: appleDelivered,
                        attempted: appleAttempted
                    ),
                    wrongAppDeliveries: appleWrongApp,
                    lostTextCount: appleLostText,
                    stopToTextLatencyMs: appleDist,
                    noiseFloorMs: appleFloor.noiseFloor,
                    wer: appleWER,
                    cer: appleCER
                ),
                p95LatencyRatio: ratio,
                werDelta: werDelta,
                passed: true
            ))
        }

        let (updatedClips, summary) = RegressionGate.summarizeDictation(
            clips: comparisons,
            thresholds: options.dictationThresholds
        )

        let formatter = ISO8601DateFormatter()
        let report = DictationABBAReport(
            generatedAt: formatter.string(from: Date()),
            status: summary.gatePassed ? "verified" : "failed",
            commitSha: SystemProbe.gitCommitSHA(repoPath: options.repoPath),
            releaseTag: options.releaseTag,
            environment: SystemProbe.environmentMetadata(isolationLabel: isolationLabel),
            methodology: DictationMethodologyMetadata(
                rounds: options.rounds,
                warmupRounds: options.warmupRounds,
                corpusVersion: corpus.manifest.corpusVersion,
                virtualAudioDevice: options.audioDeviceName
            ),
            thresholds: options.dictationThresholds,
            clips: updatedClips,
            summary: summary
        )

        let markdown = BenchmarkMarkdownRenderer.renderDictation(report)
        print(markdown)

        do {
            if let outputPath = options.outputPath {
                let url = URL(fileURLWithPath: outputPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = try report.encodePrettyJSON()
                try data.write(to: url, options: .atomic)
            }
            if let markdownPath = options.markdownOutputPath {
                let url = URL(fileURLWithPath: markdownPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try markdown.write(to: url, atomically: true, encoding: .utf8)
            }
        } catch {
            fputs("error: failed to write dictation ABBA artifacts: \(error)\n", stderr)
            return 1
        }

        return summary.gatePassed ? 0 : 2
    }

    private struct TrialOutcome {
        let delivered: Bool
        let wrongAppDetected: Bool
        let stopToTextMs: Double
        let wer: Double
        let cer: Double
    }

    private static func executeTrial(
        trial: DictationABBATrial,
        clip: VoiceEvalClip,
        audioURL: URL,
        driver: AppKitSurfaceDriver
    ) -> TrialOutcome {
        do {
            try driver.clearField()
        } catch {
            return TrialOutcome(
                delivered: false,
                wrongAppDetected: false,
                stopToTextMs: 0.0,
                wer: 1.0,
                cer: 1.0
            )
        }

        let expectedPID = ProcessInfo.processInfo.processIdentifier
        triggerDictation(arm: trial.arm, start: true)
        Thread.sleep(forTimeInterval: 0.25)

        // Play the committed 16 kHz mono WAV fixture over the active virtual audio route.
        let playResult = SystemProbe.runProcess("/usr/bin/afplay", [audioURL.path])
        let stopTimestamp = DispatchTime.now().uptimeNanoseconds
        triggerDictation(arm: trial.arm, start: false)

        if playResult.status != 0 {
            return TrialOutcome(
                delivered: false,
                wrongAppDetected: false,
                stopToTextMs: 0.0,
                wer: 1.0,
                cer: 1.0
            )
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + 8_000_000_000
        var settledText = ""
        var settleTimestamp = stopTimestamp
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let current = driver.readField().trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.isEmpty {
                settledText = current
                settleTimestamp = DispatchTime.now().uptimeNanoseconds
                if current.count >= max(1, clip.referenceTranscript.count / 2) {
                    break
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let wrongApp = frontmostPID != nil && frontmostPID != expectedPID && !settledText.isEmpty

        let latencyMs = Double(settleTimestamp - stopTimestamp) / 1_000_000.0
        let wer = VoiceEvalMetrics.wordErrorRate(
            reference: clip.referenceTranscript,
            hypothesis: settledText
        )
        let cer = VoiceEvalMetrics.characterErrorRate(
            reference: clip.referenceTranscript,
            hypothesis: settledText
        )
        let delivered = clip.isSilentOrTooShort ? settledText.isEmpty : !settledText.isEmpty

        return TrialOutcome(
            delivered: delivered,
            wrongAppDetected: wrongApp,
            stopToTextMs: max(0.0, latencyMs),
            wer: wer,
            cer: cer
        )
    }

    private static func triggerDictation(arm: DictationBenchmarkArm, start: Bool) {
        switch arm {
        case .devTypeDictation:
            // Default DevType dictation toggle via distributed notification on isolated bench runner.
            let name = Notification.Name(
                start ? "com.devtype.bench.dictation.start" : "com.devtype.bench.dictation.stop"
            )
            DistributedNotificationCenter.default().postNotificationName(
                name,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        case .appleBuiltInDictation:
            // Invoke macOS built-in Dictation via AppleScript Edit -> Start/Stop Dictation menu item.
            let action = start ? "Start Dictation…" : "Stop Dictation"
            _ = SystemProbe.runProcess("/usr/bin/osascript", [
                "-e",
                "tell application \"System Events\" to key code 63",
                "-e",
                "delay 0.08",
                "-e",
                "tell application \"System Events\" to key code 63 -- \(action)"
            ])
        }
    }

    private static func loadCorpus(path: String?) throws -> VoiceEvalCorpus {
        let corpus: VoiceEvalCorpus
        if let path {
            corpus = try VoiceEvalCorpus.load(manifestURL: URL(fileURLWithPath: path))
        } else {
            corpus = try VoiceEvalCorpus.loadBundledDefault()
        }
        try corpus.validate(minimumClips: VoiceEvalCorpus.minimumClipCount, verifyDigests: true)
        return corpus
    }

    private static func virtualAudioDevicePresent(named deviceName: String) -> Bool {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return discovery.devices.contains {
            $0.localizedName.localizedCaseInsensitiveContains(deviceName)
        }
    }

    private static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.0 }
        return VoiceEvalMetrics.roundFour(values.reduce(0.0, +) / Double(values.count))
    }
}
