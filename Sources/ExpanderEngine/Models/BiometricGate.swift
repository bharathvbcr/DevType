import Foundation
import LocalAuthentication

/// Touch ID (or the login password) in front of a secret.
///
/// **What this is, and what it is not.** The stronger form of this feature is a keychain item
/// carrying `kSecAttrAccessControl` with a biometry flag, where the Secure Enclave itself refuses
/// to hand the value over without a matching finger. That form needs the *data protection*
/// keychain, and per Apple's TN3137 the data protection keychain "is only available to code that
/// can carry an entitlement" — a keychain access group established by code signing. DevType ships
/// without entitlements (which is also why `SecretStore` uses the file-based keychain), so that
/// door is shut until the signing setup changes.
///
/// What this gate does instead is check with `LocalAuthentication` before *DevType* reads the
/// value. That is a real defence against the threat that actually applies here — someone at your
/// unlocked Mac clicking Copy Secret while you are away from the desk — and it is not a defence
/// against code already running as you, which can call `SecItemCopyMatching` itself and never ask.
/// Saying so plainly in the UI matters more than the mechanism.
public final class BiometricGate: @unchecked Sendable {
    public static let shared = BiometricGate()

    /// How long a successful check stands before the next read asks again.
    ///
    /// Copying two secrets in a row is one task, and prompting twice for it trains people to
    /// approve without reading. Short enough that the answer does not survive walking away:
    /// anything longer starts to mean "authenticated once this session", which is not what the
    /// user agreed to when they turned this on.
    public static let reuseWindow: TimeInterval = 30

    /// What the machine can actually do, in the terms the UI needs.
    public enum Availability: Equatable {
        /// Touch ID (or another biometry) is enrolled and usable. Carries the localized name
        /// macOS uses for it, so the UI never hard-codes "Touch ID" on a Mac that says otherwise.
        case biometry(String)
        /// No usable biometry, but the login password can still gate the read.
        case passwordOnly
        /// Neither — no password set, or the policy cannot be evaluated at all.
        case unavailable

        public var canGate: Bool { self != .unavailable }
    }

    /// What the user could change in System Settings to get (stronger) protection.
    ///
    /// Separate from `Availability`, which answers "can this gate a read right now?". A Mac can be
    /// `.passwordOnly` because it has no sensor, because no finger is enrolled, or because the
    /// sensor is locked out, and only some of those have a next step worth offering.
    public enum SetupHint: Equatable, Sendable {
        /// Nothing useful to do: protection is already as strong as this Mac allows.
        case none
        /// A sensor is present with no fingerprint enrolled. Carries the name macOS uses for it.
        case enrollBiometry(String)
        /// Too many failed attempts; the login password clears it.
        case biometryLockedOut
        /// A keyboard or display with the sensor is unpaired or disconnected.
        case reconnectSensor
        /// No login password, so nothing can gate a read, an export or library sync.
        case setLoginPassword

        /// Whether System Settings is where this gets fixed.
        public var opensSystemSettings: Bool {
            switch self {
            case .enrollBiometry, .setLoginPassword: return true
            case .none, .biometryLockedOut, .reconnectSensor: return false
            }
        }
    }

    /// The result of asking, in the terms the *caller* needs: proceed, stay silent, or explain.
    public enum Outcome: Equatable {
        case authorized
        /// The user said no. Not an error — never show them a dialog about their own decision.
        case cancelled
        /// Something went wrong that the user has to know about (lockout, no passcode set).
        case failed(String)
    }

    /// Read-only snapshot of the gate's current lock state for UI surfaces.
    public enum LockState: Equatable, Sendable {
        case locked
        case unlocked(expiresAt: Date)
        case disabled
        case unavailable
    }

    private let authenticator: BiometricAuthenticating
    /// One clock for both halves of the reuse window.
    ///
    /// The first version took `now` as a parameter on the *check* but stamped the *record* with
    /// `Date()`, so the two disagreed the moment a caller supplied a clock — the window silently
    /// never applied. A single injected clock is the only shape where "recorded at" and "compared
    /// against" cannot drift apart.
    private let clock: () -> Date
    private let defaults: UserDefaults
    private let reuseWindowProvider: () -> TimeInterval
    private let scheduleConceal: (TimeInterval, @escaping () -> Void) -> Void
    private var concealGeneration: UInt64 = 0
    private let lock = UnfairLock()
    private var lastSuccess: Date?
    /// Invalidating the gate retires every earlier evaluation for reuse-window purposes. The
    /// caller may still receive its requested result, but a late success cannot silently reopen
    /// authorization after the app has moved to the background.
    private var authorizationGeneration: UInt64 = 0
    private var inFlightAuthorizations = 0
    private var stateObservers: [UUID: (LockState) -> Void] = [:]

    private struct ProtectionSetup: Equatable {
        let availability: Availability
        let hint: SetupHint
    }

    private var lastProtectionSetup: ProtectionSetup?

    public init(
        authenticator: BiometricAuthenticating = LocalAuthenticationAuthenticator(),
        clock: @escaping () -> Date = Date.init,
        defaults: UserDefaults = .standard,
        reuseWindowProvider: (() -> TimeInterval)? = nil,
        scheduleConceal: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.authenticator = authenticator
        self.clock = clock
        self.defaults = defaults
        self.scheduleConceal = scheduleConceal
        self.reuseWindowProvider = reuseWindowProvider ?? {
            SecretPreferences.asksEveryTime(defaults: defaults) ? 0 : BiometricGate.reuseWindow
        }
    }

    // MARK: - Pure policy

    /// Does a read need a fresh check, given when the last one succeeded?
    ///
    /// A `nil` last-success always prompts. A timestamp in the *future* (clock moved backwards
    /// across an NTP correction or a sleep/wake) prompts too: an unbounded reuse window opened by
    /// a clock jump is exactly the kind of quiet failure that turns a security control into
    /// decoration.
    public static func needsAuthentication(
        lastSuccess: Date?,
        now: Date,
        window: TimeInterval = reuseWindow
    ) -> Bool {
        guard let lastSuccess else { return true }
        let elapsed = now.timeIntervalSince(lastSuccess)
        guard elapsed.isFinite, window.isFinite, window > 0 else { return true }
        return elapsed < 0 || elapsed >= window
    }

    /// The only two windows this gate honours: none, or the standard one.
    ///
    /// Anything else (a hand-edited preference, a bad provider) falls back to the standard window
    /// so a stray number can never hold the gate open for longer than the UI says.
    public static func sanitizedReuseWindow(_ window: TimeInterval) -> TimeInterval {
        window == 0 ? 0 : reuseWindow
    }

    /// Pure policy: which setup step explains these two `canEvaluatePolicy` answers?
    ///
    /// `nil` means that policy evaluated fine. The owner policy wins: with no login password,
    /// biometry cannot be enrolled either, so any other advice would be the wrong first step.
    public static func setupHint(
        biometryError: LAError.Code?,
        ownerError: LAError.Code?,
        name: String
    ) -> SetupHint {
        if ownerError == .passcodeNotSet { return .setLoginPassword }
        switch biometryError {
        case .biometryNotEnrolled: return .enrollBiometry(name)
        case .biometryLockout: return .biometryLockedOut
        case .biometryNotPaired, .biometryDisconnected: return .reconnectSensor
        default: return .none
        }
    }

    /// Pure policy: should this read be gated at all?
    ///
    /// Only secrets, only when the preference is on, and only when the machine can actually
    /// evaluate a policy. The last clause is not a loophole — with no password set there is
    /// nothing to check against, and refusing every read would lock the user out of their own
    /// snippets with no way to comply.
    public static func shouldGate(
        isSecret: Bool,
        preferenceEnabled: Bool,
        availability: Availability
    ) -> Bool {
        isSecret && preferenceEnabled && availability.canGate
    }

    // MARK: - Live

    public func availability() -> Availability {
        authenticator.availability()
    }

    /// What the user could set up to strengthen the gate. `.none` when there is nothing to do.
    public func setupHint() -> SetupHint {
        authenticator.setupHint()
    }

    /// The reuse window in force now: `reuseWindow`, or 0 when the user asked to be prompted
    /// every time.
    public var effectiveReuseWindow: TimeInterval {
        Self.sanitizedReuseWindow(reuseWindowProvider())
    }

    /// True while at least one interactive `LocalAuthentication` prompt is currently in flight.
    public var isAuthorizationInFlight: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlightAuthorizations > 0
    }

    var authorizationGenerationForTesting: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return authorizationGeneration
    }

    var lastSuccessForTesting: Date? {
        lock.lock()
        defer { lock.unlock() }
        return lastSuccess
    }

    /// Read-only snapshot of the current lock state. Never carries or reads secret values.
    public func lockState(
        preferenceEnabled: Bool? = nil,
        defaults: UserDefaults? = nil
    ) -> LockState {
        let currentAvailability = availability()
        guard currentAvailability.canGate else { return .unavailable }
        let enabled = preferenceEnabled
            ?? SecretPreferences.requireBiometry(
                defaults: defaults ?? self.defaults,
                availability: currentAvailability
            )
        guard enabled else { return .disabled }
        lock.lock()
        let last = lastSuccess
        lock.unlock()
        let now = clock()
        let window = effectiveReuseWindow
        guard let last, !Self.needsAuthentication(lastSuccess: last, now: now, window: window) else {
            return .locked
        }
        return .unlocked(expiresAt: last.addingTimeInterval(window))
    }

    /// Register a main-queue observer notified after authorization succeeds or `invalidate()` runs.
    @discardableResult
    public func addStateObserver(_ observer: @escaping (LockState) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        stateObservers[token] = observer
        lock.unlock()
        return token
    }

    /// Remove a previously registered state observer.
    public func removeStateObserver(_ token: UUID) {
        lock.lock()
        stateObservers.removeValue(forKey: token)
        lock.unlock()
    }

    /// Notify registered observers of the current lock state on the main queue.
    public func notifyStateChanged() {
        notifyStateObservers()
    }

    /// Notify observers only when this Mac's ability to gate a read has changed since the last
    /// call, such as after the user set a login password or enrolled a finger in System Settings.
    ///
    /// Safe to call on every activation. An unconditional notification is not: the app also
    /// becomes active when the authentication sheet closes, and observers treat a `.locked` state
    /// as a reason to conceal what that check just revealed. Never touches the authorization.
    @discardableResult
    public func notifyIfProtectionSetupChanged() -> Bool {
        let current = ProtectionSetup(availability: availability(), hint: setupHint())
        lock.lock()
        let changed = lastProtectionSetup != current
        lastProtectionSetup = current
        lock.unlock()
        if changed { notifyStateObservers() }
        return changed
    }

    /// Ask, unless a recent success still stands. Completion is always on the main queue.
    ///
    /// - Parameter reason: shown in the system prompt. Names the snippet, never the value.
    public func authorize(
        reason: String,
        completion: @escaping (Outcome) -> Void
    ) {
        lock.lock()
        let last = lastSuccess
        let generation = authorizationGeneration
        lock.unlock()

        let window = effectiveReuseWindow
        guard Self.needsAuthentication(lastSuccess: last, now: clock(), window: window) else {
            DevTypeLog.inject.info("[Secret] auth reused (within \(Int(window), privacy: .public)s)")
            return Self.dispatchToMain { completion(.authorized) }
        }

        lock.lock()
        inFlightAuthorizations += 1
        lock.unlock()

        let replyLock = NSLock()
        var didReply = false
        authenticator.evaluate(reason: reason) { [weak self] outcome in
            replyLock.lock()
            guard !didReply else { replyLock.unlock(); return }
            didReply = true
            replyLock.unlock()
            var didRecordSuccess = false
            var concealWithoutWindow = false
            if let self {
                // Stamped when the answer arrived, not when it was asked: a prompt the user left
                // sitting for a minute should not spend that minute of the window before it opens.
                let reuseWindow = self.reuseWindowProvider()
                self.lock.lock()
                if self.inFlightAuthorizations > 0 {
                    self.inFlightAuthorizations -= 1
                }
                // With no reuse window there is nothing to record: the state never leaves
                // `.locked`, and announcing a change would tell observers to conceal the value
                // this very check is about to show.
                if case .authorized = outcome, self.authorizationGeneration == generation {
                    if Self.sanitizedReuseWindow(reuseWindow) > 0 {
                        self.lastSuccess = self.clock()
                        didRecordSuccess = true
                    } else {
                        concealWithoutWindow = true
                    }
                }
                self.lock.unlock()
            }
            // Privacy: the outcome, never the snippet's value; the reason string is already the
            // snippet's title, which the user just clicked.
            DevTypeLog.inject.info("[Secret] auth → \(outcome.logLabel, privacy: .public)")
            if didRecordSuccess {
                self?.notifyStateObservers()
            }
            if concealWithoutWindow {
                self?.scheduleConcealWithoutWindow()
            }
            Self.dispatchToMain { completion(outcome) }
        }
    }

    /// Drop any standing authorization — used when the app resigns active, so returning to a
    /// machine someone else may have touched asks again.
    public func invalidate() {
        lock.lock()
        lastSuccess = nil
        authorizationGeneration &+= 1
        lock.unlock()
        authenticator.invalidate()
        notifyStateObservers()
    }

    /// With a reuse window, observers conceal a revealed value when the window runs out. "Ask every
    /// time" has no window to run out, and the stricter setting must not leave a value on screen
    /// for longer, so the same reminder is sent after the same delay. The newest check wins.
    private func scheduleConcealWithoutWindow() {
        lock.lock()
        concealGeneration &+= 1
        let generation = concealGeneration
        lock.unlock()
        scheduleConceal(Self.reuseWindow) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isCurrent = self.concealGeneration == generation
            self.lock.unlock()
            guard isCurrent, self.effectiveReuseWindow == 0 else { return }
            self.notifyStateObservers()
        }
    }

    private func notifyStateObservers() {
        lock.lock()
        let observers = Array(stateObservers.values)
        lock.unlock()
        guard !observers.isEmpty else { return }
        let state = lockState()
        Self.dispatchToMain {
            for observer in observers {
                observer(state)
            }
        }
    }

    private static func dispatchToMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

public extension BiometricGate.Outcome {
    var logLabel: String {
        switch self {
        case .authorized: return "authorized"
        case .cancelled: return "cancelled"
        case .failed(let reason): return "failed(\(reason))"
        }
    }
}

// MARK: - Authenticator

/// The LocalAuthentication surface `BiometricGate` needs, behind a protocol so tests can drive
/// every branch — including the ones a developer's Mac cannot produce on demand, like biometry
/// lockout after five failed fingers.
public protocol BiometricAuthenticating: AnyObject {
    func availability() -> BiometricGate.Availability
    /// What the user could set up to strengthen the gate. Defaults to `.none`.
    func setupHint() -> BiometricGate.SetupHint
    func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void)
    func invalidate()
}

public extension BiometricAuthenticating {
    func setupHint() -> BiometricGate.SetupHint { .none }
}

public final class LocalAuthenticationAuthenticator: BiometricAuthenticating {
    /// One `evaluatePolicy` call, behind a closure so the escalation sequence below can be driven
    /// deterministically in tests. A real Mac cannot be asked to produce a biometry lockout or a
    /// "user tapped Enter Password" on demand, and those are exactly the branches worth pinning.
    public typealias PolicyEvaluator = (
        _ policy: LAPolicy,
        _ reason: String,
        _ fallbackTitle: String,
        _ completion: @escaping (Bool, Error?) -> Void
    ) -> Void

    private let availabilityProbe: () -> BiometricGate.Availability
    private let evaluator: PolicyEvaluator?
    private let fallbackTitle: () -> String
    private let contextFactory: () -> LAContext

    public init(
        availabilityProbe: (() -> BiometricGate.Availability)? = nil,
        evaluator: PolicyEvaluator? = nil,
        fallbackTitle: @escaping () -> String = { LocalizationManager.shared.s("secret.auth.usePassword") },
        contextFactory: @escaping () -> LAContext = LAContext.init
    ) {
        self.availabilityProbe = availabilityProbe ?? LocalAuthenticationAuthenticator.probeAvailability
        self.evaluator = evaluator
        self.fallbackTitle = fallbackTitle
        self.contextFactory = contextFactory
    }

    public func availability() -> BiometricGate.Availability {
        availabilityProbe()
    }

    static func probeAvailability() -> BiometricGate.Availability {
        // A fresh context: `canEvaluatePolicy` caches, and a stale answer here would claim Touch
        // ID on a Mac where the user has since removed their fingerprints — or, after five failed
        // fingers, keep claiming biometry that is now locked out.
        let probe = LAContext()
        var error: NSError?

        if probe.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            return .biometry(biometryName(probe))
        }
        // Biometry unavailable is not the end of it: `.deviceOwnerAuthentication` still gates on
        // the login password, which is the honest fallback on a Mac with no Touch ID.
        if probe.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            return .passwordOnly
        }
        return .unavailable
    }

    /// Asks both policies separately, each with its own error: reusing one variable would let the
    /// owner policy's answer overwrite the reason biometry is unusable.
    public func setupHint() -> BiometricGate.SetupHint {
        let probe = contextFactory()
        var biometryError: NSError?
        var ownerError: NSError?
        let biometryUsable = probe.canEvaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            error: &biometryError
        )
        let ownerUsable = probe.canEvaluatePolicy(.deviceOwnerAuthentication, error: &ownerError)
        return BiometricGate.setupHint(
            biometryError: biometryUsable ? nil : Self.laErrorCode(biometryError),
            ownerError: ownerUsable ? nil : Self.laErrorCode(ownerError),
            // `biometryType` is only filled in by the evaluation above.
            name: Self.biometryName(probe)
        )
    }

    private static func laErrorCode(_ error: Error?) -> LAError.Code? {
        (error as? LAError)?.code
    }

    // MARK: - Policy choice

    /// Which policy to *start* with.
    ///
    /// This is the bug that shipped: `.deviceOwnerAuthentication` means "biometry **or** the
    /// password", and on macOS the system answers it with the password sheet — so a Mac with a
    /// perfectly good Touch ID sensor asked for a typed password every single time.
    /// `.deviceOwnerAuthenticationWithBiometrics` is the one that presents Touch ID. The password
    /// is still reachable, but as a deliberate fallback (see `shouldEscalateToPassword`) rather
    /// than as the default answer.
    public static func initialPolicy(for availability: BiometricGate.Availability) -> LAPolicy {
        switch availability {
        case .biometry: return .deviceOwnerAuthenticationWithBiometrics
        case .passwordOnly, .unavailable: return .deviceOwnerAuthentication
        }
    }

    /// After a *biometric* attempt failed, may we offer the password instead?
    ///
    /// Yes for everything that means "biometry cannot answer this" — the user asked for the
    /// password, the sensor is locked out after five failures, the fingerprints went away since we
    /// probed. No for the user's own dismissal, and no for a finger that simply did not match:
    /// macOS lets them try again in its own UI, and escalating there would turn a mis-read into a
    /// password prompt the user did not ask for.
    public static func shouldEscalateToPassword(after error: Error?) -> Bool {
        guard let error = error as? LAError else { return false }
        switch error.code {
        case .userFallback, .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled:
            return true
        default:
            return false
        }
    }

    public func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
        let availability = availabilityProbe()
        let policy = Self.initialPolicy(for: availability)
        let context = contextFactory()

        run(context: context, policy: policy, reason: reason) { [weak self] success, error in
            guard let self else { return completion(.cancelled) }
            if success { return completion(.authorized) }

            // One escalation, never a loop: only a biometric attempt can escalate, and it
            // escalates to the policy that has no biometry left to fail.
            guard policy == .deviceOwnerAuthenticationWithBiometrics,
                  Self.shouldEscalateToPassword(after: error) else {
                return completion(Self.outcome(for: error))
            }
            self.run(context: context, policy: .deviceOwnerAuthentication, reason: reason) { success, error in
                completion(success ? .authorized : Self.outcome(for: error))
            }
        }
    }

    private func run(
        context: LAContext,
        policy: LAPolicy,
        reason: String,
        completion: @escaping (Bool, Error?) -> Void
    ) {
        let title = fallbackTitle()
        if let evaluator {
            return evaluator(policy, reason, title, completion)
        }

        // Name the fallback button ourselves. Left unset, macOS labels it "Enter Password" only
        // in some configurations and hides it in others, so the way out of a failed finger was
        // not reliably visible.
        context.localizedFallbackTitle = policy == .deviceOwnerAuthenticationWithBiometrics ? title : ""
        context.evaluatePolicy(policy, localizedReason: reason, reply: completion)
    }

    public func invalidate() {
        // No persistent LAContext across evaluation sessions: each evaluation creates its own
        // fresh `LAContext` so previous evaluation state cannot linger, while backgrounding the app
        // or closing a palette window will not abort an in-flight prompt the user requested.
    }

    /// Map `LAError` to something the caller can act on.
    ///
    /// The split that matters is cancellation versus failure. A user who dismissed the prompt has
    /// already been told what happened — by themselves — and showing them an error afterwards is
    /// noise. Everything else is a condition they cannot see and may need to fix.
    static func outcome(for error: Error?) -> BiometricGate.Outcome {
        guard let error = error as? LAError else {
            return .failed(error?.localizedDescription ?? "unknown")
        }
        switch error.code {
        case .userCancel, .appCancel, .systemCancel:
            return .cancelled
        case .authenticationFailed:
            // The finger did not match and macOS already said so in its own UI.
            return .cancelled
        case .userFallback:
            // Reached only when the password escalation itself was declined or unavailable;
            // treated as a cancel so it cannot be mistaken for an authorization.
            return .cancelled
        default:
            return .failed(error.localizedDescription)
        }
    }

    private static func biometryName(_ context: LAContext) -> String {
        switch context.biometryType {
        case .touchID: return "Touch ID"
        case .faceID: return "Face ID"
        case .opticID: return "Optic ID"
        default: return "Biometrics"
        }
    }
}

/// Scripted authenticator for tests. Never used by the app.
public final class StubBiometricAuthenticator: BiometricAuthenticating {
    public var stubbedAvailability: BiometricGate.Availability
    public var stubbedSetupHint: BiometricGate.SetupHint = .none
    /// Outcomes handed out in order; the last one repeats once exhausted.
    public var scriptedOutcomes: [BiometricGate.Outcome]
    public private(set) var evaluateCount = 0
    public private(set) var invalidateCount = 0
    public private(set) var lastReason: String?

    public init(
        availability: BiometricGate.Availability = .biometry("Touch ID"),
        outcomes: [BiometricGate.Outcome] = [.authorized]
    ) {
        stubbedAvailability = availability
        scriptedOutcomes = outcomes
    }

    public func availability() -> BiometricGate.Availability { stubbedAvailability }

    public func setupHint() -> BiometricGate.SetupHint { stubbedSetupHint }

    public func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
        lastReason = reason
        let outcome = scriptedOutcomes.count > 1
            ? scriptedOutcomes.removeFirst()
            : (scriptedOutcomes.first ?? .authorized)
        evaluateCount += 1
        completion(outcome)
    }

    public func invalidate() { invalidateCount += 1 }
}
