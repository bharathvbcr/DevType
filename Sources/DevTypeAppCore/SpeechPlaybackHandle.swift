import ExpanderEngine
import Foundation

/// Ownership handle for a single logical speech playback request issued by `VoiceSpeechController`.
///
/// Carries its own immutable metadata (`displayText`, `suppressHUD`) and lifecycle state
/// (`.pending`, `.speaking`, `.paused`, `.finished`, `.preempted`, `.failed`).
///
/// Calling `stop()` is scoped exclusively to this handle and is a no-op once the handle
/// is no longer the active playback owner or has reached a terminal state. Holds no strong
/// reference to view controllers or `VoiceSpeechController`, so it is safe to store on UI
/// surfaces and cancel from `deinit`.
public final class SpeechPlaybackHandle: @unchecked Sendable {
    public let id: UUID
    public let displayText: String
    public let suppressHUD: Bool

    private let lock = UnfairLock()
    private var currentState: SpeechUtteranceLifecycleState = .pending
    private var stopHandler: ((SpeechPlaybackHandle) -> Void)?
    private var observers: [UUID: (SpeechUtteranceLifecycleState) -> Void] = [:]
    private var stopRequested = false
    private var taskStorage: Task<Void, Never>?

    public init(
        id: UUID = UUID(),
        displayText: String,
        suppressHUD: Bool = false,
        stopHandler: ((SpeechPlaybackHandle) -> Void)? = nil
    ) {
        self.id = id
        self.displayText = displayText
        self.suppressHUD = suppressHUD
        self.stopHandler = stopHandler
    }

    public var state: SpeechUtteranceLifecycleState {
        lock.withLock { currentState }
    }

    public var isActive: Bool {
        lock.withLock { currentState.isActive }
    }

    var isStopRequested: Bool {
        lock.withLock { stopRequested }
    }

    /// The asynchronous startup task driving coordinator admission for this handle.
    public var startupTask: Task<Void, Never> {
        lock.withLock { taskStorage } ?? Task {}
    }

    func setStartupTask(_ task: Task<Void, Never>) {
        lock.withLock {
            taskStorage = task
        }
    }

    /// Registers an observer for lifecycle state transitions on this handle.
    /// Observers are delivered on the main thread. If the handle has already reached a
    /// terminal state, `observer` is invoked immediately with that terminal state.
    @discardableResult
    public func addStateObserver(_ observer: @escaping (SpeechUtteranceLifecycleState) -> Void) -> UUID {
        let token = UUID()
        let terminalState = lock.withLock { () -> SpeechUtteranceLifecycleState? in
            if currentState.isTerminal {
                return currentState
            }
            observers[token] = observer
            return nil
        }
        if let terminalState {
            notify(terminalState, to: [observer])
        }
        return token
    }

    public func removeStateObserver(_ token: UUID) {
        lock.withLock {
            observers.removeValue(forKey: token)
        }
    }

    /// Stops playback only if this handle is still the active playback owner.
    /// Safe to invoke multiple times or from `deinit`.
    public func stop() {
        let handler = lock.withLock { () -> ((SpeechPlaybackHandle) -> Void)? in
            guard !currentState.isTerminal else { return nil }
            stopRequested = true
            return stopHandler
        }
        handler?(self)
    }

    /// Transitions this handle to `newState`. Terminal states are absorbing; subsequent
    /// transitions are ignored and observers/handlers are released to prevent retain cycles.
    @discardableResult
    func transition(to newState: SpeechUtteranceLifecycleState) -> Bool {
        let recipients = lock.withLock { () -> [(SpeechUtteranceLifecycleState) -> Void]? in
            guard !currentState.isTerminal, currentState != newState else {
                return nil
            }
            currentState = newState
            let currentObservers = Array(observers.values)
            if newState.isTerminal {
                observers.removeAll()
                stopHandler = nil
            }
            return currentObservers
        }
        guard let recipients else { return false }
        notify(newState, to: recipients)
        return true
    }

    private func notify(
        _ state: SpeechUtteranceLifecycleState,
        to recipients: [(SpeechUtteranceLifecycleState) -> Void]
    ) {
        guard !recipients.isEmpty else { return }
        if Thread.isMainThread {
            for observer in recipients {
                observer(state)
            }
        } else {
            DispatchQueue.main.async {
                for observer in recipients {
                    observer(state)
                }
            }
        }
    }
}
