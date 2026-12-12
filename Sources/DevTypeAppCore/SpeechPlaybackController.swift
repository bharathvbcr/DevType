import AVFoundation
import ExpanderEngine
import Foundation

/// Minimal playback interface connecting speech trigger surfaces (global hotkey, Command Palette,
/// Snippet Editor audition) to a speech synthesizer without coupling them to engine internals.
protocol SpeechPlaybackControlling: AnyObject {
    var isSpeaking: Bool { get }
    func speak(_ text: String)
    func stop()
    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID
    func removeStateObserver(_ token: UUID)
}

/// Default AppKit speech playback controller backed by `AVSpeechSynthesizer`.
final class SpeechPlaybackController: NSObject, SpeechPlaybackControlling, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    static let shared = SpeechPlaybackController()

    private let synthesizer: AVSpeechSynthesizer
    private let hudProvider: @MainActor () -> VoiceHUDPanel?
    private let voiceResolver: (String?) -> AVSpeechSynthesisVoice?
    private let preferencesProvider: () -> SpeechOutputConfiguration
    private let speakUtteranceAction: ((AVSpeechUtterance) -> Void)?
    private let stopSynthesizerAction: (() -> Void)?

    private var stateObservers: [UUID: (Bool) -> Void] = [:]
    private var activeUtteranceID: ObjectIdentifier?
    private var activeText = ""
    private var activeVoiceName = ""
    private(set) var isSpeaking = false

    override convenience init() {
        self.init(
            hudProvider: { VoiceHUDPanel.shared },
            voiceResolver: { SpeechPlaybackController.resolveVoice(for: $0) },
            preferencesProvider: {
                SpeechOutputConfiguration(
                    voiceIdentifier: VoicePreferences.speechVoiceIdentifier,
                    rate: VoicePreferences.speechRate,
                    pitch: VoicePreferences.speechPitch,
                    volume: VoicePreferences.speechVolume
                )
            }
        )
    }

    init(
        synthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer(),
        hudProvider: @escaping @MainActor () -> VoiceHUDPanel? = { VoiceHUDPanel.shared },
        voiceResolver: @escaping (String?) -> AVSpeechSynthesisVoice? = {
            SpeechPlaybackController.resolveVoice(for: $0)
        },
        preferencesProvider: @escaping () -> SpeechOutputConfiguration = {
            SpeechOutputConfiguration(
                voiceIdentifier: VoicePreferences.speechVoiceIdentifier,
                rate: VoicePreferences.speechRate,
                pitch: VoicePreferences.speechPitch,
                volume: VoicePreferences.speechVolume
            )
        },
        speakUtteranceAction: ((AVSpeechUtterance) -> Void)? = nil,
        stopSynthesizerAction: (() -> Void)? = nil
    ) {
        self.synthesizer = synthesizer
        self.hudProvider = hudProvider
        self.voiceResolver = voiceResolver
        self.preferencesProvider = preferencesProvider
        self.speakUtteranceAction = speakUtteranceAction
        self.stopSynthesizerAction = stopSynthesizerAction
        super.init()
        self.synthesizer.delegate = self
    }

    deinit {
        synthesizer.delegate = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dispatchToMain { [weak self] in
            self?.startSpeakingOnMain(trimmed)
        }
    }

    func stop() {
        dispatchToMain { [weak self] in
            self?.stopSpeakingOnMain()
        }
    }

    /// Awaits full stop of active speech playback on the main thread before dictation opens the microphone.
    func stopForDictationHandoff() async {
        await MainActor.run {
            stopSpeakingOnMain()
        }
    }

    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID {
        let token = UUID()
        stateObservers[token] = observer
        return token
    }

    func removeStateObserver(_ token: UUID) {
        stateObservers.removeValue(forKey: token)
    }

    /// Resolves the preferred `AVSpeechSynthesisVoice` identifier, falling back to the user's
    /// preferred language, current speech language, or first available system voice if unavailable.
    static func resolveVoice(
        for identifier: String?,
        availableVoices: [AVSpeechSynthesisVoice] = AVSpeechSynthesisVoice.speechVoices()
    ) -> AVSpeechSynthesisVoice? {
        if let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            if let exact = availableVoices.first(where: { $0.identifier == raw }) {
                return exact
            }
            if let direct = AVSpeechSynthesisVoice(identifier: raw) {
                return direct
            }
        }
        let preferredLanguages = Locale.preferredLanguages + [AVSpeechSynthesisVoice.currentLanguageCode()]
        for language in preferredLanguages {
            if let match = availableVoices.first(where: {
                $0.language.caseInsensitiveCompare(language) == .orderedSame
            }) {
                return match
            }
            if let voice = AVSpeechSynthesisVoice(language: language) {
                return voice
            }
        }
        return availableVoices.first
    }

    func makeUtterance(for text: String) -> (utterance: AVSpeechUtterance, voiceName: String) {
        let configuration = preferencesProvider()
        let voice = voiceResolver(configuration.voiceIdentifier)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = VoicePreferences.clampSpeechRate(configuration.rate)
        utterance.pitchMultiplier = VoicePreferences.clampSpeechPitch(configuration.pitch)
        utterance.volume = VoicePreferences.clampSpeechVolume(configuration.volume)
        let voiceName = voice?.name ?? LocalizationManager.shared.s("prefs.voice.speech.voice.systemDefault")
        return (utterance, voiceName)
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        dispatchToMain { [weak self] in
            self?.handleUtteranceStartedOnMain(utterance)
        }
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        dispatchToMain { [weak self] in
            self?.handleUtteranceProgressOnMain(utterance, characterRange: characterRange)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        dispatchToMain { [weak self] in
            self?.handleUtteranceEndedOnMain(utterance)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        dispatchToMain { [weak self] in
            self?.handleUtteranceEndedOnMain(utterance)
        }
    }

    // MARK: - Main-thread helpers

    private func dispatchToMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func startSpeakingOnMain(_ text: String) {
        let wasActive = isSpeaking || activeUtteranceID != nil || synthesizer.isSpeaking || synthesizer.isPaused
        let (utterance, voiceName) = makeUtterance(for: text)
        activeUtteranceID = ObjectIdentifier(utterance)
        activeText = text
        activeVoiceName = voiceName

        if wasActive {
            if let stopSynthesizerAction {
                stopSynthesizerAction()
            } else {
                synthesizer.stopSpeaking(at: .immediate)
            }
        }

        if let speakUtteranceAction {
            speakUtteranceAction(utterance)
        } else {
            synthesizer.speak(utterance)
        }

        setSpeaking(true)
        let initialProgress = SpeechSynthesisProgress(
            utf16Location: 0,
            utf16Length: 0,
            totalUTF16Length: text.utf16.count
        )
        updateHUDSpeakingOnMain(text: text, progress: initialProgress, voiceName: voiceName)
    }

    private func stopSpeakingOnMain() {
        let wasActive = isSpeaking || activeUtteranceID != nil
        let synthesizerActive = synthesizer.isSpeaking || synthesizer.isPaused
        activeUtteranceID = nil
        activeText = ""
        activeVoiceName = ""
        if wasActive || synthesizerActive {
            if let stopSynthesizerAction {
                stopSynthesizerAction()
            } else {
                synthesizer.stopSpeaking(at: .immediate)
            }
        }
        setSpeaking(false)
        if wasActive {
            hideHUDOnMain()
        }
    }

    private func handleUtteranceStartedOnMain(_ utterance: AVSpeechUtterance) {
        guard activeUtteranceID == ObjectIdentifier(utterance) else { return }
        setSpeaking(true)
    }

    private func handleUtteranceProgressOnMain(
        _ utterance: AVSpeechUtterance,
        characterRange: NSRange
    ) {
        guard activeUtteranceID == ObjectIdentifier(utterance) else { return }
        let progress = SpeechSynthesisProgress(
            utf16Location: characterRange.location,
            utf16Length: characterRange.length,
            totalUTF16Length: activeText.utf16.count
        )
        updateHUDSpeakingOnMain(text: activeText, progress: progress, voiceName: activeVoiceName)
    }

    private func handleUtteranceEndedOnMain(_ utterance: AVSpeechUtterance) {
        guard activeUtteranceID == ObjectIdentifier(utterance) else { return }
        activeUtteranceID = nil
        activeText = ""
        activeVoiceName = ""
        setSpeaking(false)
        hideHUDOnMain()
    }

    private func updateHUDSpeakingOnMain(
        text: String,
        progress: SpeechSynthesisProgress,
        voiceName: String
    ) {
        MainActor.assumeIsolated {
            guard let hud = hudProvider() else { return }
            hud.onStopSpeaking = { [weak self] in
                self?.stop()
            }
            hud.updateState(.speaking(
                text: text,
                progress: progress,
                isPaused: false,
                voiceName: voiceName
            ))
        }
    }

    private func hideHUDOnMain() {
        MainActor.assumeIsolated {
            hudProvider()?.hide()
        }
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        let observers = Array(stateObservers.values)
        for observer in observers {
            observer(speaking)
        }
    }
}
