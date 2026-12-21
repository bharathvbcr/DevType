import Darwin
import ExpanderEngine
import Foundation
import ResourceSoakCore

private enum SoakHostProbe {
    static func sysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let decoded = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    static func environment() -> ResourceSoakEnvironment {
        let info = ProcessInfo.processInfo
        return ResourceSoakEnvironment(
            macOSVersion: info.operatingSystemVersionString,
            hardwareModel: sysctlString("hw.model") ?? "unknown",
            chip: sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon",
            physicalMemoryBytes: info.physicalMemory,
            processorCount: info.processorCount
        )
    }

    static func buildConfigurationName() -> String {
        #if DEBUG
        return "debug"
        #else
        return "release"
        #endif
    }
}

private enum ResourceSoakRunner {
    static func writeStdErr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    static func pumpMainRunLoop(for duration: TimeInterval) {
        let deadline = Date(timeIntervalSinceNow: max(0.0, duration))
        while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            let slice = min(0.1, max(0.005, remaining))
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: slice))
        }
    }

    static func runAsyncOnMainLoop<T: Sendable>(
        _ operation: @escaping @Sendable () async -> T
    ) -> T {
        let box = AsyncResultBox<T>()
        Task.detached(priority: .userInitiated) {
            let value = await operation()
            box.store(value)
        }
        while !box.isReady {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
        return box.take()
    }

    static func makeSoakSnippets(count: Int = 500) -> [SnippetModel] {
        (0..<count).map { index in
            let body: String
            if index % 5 == 0 {
                body = "Release soak payload \(index) on %date:yyyy-MM-dd% with clipboard %clipboard%"
            } else {
                body = String(
                    repeating: "Deterministic release soak expansion text \(index). ",
                    count: 6
                )
            }
            return SnippetModel(
                title: "Soak Snippet \(index)",
                triggerKeyword: ";soak\(index)",
                replacementText: body,
                requireWordBoundary: true,
                tags: ["soak", "bucket\(index % 13)"]
            )
        }
    }

    static func run(arguments: [String]) -> Int32 {
        let options: ResourceSoakOptions
        do {
            options = try ResourceSoakOptions.parse(arguments)
        } catch {
            writeStdErr("error: \(error.localizedDescription)\n\n\(ResourceSoakOptions.usageText)\n")
            return 2
        }

        if options.showHelp {
            print(ResourceSoakOptions.usageText)
            return 0
        }

        let soakStart = Date()
        var samples: [ResourceSoakSample] = []

        func elapsed() -> Double {
            max(0.0, Date().timeIntervalSince(soakStart))
        }

        // Start core background monitors matching normal long-lived DevType execution.
        let governor = ResourceGovernor.shared
        governor.start()

        let secureInputMonitor = SecureInputMonitor()
        secureInputMonitor.startMonitoring(interval: 0.35) { _ in }

        let permissionObserver = PermissionObserver()
        permissionObserver.start { _ in }

        let logMirror = DevLogMirror()
        logMirror.start()
        let mirrorToken = governor.register(logMirror)

        let engine = EventTapEngine()
        let snippets = makeSoakSnippets(count: 500)
        engine.snippets = snippets
        engine.startHealthMonitor()

        defer {
            WhisperServerController.shared.stopIfManaged()
            engine.shutdownTapThread()
            logMirror.stop()
            governor.unregister(mirrorToken)
            permissionObserver.stop()
            secureInputMonitor.stopMonitoring()
            governor.stop()
        }

        // MARK: Stage 1 — Idle background timers soak

        print(
            "==> Stage 1/3: Idle timer soak "
                + "(duration=\(Int(options.durationSeconds))s, interval=\(options.sampleIntervalSeconds)s)"
        )
        var idleSamples: [ResourceSoakSample] = []
        let idleStart = Date()
        let idleDeadline = idleStart.addingTimeInterval(options.durationSeconds)

        let initialIdleSample = ResourceSoakStatistics.captureSample(
            elapsedSeconds: elapsed(),
            stage: .idle,
            governor: governor
        )
        idleSamples.append(initialIdleSample)
        samples.append(initialIdleSample)

        while Date() < idleDeadline {
            let remaining = idleDeadline.timeIntervalSinceNow
            let step = min(options.sampleIntervalSeconds, max(0.0, remaining))
            if step > 0.0 {
                pumpMainRunLoop(for: step)
            }
            let sample = ResourceSoakStatistics.captureSample(
                elapsedSeconds: elapsed(),
                stage: .idle,
                governor: governor
            )
            idleSamples.append(sample)
            samples.append(sample)
        }
        let idleSummary = ResourceSoakStatistics.summarizeIdle(samples: idleSamples)

        // MARK: Stage 2 — Sustained headless expansion burst

        print(
            "==> Stage 2/3: Headless expansion burst "
                + "(iterations=\(options.burstIterations), settle=\(Int(options.burstSettleSeconds))s)"
        )
        let preBurstSample = ResourceSoakStatistics.captureSample(
            elapsedSeconds: elapsed(),
            stage: .expansionBurst,
            governor: governor
        )
        samples.append(preBurstSample)

        let burstStart = Date()
        var matchedCount = 0
        var burstPeakFootprint = preBurstSample.hostPhysFootprintBytes
        let sampleEvery = max(1, options.burstIterations / 8)

        for iteration in 0..<options.burstIterations {
            let triggerIndex = iteration % snippets.count
            let buffer = "typing context ;soak\(triggerIndex) "
            if let match = engine.findMatch(in: buffer) {
                let expanded = MacroRenderer.expand(
                    content: match.snippet.replacementText,
                    clipboardText: "soak-clipboard-value"
                )
                if !expanded.text.isEmpty {
                    matchedCount += 1
                }
            }
            engine.resetBuffer()

            if (iteration + 1) % sampleEvery == 0 {
                let midSample = ResourceSoakStatistics.captureSample(
                    elapsedSeconds: elapsed(),
                    stage: .expansionBurst,
                    governor: governor
                )
                burstPeakFootprint = max(burstPeakFootprint, midSample.hostPhysFootprintBytes)
                samples.append(midSample)
            }
        }
        let burstDuration = Date().timeIntervalSince(burstStart)

        let postBurstImmediate = ResourceSoakStatistics.captureSample(
            elapsedSeconds: elapsed(),
            stage: .expansionBurst,
            governor: governor
        )
        burstPeakFootprint = max(burstPeakFootprint, postBurstImmediate.hostPhysFootprintBytes)
        samples.append(postBurstImmediate)

        // Pump the run loop during settle so autorelease pools and background queues drain.
        let settleDeadline = Date(timeIntervalSinceNow: options.burstSettleSeconds)
        while Date() < settleDeadline {
            let step = min(options.sampleIntervalSeconds, max(0.0, settleDeadline.timeIntervalSinceNow))
            if step > 0.0 {
                pumpMainRunLoop(for: step)
            }
            let settleSample = ResourceSoakStatistics.captureSample(
                elapsedSeconds: elapsed(),
                stage: .expansionSettle,
                governor: governor
            )
            samples.append(settleSample)
        }
        let postSettleSample = ResourceSoakStatistics.captureSample(
            elapsedSeconds: elapsed(),
            stage: .expansionSettle,
            governor: governor
        )
        samples.append(postSettleSample)

        let expansionBurstSummary = ResourceSoakStatistics.summarizeExpansionBurst(
            iterations: options.burstIterations,
            matchedCount: matchedCount,
            durationSeconds: burstDuration,
            preBurstPhysFootprintBytes: preBurstSample.hostPhysFootprintBytes,
            peakPhysFootprintBytes: burstPeakFootprint,
            postSettlePhysFootprintBytes: postSettleSample.hostPhysFootprintBytes
        )

        // MARK: Stage 3 — Live whisper-server profiling & ResourceGovernor eviction

        print("==> Stage 3/3: whisper-server profiling (model=\(options.whisperModel))")
        let whisperSummary = runWhisperStage(
            options: options,
            governor: governor,
            elapsed: elapsed,
            samples: &samples
        )

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let report = ResourceSoakReport(
            generatedAt: iso.string(from: Date()),
            buildConfiguration: SoakHostProbe.buildConfigurationName(),
            releaseTag: options.releaseTag,
            environment: SoakHostProbe.environment(),
            configuration: ResourceSoakConfiguration(
                durationSeconds: options.durationSeconds,
                sampleIntervalSeconds: options.sampleIntervalSeconds,
                burstIterations: options.burstIterations,
                burstSettleSeconds: options.burstSettleSeconds,
                whisperModelID: options.whisperModel,
                whisperIdleSeconds: options.whisperIdleSeconds,
                timerCadences: ProcessResourceSnapshot.defaultTimerCadences
            ),
            idle: idleSummary,
            expansionBurst: expansionBurstSummary,
            whisperServer: whisperSummary,
            samples: samples
        )

        do {
            let jsonData = try report.encodeJSON()
            if let outputPath = options.outputPath {
                let outputURL = URL(fileURLWithPath: outputPath)
                try FileManager.default.createDirectory(
                    at: outputURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try jsonData.write(to: outputURL, options: .atomic)
                print("==> Wrote resource soak report to \(outputPath)")
            } else if let text = String(data: jsonData, encoding: .utf8) {
                print(text)
            }
        } catch {
            writeStdErr("error: failed to write soak report: \(error.localizedDescription)\n")
            return 1
        }

        if whisperSummary.status == .failed {
            return 1
        }
        return 0
    }

    private static func runWhisperStage(
        options: ResourceSoakOptions,
        governor: ResourceGovernor,
        elapsed: () -> Double,
        samples: inout [ResourceSoakSample]
    ) -> WhisperServerStageSummary {
        let modelID = options.whisperModel
        let descriptor = WhisperModelCatalog.descriptor(for: modelID)
        let catalogBytes = descriptor?.byteCount

        if options.skipWhisper {
            print("SKIPPED: whisper-server stage disabled via --skip-whisper")
            return WhisperServerStageSummary(
                status: .skipped,
                modelID: modelID,
                catalogModelBytes: catalogBytes,
                skipReason: "disabled_by_flag"
            )
        }

        guard WhisperServerSetup.installedBinaryPath() != nil else {
            print("SKIPPED: whisper-server binary not installed (install whisper-cpp to enable live profiling)")
            return WhisperServerStageSummary(
                status: .skipped,
                modelID: modelID,
                catalogModelBytes: catalogBytes,
                skipReason: "whisper_binary_not_installed"
            )
        }

        let modelStatus = runAsyncOnMainLoop {
            await WhisperServerSetup.inspectModel(modelID)
        }
        guard modelStatus.isVerified else {
            print("SKIPPED: verified GGML model '\(modelID)' not cached locally")
            return WhisperServerStageSummary(
                status: .skipped,
                modelID: modelID,
                catalogModelBytes: catalogBytes,
                skipReason: "whisper_model_not_verified"
            )
        }

        let controller = WhisperServerController.shared
        let token = controller.registerWithResourceGovernor(governor)
        defer {
            controller.stopIfManaged()
            governor.unregister(token)
        }

        guard let endpoint = URL(string: "http://127.0.0.1:\(options.whisperPort)/inference") else {
            return WhisperServerStageSummary(
                status: .failed,
                modelID: modelID,
                catalogModelBytes: catalogBytes,
                failureReason: "invalid_endpoint"
            )
        }

        let startBegin = Date()
        let startResult = runAsyncOnMainLoop {
            await controller.start(model: modelID, endpoint: endpoint)
        }
        let coldStartSeconds = ResourceSoakStatistics.roundToTwoDecimals(
            max(0.0, Date().timeIntervalSince(startBegin))
        )

        switch startResult {
        case .success:
            break
        case .failure(let failure):
            let reason = sanitizeStartFailure(failure)
            writeStdErr("error: whisper-server failed to start (\(reason))\n")
            return WhisperServerStageSummary(
                status: .failed,
                modelID: modelID,
                catalogModelBytes: catalogBytes,
                failureReason: reason,
                coldStartSeconds: coldStartSeconds
            )
        }

        guard let childPID = controller.managedProcessIdentifier else {
            writeStdErr("error: whisper-server started without a managed child PID\n")
            return WhisperServerStageSummary(
                status: .failed,
                modelID: modelID,
                catalogModelBytes: catalogBytes,
                failureReason: "missing_managed_pid",
                coldStartSeconds: coldStartSeconds
            )
        }

        let coldSample = ResourceSoakStatistics.captureSample(
            elapsedSeconds: elapsed(),
            stage: .whisperColdStart,
            governor: governor,
            childPID: childPID
        )
        samples.append(coldSample)

        var idlePeakRSS = coldSample.childResidentBytes ?? 0
        var idlePeakFootprint = coldSample.childPhysFootprintBytes ?? 0

        let whisperIdleDeadline = Date(timeIntervalSinceNow: options.whisperIdleSeconds)
        while Date() < whisperIdleDeadline {
            let step = min(options.sampleIntervalSeconds, max(0.0, whisperIdleDeadline.timeIntervalSinceNow))
            if step > 0.0 {
                pumpMainRunLoop(for: step)
            }
            let sample = ResourceSoakStatistics.captureSample(
                elapsedSeconds: elapsed(),
                stage: .whisperIdle,
                governor: governor,
                childPID: childPID
            )
            idlePeakRSS = max(idlePeakRSS, sample.childResidentBytes ?? 0)
            idlePeakFootprint = max(idlePeakFootprint, sample.childPhysFootprintBytes ?? 0)
            samples.append(sample)
        }

        // Trigger ResourceGovernor memory-pressure eviction and verify child exit + RSS reclamation.
        let outcomes = governor.simulateMemoryPressure(.warning)
        let evicted = outcomes.contains {
            $0.participantName == controller.resourceParticipantName && $0.evictedItems > 0
        }

        let evictionWaitDeadline = Date(timeIntervalSinceNow: WhisperServerController.terminationGrace + 3.0)
        while Date() < evictionWaitDeadline {
            if !controller.isManagedByApp && ChildProcessUsageSampler.sample(pid: childPID) == nil {
                break
            }
            pumpMainRunLoop(for: 0.2)
        }

        let postEvictionUsage = ChildProcessUsageSampler.sample(pid: childPID)
        let postEvictionSample = ResourceSoakStatistics.captureSample(
            elapsedSeconds: elapsed(),
            stage: .whisperPostEviction,
            governor: governor,
            childPID: childPID
        )
        samples.append(postEvictionSample)

        let stillActive = controller.isManagedByApp || postEvictionUsage != nil
        let reclaimed = evicted && !stillActive

        return WhisperServerStageSummary(
            status: .measured,
            modelID: modelID,
            catalogModelBytes: catalogBytes,
            coldStartSeconds: coldStartSeconds,
            coldStartChildRSSBytes: coldSample.childResidentBytes,
            coldStartChildPhysFootprintBytes: coldSample.childPhysFootprintBytes,
            idlePeakChildRSSBytes: idlePeakRSS,
            idlePeakChildPhysFootprintBytes: idlePeakFootprint,
            evictionTriggered: true,
            evictionReclaimed: reclaimed,
            postEvictionChildActive: stillActive,
            postEvictionChildRSSBytes: postEvictionUsage?.residentBytes ?? 0
        )
    }

    private static func sanitizeStartFailure(_ failure: WhisperServerController.StartFailure) -> String {
        switch failure {
        case .invalidEndpoint: return "invalid_endpoint"
        case .notInstalled: return "not_installed"
        case .unsupportedModel: return "unsupported_model"
        case .modelMissing: return "model_missing"
        case .modelUnreadable: return "model_unreadable"
        case .modelWrongSize: return "model_wrong_size"
        case .modelDigestMismatch: return "model_digest_mismatch"
        case .modelChanged: return "model_changed"
        case .startInProgress: return "start_in_progress"
        case .cancelled: return "cancelled"
        case .launchFailed: return "launch_failed"
        case .neverBecameReady: return "never_became_ready"
        case .portBusy: return "port_busy"
        }
    }
}

private final class AsyncResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value != nil
    }

    func store(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func take() -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let resolved = value else {
            preconditionFailure("AsyncResultBox.take() called before store(_:)")
        }
        return resolved
    }
}

let exitCode = ResourceSoakRunner.run(arguments: Array(CommandLine.arguments.dropFirst()))
Foundation.exit(exitCode)
