import AppKit
import BaselineBenchCore
import Foundation
import SafariHarnessCore

enum BenchmarkRunner {
    static func main(_ arguments: [String]) -> Int32 {
        let options: BaselineBenchOptions
        do {
            options = try BaselineBenchOptions.parse(arguments)
        } catch {
            fputs("error: \(error)\n\n\(BaselineBenchOptions.usage)\n", stderr)
            return 64
        }

        switch options.command {
        case .help:
            print(BaselineBenchOptions.usage)
            return 0
        case .verifyReport(let path):
            return runVerifyReport(path: path, thresholds: options.thresholds)
        case .dryRun:
            return runDryRun(options: options)
        case .live:
            return runLive(options: options)
        }
    }

    private static func runVerifyReport(path: String, thresholds: GateThresholds) -> Int32 {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            var report = try BaselineBenchmarkReport.decode(from: data)
            report.thresholds = thresholds
            let verdict = RegressionGate.evaluate(report: report)
            if verdict.passed {
                print("BaselineBench verify-report: PASS (\(path))")
                return 0
            }
            fputs("BaselineBench verify-report: FAIL (\(path))\n", stderr)
            for violation in verdict.violations {
                fputs("  - \(violation)\n", stderr)
            }
            return 2
        } catch {
            fputs("error: could not verify report at \(path): \(error)\n", stderr)
            return 1
        }
    }

    private static func runDryRun(options: BaselineBenchOptions) -> Int32 {
        let schedule = ABBAPlanner.schedule(
            surfaces: options.surfaces,
            warmupRounds: options.warmupRounds,
            measuredRounds: options.rounds
        )
        let liveSchedule = LiveExpansionPlanner.schedule(
            surfaces: options.surfaces,
            warmupRounds: options.warmupRounds,
            measuredRounds: options.rounds
        )
        let env = SystemProbe.environmentMetadata(isolationLabel: "dry-run")
        let sha = SystemProbe.gitCommitSHA(repoPath: options.repoPath)
        print("BaselineBench DRY RUN")
        print("  commit:   \(sha)")
        print("  macOS:    \(env.macOSVersion)")
        print("  hardware: \(env.hardwareModel) (\(env.chip))")
        print("  layout:   \(env.keyboardLayout)")
        print("  surfaces: \(options.surfaces.map(\.rawValue).joined(separator: ", "))")
        print("  trials:   \(schedule.count) total (\(options.warmupRounds) warmup + \(options.rounds) measured ABBA rounds/surface)")
        print("  scenarios: \(LiveExpansionScenarioID.allCases.map(\.rawValue).joined(separator: ", ")) (\(liveSchedule.count) live expansion trials)")
        print("  gui:      windowServer=\(SystemProbe.hasInteractiveWindowServer()) tcc=\(SystemProbe.hasAccessibilityAndPostAccess())")
        return 0
    }

    private static func runLive(options: BaselineBenchOptions) -> Int32 {
        guard SystemProbe.hasInteractiveWindowServer() else {
            fputs("error: no interactive WindowServer session; live HID benchmarks require a logged-in self-hosted macOS GUI runner\n", stderr)
            return 1
        }
        guard SystemProbe.hasAccessibilityAndPostAccess() else {
            fputs("error: Accessibility and Post Events (Input Monitoring) permissions are required for live HID benchmarks\n", stderr)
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

        let seed = options.seed ?? UInt64.random(in: 1...UInt64.max)
        var rng = JitterRNG(seed: seed)
        let poster = BenchmarkHIDPoster()

        do {
            try manager.installTemporaryReplacement(trigger: options.trigger, expansion: options.expansion)
        } catch {
            fputs("error: \(error)\n", stderr)
            return 1
        }
        defer {
            do {
                try manager.restore()
            } catch {
                fputs("warning: \(error)\n", stderr)
            }
        }

        let schedule = ABBAPlanner.schedule(
            surfaces: options.surfaces,
            warmupRounds: options.warmupRounds,
            measuredRounds: options.rounds
        )

        var surfaceResults: [SurfaceBenchmarkResult] = []
        for surfaceID in options.surfaces {
            let driver = makeDriver(for: surfaceID)
            defer { driver.cleanup() }
            do {
                try driver.prepare()
            } catch {
                fputs("error: could not prepare surface \(surfaceID.rawValue): \(error)\n", stderr)
                return 1
            }

            let surfaceTrials = schedule.filter { $0.surface == surfaceID }
            var devDelivered = 0
            var devAttempted = 0
            var devLatencies: [Double] = []
            var macDelivered = 0
            var macAttempted = 0
            var macLatencies: [Double] = []

            for trial in surfaceTrials {
                let measurement = executeTrial(
                    trial: trial,
                    driver: driver,
                    poster: poster,
                    trigger: options.trigger,
                    expansion: options.expansion,
                    rng: &rng
                )
                guard !trial.isWarmup else { continue }
                switch trial.arm {
                case .devType:
                    devAttempted += 1
                    if measurement.delivered {
                        devDelivered += 1
                        devLatencies.append(measurement.latencyMs)
                    }
                case .macOSBaseline:
                    macAttempted += 1
                    if measurement.delivered {
                        macDelivered += 1
                        macLatencies.append(measurement.latencyMs)
                    }
                }
            }

            let devDist = BenchmarkStatistics.distribution(from: devLatencies)
            let macDist = BenchmarkStatistics.distribution(from: macLatencies)
            let ratio = BenchmarkStatistics.p95Ratio(devTypeP95: devDist.p95, baselineP95: macDist.p95)
            surfaceResults.append(SurfaceBenchmarkResult(
                id: surfaceID,
                label: surfaceID.displayLabel,
                devType: EngineSurfaceMetrics(
                    deliveryRate: BenchmarkStatistics.deliveryRate(delivered: devDelivered, attempted: devAttempted),
                    delivered: devDelivered,
                    attempted: devAttempted,
                    latencyMs: devDist
                ),
                macOSBaseline: EngineSurfaceMetrics(
                    deliveryRate: BenchmarkStatistics.deliveryRate(delivered: macDelivered, attempted: macAttempted),
                    delivered: macDelivered,
                    attempted: macAttempted,
                    latencyMs: macDist
                ),
                p95LatencyRatio: ratio,
                passed: true
            ))
        }

        let liveExpansionResults: [LiveExpansionScenarioResult]
        do {
            liveExpansionResults = try LiveExpansionDriver.run(
                surfaces: options.surfaces,
                warmupRounds: options.warmupRounds,
                measuredRounds: options.rounds,
                poster: poster,
                rng: &rng,
                driverFactory: makeDriver(for:)
            )
        } catch {
            fputs("error: live expansion benchmark failed: \(error)\n", stderr)
            return 1
        }
        let liveMetrics = LiveExpansionMetricsBuilder.buildMetrics(from: liveExpansionResults)
        for metricID in liveMetrics.keys.sorted() {
            if let metric = liveMetrics[metricID] {
                print(metric.formatBenchResultLine(id: metricID))
            }
        }

        let devRss = SystemProbe.devTypePID().flatMap(SystemProbe.residentMemoryMB) ?? 0.0
        let baselineRss = SystemProbe.baselineDaemonRSSMB()
        let memory = MemoryMetrics(
            devTypeRssMB: BenchmarkStatistics.roundToTenths(devRss),
            macOSBaselineDaemonRssMB: baselineRss
        )

        var (scoredSurfaces, summary) = RegressionGate.summarize(
            surfaces: surfaceResults,
            memory: memory,
            thresholds: options.thresholds
        )
        for scenarioResult in liveExpansionResults {
            if scenarioResult.attempted <= 0 || scenarioResult.deliveryRate < options.thresholds.minDevTypeDeliveryRate {
                summary.gatePassed = false
                summary.violations.append(
                    "[live_scenario_delivery] \(scenarioResult.surface.rawValue)/\(scenarioResult.scenario.rawValue): delivery \(scenarioResult.delivered)/\(scenarioResult.attempted)"
                )
            }
            if scenarioResult.stageLatenciesMs.p50.total <= 0 {
                summary.gatePassed = false
                summary.violations.append(
                    "[live_scenario_no_trace] \(scenarioResult.surface.rawValue)/\(scenarioResult.scenario.rawValue): missing ExpansionTrace.StageDurations"
                )
            }
        }

        let iso = ISO8601DateFormatter()
        let report = BaselineBenchmarkReport(
            generatedAt: iso.string(from: Date()),
            status: "verified",
            commitSha: SystemProbe.gitCommitSHA(repoPath: options.repoPath),
            releaseTag: options.releaseTag,
            environment: SystemProbe.environmentMetadata(isolationLabel: isolationLabel),
            methodology: MethodologyMetadata(
                rounds: options.rounds,
                warmupRounds: options.warmupRounds,
                seed: seed,
                trigger: options.trigger,
                expansion: options.expansion
            ),
            thresholds: options.thresholds,
            surfaces: scoredSurfaces,
            memory: memory,
            summary: summary,
            liveExpansions: liveExpansionResults,
            metrics: liveMetrics
        )

        do {
            let jsonData = try report.encodedJSON()
            if let outputPath = options.outputPath {
                let url = URL(fileURLWithPath: outputPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try jsonData.write(to: url, options: .atomic)
            } else if let text = String(data: jsonData, encoding: .utf8) {
                print(text)
            }
            if let mdPath = options.markdownOutputPath {
                let mdURL = URL(fileURLWithPath: mdPath)
                try FileManager.default.createDirectory(
                    at: mdURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let md = BenchmarkMarkdownRenderer.render(report)
                try md.write(to: mdURL, atomically: true, encoding: .utf8)
            }
        } catch {
            fputs("error: failed to write benchmark output: \(error)\n", stderr)
            return 1
        }

        if summary.gatePassed {
            print("BaselineBench LIVE GATE: PASS")
            return 0
        }
        fputs("BaselineBench LIVE GATE: FAIL\n", stderr)
        for violation in summary.violations {
            fputs("  - \(violation)\n", stderr)
        }
        return 2
    }

    private static func makeDriver(for surface: BenchmarkSurfaceID) -> SurfaceDriver {
        let env = ProcessInfo.processInfo.environment
        switch surface {
        case .appkit:
            return AppKitSurfaceDriver()
        case .safariWebKit:
            return BrowserSurfaceDriver(surfaceID: .safariWebKit, appName: "Safari", domID: "dth-plain")
        case .chromium:
            let appName = env["DEVTYPE_BENCH_CHROMIUM_APP"] ?? "Google Chrome"
            return BrowserSurfaceDriver(surfaceID: .chromium, appName: appName, domID: "dth-plain")
        case .terminal:
            let appName = env["DEVTYPE_BENCH_TERMINAL_APP"] ?? "Terminal"
            return TerminalSurfaceDriver(appName: appName)
        case .ideElectron:
            let appName = env["DEVTYPE_BENCH_IDE_APP"] ?? "Visual Studio Code"
            let bundleID = env["DEVTYPE_BENCH_IDE_BUNDLE_ID"] ?? "com.microsoft.VSCode"
            return ElectronIDESurfaceDriver(appName: appName, bundleID: bundleID)
        }
    }

    private static func executeTrial(
        trial: ABBATrial,
        driver: SurfaceDriver,
        poster: BenchmarkHIDPoster,
        trigger: String,
        expansion: String,
        rng: inout JitterRNG
    ) -> TrialMeasurement {
        try? driver.clearField()
        do {
            try poster.type(trigger, pace: .human, rng: &rng)
        } catch {
            return TrialMeasurement(delivered: false, latencyMs: 0)
        }

        // macOS built-in Text Replacement commits on a word-boundary terminator (Space).
        if trial.arm == .macOSBaseline {
            poster.pressSpace()
        }

        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start &+ 1_500_000_000 // 1.5s upper bound per trial
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let current = driver.readField()
            if current.contains(expansion) {
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000.0
                return TrialMeasurement(delivered: true, latencyMs: elapsedMs)
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return TrialMeasurement(delivered: false, latencyMs: 0)
    }
}
