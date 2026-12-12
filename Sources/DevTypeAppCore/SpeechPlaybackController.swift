import AppKit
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

/// Internal seam over `NSSpeechSynthesizer` so unit tests verify arbitration, preemption, and
/// route-change recovery deterministically without invoking AppKit audio hardware.
protocol SpeechPlaybackSynthesizing: AnyObject {
    var isSpeaking: Bool { get }
    var onDidFinish: ((Bool) -> Void)? { get set }
    func startSpeaking(_ text: String) -> Bool
    func stopSpeaking()
}

private final class LiveNSSpeechSynthesizerAdapter: NSObject, SpeechPlaybackSynthesizing, NSSpeechSynthesizerDelegate {
    private let synthesizer = NSSpeechSynthesizer()
    var onDidFinish: ((Bool) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool {
        synthesizer.isSpeaking
    }

    func startSpeaking(_ text: String) -> Bool {
        synthesizer.startSpeaking(text)
    }

    func stopSpeaking() {
        synthesizer.stopSpeaking()
    }

    func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        onDidFinish?(finishedSpeaking)
    }
}

/// Default AppKit speech playback controller backed by `NSSpeechSynthesizer`.
final class SpeechPlaybackController: NSObject, SpeechPlaybackControlling, @unchecked Sendable {
    static let shared = SpeechPlaybackController()

    private let synthesizer: SpeechPlaybackSynthesizing
    private let audioArbitrator: VoiceAudioArbitrator
    private var stateObservers: [UUID: (Bool) -> Void] = [:]
    private(set) var isSpeaking = false

    /// Monotonic token incremented on every `speak` / `stop` / preemption on the main thread
    /// so in-flight asynchronous lease acquisitions cannot leak or release the wrong lease.
    private var playbackToken: UInt64 = 0
    private var activeText: String?
    private var activeLease: VoiceAudioArbitrator.OutputLease?
    private var leaseAcquisitionTask: Task<Void, Never>?
    private var isRestartingForRouteChange = false

    convenience override init() {
        self.init(
            synthesizer: LiveNSSpeechSynthesizerAdapter(),
            audioArbitrator: .shared
        )
    }

    init(
        synthesizer: SpeechPlaybackSynthesizing,
        audioArbitrator: VoiceAudioArbitrator = .shared
    ) {
        self.synthesizer = synthesizer
        self.audioArbitrator = audioArbitrator
        super.init()
        self.synthesizer.onDidFinish = { [weak self] finishedSpeaking in
            self?.handleSynthesizerDidFinish(finishedSpeaking)
        }
    }

    deinit {
        leaseAcquisitionTask?.cancel()
        synthesizer.onDidFinish = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking()
        }
        if let lease = activeLease {
            let arbitrator = audioArbitrator
            Task {
                await arbitrator.releaseOutputLease(lease)
            }
        }
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if Thread.isMainThread {
            startSpeakingOnMain(trimmed)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.startSpeakingOnMain(trimmed)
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

    // MARK: - Synthesizer Callback

    private func handleSynthesizerDidFinish(_ finishedSpeaking: Bool) {
        _ = finishedSpeaking
        if Thread.isMainThread {
            completeSynthesizerOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.completeSynthesizerOnMain()
            }
        }
    }

    // MARK: - Main-thread helpers

    private func advancePlaybackToken() -> UInt64 {
        playbackToken &+= 1
        if playbackToken == 0 {
            playbackToken = 1
        }
        return playbackToken
    }

    private func startSpeakingOnMain(_ text: String) {
        let token = advancePlaybackToken()
        leaseAcquisitionTask?.cancel()
        leaseAcquisitionTask = nil
        isRestartingForRouteChange = false

        if synthesizer.isSpeaking {
            isRestartingForRouteChange = true
            synthesizer.stopSpeaking()
            isRestartingForRouteChange = false
        }

        activeText = text

        if activeLease != nil {
            let started = synthesizer.startSpeaking(text)
            setSpeaking(started)
            if !started {
                activeText = nil
                releaseLeaseAsyncOnMain()
            }
            return
        }

        setSpeaking(true)
        let arbitrator = audioArbitrator
        leaseAcquisitionTask = Task { [weak self] in
            do {
                let lease = try await arbitrator.acquireOutputLease(
                    label: "speechPlaybackController",
                    onPreempt: { [weak self] in
                        await self?.handlePreemption()
                    },
                    onOutputRouteChange: { [weak self] route in
                        await self?.handleOutputRouteChange(route)
                    }
                )
                await MainActor.run { [weak self] in
                    self?.completeLeaseAcquisitionOnMain(lease, for: token, text: text)
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.handleLeaseAcquisitionCancelledOnMain(for: token)
                }
            }
        }
    }

    private func completeLeaseAcquisitionOnMain(
        _ lease: VoiceAudioArbitrator.OutputLease,
        for token: UInt64,
        text: String
    ) {
        guard token == playbackToken else {
            let arbitrator = audioArbitrator
            Task {
                await arbitrator.releaseOutputLease(lease)
            }
            return
        }

        leaseAcquisitionTask = nil
        activeLease = lease

        let started = synthesizer.startSpeaking(text)
        setSpeaking(started)
        if !started {
            activeText = nil
            releaseLeaseAsyncOnMain()
        }
    }

    private func handleLeaseAcquisitionCancelledOnMain(for token: UInt64) {
        guard token == playbackToken else { return }
        leaseAcquisitionTask = nil
        activeText = nil
        setSpeaking(false)
    }

    private func stopSpeakingOnMain() {
        _ = advancePlaybackToken()
        leaseAcquisitionTask?.cancel()
        leaseAcquisitionTask = nil
        activeText = nil
        isRestartingForRouteChange = false
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking()
        }
        setSpeaking(false)
        releaseLeaseAsyncOnMain()
    }

    private func completeSynthesizerOnMain() {
        guard !isRestartingForRouteChange else { return }
        guard leaseAcquisitionTask == nil, !synthesizer.isSpeaking else { return }
        activeText = nil
        setSpeaking(false)
        releaseLeaseAsyncOnMain()
    }

    private func releaseLeaseAsyncOnMain() {
        guard let lease = activeLease else { return }
        activeLease = nil
        let arbitrator = audioArbitrator
        Task {
            await arbitrator.releaseOutputLease(lease)
        }
    }

    // MARK: - Audio Arbitration Callbacks

    private func handlePreemption() async {
        let leaseToRelease: VoiceAudioArbitrator.OutputLease? = await MainActor.run { [weak self] in
            guard let self else { return nil }
            _ = self.advancePlaybackToken()
            self.leaseAcquisitionTask?.cancel()
            self.leaseAcquisitionTask = nil
            self.activeText = nil
            self.isRestartingForRouteChange = false
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking()
            }
            self.setSpeaking(false)
            let lease = self.activeLease
            self.activeLease = nil
            return lease
        }
        if let leaseToRelease {
            await audioArbitrator.releaseOutputLease(leaseToRelease)
        }
    }

    private func handleOutputRouteChange(_ route: AudioDeviceRoute) async {
        let leaseToRelease: VoiceAudioArbitrator.OutputLease? = await MainActor.run { [weak self] in
            guard let self, self.activeLease != nil, let text = self.activeText else {
                return nil
            }
            guard route.deviceID != nil else {
                _ = self.advancePlaybackToken()
                self.leaseAcquisitionTask?.cancel()
                self.leaseAcquisitionTask = nil
                self.activeText = nil
                self.isRestartingForRouteChange = false
                if self.synthesizer.isSpeaking {
                    self.synthesizer.stopSpeaking()
                }
                self.setSpeaking(false)
                let lease = self.activeLease
                self.activeLease = nil
                return lease
            }

            self.isRestartingForRouteChange = true
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking()
            }
            self.isRestartingForRouteChange = false

            let started = self.synthesizer.startSpeaking(text)
            self.setSpeaking(started)
            guard !started else { return nil }
            self.activeText = nil
            let lease = self.activeLease
            self.activeLease = nil
            return lease
        }
        if let leaseToRelease {
            await audioArbitrator.releaseOutputLease(leaseToRelease)
        }
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        for observer in stateObservers.values {
            observer(speaking)
        }
    }
}
