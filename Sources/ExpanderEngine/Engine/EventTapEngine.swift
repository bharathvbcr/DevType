import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Typed reason why a matched snippet expansion was refused or aborted before delivery.
public enum ExpansionRefusalReason: String, CaseIterable, Equatable, Sendable {
    /// Live Secure Input check blocked expansion in a protected field.
    case secureInputLive
    /// Deferred AX / permission gate blocked the expansion.
    case gateRefused
    /// Focus moved to a different application before injection.
    case focusMoved
    /// Snippet macros or script execution failed to render.
    case renderFailed
    /// InjectionPlanner refused due to missing Accessibility / Post Events permissions.
    case plannerRefused
    /// Typed AI transform expansion was refused before delivery.
    case aiTransformRefused
    /// Inline `%key:` macro appeared mid-text and was refused.
    case inlineKeyRefused
    /// User typed additional keys after the expansion was armed.
    case userInputAfterArm
    /// Fill-in panel was cancelled or could not be presented.
    case fillInAborted
    /// Trigger conflict picker was cancelled or target focus could not be restored.
    case conflictPickerCancelled
    /// TextInjectionPipeline refused delivery (for example target changed or unsafe paste).
    case pipelineRefused
    /// TextInjectionPipeline failed silently without delivering text.
    case pipelineFailedSilent
}

/// Active temporary pause mode on `EventTapEngine`.
///
/// Unlike an indefinite user pause (`isEnabled = false`), temporary modes never persist
/// `ProcessIdentity.userPausedDefaultsKey` across app relaunch and clear automatically on timer
/// expiry, app switch, or after suppressing a single matched expansion.
public enum TemporaryPauseMode: Equatable, Sendable {
    /// Expansion is paused until `until`, then resumes automatically.
    case timed(until: Date)
    /// Expansion is paused until a different non-DevType application activates.
    case untilAppSwitch(originBundleID: String?, originPID: pid_t?)
    /// Expansion stays enabled, but the next matched trigger is suppressed once and then cleared.
    case skipNextExpansion
}

/// Decision returned by a passive caret overlay hook on the event-tap thread.
///
/// Must be computed synchronously without AppKit or AX IPC.
public enum PassiveOverlayKeyDecision: Equatable, Sendable {
    /// No passive overlay is active; process the keystroke normally.
    case ignore
    /// The passive overlay consumed bare `Tab` (accept) or bare `Esc` (dismiss); swallow the key.
    case consume
    /// The passive overlay dismissed on a non-accepting keystroke; pass the keystroke through.
    case passThrough
}

/// Decision returned by the non-activating trigger autocomplete key hook on `TapRunLoopThread`.
///
/// Must be computed synchronously under `UnfairLock` with zero AppKit calls or AX IPC.
public enum TriggerAutocompleteKeyDecision: Equatable, Sendable {
    /// Popup is hidden or does not handle this key; pass through to normal typing and matching.
    case ignore
    /// Popup consumed the key (e.g. Up/Down selection navigation) while preserving `ringBuffer`
    /// so subsequent typing or Backspace continues filtering the same partial prefix.
    case consumeKeepBuffer
    /// Popup consumed the key (e.g. Accept via Tab/Return/⌘1–⌘9 or Dismiss via Escape) and
    /// cleared the active prefix buffer.
    case consumeResetBuffer
}

/// Reason why the inline trigger autocomplete popup was dismissed.
public enum TriggerAutocompleteDismissReason: Equatable, Sendable {
    case accepted
    case escapeKey
    case noCandidates
    case exactMatchExpanded
    case mouseDown
    case appSwitch
    case modalOverlayOpened
    case secureInput
    case mutedApp
    case bufferReset
    case disabled
    case explicit
}

/// Buffer-driven state transition delivered off `TapRunLoopThread` to the trigger autocomplete coordinator.
public enum TriggerAutocompleteBufferEvent: Equatable, Sendable {
    case updated(
        prefix: String,
        candidates: [TriggerPrefixCandidate],
        context: EventTapEngine.FrontmostContext
    )
    case dismissed(reason: TriggerAutocompleteDismissReason)
}

public final class EventTapEngine {
    public static let shared = EventTapEngine()

    // MARK: - §1.1 tap thread

    /// §1.1 kill switch. When `true` (default) the tap source is attached to a dedicated
    /// `userInteractive` thread's run loop instead of the main run loop, so a slow AX probe or a
    /// disk write on the callback path can no longer stall the whole system's keyboard.
    ///
    /// Flip it back with `defaults write com.devtype.app DevTypeUseDedicatedTapThread -bool NO`
    /// (read once at first use) or by assigning before `start()`.
    public static let useDedicatedTapThreadDefaultsKey = "DevTypeUseDedicatedTapThread"

    public static var useDedicatedTapThread: Bool = {
        let key = "DevTypeUseDedicatedTapThread"
        if UserDefaults.standard.object(forKey: key) != nil {
            return UserDefaults.standard.bool(forKey: key)
        }
        return true
    }()

    let tapThread = TapRunLoopThread()

    /// §1.11: `eventTapPort` / `runLoopSource` were mutated by `start`/`stop` and read by
    /// `reEnableTap()` (from the callback) and `checkTapHealth()` (main timer) with no lock at
    /// all, in a class where everything else is locked. Once §1.1 moves the callback off main
    /// that is a live data race, so they now sit behind their own lock.
    let tapLock = UnfairLock()
    var _eventTapPort: CFMachPort?
    var _runLoopSource: CFRunLoopSource?
    var _tapRunLoop: CFRunLoop?

    let processingQueue = DispatchQueue(label: "com.devtype.eventprocessing", qos: .userInteractive)

    // MARK: - Buffer / flags

    /// §2.4: `os_unfair_lock` (via `UnfairLock`) rather than `NSLock` — `NSLock` does not donate
    /// priority, so the userInteractive tap callback could block behind a utility-QoS file-watch
    /// thread holding this lock in the `snippets` setter.
    let lock = UnfairLock()
    /// Prefix-debounce state. Owns its own lock and serializes every hold transition — see
    /// `HeldExpansionCoordinator` for the interleavings this closes. Lock ordering: paths may
    /// take `lock` then the coordinator's lock (never nested the other way — the coordinator
    /// never calls out), so the pair cannot deadlock.
    let heldCoordinator = HeldExpansionCoordinator<HeldPayload>()
    /// §2.3: a real fixed-capacity ring. The old "ring buffer" was an `Array` plus
    /// `removeFirst(...)` — an O(n) memmove on every keystroke at steady state.
    var ringBuffer = CharacterRingBuffer(capacity: EventTapEngine.maxBufferCapacity)
    var layoutBuffer = LayoutBuffer()
    /// §3.9: longest trigger the buffer can hold. Anything longer can never fire —
    /// see `overlongTriggerDiagnostics()`.
    public static let maxBufferCapacity = 64
    /// Separate RAM-only typing context capacity for proactive completions.
    /// Kept isolated from the 64-char `ringBuffer` so `AbbreviationMatcher` and
    /// `TypedRepetitionDetector` remain completely unchanged.
    public static let proactiveContextBufferCapacity = 512
    /// Separate RAM-only typing context ring buffer (never persisted to disk or logged).
    /// Guarded by `lock`.
    var proactiveContextBuffer = CharacterRingBuffer(
        capacity: EventTapEngine.proactiveContextBufferCapacity
    )
    /// UTF-16 units fetched per keyDown. Stack scratch, not a heap allocation (§2.3).
    static let unicodeScratchCapacity = 128
    /// UTF-16 length of the most recent keyDown that appended to the buffer (for AX erase math).
    var lastEventUTF16Count: Int = 1

    /// Lightweight tap-thread tracker for dead-key composition (`length == 0` on a real `.literal`
    /// key). Preserves `ringBuffer` across a single dead key while disarming blind undo, and flags
    /// a buffer reset if composition times out or a second dead key chains before text commits.
    struct DeadKeyCompositionState: Equatable {
        static let defaultTimeout: TimeInterval = 2.0

        private(set) var deadline: Date?

        var isPending: Bool { deadline != nil }

        enum DeadKeyOutcome: Equatable {
            /// First dead key armed a composition deadline; keep `ringBuffer` intact.
            case armed
            /// A second dead key arrived before composition finished; clear `ringBuffer`.
            case clearBuffer
        }

        enum CommitOutcome: Equatable {
            /// No pending dead key, or a valid non-empty character committed before the deadline.
            case keepBuffer
            /// A pending dead key timed out or was cancelled by delete; clear `ringBuffer`.
            case clearBuffer
        }

        mutating func recordDeadKey(at now: Date, timeout: TimeInterval = Self.defaultTimeout) -> DeadKeyOutcome {
            if deadline != nil {
                deadline = nil
                return .clearBuffer
            }
            deadline = now.addingTimeInterval(timeout)
            return .armed
        }

        mutating func recordCommittedText(at now: Date) -> CommitOutcome {
            guard let activeDeadline = deadline else { return .keepBuffer }
            deadline = nil
            return now <= activeDeadline ? .keepBuffer : .clearBuffer
        }

        mutating func recordDelete() -> CommitOutcome {
            guard deadline != nil else { return .keepBuffer }
            deadline = nil
            return .clearBuffer
        }

        mutating func reset() {
            deadline = nil
        }
    }

    /// Pending dead-key composition state. Guarded by `lock`.
    var deadKeyComposition = DeadKeyCompositionState()

    var _isEnabled: Bool = true
    /// Active temporary pause mode (timed, until app switch, or skip-next). Guarded by `lock`.
    var _temporaryPauseMode: TemporaryPauseMode?
    /// One-shot auto-resume timer for `.timed(until:)`. Guarded by `lock`.
    var _temporaryPauseTimer: DispatchSourceTimer?
    /// Monotonic token invalidating stale timer callbacks after cancellation or reschedule. Guarded by `lock`.
    var _temporaryPauseToken: UInt64 = 0
    var _isTapRunning: Bool = false
    /// Desired tap state set by `start()` and cleared only by an explicit `stop()`. Keeps the
    /// health monitor retrying with backoff after a transient `start()` failure instead of
    /// permanently halting recovery when `_isTapRunning` drops to `false`.
    var _wantsTapRunning: Bool = false
    /// Latched by the first `start()`, never cleared: the question it answers is "has this
    /// process ever asked?", and a later stop does not make the answer no again.
    var _hasAttemptedTapStart: Bool = false
    var _isExpanding: Bool = false
    /// §8.3: keystrokes typed while an expansion is in flight, held so they cannot land ahead of
    /// the paste. Guarded by `lock` — mutated from the tap callback and from `endExpansion`.
    var _typeAhead = TypeAheadBuffer()
    /// True from the moment `endExpansion` seeds the ring with replayed type-ahead until the last
    /// of those characters has been posted. A real key in that gap lands in the field before or
    /// after them, and the buffer cannot know which, so such a key bypasses matching instead.
    /// Guarded by `lock`.
    var _replayInFlight = false
    /// Nested suspend depth (fill-in + inline search / AI panels). Matching is skipped while > 0.
    var _matchingSuspendCount: Int = 0
    /// Live suspension owners, newest last, for `matchingSuspensionDiagnostics()`. A leaked
    /// suspension is invisible in every other counter — the tap still runs, the engine is still
    /// enabled, permissions are still granted, and not one snippet expands.
    var _matchingSuspendOwners: [(id: UUID?, reason: String, since: Date)] = []
    /// Events forwarded synchronously on the tap thread to a passive non-activating overlay
    /// (such as `.ghostText`). Bare `Tab` and bare `Esc` may be consumed by returning `true`;
    /// mouse down and non-accepting keystrokes dismiss the overlay while passing through.
    public enum PassiveOverlayKeyEvent: Equatable, Sendable {
        case acceptTab
        case dismissEscape
        case dismissOtherKey
        case dismissMouseDown
    }

    var _isSecureInputActive: Bool = false
    var _onEscapeKey: (@Sendable () -> Bool)?
    var _onProactiveCompletionKey: (@Sendable (ProactiveCompletionKeyAction) -> Bool)?
    var _onProactiveCompletionTriggered: (@Sendable (ProactiveCompletionScheduleRequest) -> Void)?
    var _onProactiveCompletionCancelled: (@Sendable (ProactiveCompletionCancelReason) -> Void)?
    var _proactiveCompletionEnabledProvider: @Sendable () -> Bool = {
        AIPreferences.isProactiveCompletionEnabled
    }
    var _proactiveCompletionAllowedProvider: @Sendable (String) -> Bool = {
        AIPreferences.isProactiveCompletionAllowed(bundleID: $0)
    }
    var _onPassiveOverlayEvent: (@Sendable (PassiveOverlayKeyEvent) -> Bool)?
    var _onPassiveOverlayKey: (@Sendable (_ keyCode: Int64, _ flags: CGEventFlags, _ isAutorepeat: Bool) -> PassiveOverlayKeyDecision)?
    var _onPassiveOverlayMouseDown: (@Sendable () -> Void)?
    var _onTriggerAutocompleteKey: (@Sendable (_ keyCode: Int64, _ flags: CGEventFlags, _ isAutorepeat: Bool) -> TriggerAutocompleteKeyDecision)?
    var _onTriggerAutocompleteMouseDown: (@Sendable () -> Void)?
    var _onTriggerAutocompleteBufferChanged: (@Sendable (TriggerAutocompleteBufferEvent) -> Void)?
    var _isTriggerAutocompleteVisibleProvider: (@Sendable () -> Bool)?
    var _triggerAutocompleteEnabledProvider: @Sendable () -> Bool = {
        TriggerAutocompletePreferences.isEnabled
    }
    var _triggerAutocompleteMinPrefixLengthProvider: @Sendable () -> Int = {
        TriggerAutocompletePreferences.minPrefixLength
    }
    var _onExpansionRefused: ((ExpansionRefusalReason) -> Void)?
    var _onMutedContextChanged: ((Bool) -> Void)?
    var _onPauseStateChanged: ((TemporaryPauseMode?) -> Void)?

    /// Dedicated pause-debounced scheduler for proactive completions (runs off `TapRunLoopThread`).
    public var proactiveCompletionScheduler = ProactiveCompletionScheduler()

    // MARK: - §2.1 cached matcher

    /// §2.1 / §2.4: read-mostly `(snippets, matcher)` state, swapped as one immutable reference.
    /// The callback copies a single class pointer out from under this lock and never rebuilds
    /// anything — the matcher used to be reconstructed from scratch on *every keystroke*.
    let matchStateLock = UnfairLock()
    var _matchSnapshot: SnippetMatchSnapshot = .empty
    var _snapshotRevision: UInt64 = 0
    /// Serializes matcher builds started on the main thread. The `snippets` setter stays
    /// synchronous; only `applySnippetSnapshot` hops, and only when the caller is main.
    let snapshotQueue = DispatchQueue(label: "com.devtype.snippet-snapshot", qos: .userInitiated)
    var _lastSnippetSnapshotBuiltOnMain = false

    /// The library **before** secrets are filtered out, for diagnostics only — see
    /// `silentNoExpandDiagnostics()`. Never read by the matcher or the keystroke path.
    let libraryLock = UnfairLock()
    var _fullLibrary: [SnippetModel] = []

    // MARK: - §2.3 cached frontmost context

    /// Everything the callback needs that would otherwise cost AppKit / Carbon IPC per keystroke.
    /// With §1.1 moving the callback off the main thread these caches are **mandatory**
    /// (`NSWorkspace` is AppKit), not merely an optimization.
    public struct FrontmostContext: Equatable, Sendable {
        public typealias URLCacheKey = BrowserURLCacheKey

        public var bundleID: String?
        /// Frontmost application's localized display name, cached on the main thread during app
        /// activation so `{{app}}` / `%app%` macros never query `NSWorkspace` off-main.
        public var appName: String?
        /// PWA-canonicalized bundle ID (`AXWriteCapabilityStore.canonicalBundleID(_:)`).
        public var canonicalBundleID: String?
        public var processID: pid_t?
        /// Frontmost application's executable path, cached on the main thread during app activation
        /// so `filter_exec` rules evaluate safely off-main with zero AppKit calls.
        public var executablePath: String?
        /// Active window title tracked via `AXObserver` (`kAXTitleAttribute`, 50 ms timeout).
        public var windowTitle: String?
        /// Cached active browser tab URL resolved via `BrowserURLBridge`, if applicable.
        public var browserURL: String?
        /// `AppRuleStore` block verdict for `bundleID`; refreshed on app switch and rule changes.
        public var isMuted: Bool
        /// True when `AppRuleStore` allows expansion for `bundleID`.
        public var isExpansionAllowed: Bool { !isMuted }
        /// Optional per-app `ExpansionPolicy` override from `AppRuleStore`; refreshed on app switch
        /// and rule changes so the tap thread never hits locks or disk.
        public var expansionPolicyOverride: ExpansionPolicy?
        /// Dedicated terminal app — a pure bundle-ID set lookup, no AX and no NSWorkspace.
        public var isTerminal: Bool
        /// Precompiled delimiter set matching `expansionPolicyOverride`, cached off the tap thread.
        public var compiledDelimiterSet: CompiledDelimiterSet?
        /// True when `AppRuleStore` contains an active URL context rule matching `bundleID` (or all
        /// browsers), cached off the tap thread so cold-miss verification never acquires store locks.
        public var hasPendingURLAppRules: Bool
        /// True when a site or window rule that blocks could apply here but the URL or title it
        /// needs is unknown. Expansion verifies first, and other tap features treat it as muted.
        public var isMuteUndetermined: Bool
        /// True when the window is known to have no title, as opposed to `windowTitle` being unread.
        public var hasBlankWindowTitle: Bool

        /// Title and URL in the form app rules expect, where an empty title means "has none".
        public var sourceContext: AppSourceContext {
            AppSourceContext(
                windowTitle: windowTitle ?? (hasBlankWindowTitle ? "" : nil),
                browserURL: browserURL
            )
        }

        /// True when text in this window must be left alone: muted, or possibly muted.
        public var isMutedOrUndetermined: Bool { isMuted || isMuteUndetermined }

        /// True when an app rule needs a page address or window title that is still unknown.
        var needsAppRuleVerification: Bool {
            isMuteUndetermined || (browserURL == nil && hasPendingURLAppRules)
        }

        /// Cache key pairing `(processID, windowTitle)` for in-memory browser URL lookup.
        public var urlCacheKey: URLCacheKey? {
            guard let processID, processID > 0 else { return nil }
            return URLCacheKey(processID: processID, windowTitle: windowTitle ?? "")
        }

        public init(
            bundleID: String? = nil,
            appName: String? = nil,
            canonicalBundleID: String? = nil,
            processID: pid_t? = nil,
            executablePath: String? = nil,
            windowTitle: String? = nil,
            browserURL: String? = nil,
            isMuted: Bool = false,
            isTerminal: Bool = false,
            expansionPolicyOverride: ExpansionPolicy? = nil,
            compiledDelimiterSet: CompiledDelimiterSet? = nil,
            hasPendingURLAppRules: Bool = false,
            isMuteUndetermined: Bool = false,
            hasBlankWindowTitle: Bool = false
        ) {
            self.bundleID = bundleID
            self.appName = appName
            self.canonicalBundleID = canonicalBundleID
                ?? bundleID.map { AXWriteCapabilityStore.canonicalBundleID($0) }
            self.processID = processID
            self.executablePath = executablePath
            self.windowTitle = windowTitle
            self.browserURL = browserURL
            self.isMuted = isMuted
            self.isTerminal = isTerminal
            self.expansionPolicyOverride = expansionPolicyOverride
            self.compiledDelimiterSet = compiledDelimiterSet
                ?? expansionPolicyOverride.map { CompiledDelimiterSet($0.delimiterSet) }
            self.hasPendingURLAppRules = hasPendingURLAppRules
            self.isMuteUndetermined = isMuteUndetermined
            self.hasBlankWindowTitle = hasBlankWindowTitle
        }
    }

    let contextLock = UnfairLock()
    var _frontmostContext = FrontmostContext()
    /// Last context of another app, kept while DevType itself is frontmost. Under `contextLock`.
    var _lastExternalContext: FrontmostContext?
    /// Rules consulted for mutes and trigger overrides (injectable for tests).
    var appRuleStore: AppRuleStore = .shared
    /// Reads the focused window's title when a rule needs it and none is cached (injectable for
    /// tests). Never called on the tap thread.
    var windowTitleReader: (pid_t) -> String? = { EventTapEngine.liveWindowTitle(pid: $0) }
    /// Local-first Apple Events browser URL bridge (injectable for tests).
    var browserURLBridge: BrowserURLBridge = .shared
    /// Demand-driven policy deciding when to refresh `FrontmostContext.browserURL` and in which mode.
    var browserURLResolutionPolicy = BrowserURLResolutionPolicy()
    /// Injectable AI enablement seam for `BrowserURLResolutionPolicy` (defaults to `AIPreferences.isEnabled`).
    var isAIContextEnabledProvider: () -> Bool = { AIPreferences.isEnabled }
    /// Injectable live Secure Event Input seam for `BrowserURLResolutionPolicy`.
    var isSecureInputActiveProvider: () -> Bool = { AXContextChecker.isSecureEventInputEnabledLive() }
    /// Shared script macro policy and async execution coordinator (injectable for tests).
    var scriptExecutionCoordinator: ScriptMacroExecutionCoordinator = .shared
    /// Main-runloop `AXObserver` tracking focused window and title changes for the frontmost app.
    var axWindowObserver: AXObserver?
    var axObservedPID: pid_t?
    var axObservedWindow: AXUIElement?
    /// Cached `KeyboardLayoutState.shared.snapshot().isTwoSetKorean`. The tap used to call
    /// `TISCopyCurrentKeyboardInputSource` + a CFString bridge per key just to test a constant.
    var _allowPhysicalFallback = false
    var muteObserverInstalled = false

    // MARK: - §2.10 tap disable telemetry

    /// §2.10: per-reason counters for `tapDisabledBy…`. `byTimeout` means *our callback was too
    /// slow* and is the actionable one; `byUserInput` is the user/system disabling the tap.
    public struct TapDisableCounters: Equatable {
        public var byTimeout: Int = 0
        public var byUserInput: Int = 0
        public var reEnables: Int = 0
        public var escalatedReinstalls: Int = 0
        public var lastTimeoutAt: Date?
        public var lastUserInputAt: Date?

        public init() {}

        public var summaryLine: String {
            "Tap disables: byTimeout=\(byTimeout) byUserInput=\(byUserInput)"
                + " reEnables=\(reEnables) reinstalls=\(escalatedReinstalls)"
        }
    }

    public enum TapDisableReason: Equatable {
        /// `kCGEventTapDisabledByTimeout` — the callback exceeded the system budget.
        case timeout
        /// `kCGEventTapDisabledByUserInput`.
        case userInput
        case unspecified
    }

    /// Timeout disables inside `tapDisableEscalationWindow` before a plain re-enable is treated
    /// as insufficient and a full tap reinstall is attempted.
    public static let tapDisableEscalationThreshold = 3
    public static let tapDisableEscalationWindow: TimeInterval = 10.0
    public static let tapReinstallInitialBackoff: TimeInterval = 5.0
    public static let tapReinstallMaxBackoff: TimeInterval = 60.0
    public static let healthReinstallInitialBackoff: TimeInterval = 2.0
    public static let healthReinstallMaxBackoff: TimeInterval = 60.0

    let counterLock = UnfairLock()
    var _tapDisableCounters = TapDisableCounters()
    var _recentTimeoutStamps: [Date] = []
    var _nextReinstallAllowedAt: Date?
    var _reinstallBackoff: TimeInterval = EventTapEngine.tapReinstallInitialBackoff
    /// Guarded by `lock`: exponential backoff for health-monitor reinstall retries after transient
    /// `start()` failures.
    var _nextHealthReinstallAllowedAt: Date?
    var _healthReinstallBackoff: TimeInterval = EventTapEngine.healthReinstallInitialBackoff
    /// Optional test seam overriding `start()` during health-monitor reinstall attempts.
    var reinstallTapStarter: (() -> Bool)?
    /// Optional test seam overriding `PermissionCoordinator.shared.cachedSnapshot.blocksDefaultEventTap`.
    var blocksDefaultEventTapProbe: (() -> Bool)?

    /// §2.10: public so `DiagnosticReport` can print them.
    public var tapDisableCounters: TapDisableCounters {
        counterLock.withLock { _tapDisableCounters }
    }

    /// Event-time quiescence clock (boot nanos via CGEvent.timestamp).
    public let inputClock = InputClock()

    var appSwitchObserver: NSObjectProtocol?
    var layoutListener: UUID?
    var healthTimer: DispatchSourceTimer?
    /// How often to probe `CGEvent.tapIsEnabled` for silent inert taps (macOS TCC/re-sign class).
    let healthCheckInterval: TimeInterval = 2.0
    /// Kernel coalescing window for the health timer. The permission poll uses its own timer:
    /// a fully capable process can still lose the event tap, so the health check must keep
    /// running when the permission poll backs off.
    public static let healthCheckLeeway: DispatchTimeInterval = .milliseconds(500)

    /// Invoked on the main queue when health monitor clears / reinstalls a dead tap.
    public var onTapHealthChanged: (() -> Void)?

    /// Called on the main queue after a snippet expansion inject completes successfully.
    public var onExpansionSucceeded: ((SnippetModel) -> Void)?

    /// Called asynchronously on the main queue when a matched expansion is refused or aborted.
    /// Never blocks the `CGEventTap` thread.
    public var onExpansionRefused: ((ExpansionRefusalReason) -> Void)? {
        get { lock.withLock { _onExpansionRefused } }
        set { lock.withLock { _onExpansionRefused = newValue } }
    }

    /// Edge-triggered callback invoked asynchronously on the main queue when the frontmost
    /// application's effective muted state transitions.
    public var onMutedContextChanged: ((Bool) -> Void)? {
        get { lock.withLock { _onMutedContextChanged } }
        set { lock.withLock { _onMutedContextChanged = newValue } }
    }

    /// Invoked asynchronously on the main queue whenever temporary pause state or `isEnabled`
    /// changes (timed pause armed/expired, app-switch resume, skip-next armed/consumed, or manual toggle).
    public var onPauseStateChanged: ((TemporaryPauseMode?) -> Void)? {
        get { lock.withLock { _onPauseStateChanged } }
        set { lock.withLock { _onPauseStateChanged = newValue } }
    }

    func notifyExpansionRefused(_ reason: ExpansionRefusalReason) {
        let handler = lock.withLock { _onExpansionRefused }
        guard let handler else { return }
        DispatchQueue.main.async {
            handler(reason)
        }
    }

    func notifyMutedContextChanged(_ isMuted: Bool) {
        let handler = lock.withLock { _onMutedContextChanged }
        guard let handler else { return }
        DispatchQueue.main.async {
            handler(isMuted)
        }
    }

    func notifyPauseStateChanged(_ mode: TemporaryPauseMode?) {
        let handler = lock.withLock { _onPauseStateChanged }
        guard let handler else { return }
        DispatchQueue.main.async {
            handler(mode)
        }
    }

    /// Fires once when a phrase reaches `TypedRepetitionDetector.repeatThreshold`, so the app
    /// can offer to turn it into a snippet. Never fires unless the user switched the feature on
    /// *and* confirmed the consent prompt.
    public var onRepetitionNoticed: ((TypedRepetitionDetector.Candidate) -> Void)?

    /// User preference: disable the runtime trigger-conflict picker overlay and fall back to
    /// silent first-match-wins behavior. Conflict picking is enabled by default.
    public static let triggerConflictPickerDisabledDefaultsKey = "devtype.triggerConflictPicker.disabled"

    public static var isTriggerConflictPickerEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: triggerConflictPickerDisabledDefaultsKey) }
        set { UserDefaults.standard.set(!newValue, forKey: triggerConflictPickerDisabledDefaultsKey) }
    }

    /// Injectable seam reading `isTriggerConflictPickerEnabled` so tests can toggle behavior
    /// without mutating `UserDefaults.standard`.
    var triggerConflictPickerEnabledProvider: () -> Bool = {
        EventTapEngine.isTriggerConflictPickerEnabled
    }

    /// Present fill-in UI from the app target. `(title, fields, preview, completion)` — completion nil = cancel.
    public var presentFillIn: ((
        String,
        [FillField],
        @escaping ([Int: String]) -> FillInPreview,
        @escaping ([Int: String]?) -> Void
    ) -> Void)?

    /// Present the runtime trigger-conflict picker overlay from the app target when two or more
    /// in-scope snippets match the same typed trigger.
    /// Parameters: typed trigger text, colliding candidates in library order, armed target focus
    /// PID, and completion `(chosenSnippet, focusRestored)` where `chosenSnippet == nil` cancels.
    public var presentTriggerConflictPicker: ((
        _ triggerText: String,
        _ candidates: [SnippetModel],
        _ armedFocusPID: pid_t?,
        _ completion: @escaping (_ chosen: SnippetModel?, _ focusRestored: Bool) -> Void
    ) -> Void)?

    /// Typed-path / off-pipeline AI handoff. App target presents the preview (or action)
    /// panel. Called on the main queue after the trigger erase has finished and expansion ended.
    /// Parameters: captured selection text, transform kind, source app for reactivation,
    /// optional custom instructions (snippet body for `.custom`), erased trigger to restore on cancel.
    public var presentAITransform: ((
        _ input: String,
        _ kind: AITransformKind,
        _ sourceApp: NSRunningApplication?,
        _ customInstructions: String?,
        _ restoreOnCancel: String?
    ) -> Void)?

    /// Localization key for the typed-AI path when selection is absent or stale.
    /// UI should show a hint that points the user at the AI hotkey / palette.
    public static let aiSelectionUnavailableHintKey = "ai.typed.selectionUnavailable"

    /// Localization key when a fresh cache exists but the host is weak-AX (Chrome/Slack/Electron).
    public static let aiWeakAXHintKey = "ai.typed.weakAX"

    /// Localization key when the snippet's transform is `.custom` but its body — which *is* the
    /// instruction set for `.custom` — is blank.
    public static let aiCustomInstructionsMissingHintKey = "ai.typed.customInstructionsMissing"

    /// Titles paired with the hints above. A missing-instructions refusal is not a selection
    /// problem, and telling the user "No Selection" when their selection was fine sends them
    /// looking in the wrong place.
    public static let aiSelectionHintTitleKey = "ai.alert.noSelection.title"
    public static let aiRefusedHintTitleKey = "ai.alert.failed.title"

    /// Typed AI path: refused before anything was erased. Invoked on the main queue with a
    /// title key and a message key (see the `ai.typed.*` keys above).
    public var presentAITransformHint: ((_ titleKey: String, _ messageKey: String) -> Void)?

    /// Non-blocking failure / block hint for shell & script macros. Invoked on the main queue
    /// with a title localization key and a message localization key so the app can display a
    /// toast without stealing focus or inserting partial output.
    public var presentScriptMacroHint: ((_ titleKey: String, _ messageKey: String) -> Void)?

    /// Synchronous hook invoked on the tap thread when a bare, non-autorepeat Escape keyDown
    /// arrives. Returning `true` consumes and swallows Escape after resetting the buffer and
    /// clearing the last expansion record; returning `false` lets Escape pass through normally.
    /// Must be fast and non-blocking (no AppKit or synchronous IPC on the tap thread).
    public var onEscapeKey: (@Sendable () -> Bool)? {
        get { lock.withLock { _onEscapeKey } }
        set { lock.withLock { _onEscapeKey = newValue } }
    }

    /// Synchronous lock-guarded hook invoked on the tap thread for passive overlays (`.ghostText`).
    /// Returning `true` for `.acceptTab` or `.dismissEscape` swallows the key event without
    /// leaking it to the frontmost app; `.dismissOtherKey` and `.dismissMouseDown` notify the
    /// overlay to clear while always passing the event through.
    public var onPassiveOverlayEvent: (@Sendable (PassiveOverlayKeyEvent) -> Bool)? {
        get { lock.withLock { _onPassiveOverlayEvent } }
        set { lock.withLock { _onPassiveOverlayEvent = newValue } }
    }

    /// Synchronous lock-guarded hook invoked on the tap thread for passive caret overlays
    /// (such as `GhostTextHUDPanel`). Returning `.consume` swallows bare `Tab` or bare `Esc`
    /// without leaking the key to the host app; `.passThrough` dismisses stale pills while
    /// keeping normal typing and snippet matching uninterrupted.
    /// Must be fast and non-blocking (no AppKit or synchronous AX IPC on the tap thread).
    public var onPassiveOverlayKey: (
        @Sendable (_ keyCode: Int64, _ flags: CGEventFlags, _ isAutorepeat: Bool) -> PassiveOverlayKeyDecision
    )? {
        get { lock.withLock { _onPassiveOverlayKey } }
        set { lock.withLock { _onPassiveOverlayKey = newValue } }
    }

    /// Synchronous lock-guarded hook invoked on the tap thread whenever a mouse-down event
    /// moves the caret, allowing passive caret overlays to dismiss immediately.
    /// Must be fast and non-blocking (no AppKit or synchronous AX IPC on the tap thread).
    public var onPassiveOverlayMouseDown: (@Sendable () -> Void)? {
        get { lock.withLock { _onPassiveOverlayMouseDown } }
        set { lock.withLock { _onPassiveOverlayMouseDown = newValue } }
    }

    /// Synchronous lock-guarded hook invoked on `TapRunLoopThread` while the caret-anchored
    /// trigger autocomplete popup is visible. Must never touch AppKit or AX IPC.
    public var onTriggerAutocompleteKey: (
        @Sendable (_ keyCode: Int64, _ flags: CGEventFlags, _ isAutorepeat: Bool) -> TriggerAutocompleteKeyDecision
    )? {
        get { lock.withLock { _onTriggerAutocompleteKey } }
        set { lock.withLock { _onTriggerAutocompleteKey = newValue } }
    }

    /// Synchronous lock-guarded mouse-down hook invoked on `TapRunLoopThread` so trigger
    /// autocomplete dismisses immediately when the user clicks elsewhere.
    public var onTriggerAutocompleteMouseDown: (@Sendable () -> Void)? {
        get { lock.withLock { _onTriggerAutocompleteMouseDown } }
        set { lock.withLock { _onTriggerAutocompleteMouseDown = newValue } }
    }

    /// Lock-guarded callback invoked on `TapRunLoopThread` when typing, backspacing, buffer
    /// resets, or exact matches update or dismiss trigger autocomplete candidates.
    /// Implementations must only update lock-guarded state synchronously and dispatch UI work
    /// asynchronously to the main queue.
    public var onTriggerAutocompleteBufferChanged: (@Sendable (TriggerAutocompleteBufferEvent) -> Void)? {
        get { lock.withLock { _onTriggerAutocompleteBufferChanged } }
        set { lock.withLock { _onTriggerAutocompleteBufferChanged = newValue } }
    }

    /// Lock-guarded visibility probe used on `TapRunLoopThread` so proactive AI completions
    /// are suppressed whenever trigger autocomplete is active.
    public var isTriggerAutocompleteVisibleProvider: (@Sendable () -> Bool)? {
        get { lock.withLock { _isTriggerAutocompleteVisibleProvider } }
        set { lock.withLock { _isTriggerAutocompleteVisibleProvider = newValue } }
    }

    /// Testable provider for whether inline trigger autocomplete is enabled (defaults to
    /// `TriggerAutocompletePreferences.isEnabled`).
    public var triggerAutocompleteEnabledProvider: @Sendable () -> Bool {
        get { lock.withLock { _triggerAutocompleteEnabledProvider } }
        set { lock.withLock { _triggerAutocompleteEnabledProvider = newValue } }
    }

    /// Testable provider for the minimum prefix length before inline trigger autocomplete opens
    /// (defaults to `TriggerAutocompletePreferences.minPrefixLength`).
    public var triggerAutocompleteMinPrefixLengthProvider: @Sendable () -> Int {
        get { lock.withLock { _triggerAutocompleteMinPrefixLengthProvider } }
        set { lock.withLock { _triggerAutocompleteMinPrefixLengthProvider = newValue } }
    }

    // MARK: - Voice modifier push-to-talk & Escape swallow

    let voiceTriggerLock = UnfairLock()
    var _voiceTriggerMachine = VoiceModifierTriggerStateMachine()
    var _voiceHoldTimer: DispatchSourceTimer?
    var _isVoiceSessionActive: Bool = false

    /// Dispatched asynchronously on the main queue when a bound single modifier is held past the
    /// hold threshold in Hold to Talk or Hybrid mode.
    public var onVoiceHoldStart: (() -> Void)?
    /// Dispatched asynchronously on the main queue when a held modifier is released.
    public var onVoiceHoldRelease: (() -> Void)?
    /// Dispatched asynchronously on the main queue when a quick tap (Hybrid) or tap (Toggle) starts
    /// hands-free dictation.
    public var onVoiceHandsFreeStart: (() -> Void)?
    /// Dispatched asynchronously on the main queue when a second tap stops hands-free dictation.
    public var onVoiceHandsFreeStop: (() -> Void)?

    /// Key action intercepted by the tap while a proactive completion chip is visible.
    public enum ProactiveCompletionKeyAction: Equatable, Sendable {
        /// Bare `Tab`: accept the full completion suggestion.
        case acceptFull
        /// `Option+Right`: accept the next word of the completion suggestion.
        case acceptNextWord
        /// Bare `Escape`: dismiss the completion suggestion.
        case dismiss
    }

    /// Optional non-activating key-intercept handler for an active proactive completion chip.
    /// Invoked on `TapRunLoopThread` ONLY for `Tab`, `Option+Right`, or bare `Escape`.
    /// Return `true` ONLY when a completion chip is currently visible and consumed the key;
    /// return `false` to pass the key through unmodified.
    public var onProactiveCompletionKey: (@Sendable (ProactiveCompletionKeyAction) -> Bool)? {
        get { lock.withLock { _onProactiveCompletionKey } }
        set { lock.withLock { _onProactiveCompletionKey = newValue } }
    }

    /// Invoked off `TapRunLoopThread` when the pause-debounced proactive completion timer fires.
    public var onProactiveCompletionTriggered: (@Sendable (ProactiveCompletionScheduleRequest) -> Void)? {
        get { lock.withLock { _onProactiveCompletionTriggered } }
        set { lock.withLock { _onProactiveCompletionTriggered = newValue } }
    }

    /// Invoked off `TapRunLoopThread` when pending/active proactive completion state is cancelled.
    public var onProactiveCompletionCancelled: (@Sendable (ProactiveCompletionCancelReason) -> Void)? {
        get { lock.withLock { _onProactiveCompletionCancelled } }
        set { lock.withLock { _onProactiveCompletionCancelled = newValue } }
    }

    /// Snapshot of the RAM-only 512-character proactive completion context buffer.
    public var proactiveContextBufferSnapshot: String {
        lock.withLock { String(proactiveContextBuffer.makeArray()) }
    }

    /// Clears the RAM-only 512-character proactive completion buffer and cancels any pending timer.
    public func clearProactiveContextBuffer(reason: ProactiveCompletionCancelReason = .manual) {
        lock.withLock {
            proactiveContextBuffer.removeAll()
        }
        cancelProactiveCompletionSchedule(reason: reason)
    }

    func cancelProactiveCompletionSchedule(reason: ProactiveCompletionCancelReason) {
        let onCancel = lock.withLock { _onProactiveCompletionCancelled }
        proactiveCompletionScheduler.cancel(reason: reason, onCancel: onCancel)
    }

    public var isVoiceSessionActive: Bool {
        voiceTriggerLock.withLock { _isVoiceSessionActive }
    }

    public func configureVoiceTrigger(
        modifier: VoiceModifierKey?,
        activationMode: VoicePreferences.ActivationMode,
        shortcutsDisabled: Bool,
        holdThresholdSeconds: TimeInterval = 0.25
    ) {
        let config = VoiceModifierTriggerStateMachine.Configuration(
            boundModifier: modifier,
            activationMode: activationMode,
            shortcutsDisabled: shortcutsDisabled,
            holdThresholdSeconds: holdThresholdSeconds
        )
        voiceTriggerLock.withLock {
            let action = _voiceTriggerMachine.updateConfiguration(config)
            if case .cancelHoldTimer = action {
                cancelVoiceHoldTimerLocked()
            }
        }
    }

    public func setVoiceSessionActive(_ active: Bool) {
        voiceTriggerLock.withLock {
            _isVoiceSessionActive = active
            if !active {
                let action = _voiceTriggerMachine.notifySessionEnded()
                if case .cancelHoldTimer = action {
                    cancelVoiceHoldTimerLocked()
                }
            }
        }
    }

    public func notifyVoiceSessionLockedHandsFree() {
        voiceTriggerLock.withLock {
            _voiceTriggerMachine.notifySessionLockedHandsFree()
        }
    }

    public func resetVoiceTriggerState() {
        voiceTriggerLock.withLock {
            let action = _voiceTriggerMachine.notifySessionEnded()
            if case .cancelHoldTimer = action {
                cancelVoiceHoldTimerLocked()
            }
        }
    }

    /// Keycodes that desync the ring buffer. Return/Tab intentionally omitted — DevType may
    /// treat them as terminators and swallow (unlike SnipKey listenOnly clearBuffer).
    public static let bufferResetKeyCodes: Set<Int64> = [
        53, 115, 116, 117, 119, 121, 123, 124, 125, 126,
        Int64(kVK_F1), Int64(kVK_F2), Int64(kVK_F3), Int64(kVK_F4), Int64(kVK_F5),
        Int64(kVK_F6), Int64(kVK_F7), Int64(kVK_F8), Int64(kVK_F9), Int64(kVK_F10),
        Int64(kVK_F11), Int64(kVK_F12), Int64(kVK_F13), Int64(kVK_F14), Int64(kVK_F15),
        Int64(kVK_F16), Int64(kVK_F17), Int64(kVK_F18), Int64(kVK_F19), Int64(kVK_F20)
    ]

    static let mouseDownTypes: Set<CGEventType> = [
        .leftMouseDown, .rightMouseDown, .otherMouseDown
    ]

    /// Keys that move the caret off a selection, or cancel it, without editing text: Escape, Home,
    /// Page Up, End, Page Down, and the arrows. Deliberately not `bufferResetKeyCodes` — a function
    /// key or a chord such as ⌘C leaves the selection standing.
    static let selectionDismissingKeyCodes: Set<Int64> = [53, 115, 116, 119, 121, 123, 124, 125, 126]

    /// Tells the selection cache the user dismissed their selection instead of typing over it.
    /// Called on the tap thread, so it may only take a short lock. Injectable so a test can observe
    /// it without touching the shared monitor.
    var onSelectionDismissed: () -> Void = { SelectionMonitor.shared.noteSelectionDismissed() }

    /// Posts one replayed type-ahead character. Injectable so a test can observe the replay
    /// without sending keystrokes to the machine it runs on; production always uses the HID poster.
    var typeAheadReplayPoster: (String) -> Void = { character in
        _ = HIDKeyPoster.shared.postUnicodeKeyEvent(unicode: character, keyCode: 0, flags: [])
    }

    /// The injection pipeline this engine drives: the one whose ledger its input revision, delivery
    /// window and undo record live in. A seam so a test owns that ledger instead of sharing the
    /// process-wide one.
    var pipeline: TextInjectionPipeline = .shared

    /// The wall clock the type-ahead hold is measured against. A seam so a test steps a window past
    /// its deadline instead of sleeping through it.
    var now: () -> Date = { Date() }

    /// Puts the swallowed terminator back when the type-ahead hold surrenders before the
    /// expansion wrote anything. Injectable for the same reason as `typeAheadReplayPoster`.
    /// Production posts it as the key it was (code and flags) through this engine's own
    /// `pipeline`, by HID only: this runs on the tap thread, where the AX-insert fallback's
    /// synchronous focus query must not. Its ledger has already settled the debt by the time this
    /// runs, so it posts through `repostSettledKey`, not the debt-checked entry. Nil uses that
    /// default.
    var swallowedKeyPoster: ((SwallowedKey) -> Void)?

    func postSurrenderedTerminator(_ key: SwallowedKey) {
        if let swallowedKeyPoster {
            swallowedKeyPoster(key)
        } else {
            // Runs inside the tap callback: HID only, never the AX fallback's synchronous IPC.
            _ = pipeline.repostSettledKey(key, allowAXFallback: false)
        }
    }

    /// The non-IPC Secure Input read the tap trusts over its polled flag. Injectable so a test can
    /// stage "the flag says secure, the system says otherwise" without owning the real state.
    var liveSecureInputProbe: () -> Bool = { AXContextChecker.isSecureEventInputEnabledLive() }

    /// Detector fed on phrase-ending keys when typed-repetition detection is active. Injectable
    /// so benchmarks and tests isolate state without mutating `TypedRepetitionDetector.shared`.
    var repetitionDetector: TypedRepetitionDetector = .shared

    /// External system reads made on the deferred expansion path (permissions, AX focus, expand
    /// gate, clipboard, frontmost PID, retry policy, clock, telemetry). Injectable for headless
    /// end-to-end benchmarks and tests.
    var expansionEnvironment: ExpansionEnvironment = .live

    /// Minimum spacing between proactive typing-start / focus-change prewarm triggers.
    var proactivePrewarmCooldown: TimeInterval = AITransformRouter.defaultPrewarmCooldown
    let proactivePrewarmLock = UnfairLock()
    var _lastProactivePrewarmAt: Date?
    /// Injectable AI-enabled check for proactive prewarming (production reads `AIPreferences.isEnabled`).
    var isAIEnabledProvider: @Sendable () -> Bool = { AIPreferences.isEnabled }
    /// Injectable asynchronous prewarm sink (production routes to `AITransformRouter.shared.prewarm`).
    var proactivePrewarmHandler: @Sendable (String) async -> Void = { trigger in
        await AITransformRouter.shared.prewarm(kind: .proofread, customInstructions: nil, trigger: trigger)
    }
    /// Injectable speculative cancellation sink invoked asynchronously on real keystrokes.
    var proactiveSpeculativeCancelHandler: @Sendable () -> Void = {
        _ = AITransformRouter.shared.cancelSpeculativeTransforms(reason: "keystroke")
    }

    let matchDropLock = UnfairLock()
    var _matchDrops = MatchDropCounters()

    let tapCallback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
        let engine = Unmanaged<EventTapEngine>.fromOpaque(refcon).takeUnretainedValue()
        // §1.1: this now runs on `TapRunLoopThread`, which (unlike the main run loop) does not
        // wrap each source callout in an autorelease pool of its own.
        return autoreleasepool { () -> Unmanaged<CGEvent>? in
            engine.handleTapEvent(type: type, event: event)
        }
    }

    public init() {
        let paused = UserDefaults.standard.bool(forKey: ProcessIdentity.userPausedDefaultsKey)
        _isEnabled = !paused
        installAppSwitchObserver()
        installInputSourceObserver()
        installMuteListObserver()
        refreshInputSourceCache()
        KeyboardLayoutState.shared.refreshOnMain()
        primeFrontmostContext()
    }

    deinit {
        lock.withLock {
            cancelTemporaryPauseTimerLocked()
        }
        voiceTriggerLock.withLock {
            cancelVoiceHoldTimerLocked()
        }
        removeAppSwitchObserver()
        removeAXWindowObserver()
        removeInputSourceObserver()
        // §1.1: the worker parks in `CFRunLoopRun()` and keeps itself alive; without this a
        // discarded engine (tests) would leak a running thread.
        tapThread.shutdown()
    }
}
