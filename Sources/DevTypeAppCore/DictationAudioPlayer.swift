import AVFoundation
import Foundation

/// Minimal playback backend protocol so `DictationAudioPlayer` can be unit-tested
/// deterministically without hardware audio output.
@MainActor
protocol DictationAudioPlaybackBackend: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get set }
    var isPlaying: Bool { get }
    var onDidFinish: (() -> Void)? { get set }

    @discardableResult
    func play() -> Bool
    func pause()
    func stop()
}

/// Production `AVAudioPlayer` adapter for playing back persisted `capture.caf` recordings.
@MainActor
final class AVDictationAudioBackend: NSObject, DictationAudioPlaybackBackend, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    var onDidFinish: (() -> Void)?

    var duration: TimeInterval { player.duration }
    var currentTime: TimeInterval {
        get { player.currentTime }
        set { player.currentTime = max(0, min(newValue, player.duration)) }
    }

    var isPlaying: Bool { player.isPlaying }

    init(url: URL) throws {
        self.player = try AVAudioPlayer(contentsOf: url)
        super.init()
        self.player.delegate = self
        self.player.prepareToPlay()
    }

    @discardableResult
    func play() -> Bool {
        player.play()
    }

    func pause() {
        player.pause()
    }

    func stop() {
        player.stop()
        player.currentTime = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        _ = flag
        Task { @MainActor [weak self] in
            self?.onDidFinish?()
        }
    }
}

/// `@MainActor` playback controller for reviewing saved `capture.caf` recordings in
/// `DictationHistoryWindowController`.
@MainActor
final class DictationAudioPlayer {
    struct State: Equatable {
        let loadedURL: URL?
        let isPlaying: Bool
        let currentTime: TimeInterval
        let duration: TimeInterval

        static let empty = State(loadedURL: nil, isPlaying: false, currentTime: 0, duration: 0)
    }

    private let backendFactory: @MainActor (URL) throws -> DictationAudioPlaybackBackend
    private var backend: DictationAudioPlaybackBackend?
    private var progressTimer: Timer?
    private(set) var state: State = .empty {
        didSet {
            if state != oldValue {
                onStateChange?(state)
            }
        }
    }

    var onStateChange: ((State) -> Void)?

    init(
        backendFactory: @escaping @MainActor (URL) throws -> DictationAudioPlaybackBackend = { url in
            try AVDictationAudioBackend(url: url)
        }
    ) {
        self.backendFactory = backendFactory
    }

    deinit {
        progressTimer?.invalidate()
    }

    /// Loads an audio file for playback. Always stops any previously playing recording first.
    @discardableResult
    func load(url: URL?) -> Bool {
        stop()
        guard let url else {
            state = .empty
            return false
        }
        do {
            let newBackend = try backendFactory(url)
            newBackend.onDidFinish = { [weak self] in
                self?.handleDidFinish()
            }
            backend = newBackend
            state = State(
                loadedURL: url,
                isPlaying: false,
                currentTime: 0,
                duration: max(0, newBackend.duration)
            )
            return true
        } catch {
            backend = nil
            state = .empty
            return false
        }
    }

    /// Toggles between playing and paused states for the currently loaded recording.
    @discardableResult
    func togglePlayPause() -> Bool {
        guard let backend else { return false }
        if backend.isPlaying {
            pause()
            return true
        }
        return play()
    }

    @discardableResult
    func play() -> Bool {
        guard let backend else { return false }
        guard backend.play() else { return false }
        startProgressTimer()
        state = State(
            loadedURL: state.loadedURL,
            isPlaying: true,
            currentTime: backend.currentTime,
            duration: max(0, backend.duration)
        )
        return true
    }

    func pause() {
        guard let backend else { return }
        backend.pause()
        stopProgressTimer()
        state = State(
            loadedURL: state.loadedURL,
            isPlaying: false,
            currentTime: backend.currentTime,
            duration: max(0, backend.duration)
        )
    }

    func seek(to time: TimeInterval) {
        guard let backend else { return }
        let clamped = max(0, min(time, max(0, backend.duration)))
        backend.currentTime = clamped
        state = State(
            loadedURL: state.loadedURL,
            isPlaying: backend.isPlaying,
            currentTime: clamped,
            duration: max(0, backend.duration)
        )
    }

    /// Stops playback and resets the playhead to the start without clearing the loaded file.
    func stopPlaybackOnly() {
        stopProgressTimer()
        backend?.stop()
        if let loadedURL = state.loadedURL, let backend {
            state = State(
                loadedURL: loadedURL,
                isPlaying: false,
                currentTime: 0,
                duration: max(0, backend.duration)
            )
        } else {
            state = .empty
        }
    }

    /// Stops playback and releases the underlying player backend.
    func stop() {
        stopProgressTimer()
        backend?.onDidFinish = nil
        backend?.stop()
        backend = nil
        state = .empty
    }

    private func handleDidFinish() {
        stopProgressTimer()
        guard let backend else {
            state = .empty
            return
        }
        state = State(
            loadedURL: state.loadedURL,
            isPlaying: false,
            currentTime: 0,
            duration: max(0, backend.duration)
        )
    }

    private func startProgressTimer() {
        stopProgressTimer()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshProgress()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func refreshProgress() {
        guard let backend else {
            stopProgressTimer()
            return
        }
        state = State(
            loadedURL: state.loadedURL,
            isPlaying: backend.isPlaying,
            currentTime: backend.currentTime,
            duration: max(0, backend.duration)
        )
        if !backend.isPlaying {
            stopProgressTimer()
        }
    }

    static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let minutes = total / 60
        let remainder = total % 60
        return String(format: "%d:%02d", minutes, remainder)
    }
}
