import AIEvalCore
import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Deterministic offline `DEVTYPE_BENCH` benchmarks for cloud AI SSE stream parsing,
/// recorded cassette replay streaming latency, `PreEgressPrivacyGuard` redaction/restoration,
/// and `RecentSecretFingerprintLedger` 200 KB secret scanning (15 ms bound).
///
/// Set `DEVTYPE_BENCH=1` to run:
/// ```sh
/// DEVTYPE_BENCH=1 ./Scripts/run-benchmarks.sh --filter CloudAITransformBenchmarkTests
/// ```
///
/// Hermetic and offline: replays sanitized wire-format cassettes through
/// `CloudCassetteReplayURLProtocol` with zero network egress or real credentials.
final class CloudAITransformBenchmarkTests: XCTestCase {
    private static let suiteName = "CloudAITransformBenchmarkTests"
    private static let sseParserCeilingMs: Double = 30.0
    private static let replayStreamingTTFTCeilingMs: Double = 150.0
    private static let replayStreamingTotalCeilingMs: Double = 300.0
    private static let privacyGuardCeilingMs: Double = 40.0
    private static let secretLedger200KBCeilingMs: Double = 15.0

    private var savedRemovesMarkdown = true

    override func setUp() {
        super.setUp()
        savedRemovesMarkdown = AIPreferences.removesMarkdown
        AIPreferences.removesMarkdown = true
        CloudCassetteReplayStore.shared.reset()
    }

    override func tearDown() {
        CloudCassetteReplayStore.shared.reset()
        AIPreferences.removesMarkdown = savedRemovesMarkdown
        super.tearDown()
    }

    /// Measures `CloudStreamParser` throughput across all four providers' wire-format SSE
    /// cassettes fed in 16-byte chunks to catch framing/JSON-decoding regressions.
    func testCloudStreamParserFourProvidersBenchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let cassettes = try CloudAIProvider.allCases.map { provider -> (CloudAIProvider, [Data]) in
            let cassette = try CloudReplayCassette.load(for: provider)
            try CloudCassetteSanitizer.validate(cassette)
            let sseBodies = cassette.entries
                .filter { $0.statusCode == 200 && !$0.sseChunks.isEmpty }
                .map { Data($0.sseChunks.joined().utf8) }
            XCTAssertFalse(sseBodies.isEmpty, "Expected SSE entries for \(provider.rawValue)")
            return (provider, sseBodies)
        }

        BenchmarkGate.assertWithin(
            "CloudStreamParser 4-provider SSE replay",
            metricID: "cloud_ai.sse_parser_four_providers",
            suite: Self.suiteName,
            ceilingMs: Self.sseParserCeilingMs,
            warmup: 1,
            runs: 5
        ) {
            var totalChars = 0
            for _ in 0..<20 {
                for (provider, payloads) in cassettes {
                    for payload in payloads {
                        var parser = CloudStreamParser(provider: provider)
                        var offset = 0
                        while offset < payload.count {
                            let end = min(payload.count, offset + 16)
                            let slice = payload[offset..<end]
                            for delta in parser.consume(Data(slice)) {
                                totalChars &+= delta.utf8.count
                            }
                            offset = end
                        }
                        for delta in parser.finish() {
                            totalChars &+= delta.utf8.count
                        }
                        XCTAssertFalse(parser.safetyBlocked)
                    }
                }
            }
            XCTAssertGreaterThan(totalChars, 0)
        }
    }

    /// Measures end-to-end streaming TTFT and total latency through `AITransformRouter`,
    /// `PreEgressPrivacyGuard`, `CloudHTTPTransformBackend`, and `CloudCassetteReplayURLProtocol`
    /// across OpenAI, Anthropic, Google Gemini, and OpenRouter cassettes.
    func testCloudReplayStreamingLatencyBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()

        let replaySession = CloudEndpointSecurity.makeSession(
            protocolClasses: [CloudCassetteReplayURLProtocol.self]
        )
        let input = "acount holder alex.morgan@example.com (phone +1 555-019-2834) verfied card 4111-1111-1111-1111 and tax ID 123-45-6789."

        var bestTTFTMs = Double.infinity
        var bestTotalMs = Double.infinity

        for provider in CloudAIProvider.allCases {
            let cassette = try CloudReplayCassette.load(for: provider)
            try CloudCassetteSanitizer.validate(cassette)
            CloudCassetteReplayStore.shared.install([cassette])

            let cloudBackend = CloudHTTPTransformBackend(
                providerSelection: { provider },
                modelProvider: { _ in cassette.model },
                apiKeyStateProvider: { requested in
                    requested == provider ? .available("replay-offline-fixture-token") : .missing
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

            for _ in 0..<2 {
                let startedNs = DispatchTime.now().uptimeNanoseconds
                let tracker = CloudBenchTimestampBox()
                let metadataBox = CloudBenchMetadataBox()

                let result: Result<String, AITransformError> = await withCheckedContinuation { continuation in
                    _ = router.transformStreaming(
                        kind: .proofread,
                        input: input,
                        onMetadata: { metadata in
                            metadataBox.set(metadata)
                        },
                        onPartial: { partial in
                            guard let partial, !partial.isEmpty else { return }
                            tracker.recordFirstIfUnset(DispatchTime.now().uptimeNanoseconds)
                        },
                        completionQueue: .global(qos: .userInitiated),
                        completion: { outcome in
                            continuation.resume(returning: outcome)
                        }
                    )
                }

                let finishedNs = DispatchTime.now().uptimeNanoseconds
                let output = try result.get()
                XCTAssertTrue(output.contains("alex.morgan@example.com"))
                XCTAssertTrue(output.contains("+1 555-019-2834"))
                XCTAssertTrue(output.contains("4111-1111-1111-1111"))
                XCTAssertTrue(output.contains("123-45-6789"))
                XCTAssertEqual(metadataBox.get()?.placeholderIntegrityWarning, false)

                let totalMs = Double(finishedNs &- startedNs) / 1_000_000.0
                let ttftMs = tracker.elapsedMs(since: startedNs) ?? totalMs
                bestTTFTMs = min(bestTTFTMs, ttftMs)
                bestTotalMs = min(bestTotalMs, totalMs)
            }
        }

        BenchmarkGate.recordMetric(
            id: "cloud_ai.replay_streaming_ttft",
            suite: Self.suiteName,
            measuredMs: bestTTFTMs,
            ceilingMs: Self.replayStreamingTTFTCeilingMs,
            label: "Cloud AI SSE replay streaming TTFT"
        )
        BenchmarkGate.recordMetric(
            id: "cloud_ai.replay_streaming_total",
            suite: Self.suiteName,
            measuredMs: bestTotalMs,
            ceilingMs: Self.replayStreamingTotalCeilingMs,
            label: "Cloud AI SSE replay streaming total"
        )

        let ttftVerdict = BenchmarkGate.verdict(
            measuredMs: bestTTFTMs,
            ceilingMs: Self.replayStreamingTTFTCeilingMs
        )
        if !ttftVerdict.passed {
            XCTFail(String(
                format: "Cloud replay streaming TTFT %.2f ms exceeds ceiling %.0f ms",
                bestTTFTMs,
                Self.replayStreamingTTFTCeilingMs
            ))
        }
        let totalVerdict = BenchmarkGate.verdict(
            measuredMs: bestTotalMs,
            ceilingMs: Self.replayStreamingTotalCeilingMs
        )
        if !totalVerdict.passed {
            XCTFail(String(
                format: "Cloud replay streaming total %.2f ms exceeds ceiling %.0f ms",
                bestTotalMs,
                Self.replayStreamingTotalCeilingMs
            ))
        }
    }

    /// Measures `PreEgressPrivacyGuard.evaluate` + `RedactionContext.restore` on realistic
    /// multi-entity PII payloads (emails, phones, Luhn payment cards, US SSNs).
    func testPreEgressPrivacyGuardEvaluateAndRestoreBenchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let ledger = RecentSecretFingerprintLedger()
        let payloads = [
            "Please email alice.dev@example.com or bob@example.org and call (415) 555-0199.",
            "Billing reference: card 4111-1111-1111-1111, backup 4242-4242-4242-4242, SSN 123-45-6789.",
            "Escalation contact ops@example.com at +1 (206) 555-0142 for tax record 219-09-9999."
        ]

        BenchmarkGate.assertWithin(
            "PreEgressPrivacyGuard evaluate + restore",
            metricID: "cloud_ai.privacy_guard_evaluate_and_restore",
            suite: Self.suiteName,
            ceilingMs: Self.privacyGuardCeilingMs,
            warmup: 1,
            runs: 5
        ) {
            var restoredChars = 0
            for _ in 0..<50 {
                for payload in payloads {
                    let evaluation = PreEgressPrivacyGuard.evaluate(input: payload, ledger: ledger)
                    guard case .allowed(let context) = evaluation else {
                        XCTFail("Expected synthetic PII payload to be allowed after redaction")
                        return
                    }
                    let restored = context.restore(context.redactedText, isFinal: true)
                    XCTAssertFalse(restored.placeholderIntegrityWarning)
                    XCTAssertEqual(restored.text, payload)
                    restoredChars &+= restored.text.utf8.count
                }
            }
            XCTAssertGreaterThan(restoredChars, 0)
        }
    }

    /// Enforces the 15 ms bound on `RecentSecretFingerprintLedger.containsRecordedSecret(in:)`
    /// scanning a 200 KB document against 16 recorded Touch ID secret fingerprints.
    func testRecentSecretFingerprintLedger200KBScanBenchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let ledger = RecentSecretFingerprintLedger()
        for index in 0..<16 {
            ledger.record(secret: "devtype-synthetic-touchid-secret-\(index)-9f8e7d6c5b4a")
        }

        let paragraph = """
        Engineering release notes for build 2026.12: verified streaming latency, \
        pre-egress placeholder integrity, and local clipboard hygiene across all \
        configured providers without leaking credentials or personal identifiers. \n
        """
        let repeatCount = max(1, (200 * 1_024) / paragraph.utf8.count)
        let document200KB = String(repeating: paragraph, count: repeatCount)
        XCTAssertGreaterThanOrEqual(document200KB.utf8.count, 200 * 1_024)

        BenchmarkGate.assertWithin(
            "RecentSecretFingerprintLedger 200 KB scan",
            metricID: "cloud_ai.secret_ledger_200kb_scan",
            suite: Self.suiteName,
            ceilingMs: Self.secretLedger200KBCeilingMs,
            warmup: 1,
            runs: 5
        ) {
            let matched = ledger.containsRecordedSecret(in: document200KB)
            XCTAssertFalse(matched)
        }
    }
}

private final class CloudBenchTimestampBox: @unchecked Sendable {
    private let lock = NSLock()
    private var firstNs: UInt64?

    func recordFirstIfUnset(_ timestamp: UInt64) {
        lock.lock()
        if firstNs == nil {
            firstNs = timestamp
        }
        lock.unlock()
    }

    func elapsedMs(since startNs: UInt64) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let firstNs, firstNs >= startNs else { return nil }
        return Double(firstNs - startNs) / 1_000_000.0
    }
}

private final class CloudBenchMetadataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var metadata: AITransformRouteMetadata?

    func set(_ value: AITransformRouteMetadata) {
        lock.lock()
        metadata = value
        lock.unlock()
    }

    func get() -> AITransformRouteMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return metadata
    }
}
