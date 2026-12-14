import Foundation
import ExpanderEngine

/// Centralizes secret read recovery and `BiometricGate` lock-state observation across copy,
/// inline search, and the secret editor.
///
/// Keychain unlock and legacy migration dialogs remain owned by `AppDelegate` and are wired in
/// through closures so there is still only one interactive doorway to `SecretStore`.
final class SecretAccessCoordinator {
    static let shared = SecretAccessCoordinator()

    typealias Resolver = (
        _ snippet: SnippetModel,
        _ clipboardText: String?,
        _ lookup: ((String) -> String?)?,
        _ renderContext: MacroRenderContext?,
        _ loc: LocalizationManager,
        _ completion: @escaping (Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void
    ) -> Void
    typealias KeychainUnlockHandler = (_ thenRetry: @escaping () -> Void) -> Void
    typealias SecretMigrationHandler = (
        _ snippet: SnippetModel,
        _ pendingCount: Int,
        _ thenRetry: @escaping () -> Void
    ) -> Void
    typealias ExpiryScheduler = (TimeInterval, @escaping () -> Void) -> () -> Void

    private let gate: BiometricGate
    private let clock: () -> Date
    private let scheduleExpiry: ExpiryScheduler
    private let resolver: Resolver
    private let lock = NSLock()
    private var offerKeychainUnlock: KeychainUnlockHandler?
    private var offerSecretMigration: SecretMigrationHandler?
    private var gateObserverToken: UUID?
    private var cancelPendingExpiry: (() -> Void)?
    private var lockObservers: [UUID: () -> Void] = [:]

    init(
        gate: BiometricGate = .shared,
        clock: @escaping () -> Date = Date.init,
        scheduleExpiry: @escaping ExpiryScheduler = SecretAccessCoordinator.defaultScheduleExpiry,
        resolver: @escaping Resolver = SecretAccessCoordinator.defaultResolve,
        offerKeychainUnlock: KeychainUnlockHandler? = nil,
        offerSecretMigration: SecretMigrationHandler? = nil
    ) {
        self.gate = gate
        self.clock = clock
        self.scheduleExpiry = scheduleExpiry
        self.resolver = resolver
        self.offerKeychainUnlock = offerKeychainUnlock
        self.offerSecretMigration = offerSecretMigration

        self.gateObserverToken = gate.addStateObserver { [weak self] state in
            self?.handleGateState(state)
        }
        handleGateState(gate.lockState(), notifyIfLocked: false)
    }

    deinit {
        cancelExpiryTimer()
        if let gateObserverToken {
            gate.removeStateObserver(gateObserverToken)
        }
    }

    /// Wires the interactive unlock and migration doorways owned by `AppDelegate`.
    func configureRecovery(
        offerKeychainUnlock: KeychainUnlockHandler?,
        offerSecretMigration: SecretMigrationHandler?
    ) {
        lock.lock()
        self.offerKeychainUnlock = offerKeychainUnlock
        self.offerSecretMigration = offerSecretMigration
        lock.unlock()
    }

    var hasConfiguredRecovery: Bool {
        lock.lock()
        let configured = offerKeychainUnlock != nil || offerSecretMigration != nil
        lock.unlock()
        return configured
    }

    /// Registers a main-thread observer invoked whenever `BiometricGate` transitions to `.locked`,
    /// including explicit `invalidate()` calls and reuse-window expiry.
    @discardableResult
    func addLockObserver(_ observer: @escaping () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        lockObservers[token] = observer
        lock.unlock()
        return token
    }

    func removeLockObserver(_ token: UUID) {
        lock.lock()
        lockObservers.removeValue(forKey: token)
        lock.unlock()
    }

    /// Resolves a snippet through `SecretMenuFlow.resolve` (or the injected test resolver) and,
    /// when `allowInteractiveRecovery` is `true`, routes `.keychainLocked` and
    /// `.migrationRequired` through the configured recovery closures and retries automatically.
    func resolve(
        _ snippet: SnippetModel,
        clipboardText: String? = nil,
        lookup: ((String) -> String?)? = nil,
        renderContext: MacroRenderContext? = nil,
        loc: LocalizationManager = .shared,
        allowInteractiveRecovery: Bool = true,
        completion: @escaping (Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void
    ) {
        resolveWithRecoveryTracking(
            snippet,
            clipboardText: clipboardText,
            lookup: lookup,
            renderContext: renderContext,
            loc: loc,
            allowInteractiveRecovery: allowInteractiveRecovery,
            attemptedUnlock: false,
            attemptedMigration: false,
            completion: completion
        )
    }

    /// Invokes the configured unlock or migration doorway for a recoverable failure and runs
    /// `retry` once recovery succeeds. Returns `false` if the failure is not recoverable or no
    /// handler is configured.
    @discardableResult
    func recover(
        from failure: SecretMenuFlow.ResolveFailure,
        for snippet: SnippetModel,
        thenRetry retry: @escaping () -> Void
    ) -> Bool {
        lock.lock()
        let unlockHandler = offerKeychainUnlock
        let migrationHandler = offerSecretMigration
        lock.unlock()

        switch failure {
        case .keychainLocked:
            guard let unlockHandler else { return false }
            unlockHandler(retry)
            return true
        case .migrationRequired(let pendingCount):
            guard let migrationHandler else { return false }
            migrationHandler(snippet, pendingCount, retry)
            return true
        default:
            return false
        }
    }

    private func resolveWithRecoveryTracking(
        _ snippet: SnippetModel,
        clipboardText: String?,
        lookup: ((String) -> String?)?,
        renderContext: MacroRenderContext?,
        loc: LocalizationManager,
        allowInteractiveRecovery: Bool,
        attemptedUnlock: Bool,
        attemptedMigration: Bool,
        completion: @escaping (Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void
    ) {
        resolver(snippet, clipboardText, lookup, renderContext, loc) { [weak self] result in
            guard let self else { return }
            guard allowInteractiveRecovery, case .failure(let failure) = result else {
                completion(result)
                return
            }

            switch failure {
            case .keychainLocked where !attemptedUnlock:
                let handled = self.recover(from: failure, for: snippet) { [weak self] in
                    self?.resolveWithRecoveryTracking(
                        snippet,
                        clipboardText: clipboardText,
                        lookup: lookup,
                        renderContext: renderContext,
                        loc: loc,
                        allowInteractiveRecovery: allowInteractiveRecovery,
                        attemptedUnlock: true,
                        attemptedMigration: attemptedMigration,
                        completion: completion
                    )
                }
                if !handled {
                    completion(result)
                }
            case .migrationRequired where !attemptedMigration:
                let handled = self.recover(from: failure, for: snippet) { [weak self] in
                    self?.resolveWithRecoveryTracking(
                        snippet,
                        clipboardText: clipboardText,
                        lookup: lookup,
                        renderContext: renderContext,
                        loc: loc,
                        allowInteractiveRecovery: allowInteractiveRecovery,
                        attemptedUnlock: attemptedUnlock,
                        attemptedMigration: true,
                        completion: completion
                    )
                }
                if !handled {
                    completion(result)
                }
            default:
                completion(result)
            }
        }
    }

    private func handleGateState(_ state: BiometricGate.LockState, notifyIfLocked: Bool = true) {
        switch state {
        case .unlocked(let expiresAt):
            scheduleReuseWindowExpiry(expiresAt: expiresAt)
        case .locked:
            cancelExpiryTimer()
            if notifyIfLocked {
                notifyLockObservers()
            }
        case .disabled, .unavailable:
            cancelExpiryTimer()
        }
    }

    private func scheduleReuseWindowExpiry(expiresAt: Date) {
        cancelExpiryTimer()
        let delay = max(0, expiresAt.timeIntervalSince(clock()))
        let cancel = scheduleExpiry(delay) { [weak self] in
            self?.handleReuseWindowExpired()
        }
        lock.lock()
        cancelPendingExpiry = cancel
        lock.unlock()
    }

    private func handleReuseWindowExpired() {
        lock.lock()
        cancelPendingExpiry = nil
        lock.unlock()

        switch gate.lockState() {
        case .unlocked(let expiresAt):
            scheduleReuseWindowExpiry(expiresAt: expiresAt)
        case .locked:
            notifyLockObservers()
        case .disabled, .unavailable:
            break
        }
    }

    private func cancelExpiryTimer() {
        lock.lock()
        let cancel = cancelPendingExpiry
        cancelPendingExpiry = nil
        lock.unlock()
        cancel?()
    }

    private func notifyLockObservers() {
        lock.lock()
        let observers = Array(lockObservers.values)
        lock.unlock()
        guard !observers.isEmpty else { return }
        let deliver = {
            for observer in observers {
                observer()
            }
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }

    private static func defaultResolve(
        snippet: SnippetModel,
        clipboardText: String?,
        lookup: ((String) -> String?)?,
        renderContext: MacroRenderContext?,
        loc: LocalizationManager,
        completion: @escaping (Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void
    ) {
        SecretMenuFlow.resolve(
            snippet,
            clipboardText: clipboardText,
            lookup: lookup,
            renderContext: renderContext,
            loc: loc,
            completion: completion
        )
    }

    private static func defaultScheduleExpiry(
        _ delay: TimeInterval,
        block: @escaping () -> Void
    ) -> () -> Void {
        let item = DispatchWorkItem(block: block)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
}
