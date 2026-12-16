import ExpanderEngine
import Foundation

/// App-layer runtime coordinator that subscribes to typed diffs from `SyncedPreferencesStore`
/// and applies side effects (such as Read Aloud playback teardown and UI change broadcasts)
/// without posting `.devTypePreferencesChanged` back to `preferences.json`.
public final class SyncedPreferencesRuntimeCoordinator {
    private let store: SyncedPreferencesStore
    private let speechController: VoiceSpeechController
    private let lock = UnfairLock()
    private var listenerToken: UUID?

    public init(
        store: SyncedPreferencesStore = .shared,
        speechController: VoiceSpeechController = .shared
    ) {
        self.store = store
        self.speechController = speechController
    }

    deinit {
        stop()
    }

    /// True while subscribed to `store`.
    public var isStarted: Bool {
        lock.withLock { listenerToken != nil }
    }

    /// Subscribes to typed preference diffs on `store`. Calling `start()` when already started
    /// is a no-op so duplicate listeners are never registered.
    public func start() {
        let shouldRegister = lock.withLock { listenerToken == nil }
        guard shouldRegister else { return }
        let token = store.addChangeListener { [weak self] change in
            self?.handleChange(change)
        }
        let duplicateToken: UUID? = lock.withLock {
            if listenerToken == nil {
                listenerToken = token
                return nil
            }
            return token
        }
        if let duplicateToken {
            store.removeListener(duplicateToken)
        }
    }

    /// Unsubscribes from `store`.
    public func stop() {
        let token: UUID? = lock.withLock {
            let existing = listenerToken
            listenerToken = nil
            return existing
        }
        if let token {
            store.removeListener(token)
        }
    }

    private func handleChange(_ change: SyncedPreferencesChange) {
        if change.changedKeys.contains(VoicePreferences.ttsEnabledKey) {
            let isEnabled = change.snapshot.speechSynthesisEnabled
                ?? speechController.isSpeechSynthesisEnabled
            speechController.applySyncedSpeechSynthesisEnabled(isEnabled)
        }
    }
}
