import AVFoundation
import CoreAudio
import Foundation
import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine

final class VoiceProcessingCaptureTests: XCTestCase {
    // MARK: - Voice feedback cues

    func testSynthesizedCuesProduceBoundedClickFreePCMBuffers() throws {
        let expectedFormat = try XCTUnwrap(VoiceFeedbackCue.makeCueFormat())
        for cue in [VoiceFeedbackCue.start, .finish] {
            let buffer = try XCTUnwrap(cue.makePCMBuffer(), "cue \(cue.rawValue) failed to synthesize")
            XCTAssertEqual(buffer.format.sampleRate, expectedFormat.sampleRate)
            XCTAssertEqual(buffer.format.channelCount, 1)
            XCTAssertEqual(buffer.format.commonFormat, .pcmFormatFloat32)
            XCTAssertGreaterThan(buffer.frameLength, 0)

            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            let count = Int(buffer.frameLength)
            var peak: Float = 0
            for index in 0..<count {
                let sample = samples[index]
                XCTAssertTrue(sample.isFinite, "cue \(cue.rawValue) produced non-finite sample")
                peak = max(peak, abs(sample))
            }
            XCTAssertGreaterThan(peak, 0.05, "cue \(cue.rawValue) must be audible")
            XCTAssertLessThanOrEqual(peak, 1.0, "cue \(cue.rawValue) must not clip")
            XCTAssertLessThan(abs(samples[0]), 0.01, "cue \(cue.rawValue) must fade in smoothly")
            XCTAssertLessThan(abs(samples[count - 1]), 0.01, "cue \(cue.rawValue) must fade out smoothly")
        }
    }

    // MARK: - Core Audio HAL dual-route monitor

    func testHALRouteMonitorReportsInputAndOutputChangesUntilInvalidated() {
        let recorder = RouteChangeRecorder()
        let monitor = HALAudioRouteMonitor(
            onChange: { recorder.append($0) },
            registerSystemListeners: false
        )

        monitor.handlePropertyChange(selector: kAudioHardwarePropertyDefaultInputDevice)
        monitor.handlePropertyChange(selector: kAudioHardwarePropertyDefaultOutputDevice)
        monitor.handlePropertyChange(selector: kAudioDevicePropertyTransportType)
        XCTAssertEqual(recorder.values, [.input, .output])

        monitor.invalidate()
        monitor.invalidate()

        monitor.handlePropertyChange(selector: kAudioHardwarePropertyDefaultInputDevice)
        monitor.handlePropertyChange(selector: kAudioHardwarePropertyDefaultOutputDevice)
        XCTAssertEqual(recorder.values, [.input, .output])
    }

    // MARK: - Voice Processing IO engine configuration fallback

    func testConfigureEngineFallsBackToStandardEngineWhenVoiceProcessingThrows() {
        enum StubError: Error { case unsupportedHardware }

        let configured = AVAudioEngineCaptureInput.configureEngine(
            enableVoiceProcessing: true,
            voiceProcessingEnabler: { _ in throw StubError.unsupportedHardware }
        )
        XCTAssertFalse(
            configured.isVoiceProcessingEnabled,
            "a throwing setVoiceProcessingEnabled(true) must fall back to standard capture"
        )
        configured.engine.stop()
        configured.engine.reset()
    }

    func testConfigureEngineReportsVoiceProcessingEnabledWhenSupported() {
        let configured = AVAudioEngineCaptureInput.configureEngine(
            enableVoiceProcessing: true,
            voiceProcessingEnabler: { _ in }
        )
        XCTAssertTrue(configured.isVoiceProcessingEnabled)
        configured.engine.stop()
        configured.engine.reset()
    }

    func testConfigureEngineRespectsDisabledFlag() {
        let called = Flag()
        let configured = AVAudioEngineCaptureInput.configureEngine(
            enableVoiceProcessing: false,
            voiceProcessingEnabler: { _ in called.set() }
        )
        XCTAssertFalse(called.value)
        XCTAssertFalse(configured.isVoiceProcessingEnabled)
        configured.engine.stop()
        configured.engine.reset()
    }

    // MARK: - DurableVoiceCapture VPIO fallback, format conversion, cues, and route recovery

    func testOpenSegmentFallsBackToStandardCaptureWhenVoiceProcessingStartFails() async throws {
        let directory = try makeDirectory(named: "vpio-fallback")
        defer { try? FileManager.default.removeItem(at: directory) }

        let vpioFailing = try FakeCaptureInput(isVoiceProcessingEnabled: true)
        vpioFailing.failStart = true
        let standardFallback = try FakeCaptureInput(isVoiceProcessingEnabled: false)

        let capture = DurableVoiceCapture(
            makeInput: { vpioFailing },
            makeFallbackInput: { standardFallback },
            hasInputDevice: { true }
        )

        try await capture.startCapture(sessionDirectory: directory)
        XCTAssertEqual(vpioFailing.stopCount, 1)
        XCTAssertTrue(standardFallback.wasStarted)

        try standardFallback.deliver(chunks: 4)
        let artifact = try await capture.stopCapture()
        XCTAssertEqual(artifact.frameCount, 4 * 1600)
        XCTAssertEqual(artifact.gapCount, 0)
    }

    func testVoiceProcessingFormatVariationsConvertWithZeroRejectedFrames() async throws {
        let formats: [(Double, AVAudioChannelCount)] = [
            (24_000, 1),
            (44_100, 2),
            (48_000, 2),
            (16_000, 1),
        ]

        for (sampleRate, channels) in formats {
            let directory = try makeDirectory(named: "vpio-fmt-\(Int(sampleRate))-\(channels)")
            defer { try? FileManager.default.removeItem(at: directory) }

            let format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: channels,
                interleaved: false
            ))
            let input = try FakeCaptureInput(format: format, isVoiceProcessingEnabled: true)
            let capture = DurableVoiceCapture(
                makeInput: { input },
                makeFallbackInput: { try FakeCaptureInput(isVoiceProcessingEnabled: false) },
                hasInputDevice: { true }
            )

            try await capture.startCapture(sessionDirectory: directory)
            try input.deliver(chunks: 3)
            let artifact = try await capture.stopCapture()
            XCTAssertEqual(artifact.sampleRate, 16_000)
            XCTAssertEqual(artifact.channelCount, 1)
            XCTAssertGreaterThan(artifact.frameCount, 0)
            XCTAssertEqual(artifact.gapCount, 0)
        }
    }

    func testRouteSwitchWithFormatChangeDrainsCuesAndRebuildsCleanly() async throws {
        let directory = try makeDirectory(named: "vpio-route-switch")
        defer { try? FileManager.default.removeItem(at: directory) }

        let speakerFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let headphoneFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        ))
        let first = try FakeCaptureInput(format: speakerFormat, isVoiceProcessingEnabled: true)
        let second = try FakeCaptureInput(format: headphoneFormat, isVoiceProcessingEnabled: true)
        let queue = InputSequence([first, second])

        let capture = DurableVoiceCapture(
            makeInput: { try queue.next() },
            makeFallbackInput: { try FakeCaptureInput(isVoiceProcessingEnabled: false) },
            hasInputDevice: { true }
        )

        try await capture.startCapture(sessionDirectory: directory)
        await capture.playFeedbackCue(.start)
        XCTAssertEqual(first.playedCues, [.start])
        try first.deliver(chunks: 3)

        // Simulate HAL output route change mid-session.
        first.simulateDeviceChange()
        let deadline = Date().addingTimeInterval(3)
        while !second.wasStarted, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(second.wasStarted, "route change must rebuild with the new hardware format")
        XCTAssertEqual(first.drainCueTimeouts, [0], "rebuild must immediately drain pending cues on the old segment")
        XCTAssertEqual(first.stopCount, 1)

        try second.deliver(chunks: 3)
        await capture.playFeedbackCue(.finish)
        XCTAssertEqual(second.playedCues, [.finish])

        let artifact = try await capture.stopCapture()
        XCTAssertEqual(second.drainCueTimeouts.count, 1)
        XCTAssertGreaterThan(second.drainCueTimeouts[0], 0, "normal stop must allow the finish cue to drain")
        XCTAssertGreaterThan(artifact.frameCount, 0)
    }

    // MARK: - Source contracts

    func testVoiceDictationControllerDoesNotCallNSSoundBeep() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/VoiceDictationController.swift")
        XCTAssertFalse(
            source.contains("NSSound.beep()"),
            "VoiceDictationController must render feedback cues through DurableVoiceCapture instead of NSSound.beep()"
        )
        XCTAssertTrue(source.contains("playFeedbackCue(.start)"))
        XCTAssertTrue(source.contains("playFeedbackCue(.finish)"))
    }

    func testCaptureInputEnablesVoiceProcessingBeforeReadingOutputFormat() throws {
        let source = try SourceTree.text("Sources/ExpanderEngine/Voice/Audio/CaptureInput.swift")
        let enableRange = try XCTUnwrap(
            source.range(of: "setVoiceProcessingEnabled(true)"),
            "AVAudioEngineCaptureInput must enable Voice Processing IO"
        )
        let formatRange = try XCTUnwrap(
            source.range(of: "engine.inputNode.outputFormat(forBus: 0)"),
            "AVAudioEngineCaptureInput must read post-enable outputFormat(forBus: 0)"
        )
        XCTAssertLessThan(
            enableRange.lowerBound,
            formatRange.lowerBound,
            "Voice Processing IO must be configured before reading inputNode.outputFormat(forBus: 0)"
        )
        XCTAssertTrue(source.contains("AVAudioPlayerNode"))
        XCTAssertTrue(source.contains("engine.mainMixerNode"))
    }

    // MARK: - Helpers

    private func makeDirectory(named prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private final class RouteChangeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [AudioRouteChange] = []
        func append(_ change: AudioRouteChange) { lock.withLock { storage.append(change) } }
        var values: [AudioRouteChange] { lock.withLock { storage } }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var state = false
        func set() { lock.withLock { state = true } }
        var value: Bool { lock.withLock { state } }
    }

    private final class InputSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: [FakeCaptureInput]
        init(_ inputs: [FakeCaptureInput]) { remaining = inputs }
        func next() throws -> any CaptureInput {
            try lock.withLock {
                guard !remaining.isEmpty else {
                    throw VoiceFailure(stage: .audioCapture, code: .noMicrophone, redactedDetail: "sequence exhausted")
                }
                return remaining.removeFirst()
            }
        }
    }
}
