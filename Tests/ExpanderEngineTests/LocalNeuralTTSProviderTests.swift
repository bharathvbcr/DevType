import AVFAudio
import Foundation
import XCTest
@testable import ExpanderEngine

final class LocalNeuralTTSProviderTests: XCTestCase {
    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testRejectsNonLoopbackURLsBeforeTransport() async {
        let invalidURLs = [
            "https://api.openai.com/v1/audio/speech",
            "http://192.168.1.50:8880/v1/audio/speech",
            "http://10.0.0.2:8880/v1/audio/speech",
            "file:///tmp/audio.wav",
            "ftp://127.0.0.1:8880/v1/audio/speech"
        ]

        for raw in invalidURLs {
            let calls = TTSLockedInt()
            let provider = LocalNeuralTTSProvider(
                endpointURL: URL(string: raw)!,
                safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
                transport: { _, _ in
                    calls.increment()
                    throw URLError(.badServerResponse)
                }
            )

            let readiness = await provider.probe()
            guard case .requiresConfiguration(.invalidEndpointFormat) = readiness else {
                XCTFail("Expected invalidEndpointFormat for \(raw), got \(readiness)")
                continue
            }

            do {
                _ = try await provider.synthesize(SynthesisRequest(text: "Hello world"))
                XCTFail("Expected non-loopback URL \(raw) to be refused")
            } catch let failure as VoiceFailure {
                XCTAssertEqual(failure.stage, .synthesis)
                XCTAssertEqual(failure.code, .endpointUnreachable)
                XCTAssertEqual(failure.userAction, .configureEndpoint)
            } catch {
                XCTFail("Expected typed VoiceFailure for \(raw), got \(error)")
            }
            XCTAssertEqual(calls.value, 0, "Transport must never be called for \(raw)")
        }
    }

    func testRejectsCredentialsInURLBeforeTransport() async {
        let calls = TTSLockedInt()
        let endpoint = URL(string: "http://user:secret@127.0.0.1:8880/v1/audio/speech")!
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { _, _ in
                calls.increment()
                throw URLError(.badServerResponse)
            }
        )

        let readiness = await provider.probe()
        XCTAssertEqual(readiness, .requiresConfiguration(.invalidEndpointFormat))

        do {
            _ = try await provider.synthesize(SynthesisRequest(text: "Hello world"))
            XCTFail("Expected embedded URL credentials to be refused")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.stage, .synthesis)
            XCTAssertEqual(failure.code, .endpointUnreachable)
            XCTAssertEqual(failure.userAction, .configureEndpoint)
        } catch {
            XCTFail("Expected typed VoiceFailure, got \(error)")
        }
        XCTAssertEqual(calls.value, 0)
    }

    func testRejectsHTTPRedirects() async {
        let endpoint = URL(string: "http://127.0.0.1:8880/v1/audio/speech")!
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://evil.example/steal"]
                )!
                return (Data(), response)
            }
        )

        let readiness = await provider.probe()
        if case .ready = readiness {
            XCTFail("302 redirect must never report ready")
        }

        do {
            _ = try await provider.synthesize(SynthesisRequest(text: "Hello world"))
            XCTFail("HTTP 302 redirect must be refused")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.stage, .synthesis)
            XCTAssertEqual(failure.code, .endpointUnreachable)
            XCTAssertTrue(failure.redactedDetail?.contains("redirect") == true)
        } catch {
            XCTFail("Expected typed VoiceFailure, got \(error)")
        }
    }

    func testRejectsInvalidWAVHeadersAndMalformedPayloads() async {
        let endpoint = URL(string: "http://127.0.0.1:8880/v1/audio/speech")!
        let malformedPayloads: [Data] = [
            Data(),
            Data("not-a-wav-file".utf8),
            Data("RIFF\u{00}\u{00}\u{00}\u{00}AVI ".utf8) + Data(repeating: 0, count: 40),
            // Valid RIFF/WAVE header prefix but truncated before data chunk
            Data("RIFF$\u{00}\u{00}\u{00}WAVEfmt ".utf8) + Data(repeating: 0, count: 32)
        ]

        for payload in malformedPayloads {
            let provider = LocalNeuralTTSProvider(
                endpointURL: endpoint,
                safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
                transport: { request, _ in
                    let response = HTTPURLResponse(
                        url: request.url!,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "audio/wav"]
                    )!
                    return (payload, response)
                }
            )

            do {
                _ = try await provider.synthesize(SynthesisRequest(text: "Hello"))
                XCTFail("Malformed audio payload of \(payload.count) bytes must be rejected")
            } catch let failure as VoiceFailure {
                XCTAssertEqual(failure.stage, .synthesis)
                XCTAssertEqual(failure.code, .audioEncodingFailed)
            } catch {
                XCTFail("Expected typed VoiceFailure, got \(error)")
            }
        }
    }

    func testRejectsResponsesExceedingByteCeiling() async {
        let endpoint = URL(string: "http://127.0.0.1:8880/v1/audio/speech")!
        let ceiling = 1_024
        let oversizedPCM = Data(repeating: 0x01, count: 2_048)
        let oversizedWAV = WavTestData.createWavData(
            fromPCM: oversizedPCM,
            sampleRate: 24_000,
            channels: 1,
            bitsPerSample: 16
        )

        // 1. Transport enforces LocalEndpointSecurity.Violation.responseTooLarge
        let transportCappedProvider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            maximumResponseBytes: ceiling,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { _, limit in
                XCTAssertEqual(limit, ceiling)
                throw LocalEndpointSecurity.Violation.responseTooLarge
            }
        )

        do {
            _ = try await transportCappedProvider.synthesize(SynthesisRequest(text: "Oversized"))
            XCTFail("Expected responseTooLarge to fail")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.stage, .synthesis)
            XCTAssertEqual(failure.code, .audioEncodingFailed)
        } catch {
            XCTFail("Expected typed VoiceFailure, got \(error)")
        }

        // 2. Adapter-level ceiling check even if a custom transport returns oversized data
        let adapterCappedProvider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            maximumResponseBytes: ceiling,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "audio/wav"]
                )!
                return (oversizedWAV, response)
            }
        )

        do {
            _ = try await adapterCappedProvider.synthesize(SynthesisRequest(text: "Oversized"))
            XCTFail("Expected adapter byte ceiling to reject oversized WAV")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.stage, .synthesis)
            XCTAssertEqual(failure.code, .audioEncodingFailed)
        } catch {
            XCTFail("Expected typed VoiceFailure, got \(error)")
        }
    }

    func testEnforcesPerOperationTimeoutsAndResponseBudgets() async throws {
        let endpoint = URL(string: "http://127.0.0.1:8880/v1/audio/speech")!
        let recorded = TTSRecordedRequests()
        let validWAV = WavTestData.createWavData(
            fromPCM: Data(repeating: 0, count: 480),
            sampleRate: 24_000,
            channels: 1,
            bitsPerSample: 16
        )

        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            readinessTimeout: 1.5,
            catalogTimeout: 4.5,
            synthesisTimeout: 12.0,
            maximumResponseBytes: LocalEndpointSecurity.maximumSynthesisResponseBytes,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, limit in
                recorded.append((request, limit))
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                if request.url?.path.hasSuffix("/voices") == true {
                    return (Data("{\"voices\":[\"af_heart\"]}".utf8), response)
                }
                if request.httpMethod == "POST" {
                    return (validWAV, response)
                }
                return (Data("{}".utf8), response)
            }
        )

        let readiness = await provider.probe()
        XCTAssertTrue(readiness.isReady)

        let voices = await provider.availableVoices()
        XCTAssertEqual(voices.map(\.id), ["af_heart"])

        let audio = try await provider.synthesize(SynthesisRequest(
            text: "Hello from Kokoro",
            deadline: Date().addingTimeInterval(60.0)
        ))
        XCTAssertEqual(audio.sampleRate, 24_000)
        XCTAssertEqual(audio.channelCount, 1)
        XCTAssertEqual(audio.bitsPerSample, 16)
        XCTAssertEqual(audio.frameCount, 240)

        // Verify in-memory PCM buffer decoding (zero disk persistence)
        let pcmBuffer = try AVAudioSynthesisPlayer.makePCMBuffer(from: audio)
        XCTAssertEqual(Int(pcmBuffer.frameLength), 240)
        XCTAssertEqual(pcmBuffer.format.sampleRate, 24_000)

        let entries = recorded.all
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].request.timeoutInterval, 1.5, accuracy: 0.01)
        XCTAssertEqual(entries[0].limit, LocalEndpointSecurity.maximumReadinessResponseBytes)
        XCTAssertEqual(entries[1].request.timeoutInterval, 4.5, accuracy: 0.01)
        XCTAssertEqual(entries[1].limit, LocalEndpointSecurity.maximumModelCatalogResponseBytes)
        XCTAssertEqual(entries[2].request.timeoutInterval, 12.0, accuracy: 0.01)
        XCTAssertEqual(entries[2].limit, LocalEndpointSecurity.maximumSynthesisResponseBytes)
    }

    func testSynthesizeEnforcesSubSecondWallClockDeadlineAgainstHangingTransport() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let recorded = TTSRecordedRequests()
        let transportCancelled = TTSLockedInt()
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            synthesisTimeout: 30.0,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, limit in
                recorded.append((request, limit))
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch is CancellationError {
                    transportCancelled.increment()
                    throw CancellationError()
                }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (Data(), response)
            }
        )

        let started = ContinuousClock().now
        do {
            _ = try await provider.synthesize(SynthesisRequest(
                text: "Timeout test",
                deadline: Date().addingTimeInterval(0.08)
            ))
            XCTFail("Expected hanging synthesis transport to fail with .requestTimeout")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.stage, .synthesis)
            XCTAssertEqual(failure.code, .requestTimeout)
        } catch {
            XCTFail("Expected VoiceFailure(.requestTimeout), got \(error)")
        }

        let elapsed = ContinuousClock().now - started
        XCTAssertLessThan(
            elapsed,
            .milliseconds(900),
            "Sub-second deadline must not be rounded up to 1.0s"
        )
        XCTAssertEqual(transportCancelled.value, 1, "Deadline expiry must cancel the transport task")
        let entry = try XCTUnwrap(recorded.all.first)
        XCTAssertLessThan(
            entry.request.timeoutInterval,
            1.0,
            "Sub-second remaining budget must be preserved on URLRequest.timeoutInterval"
        )
    }

    func testSynthesizeRejectsExpiredDeadlineBeforeCallingTransport() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let calls = TTSLockedInt()
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { _, _ in
                calls.increment()
                throw URLError(.badServerResponse)
            }
        )

        do {
            _ = try await provider.synthesize(SynthesisRequest(
                text: "Expired request",
                deadline: Date().addingTimeInterval(-1.0)
            ))
            XCTFail("Expected expired deadline to throw VoiceFailure(.requestTimeout)")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.stage, .synthesis)
            XCTAssertEqual(failure.code, .requestTimeout)
        } catch {
            XCTFail("Expected VoiceFailure(.requestTimeout), got \(error)")
        }
        XCTAssertEqual(calls.value, 0)
    }

    func testSynthesizePreservesExplicitCancellationWithActiveDeadline() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let started = expectation(description: "Synthesis transport started")
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            synthesisTimeout: 30.0,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { _, _ in
                started.fulfill()
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw URLError(.badServerResponse)
            }
        )

        let sessionID = VoiceSessionID()
        let task = Task<SynthesizedAudio, Error> {
            try await provider.synthesize(SynthesisRequest(
                sessionID: sessionID,
                text: "Cancel explicitly",
                deadline: Date().addingTimeInterval(30.0)
            ))
        }

        await fulfillment(of: [started], timeout: 10)
        await provider.cancel(sessionID: sessionID)

        do {
            _ = try await task.value
            XCTFail("Expected cancelled synthesis to throw CancellationError")
        } catch is CancellationError {
            // Expected: explicit cancellation must not be rewritten as .requestTimeout.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testProbeAndAvailableVoicesEnforceWallClockDeadlines() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let cancellations = TTSLockedInt()
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            readinessTimeout: 0.5,
            catalogTimeout: 0.5,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch is CancellationError {
                    cancellations.increment()
                    throw CancellationError()
                }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (Data("{}".utf8), response)
            }
        )

        let readiness = await provider.probe()
        XCTAssertEqual(
            readiness,
            .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .requestTimeout)
        )

        let voices = await provider.availableVoices()
        XCTAssertTrue(voices.isEmpty)
        XCTAssertEqual(cancellations.value, 2)
    }
}

private final class TTSLockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

private final class TTSRecordedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(request: URLRequest, limit: Int)] = []

    var all: [(request: URLRequest, limit: Int)] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func append(_ entry: (request: URLRequest, limit: Int)) {
        lock.lock()
        items.append(entry)
        lock.unlock()
    }
}
