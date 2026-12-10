import AppKit
import ExpanderEngine

/// App-layer controller bridging `SpeechSynthesisCoordinator` and `VoiceHUDPanel`.
///
/// Streams throttled output RMS levels to `FluidWaveVisualizerView` while speaking,
/// enforces fail-closed secret refusal before any decryption or biometric gate runs,
/// and stops cleanly when the user cancels or dictation begins.
@MainActor
public final class VoiceSpeechController {
    public static let shared = VoiceSpeechController()

    private let coordinator: SpeechSynthesisCoordinator
    private let hud: VoiceHUDPanel
    private var callbacksInstalled = false
    private var activeSpeechGeneration: SessionGeneration?

    public convenience init() {
        self.init(coordinator: .shared, hud: .shared)
    }

    init(coordinator: SpeechSynthesisCoordinator, hud: VoiceHUDPanel) {
        self.coordinator = coordinator
        self.hud = hud
    }

    /// Whether this controller is currently driving the HUD for speech playback.
    public var isSpeaking: Bool {
        activeSpeechGeneration != nil
    }

    /// Always refuses secrets fail-closed without touching `SecretStore` or `BiometricGate`.
    @discardableResult
    public func speak(secret: SecretModel) async -> Result<SessionGeneration, SpeechSynthesisError> {
        do {
            let gen = try await coordinator.speak(secret: secret)
            return .success(gen)
        } catch let error as SpeechSynthesisError {
            return .failure(error)
        } catch {
            return .failure(.secretRefused)
        }
    }

    /// Reads a non-secret snippet aloud with live HUD waveform feedback.
    /// Refuses `snippet.isSecret == true` fail-closed before synthesis starts.
    @discardableResult
    public func speak(snippet: SnippetModel) async -> Result<SessionGeneration, SpeechSynthesisError> {
        await installCallbacksIfNeeded()
        do {
            let generation = try await coordinator.speak(snippet: snippet)
            activeSpeechGeneration = generation
            return .success(generation)
        } catch let error as SpeechSynthesisError {
            return .failure(error)
        } catch {
            return .failure(.playbackEngineFailed(error.localizedDescription))
        }
    }

    /// Reads arbitrary plain text aloud with live HUD waveform feedback.
    @discardableResult
    public func speak(
        text: String,
        voiceIdentifier: String? = VoicePreferences.ttsVoiceIdentifier,
        rate: Float = VoicePreferences.ttsRate,
        pitch: Float = VoicePreferences.ttsPitch,
        volume: Float = VoicePreferences.ttsVolume
    ) async -> Result<SessionGeneration, SpeechSynthesisError> {
        await installCallbacksIfNeeded()
        do {
            let generation = try await coordinator.speak(
                text: text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitch: pitch,
                volume: volume
            )
            activeSpeechGeneration = generation
            return .success(generation)
        } catch let error as SpeechSynthesisError {
            return .failure(error)
        } catch {
            return .failure(.playbackEngineFailed(error.localizedDescription))
        }
    }

    /// Cancels active speech playback (ramping gain down cleanly) and hides the HUD if it
    /// was displaying speech.
    public func cancelSpeaking() {
        let wasSpeaking = activeSpeechGeneration != nil
        activeSpeechGeneration = nil
        if wasSpeaking {
            hud.updateAudioLevel(0)
            hud.hide()
        }
        Task { [coordinator] in
            await coordinator.stop()
        }
    }

    /// Stops speech playback and releases the output graph immediately when dictation starts.
    /// Does not hide the HUD because dictation is taking over the HUD surface.
    public func stopForDictation() {
        activeSpeechGeneration = nil
        hud.updateAudioLevel(0)
        Task { [coordinator] in
            await coordinator.stopForDictation()
        }
    }

    // MARK: - Coordinator Callback Wiring

    private func installCallbacksIfNeeded() async {
        guard !callbacksInstalled else { return }
        callbacksInstalled = true

        await coordinator.setOnPhaseChange { [weak self] phase in
            Task { @MainActor [weak self] in
                self?.handlePhaseChange(phase)
            }
        }

        await coordinator.setOnAudioLevel { [weak self] level in
            Task { @MainActor [weak self] in
                self?.handleAudioLevel(level)
            }
        }

        await coordinator.setOnError { [weak self] error in
            Task { @MainActor [weak self] in
                self?.handleError(error)
            }
        }
    }

    private func handlePhaseChange(_ phase: SpeechSynthesisPhase) {
        switch phase {
        case .speaking(let generation, let text, let voiceName):
            activeSpeechGeneration = generation
            hud.updateState(.speaking(text: text, voiceName: voiceName))

        case .stopping(let generation):
            guard activeSpeechGeneration == generation else { return }
            hud.updateAudioLevel(0)

        case .idle:
            if activeSpeechGeneration != nil {
                activeSpeechGeneration = nil
                hud.updateAudioLevel(0)
                hud.hide()
            }
        }
    }

    private func handleAudioLevel(_ level: Float) {
        guard activeSpeechGeneration != nil || level == 0 else { return }
        hud.updateAudioLevel(level)
    }

    private func handleError(_ error: SpeechSynthesisError) {
        _ = error
        if activeSpeechGeneration != nil {
            activeSpeechGeneration = nil
            hud.updateAudioLevel(0)
            hud.hide()
        }
    }
}
