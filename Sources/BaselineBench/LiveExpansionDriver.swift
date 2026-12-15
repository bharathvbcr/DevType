import AppKit
import BaselineBenchCore
import ExpanderEngine
import Foundation
import SafariHarnessCore

/// Executes the five end-to-end DevType expansion scenarios on live macOS GUI surfaces
/// through real `CGEventTap`, `AXContextChecker`, `AXSettleRetry`, `NSPasteboard.general`,
/// and `HIDKeyPoster` paths while recording privacy-stripped `ExpansionTrace.StageDurations`.
enum LiveExpansionDriver {
    struct ScenarioSpec {
        let id: LiveExpansionScenarioID
        let snippets: [SnippetModel]
        let triggers: [String]
        let expectedSubstrings: [String]
        let clipboardSeed: String?
    }

    private static func makeSnippet(
        title: String,
        trigger: String,
        replacement: String,
        markdown: Bool = false
    ) -> SnippetModel {
        SnippetModel(
            title: title,
            triggerKeyword: trigger,
            replacementText: replacement,
            isCaseSensitive: false,
            requireWordBoundary: false,
            isPlainText: !markdown,
            contentFormat: markdown ? .markdown : .plainText
        )
    }

    static func spec(for scenario: LiveExpansionScenarioID) -> ScenarioSpec {
        switch scenario {
        case .s1PlainText:
            return ScenarioSpec(
                id: scenario,
                snippets: [
                    makeSnippet(
                        title: "Live S1 plain",
                        trigger: ";dtls1",
                        replacement: "Hello from DevType live bench!"
                    )
                ],
                triggers: [";dtls1"],
                expectedSubstrings: ["Hello from DevType live bench!"],
                clipboardSeed: nil
            )
        case .s2MacroHeavy:
            let nested = makeSnippet(
                title: "Live S2 signature",
                trigger: ";dtlsig",
                replacement: "Best regards, DevType Team"
            )
            let macro = makeSnippet(
                title: "Live S2 macro",
                trigger: ";dtls2",
                replacement: "Date: %Y-%m-%d | Clip: %clipboard | {{snippet:;dtlsig}}"
            )
            return ScenarioSpec(
                id: scenario,
                snippets: [nested, macro],
                triggers: [";dtls2"],
                expectedSubstrings: ["Clip: Ticket-42", "Best regards, DevType Team"],
                clipboardSeed: "Ticket-42"
            )
        case .s3MarkdownRTF:
            return ScenarioSpec(
                id: scenario,
                snippets: [
                    makeSnippet(
                        title: "Live S3 markdown",
                        trigger: ";dtls3",
                        replacement: "**Release Summary**\n\n- Fixed `AX` focus stall\n- Added _stage latency_ telemetry\n",
                        markdown: true
                    )
                ],
                triggers: [";dtls3"],
                expectedSubstrings: ["Release Summary"],
                clipboardSeed: nil
            )
        case .s4LargeLibrary2000:
            var snippets = (0..<1_999).map { index in
                makeSnippet(
                    title: "Live library \(index)",
                    trigger: ";dtllib\(index)",
                    replacement: "Library replacement \(index)"
                )
            }
            snippets.append(makeSnippet(
                title: "Live S4 target",
                trigger: ";dtls4",
                replacement: "Matched inside 2000-snippet library"
            ))
            return ScenarioSpec(
                id: scenario,
                snippets: snippets,
                triggers: [";dtls4"],
                expectedSubstrings: ["Matched inside 2000-snippet library"],
                clipboardSeed: nil
            )
        case .s5BackToBackHoldOff:
            let first = makeSnippet(
                title: "Live S5 first",
                trigger: ";dtls5a",
                replacement: "First payload "
            )
            let second = makeSnippet(
                title: "Live S5 second",
                trigger: ";dtls5b",
                replacement: "Second payload"
            )
            return ScenarioSpec(
                id: scenario,
                snippets: [first, second],
                triggers: [";dtls5a", ";dtls5b"],
                expectedSubstrings: ["First payload ", "Second payload"],
                clipboardSeed: nil
            )
        }
    }

    static func run(
        surfaces: [BenchmarkSurfaceID],
        warmupRounds: Int,
        measuredRounds: Int,
        poster: BenchmarkHIDPoster,
        rng: inout JitterRNG,
        driverFactory: (BenchmarkSurfaceID) -> SurfaceDriver
    ) throws -> [LiveExpansionScenarioResult] {
        let engine = EventTapEngine()
        guard engine.start() else {
            throw NSError(
                domain: "BaselineBench.LiveExpansionDriver",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to start live CGEventTap (verify Accessibility and Input Monitoring grants)"
                ]
            )
        }
        defer {
            engine.stop()
        }

        let schedule = LiveExpansionPlanner.schedule(
            surfaces: surfaces,
            warmupRounds: warmupRounds,
            measuredRounds: measuredRounds
        )
        let typingQueue = DispatchQueue(label: "dev.devtype.baselinebench.live-hid", qos: .userInteractive)
        var results: [LiveExpansionScenarioResult] = []

        for surfaceID in surfaces {
            let driver = driverFactory(surfaceID)
            defer { driver.cleanup() }
            try driver.prepare()

            for scenarioID in LiveExpansionScenarioID.allCases {
                let spec = spec(for: scenarioID)
                engine.snippets = spec.snippets
                let trials = schedule.filter { $0.surface == surfaceID && $0.scenario == scenarioID }
                var delivered = 0
                var attempted = 0
                var samples: [StageLatencySampleMs] = []

                for trial in trials {
                    let outcome = executeTrial(
                        spec: spec,
                        engine: engine,
                        driver: driver,
                        poster: poster,
                        typingQueue: typingQueue,
                        rng: &rng
                    )
                    guard !trial.isWarmup else { continue }
                    attempted += 1
                    if outcome.delivered, let stageSample = outcome.stageSample {
                        delivered += 1
                        samples.append(stageSample)
                    }
                }

                results.append(LiveExpansionScenarioResult(
                    surface: surfaceID,
                    scenario: scenarioID,
                    delivered: delivered,
                    attempted: attempted,
                    stageLatenciesMs: StageLatencyPercentiles.from(samples: samples)
                ))
            }
        }

        return results
    }

    private static func executeTrial(
        spec: ScenarioSpec,
        engine: EventTapEngine,
        driver: SurfaceDriver,
        poster: BenchmarkHIDPoster,
        typingQueue: DispatchQueue,
        rng: inout JitterRNG
    ) -> (delivered: Bool, stageSample: StageLatencySampleMs?) {
        let pasteboard = NSPasteboard.general
        let savedClipboard: String? = spec.clipboardSeed != nil ? pasteboard.string(forType: .string) : nil
        if let seed = spec.clipboardSeed {
            pasteboard.clearContents()
            pasteboard.setString(seed, forType: .string)
        }
        defer {
            if spec.clipboardSeed != nil {
                pasteboard.clearContents()
                if let savedClipboard {
                    pasteboard.setString(savedClipboard, forType: .string)
                }
            }
        }

        try? driver.clearField()
        engine.resetBuffer()

        let startedAt = Date()
        var completedCount = 0
        let expectedCount = spec.triggers.count
        let previousHandler = engine.onExpansionSucceeded
        engine.onExpansionSucceeded = { _ in
            completedCount += 1
        }
        defer {
            engine.onExpansionSucceeded = previousHandler
            engine.resetBuffer()
        }

        for (index, trigger) in spec.triggers.enumerated() {
            let targetCount = index + 1
            let seed = rng.nextUInt64()
            var typingFinished = false
            typingQueue.async {
                var localRNG = JitterRNG(seed: seed)
                try? poster.type(trigger, pace: .human, rng: &localRNG)
                DispatchQueue.main.async {
                    typingFinished = true
                }
            }

            let deadline = Date(timeIntervalSinceNow: 2.5)
            while !typingFinished || completedCount < targetCount || engine.isExpanding, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
            if completedCount < targetCount {
                return (false, nil)
            }
        }

        let settleDeadline = Date(timeIntervalSinceNow: 0.5)
        var verifiedField = false
        while Date() < settleDeadline {
            let fieldText = driver.readField()
            if spec.expectedSubstrings.allSatisfy({ fieldText.contains($0) }) {
                verifiedField = true
                break
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        guard verifiedField else {
            return (false, nil)
        }

        let entries = InjectTelemetryLog.shared
            .recentStageLatencies()
            .filter { $0.timestamp >= startedAt }
        let matched = Array(entries.suffix(expectedCount))
        guard matched.count == expectedCount else {
            return (false, nil)
        }
        let stageSamples = matched.map { StageLatencySampleMs(from: $0.durations) }
        return (true, StageLatencySampleMs.combining(stageSamples))
    }
}
