import Foundation
import XCTest
@testable import ExpanderEngine

final class VoiceSynthesisLatencyTraceTests: XCTestCase {
    func testSynthesisLatencyTraceIsStrictlyContentFreeAndSanitizesDurations() throws {
        let secret = "private spoken text http://127.0.0.1:8880/v1/audio/speech af_heart"
        let mappedUnknown = VoiceSynthesisLatencyTrace.provider(forID: secret)
        XCTAssertEqual(mappedUnknown, .unknown)
        XCTAssertEqual(
            VoiceSynthesisLatencyTrace.provider(forID: SynthesisProviderRegistry.ProviderID.localNeuralTTS),
            .localNeuralTTS
        )
        XCTAssertEqual(
            VoiceSynthesisLatencyTrace.provider(forID: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis),
            .appleSpeechSynthesis
        )

        let trace = VoiceSynthesisLatencyTrace(
            provider: mappedUnknown,
            outcome: .completed,
            probeMs: -2.5,
            synthesisMs: .nan,
            playbackHandoffMs: 4.25,
            timeToFirstAudioMs: .infinity,
            payloadBytes: -512,
            cancelMs: -1.0
        )

        XCTAssertEqual(trace.probeMs, 0)
        XCTAssertEqual(trace.synthesisMs, 0)
        XCTAssertEqual(trace.playbackHandoffMs ?? -1, 4.25, accuracy: 0.001)
        XCTAssertEqual(trace.timeToFirstAudioMs, 0)
        XCTAssertEqual(trace.payloadBytes, 0)
        XCTAssertEqual(trace.cancelMs, 0)

        let encoded = try JSONEncoder().encode(trace)
        let jsonString = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(jsonString.contains(secret))
        XCTAssertFalse(jsonString.contains("private spoken text"))

        let jsonObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        let allowedKeys: Set<String> = [
            "id",
            "recordedAt",
            "provider",
            "outcome",
            "probeMs",
            "synthesisMs",
            "playbackHandoffMs",
            "timeToFirstAudioMs",
            "payloadBytes",
            "cancelMs"
        ]
        XCTAssertTrue(
            Set(jsonObject.keys).isSubset(of: allowedKeys),
            "Unexpected keys in VoiceSynthesisLatencyTrace JSON: \(Set(jsonObject.keys).subtracting(allowedKeys))"
        )
    }

    func testDiagnosticsRecorderRetainsAtMost64SynthesisLatencyTraces() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-synth-latency-ring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let recorder = VoiceDiagnosticsRecorder(
            traceURL: directory.appendingPathComponent("voice-diagnostics.log"),
            terminalManifestURL: directory.appendingPathComponent("voice-terminal-manifest.json")
        )

        var recordedIDs: [UUID] = []
        for index in 0..<80 {
            let trace = VoiceSynthesisLatencyTrace(
                provider: .localNeuralTTS,
                outcome: .completed,
                probeMs: Double(index),
                synthesisMs: 10.0,
                playbackHandoffMs: 2.0,
                timeToFirstAudioMs: Double(index) + 12.0,
                payloadBytes: 4_096
            )
            recordedIDs.append(trace.id)
            recorder.recordSynthesisLatency(trace)
        }

        let stored = recorder.recentSynthesisLatencyTraces()
        XCTAssertEqual(stored.count, VoiceDiagnosticsRecorder.maxSynthesisLatencyTraces)
        XCTAssertEqual(stored.count, 64)
        XCTAssertEqual(stored.first?.id, recordedIDs[16])
        XCTAssertEqual(stored.last?.id, recordedIDs[79])
        XCTAssertEqual(stored.first?.probeMs ?? -1, 16.0, accuracy: 0.001)

        recorder.clearSynthesisLatencyTraces()
        XCTAssertTrue(recorder.recentSynthesisLatencyTraces().isEmpty)
    }

    func testCoordinatorRecordsTraceForCompletedUtteranceWithoutSpokenText() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-synth-trace-complete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let pcm = Data(repeating: 0x01, count: 4_800)
        let wavData = WavTestData.createWavData(
            fromPCM: pcm,
            sampleRate: 24_000,
            channels: 1,
            bitsPerSample: 16
        )
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                let url = request.url ?? endpoint
                if request.httpMethod == "GET" {
                    let ok = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (Data("{}".utf8), ok)
                }
                let ok = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "audio/wav"]
                )!
                return (wavData, ok)
            }
        )
        let recorder = VoiceDiagnosticsRecorder(
            traceURL: directory.appendingPathComponent("voice-diagnostics.log"),
            terminalManifestURL: directory.appendingPathComponent("voice-terminal-manifest.json")
        )
        let player = TraceStubSynthesisPlayer()
        let coordinator = VoiceSynthesisCoordinator(
            registry: SynthesisProviderRegistry(providers: [provider]),
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            diagnosticsRecorder: recorder
        )

        let spokenText = "Confidential spoken phrase that must never appear in telemetry"
        try await coordinator.speak(
            text: spokenText,
            privacyRoute: .localNetworkOnly,
            preferredProviderID: SynthesisProviderRegistry.ProviderID.localNeuralTTS
        )

        let traces = recorder.recentSynthesisLatencyTraces()
        XCTAssertEqual(traces.count, 1)
        let trace = try XCTUnwrap(traces.first)
        XCTAssertEqual(trace.provider, .localNeuralTTS)
        XCTAssertEqual(trace.outcome, .completed)
        XCTAssertEqual(trace.payloadBytes, wavData.count)
        XCTAssertNil(trace.cancelMs)

        let probeMs = try XCTUnwrap(trace.probeMs)
        let synthesisMs = try XCTUnwrap(trace.synthesisMs)
        let playbackHandoffMs = try XCTUnwrap(trace.playbackHandoffMs)
        let timeToFirstAudioMs = try XCTUnwrap(trace.timeToFirstAudioMs)
        XCTAssertTrue(probeMs.isFinite && probeMs >= 0)
        XCTAssertTrue(synthesisMs.isFinite && synthesisMs >= 0)
        XCTAssertTrue(playbackHandoffMs.isFinite && playbackHandoffMs >= 0)
        XCTAssertTrue(timeToFirstAudioMs.isFinite && timeToFirstAudioMs >= 0)

        let encoded = try JSONEncoder().encode(trace)
        let jsonString = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("Confidential spoken phrase"))
    }

    func testCoordinatorRecordsTraceForCancelledUtterance() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-synth-trace-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let requestStarted = expectation(description: "Synthesis HTTP request started")
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                let url = request.url ?? endpoint
                if request.httpMethod == "GET" {
                    let ok = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (Data("{}".utf8), ok)
                }
                requestStarted.fulfill()
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw URLError(.timedOut)
            }
        )
        let recorder = VoiceDiagnosticsRecorder(
            traceURL: directory.appendingPathComponent("voice-diagnostics.log"),
            terminalManifestURL: directory.appendingPathComponent("voice-terminal-manifest.json")
        )
        let player = TraceStubSynthesisPlayer()
        let coordinator = VoiceSynthesisCoordinator(
            registry: SynthesisProviderRegistry(providers: [provider]),
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            diagnosticsRecorder: recorder
        )

        let speakTask = Task {
            try? await coordinator.speak(
                text: "Secret text cancelled before audio arrives",
                privacyRoute: .localNetworkOnly,
                preferredProviderID: SynthesisProviderRegistry.ProviderID.localNeuralTTS
            )
        }

        await fulfillment(of: [requestStarted], timeout: 2.0)
        await coordinator.cancelActiveSynthesis()
        await speakTask.value

        let traces = recorder.recentSynthesisLatencyTraces()
        XCTAssertEqual(traces.count, 1)
        let trace = try XCTUnwrap(traces.first)
        XCTAssertEqual(trace.provider, .localNeuralTTS)
        XCTAssertEqual(trace.outcome, .cancelled)
        XCTAssertNil(trace.timeToFirstAudioMs)
        let probeMs = try XCTUnwrap(trace.probeMs)
        let cancelMs = try XCTUnwrap(trace.cancelMs)
        XCTAssertTrue(probeMs.isFinite && probeMs >= 0)
        XCTAssertTrue(cancelMs.isFinite && cancelMs >= 0)

        let encoded = try JSONEncoder().encode(trace)
        let jsonString = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("Secret text cancelled"))
    }
}

private final class TraceStubSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    func play(_ audio: SynthesizedAudio) async throws {}
    func stop() async {}
}
