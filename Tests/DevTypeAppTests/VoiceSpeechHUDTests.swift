import XCTest
@preconcurrency import AVFAudio
@testable import DevTypeAppCore
@testable import ExpanderEngine

private final class AppTestPlaybackBackend: AudioPlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRunning = false
    private var _volume: Float = 1.0
    var teardownCount = 0

    let outputFormat: AVAudioFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    var isRunning: Bool { lock.withLock { _isRunning } }
    var outputVolume: Float {
        get { lock.withLock { _volume } }
        set { lock.withLock { _volume = newValue } }
    }

    func setOnConfigurationChange(_ handler: (@Sendable () -> Void)?) {}
    func start() throws { lock.withLock { _isRunning = true } }
    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completionHandler: @escaping @Sendable () -> Void) {
        // Keep buffer in flight so speaking state stays active until cancelled or stopped.
        _ = buffer
        _ = completionHandler
    }
    func play() {}
    func stopAndResetPlayer() {}
    func teardown() {
        lock.withLock {
            teardownCount += 1
            _isRunning = false
        }
    }
}

private final class AppTestSynthesizer: SpeechBufferSynthesizing, @unchecked Sendable {
    private let lock = NSLock()
    var synthesizeCalls = 0
    private var onBuffer: (@Sendable (AVAudioPCMBuffer, SessionGeneration) -> Void)?
    private var activeGen: SessionGeneration?

    func validateAndResolveVoice(for request: SpeechSynthesisRequest) throws -> (identifier: String, displayName: String) {
        return ("com.apple.voice.compact.en-US.Samantha", "Samantha")
    }

    func synthesize(
        request: SpeechSynthesisRequest,
        generation: SessionGeneration,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, SessionGeneration) -> Void,
        onComplete: @escaping @Sendable (SessionGeneration, SpeechSynthesisError?) -> Void
    ) throws {
        _ = onComplete
        lock.withLock {
            synthesizeCalls += 1
            self.onBuffer = onBuffer
            self.activeGen = generation
        }
    }

    func emitLoudBuffer() {
        let (callback, gen) = lock.withLock { (onBuffer, activeGen) }
        guard let callback, let gen else { return }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        buffer.frameLength = 512
        if let ch = buffer.floatChannelData {
            for c in 0..<2 {
                for i in 0..<512 {
                    ch[c][i] = 0.5
                }
            }
        }
        callback(buffer, gen)
    }

    func cancel(generation: SessionGeneration) {
        lock.withLock {
            if activeGen == generation {
                activeGen = nil
            }
        }
    }
}

@MainActor
final class VoiceSpeechHUDTests: XCTestCase {

    func testOutputRMSLevelsAnimateVoiceHUDPanelAndStopCleanlyOnCancel() async {
        let synth = AppTestSynthesizer()
        let backend = AppTestPlaybackBackend()
        let graph = AudioPlaybackGraph(
            throttleInterval: 0,
            fadeOutDuration: 0,
            startRetryDelays: [],
            backendFactory: { backend }
        )
        let coordinator = SpeechSynthesisCoordinator(
            synthesizer: synth,
            playbackGraph: graph,
            isSecureInputEnabled: { false }
        )
        let hud = VoiceHUDPanel()
        let controller = VoiceSpeechController(coordinator: coordinator, hud: hud)

        let result = await controller.speak(text: "Testing live waveform metering")
        if case .failure(let err) = result {
            XCTFail("Expected speech to start, got error: \(err)")
            return
        }

        // Emit a loud PCM buffer and let the async level callback reach MainActor.
        synth.emitLoudBuffer()
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(controller.isSpeaking)
        XCTAssertTrue(hud.isWaveAnimatingForTesting, "FluidWaveVisualizerView must animate while speaking")
        XCTAssertGreaterThan(hud.currentAudioLevelForTesting, 0.0, "Output RMS level must drive VoiceHUDPanel waveform")

        // User cancels playback -> level resets to 0 and HUD stops animating cleanly.
        controller.cancelSpeaking()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertEqual(hud.currentAudioLevelForTesting, 0.0, accuracy: 0.0001)
        XCTAssertFalse(hud.isWaveAnimatingForTesting)
    }

    func testStopForDictationResetsHUDLevelAndTearsDownPlaybackGraph() async {
        let synth = AppTestSynthesizer()
        let backend = AppTestPlaybackBackend()
        let graph = AudioPlaybackGraph(
            throttleInterval: 0,
            fadeOutDuration: 0,
            startRetryDelays: [],
            backendFactory: { backend }
        )
        let coordinator = SpeechSynthesisCoordinator(
            synthesizer: synth,
            playbackGraph: graph,
            isSecureInputEnabled: { false }
        )
        let hud = VoiceHUDPanel()
        let controller = VoiceSpeechController(coordinator: coordinator, hud: hud)

        _ = await controller.speak(text: "Interruptible speech")
        synth.emitLoudBuffer()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertGreaterThan(hud.currentAudioLevelForTesting, 0.0)

        controller.stopForDictation()
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertEqual(hud.currentAudioLevelForTesting, 0.0, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(backend.teardownCount, 1)
    }

    func testVoiceSpeechControllerRefusesSecretsFailClosedWithoutShowingHUD() async {
        let synth = AppTestSynthesizer()
        let backend = AppTestPlaybackBackend()
        let graph = AudioPlaybackGraph(
            fadeOutDuration: 0,
            startRetryDelays: [],
            backendFactory: { backend }
        )
        let coordinator = SpeechSynthesisCoordinator(
            synthesizer: synth,
            playbackGraph: graph,
            isSecureInputEnabled: { false }
        )
        let hud = VoiceHUDPanel()
        let controller = VoiceSpeechController(coordinator: coordinator, hud: hud)

        let secretResult = await controller.speak(secret: SecretModel(title: "DB Token"))
        XCTAssertEqual(secretResult, .failure(.secretRefused))

        let secretSnippet = SnippetModel(
            title: "SSH Passphrase",
            triggerKeyword: ";ssh",
            replacementText: "",
            isSecret: true
        )
        let snippetResult = await controller.speak(snippet: secretSnippet)
        XCTAssertEqual(snippetResult, .failure(.secretRefused))

        XCTAssertEqual(synth.synthesizeCalls, 0)
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(hud.isWaveAnimatingForTesting)
    }
}
