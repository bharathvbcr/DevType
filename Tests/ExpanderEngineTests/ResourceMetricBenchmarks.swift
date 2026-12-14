import Foundation
import XCTest
@testable import ExpanderEngine

/// `XCTMemoryMetric` and `XCTCPUMetric` benchmarks for core `ExpanderEngine` paths.
///
/// Gated by `DEVTYPE_XCTMETRIC=1` (automatically set by `ResourceMetrics.xctestplan`) so plain
/// `./Scripts/test.sh` runs remain fast and deterministic while `xcodebuild test -testPlan ResourceMetrics`
/// records physical memory footprint and CPU metrics into `.xcresult`.
final class ResourceMetricBenchmarks: XCTestCase {
    private func requireXCTMetricMode() throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_XCTMETRIC"] == "1" else {
            throw XCTSkip("set DEVTYPE_XCTMETRIC=1 or run ResourceMetrics.xctestplan")
        }
    }

    private func metricOptions(iterations: Int = 5) -> XCTMeasureOptions {
        let options = XCTMeasureOptions.default
        options.iterationCount = iterations
        return options
    }

    private func makeLibrary(count: Int) -> [SnippetGroup] {
        let snippets = (0..<count).map { index in
            SnippetModel(
                title: "Engineering Snippet \(index) Topic \(index % 41)",
                triggerKeyword: ";eng\(index % 101)k\(index)",
                replacementText: String(repeating: "Deterministic expansion payload \(index). ", count: 16),
                tags: ["work", "tag\(index % 17)"]
            )
        }
        return [SnippetGroup(name: "Engineering", snippets: snippets)]
    }

    func testSnippetSearchResourceMetrics() throws {
        try requireXCTMetricMode()
        let groups = makeLibrary(count: 2_000)
        let queries = ["eng1", "eng12", "eng12k", "topic", "work"]

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            SnippetSearch.invalidateIndexCache()
            for query in queries {
                let hits = SnippetSearch.run(query: query, in: groups, includeDisabled: true, limit: 40)
                XCTAssertFalse(hits.isEmpty)
            }
            SnippetSearch.invalidateIndexCache()
        }
    }

    func testKeystrokeRingBufferMatchingResourceMetrics() throws {
        try requireXCTMetricMode()
        let snippets = (0..<500).map { index in
            SnippetModel(
                title: "Trigger \(index)",
                triggerKeyword: ";trig\(index)",
                replacementText: "Expanded value \(index)"
            )
        }
        let matcher = AbbreviationMatcher(snippets: snippets)
        let keystrokeStream = Array("the quick brown fox jumps over ;trig42 and keeps typing ;trig199 ")

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            var ringBuffer: [Character] = []
            ringBuffer.reserveCapacity(AbbreviationMatcher.matchableTriggerLimit)
            var matches = 0
            for _ in 0..<80 {
                for ch in keystrokeStream {
                    if ringBuffer.count >= AbbreviationMatcher.matchableTriggerLimit {
                        ringBuffer.removeFirst()
                    }
                    ringBuffer.append(ch)
                    if matcher.match(characters: ringBuffer) != nil {
                        matches += 1
                    }
                }
            }
            XCTAssertGreaterThan(matches, 0)
        }
    }

    func testWhisperAudioPayloadWAVConversionResourceMetrics() throws {
        try requireXCTMetricMode()

        // Synthesize 4 seconds of 44.1 kHz mono 16-bit PCM WAV so AVAudioConverter performs
        // realistic resampling down to 16 kHz mono PCM WAV.
        let sampleRate: Int32 = 44_100
        let sampleCount = Int(sampleRate) * 4
        var pcm = Data(capacity: sampleCount * MemoryLayout<Int16>.size)
        for index in 0..<sampleCount {
            let sample = Int16(truncatingIfNeeded: (index % 256) * 64)
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        let sourceWav = WavTestData.createWavData(
            fromPCM: pcm,
            sampleRate: sampleRate,
            channels: 1,
            bitsPerSample: 16
        )
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-xctmetric-\(UUID().uuidString).wav")
        try sourceWav.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            do {
                let converted = try WhisperAudioPayload.wav16kMono(from: tempURL)
                XCTAssertGreaterThan(converted.count, 44)
            } catch {
                XCTFail("WAV conversion failed during benchmark: \(error)")
            }
        }
    }
}
