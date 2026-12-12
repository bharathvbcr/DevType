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

/// Default AppKit speech playback controller backed by `AVSpeechOutputService` with fail-closed
/// `SpeechSynthesisAdmissionGate` and on-device voice filter enforcement.
final class SpeechPlaybackController: SpeechPlaybackControlling, @unchecked Sendable {
    static let shared = SpeechPlaybackController()

    private let synthesizer: SpeechSynthesizing
    private let admissionGate: SpeechSynthesisAdmissionGate
    private let isSpeechSynthesisEnabled: () -> Bool
    private let configurationProvider: () -> SpeechOutputConfiguration
    private let refusalNotifier: (SpeechSynthesisFailure) -> Void
    private var stateObservers: [UUID: (Bool) -> Void] = [:]
    private(set) var isSpeaking = false

    init(
        synthesizer: SpeechSynthesizing = AVSpeechOutputService(),
        admissionGate: SpeechSynthesisAdmissionGate = .live(),
        isSpeechSynthesisEnabled: @escaping () -> Bool = { VoicePreferences.isSpeechSynthesisEnabled },
        configurationProvider: @escaping () -> SpeechOutputConfiguration = { .current },
        refusalNotifier: @escaping (SpeechSynthesisFailure) -> Void = { failure in
            ToastPanel.show(
                LocalizationManager.shared.s(failure.localizationKey),
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
        }
    ) {
        self.synthesizer = synthesizer
        self.admissionGate = admissionGate
        self.isSpeechSynthesisEnabled = isSpeechSynthesisEnabled
        self.configurationProvider = configurationProvider
        self.refusalNotifier = refusalNotifier
        self.synthesizer.onSpeakingStateChanged = { [weak self] speaking in
            self?.handleSynthesizerStateChanged(speaking)
        }
    }

    deinit {
        synthesizer.onSpeakingStateChanged = nil
    }

    func speak(_ text: String) {
        if Thread.isMainThread {
            startSpeakingOnMain(text)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.startSpeakingOnMain(text)
            }
        }
    }

    func stop() {
        if Thread.isMainThread {
            stopSpeakingOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stopSpeakingOnMain()
            }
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

    // MARK: - Main-thread helpers

    private func handleSynthesizerStateChanged(_ speaking: Bool) {
        if Thread.isMainThread {
            setSpeaking(speaking)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.setSpeaking(speaking)
            }
        }
    }

    private func startSpeakingOnMain(_ text: String) {
        guard isSpeechSynthesisEnabled() else {
            refusePlaybackOnMain(.disabled)
            return
        }

        let validatedText: String
        switch admissionGate.validate(text: text) {
        case .success(let admitted):
            validatedText = admitted
        case .failure(.emptyText):
            resetSpeakingStateOnMain(notifyAlways: true)
            return
        case .failure(let failure):
            refusePlaybackOnMain(failure)
            return
        }

        let started = synthesizer.speak(validatedText, configuration: configurationProvider())
        if started {
            setSpeaking(true)
        } else {
            refusePlaybackOnMain(.voiceNotPermitted)
        }
    }

    private func stopSpeakingOnMain() {
        synthesizer.stop()
        setSpeaking(false)
    }

    private func refusePlaybackOnMain(_ failure: SpeechSynthesisFailure) {
        resetSpeakingStateOnMain(notifyAlways: true)
        refusalNotifier(failure)
    }

    private func resetSpeakingStateOnMain(notifyAlways: Bool) {
        if synthesizer.isSpeaking || isSpeaking {
            synthesizer.stop()
        }
        let changed = isSpeaking
        isSpeaking = false
        if changed || notifyAlways {
            notifyObservers(false)
        }
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        notifyObservers(speaking)
    }

    private func notifyObservers(_ speaking: Bool) {
        for observer in stateObservers.values {
            observer(speaking)
        }
    }
}
