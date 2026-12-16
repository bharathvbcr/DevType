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

    func testMarkdownRichTextCompilerResourceMetrics() throws {
        try requireXCTMetricMode()

        let singleDocument = """
        # Weekly Release Summary

        Hi **engineering**, here is the *latest* update for `DevType` with ~~deprecated~~ notes removed and a link to [the roadmap](https://example.com/roadmap).

        ## Completed Work

        - Shipped the **sandboxed** Markdown preview for `SnippetEditorController`
        - Added *CommonMark 0.31.2* and *GFM* conformance tracking in CI
        - Verified [pasteboard delivery](https://example.com/pasteboard) stays byte-identical

        > Performance and conformance should be measured continuously on real documents.
        """
        let sections = (0..<40).map { idx in
            """
            ## Section \(idx + 1)

            Standard **paragraph** with `inline` code and a [reference link](https://example.com/section/\(idx + 1)) plus *emphasis* and ~~old~~ text.

            - Bullet one for section \(idx + 1)
            - Bullet two with **bold** details
            """
        }
        let largeDocument = sections.joined(separator: "\n\n")

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            for _ in 0..<10 {
                let compiled = MarkdownRichTextCompiler.compile(singleDocument)
                XCTAssertFalse(compiled.html.isEmpty)
                XCTAssertFalse(compiled.rtf.isEmpty)
            }
            let preview = MarkdownRichTextCompiler.compilePreview(largeDocument)
            XCTAssertFalse(preview.plainText.isEmpty)
        }
    }

    func testSnippetStoreResourceMetrics() throws {
        try requireXCTMetricMode()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-xctmetric-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "ResourceMetricBenchmarks.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let fileURL = tempDir.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: fileURL, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: tempDir
        )
        let groups = makeLibrary(count: 500)

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            let outcome = store.saveGroups(groups)
            XCTAssertTrue(outcome.didSave)
            store.reloadFromDisk()
            let reloaded = store.loadGroups()
            XCTAssertEqual(reloaded.first?.snippets.count, 500)
        }
    }

    func testMacroRendererResourceMetrics() throws {
        try requireXCTMetricMode()

        let template = """
        Hello %filltext:name=Recipient%,
        Date: %date:%Y-%m-%d% ({{date}})
        Clipboard: %clipboard / {{clipboard}}
        Nested: %snippet:sig% / {{snippet:sig}}
        """
        let fillValues = [0: "Engineering Team"]
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)
        let nestedSnippets: [String: String] = [
            "sig": "Best regards, DevType Automation"
        ]

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            var totalChars = 0
            for _ in 0..<200 {
                let expanded = MacroRenderer.expand(
                    content: template,
                    fillValues: fillValues,
                    lookup: { nestedSnippets[$0] },
                    clipboardText: "release-v1.7.0",
                    now: fixedDate
                )
                XCTAssertNil(expanded.failure)
                totalChars &+= expanded.text.utf8.count
            }
            XCTAssertGreaterThan(totalChars, 0)
        }
    }
}

/// `@MainActor` `XCTMemoryMetric` and `XCTCPUMetric` benchmark for the linear voice streaming path
/// (`VoiceInsertionService` + `VoiceTranscriptReconciler`).
///
/// Gated by `DEVTYPE_XCTMETRIC=1` (automatically set by `ResourceMetrics.xctestplan`).
@MainActor
final class VoiceStreamingResourceMetricBenchmarks: XCTestCase {
    private func requireXCTMetricMode() throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_XCTMETRIC"] == "1" else {
            throw XCTSkip("set DEVTYPE_XCTMETRIC=1 or run ResourceMetrics.xctestplan")
        }
    }

    private func makeSegmentStream(segmentCount: Int, revisionsPerSegment: Int) -> [SpeechSegment] {
        var out: [SpeechSegment] = []
        out.reserveCapacity(segmentCount * revisionsPerSegment)
        for index in 0..<segmentCount {
            for revision in 1...revisionsPerSegment {
                let words = (0..<(4 * revision)).map { "w\(index)x\($0)" }.joined(separator: " ")
                out.append(
                    SpeechSegment(
                        segmentID: "s\(index)",
                        revision: UInt64(revision),
                        text: words,
                        finality: revision == revisionsPerSegment ? .final : .volatile
                    )
                )
            }
        }
        return out
    }

    func testVoiceStreamingResourceMetrics() throws {
        try requireXCTMetricMode()

        let stream = makeSegmentStream(segmentCount: 150, revisionsPerSegment: 3)
        let tracingKey = VoicePreferences.voiceTracingKey
        let previousTracing = UserDefaults.standard.object(forKey: tracingKey)
        VoicePreferences.isVoiceTracingEnabled = false
        defer {
            if let previousTracing {
                UserDefaults.standard.set(previousTracing, forKey: tracingKey)
            } else {
                UserDefaults.standard.removeObject(forKey: tracingKey)
            }
        }

        let options = XCTMeasureOptions.default
        options.iterationCount = 5

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: options) {
            let service = VoiceInsertionService(
                submit: { _, completion in completion(.succeeded) },
                liveMode: .previewInHUD
            )
            service.beginSession()
            let reconciler = VoiceTranscriptReconciler(maxOwnedLength: Int.max)
            var sink = 0
            for segment in stream {
                service.applyLiveSegment(segment)
                let target = service.recognizedText
                let edit = reconciler.reconcile(target: target)
                if segment.finality == .final {
                    reconciler.sealPrefix(target)
                }
                sink &+= edit.textToInject.utf8.count &+ target.utf8.count
            }
            sink &+= service.diagnosticsTextBuildCount
            XCTAssertGreaterThan(sink, 0)
        }
    }
}
