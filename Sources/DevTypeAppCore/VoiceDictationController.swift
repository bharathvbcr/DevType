import AppKit
import ExpanderEngine

private struct RecoveredVoiceActivityMetadata: Sendable {
    let sessionID: VoiceSessionID
    let timestamp: Date
    let characterCount: Int
}

private struct RetryableVoiceAICommand: @unchecked Sendable {
    let command: VoiceAICommand
    let input: String
    let replacing: SelectionReplacement?
    let destination: NSRunningApplication?
}

/// Lock-owned state machine for the app-side start gesture. Permission prompts and coordinator
/// setup both suspend; treating those intervals as idle lets repeated hotkeys create overlapping
/// sessions and lets a late permission continuation resurrect an attempt the user stopped.
struct VoiceDictationLifecycle {
    typealias Attempt = UInt64

    enum Phase: Equatable {
        case idle
        case preparing(attempt: Attempt)
        case awaitingPreflight(attempt: Attempt, holdReleased: Bool)
        case starting(attempt: Attempt)
        case active(attempt: Attempt)
        case finishing(attempt: Attempt)

        var attempt: Attempt? {
            switch self {
            case .idle: return nil
            case .preparing(let attempt), .awaitingPreflight(let attempt, _),
                 .starting(let attempt), .active(let attempt), .finishing(let attempt):
                return attempt
            }
        }
    }

    enum ToggleDecision: Equatable {
        case begin(attempt: Attempt)
        case cancelPreparation(attempt: Attempt)
        case stop(attempt: Attempt)
        case ignore
    }

    enum FinishDecision: Equatable {
        case none
        case cancelPreparation(attempt: Attempt)
        case stop(attempt: Attempt)
        case alreadyFinishing(attempt: Attempt)
    }

    private(set) var phase: Phase = .idle
    private var latestAttempt: Attempt = 0

    mutating func toggle() -> ToggleDecision {
        switch phase {
        case .idle:
            latestAttempt &+= 1
            if latestAttempt == 0 { latestAttempt = 1 }
            phase = .preparing(attempt: latestAttempt)
            return .begin(attempt: latestAttempt)
        case .preparing(let attempt), .awaitingPreflight(let attempt, _):
            phase = .idle
            return .cancelPreparation(attempt: attempt)
        case .starting(let attempt), .active(let attempt):
            phase = .finishing(attempt: attempt)
            return .stop(attempt: attempt)
        case .finishing:
            return .ignore
        }
    }

    mutating func beginIfIdle() -> Attempt? {
        guard phase == .idle else { return nil }
        latestAttempt &+= 1
        if latestAttempt == 0 { latestAttempt = 1 }
        phase = .preparing(attempt: latestAttempt)
        return latestAttempt
    }

    mutating func requestStop() -> FinishDecision {
        switch phase {
        case .idle:
            return .none
        case .preparing(let attempt), .awaitingPreflight(let attempt, _):
            phase = .idle
            return .cancelPreparation(attempt: attempt)
        case .starting(let attempt), .active(let attempt):
            phase = .finishing(attempt: attempt)
            return .stop(attempt: attempt)
        case .finishing(let attempt):
            return .alreadyFinishing(attempt: attempt)
        }
    }

    /// Releasing a held trigger while a modal preflight alert is open must not abort the attempt;
    /// remember the release so confirming the alert promotes the session into hands-free capture.
    mutating func requestHoldRelease() -> FinishDecision {
        switch phase {
        case .awaitingPreflight(let attempt, _):
            phase = .awaitingPreflight(attempt: attempt, holdReleased: true)
            return .none
        case .idle, .preparing, .starting, .active, .finishing:
            return requestStop()
        }
    }

    /// Suspends `.preparing` while a blocking modal preflight prompt is presented.
    @discardableResult
    mutating func enterModalPreflight(attempt: Attempt) -> Bool {
        guard phase == .preparing(attempt: attempt) else { return false }
        phase = .awaitingPreflight(attempt: attempt, holdReleased: false)
        return true
    }

    /// Resumes `.preparing` after a modal preflight prompt is confirmed. Returns whether a held
    /// trigger was released while the prompt was open, or `nil` if the attempt was cancelled.
    mutating func exitModalPreflight(attempt: Attempt) -> Bool? {
        guard case .awaitingPreflight(let activeAttempt, let holdReleased) = phase,
              activeAttempt == attempt else {
            return nil
        }
        phase = .preparing(attempt: attempt)
        return holdReleased
    }

    /// Cancel may escalate a Stop already waiting for capture setup, so `.finishing` remains an
    /// actionable result here rather than being ignored like another toggle.
    mutating func requestCancel() -> FinishDecision {
        switch requestStop() {
        case .alreadyFinishing(let attempt): return .stop(attempt: attempt)
        case let decision: return decision
        }
    }

    func isPreparing(attempt: Attempt) -> Bool {
        phase == .preparing(attempt: attempt)
    }

    func isLatestAttempt(_ attempt: Attempt) -> Bool {
        latestAttempt == attempt
    }

    mutating func beginCoordinatorStart(attempt: Attempt) -> SessionGeneration? {
        guard phase == .preparing(attempt: attempt) else { return nil }
        phase = .starting(attempt: attempt)
        return SessionGeneration(rawValue: attempt)
    }

    func mayEnterCoordinator(attempt: Attempt) -> Bool {
        phase == .starting(attempt: attempt)
    }

    @discardableResult
    mutating func coordinatorDidStart(attempt: Attempt) -> Bool {
        guard phase == .starting(attempt: attempt) else { return false }
        phase = .active(attempt: attempt)
        return true
    }

    /// Ends only the matching attempt. A late permission result or start failure from an older
    /// generation cannot clear a newer session.
    @discardableResult
    mutating func finish(attempt: Attempt) -> Phase? {
        guard phase.attempt == attempt else { return nil }
        let previous = phase
        phase = .idle
        return previous
    }

    mutating func finishCurrentSession() {
        phase = .idle
    }
}

/// Single-consumption identity for the asynchronous spoken-command transform that outlives its
/// voice session. A completed `.voiceCommandExecuted` session releases the ordinary dictation
/// lifecycle before the model answers, so that lifecycle cannot by itself reject a late result.
struct VoiceAITransformLifecycle {
    typealias Operation = UInt64

    private var nextOperation: Operation = 0
    private(set) var activeOperation: Operation?

    mutating func begin() -> Operation {
        nextOperation &+= 1
        if nextOperation == 0 { nextOperation = 1 }
        activeOperation = nextOperation
        return nextOperation
    }

    @discardableResult
    mutating func invalidate() -> Operation? {
        let invalidated = activeOperation
        activeOperation = nil
        return invalidated
    }

    mutating func claimCompletion(_ operation: Operation) -> Bool {
        guard activeOperation == operation else { return false }
        activeOperation = nil
        return true
    }

    func isActive(_ operation: Operation) -> Bool {
        activeOperation == operation
    }
}

/// Immutable identity and payload for the asynchronous correction-diff refinement. The terminal
/// callback has already released the active phase by the time this request runs, so freshness is
/// defined by the monotonically increasing attempt rather than by `phase` being non-idle.
struct VoiceCorrectionDiffRequest: Sendable {
    let attempt: VoiceDictationLifecycle.Attempt
    let finalText: String

    var generation: SessionGeneration { SessionGeneration(rawValue: attempt) }

    /// Resolves only this request's generation and rejects it again after the actor hop. The caller
    /// performs one final lock-owned check at the exact HUD mutation boundary, covering a newer
    /// attempt that begins after this method returns.
    func prepare(
        transcriptLookup: @escaping @Sendable (
            SessionGeneration
        ) async -> (raw: String, final: String)?,
        isLatestAttempt: @escaping @Sendable (VoiceDictationLifecycle.Attempt) -> Bool,
        onDiffMeasured: (@Sendable (Double) -> Void)? = nil
    ) async -> [TranscriptDiffEngine.Segment]? {
        guard !Task.isCancelled, isLatestAttempt(attempt) else { return nil }
        guard let transcripts = await transcriptLookup(generation) else { return nil }
        guard !Task.isCancelled, isLatestAttempt(attempt) else { return nil }

        let raw = transcripts.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw != finalText else { return nil }

        let diffStartNs = DispatchTime.now().uptimeNanoseconds
        let comparison = TranscriptDiffEngine.compare(
            verbatim: raw, cleaned: finalText,
            isCancelled: { Task.isCancelled || !isLatestAttempt(attempt) }
        )
        let diffMs = Double(DispatchTime.now().uptimeNanoseconds &- diffStartNs) / 1_000_000.0
        onDiffMeasured?(diffMs)
        switch comparison {
        case .compared(let segments):
            guard !Task.isCancelled, isLatestAttempt(attempt),
                  segments.contains(where: { $0.isCut }) else { return nil }
            return segments
        case .omitted(let reason):
            DevTypeLog.app.debug("[Voice] transcript comparison omitted: \(reason.rawValue, privacy: .public)")
            return nil
        }
    }
}

/// App-layer glue for voice dictation.
///
/// All session logic lives in `VoiceSessionCoordinator` (engine side): the reducer owns
/// state, `LiveSpeechStream` produces live segments, `VoiceInsertionService` owns what has
/// been typed. This type does only what needs AppKit — resolve the target application,
/// check microphone permission, drive the hotkey, and map session phases onto the HUD.
public final class VoiceDictationController: @unchecked Sendable {
    public static let shared = VoiceDictationController()

    private let lock = UnfairLock()
    private var lastToggleTime: DispatchTime?
    private var lifecycle = VoiceDictationLifecycle()
    private var activeDictationMode: DictationMode = .handsFree
    private var carbonChordPressedAt: DispatchTime?
    private static let hybridTapThresholdNanos: UInt64 = 250_000_000
    private var currentModelName: String = ""
    private var coordinatorStartTask: (attempt: UInt64, task: Task<Void, Never>)?
    private var callbackWiringTask: Task<Void, Never>?
    private var aiTransformLifecycle = VoiceAITransformLifecycle()
    private var aiTransformHandle: (
        operation: VoiceAITransformLifecycle.Operation,
        handle: AITransformDiscardHandle
    )?
    /// The app this dictation was aimed at. A spoken AI command finishes asynchronously — the
    /// user is waiting on a model — and its output has to go back to the app they were dictating
    /// into, not to whatever happens to be in front when the model answers.
    private var sessionSourceApp: NSRunningApplication?
    /// Latest `.savedButNotInserted` metadata emitted by `VoiceSessionCoordinator` for the active
    /// session, consumed when `handlePhase` updates the HUD with a `Recover` trigger.
    private var pendingRecoverableMetadata: RecoveredVoiceActivityMetadata?
    /// Last retryable spoken AI command that failed, exposed to the recovery popover's `Retry` button.
    private var lastRetryableAICommand: RetryableVoiceAICommand?

    private var cancelCoordinatorSessionForTesting: (@Sendable (VoiceDictationLifecycle.Attempt) -> Void)?
    private var hideHUDForTesting: (@Sendable () -> Void)?
    private let audioArbitrator: VoiceAudioArbitrator
    private let muteStore: AppMuteStore
    private var closeRecoveryPopoverForTesting: (@Sendable () -> Void)?
    private var continuePostConsentForTesting: (@Sendable (VoiceDictationLifecycle.Attempt, DictationMode, TranscriptionEngine) -> Void)?
    private var preflight = VoiceDictationPreflightEnvironment()
    private var beginSessionForTesting: (@Sendable (VoiceDictationLifecycle.Attempt, DictationMode) -> Void)?
    private var showErrorForTesting: (@Sendable (String, VoiceHUDActionKind?) -> Void)?
    private var showReadyNoticeForTesting: (@Sendable (String) -> Void)?
    private var preflightTerminalForTesting: (@Sendable (VoiceTerminalDiagnostic) -> Void)?
    private var targetBundleIdentifierOverrideForTesting: (@Sendable (NSRunningApplication?) -> String?)?
    private var showMutedAppNoticeForTesting: (@Sendable (String?) -> Void)?
    private var performAITextDeliveryForTesting: (@MainActor (String, NSRunningApplication?, SelectionReplacement?) -> Void)?
    private var aiTransformRouterForTesting: AITransformRouter?
    private var sourceBundleIDOverrideForTesting: String?
    private var insertionServiceForTesting: VoiceInsertionService?
    private var updateVoiceAIHUDForTesting: (@Sendable (VoiceHUDState) -> Void)?
    private var deliverAITextGateForTesting: ((
        @escaping (SelectionReader.SourceUnavailability) -> Void,
        @escaping (@escaping @Sendable () -> Bool) -> Void
    ) -> Void)?
    private var injectAITextForTesting: ((String, SelectionReplacement?) -> Void)?
    private let speechHandoff: @Sendable () async -> Void

    private var synthesisTask: Task<Void, Never>?
    private var synthesisCommandID: UInt64 = 0
    private let synthesisCoordinator: VoiceSynthesisCoordinator
    private let speechOutputCoordinator: SpeechOutputCoordinator
    private let onSynthesisCancelled: (@Sendable () -> Void)?
    private let skipsHardwareDictationStartForTesting: Bool

    init(
        audioArbitrator: VoiceAudioArbitrator = .shared,
        muteStore: AppMuteStore = .shared,
        speechOutputCoordinator: SpeechOutputCoordinator? = nil,
        speechHandoff: @escaping @Sendable () async -> Void = {
            await VoiceSpeechController.shared.stopForDictationHandoff()
        },
        synthesisCoordinator: VoiceSynthesisCoordinator = .shared,
        skipsHardwareDictationStartForTesting: Bool = false,
        onSynthesisCancelled: (@Sendable () -> Void)? = nil
    ) {
        self.audioArbitrator = audioArbitrator
        self.muteStore = muteStore
        if let speechOutputCoordinator {
            self.speechOutputCoordinator = speechOutputCoordinator
        } else if audioArbitrator === VoiceAudioArbitrator.shared {
            self.speechOutputCoordinator = synthesisCoordinator.outputCoordinator
        } else {
            self.speechOutputCoordinator = SpeechOutputCoordinator(audioArbitrator: audioArbitrator)
        }
        self.speechHandoff = speechHandoff
        self.synthesisCoordinator = synthesisCoordinator
        self.skipsHardwareDictationStartForTesting = skipsHardwareDictationStartForTesting
        self.onSynthesisCancelled = onSynthesisCancelled
    }

    /// Preempts any active speech output across all synthesis engines via `SpeechOutputCoordinator`
    /// and `VoiceAudioArbitrator` before dictation captures the microphone.
    func preemptActiveSpeechForDictation() async {
        cancelLocalSynthesisTask()
        await speechOutputCoordinator.preemptForDictation()
        await audioArbitrator.preemptActiveOutput(reason: "dictation")
    }

    /// Single active audio owner: preempts all speech output engines and the arbitrator's output
    /// lease, then stops any UI/HUD state owned by `VoiceSpeechController`, before dictation
    /// opens the microphone.
    func performSpeechHandoff() async {
        await preemptActiveSpeechForDictation()
        await speechHandoff()
    }

    /// True whenever a dictation session or post-dictation spoken AI transform is in progress.
    /// Consulted by `WhisperServerController` so `ResourceGovernor` never evicts an active session.
    public var isDictationActive: Bool {
        lock.withLock {
            lifecycle.phase != .idle || aiTransformLifecycle.activeOperation != nil
        }
    }

    // MARK: - Testing

    static func makeForTesting(
        muteStore: AppMuteStore = .shared,
        onCancelCoordinatorSession: (@Sendable (VoiceDictationLifecycle.Attempt) -> Void)? = nil,
        onHideHUD: (@Sendable () -> Void)? = nil,
        onCloseRecoveryPopover: (@Sendable () -> Void)? = nil,
        onContinuePostConsent: (@Sendable (VoiceDictationLifecycle.Attempt, DictationMode, TranscriptionEngine) -> Void)? = nil,
        preflight: VoiceDictationPreflightEnvironment = .withFakeGeminiKeyForTesting,
        onBeginSession: (@Sendable (VoiceDictationLifecycle.Attempt, DictationMode) -> Void)? = nil,
        onShowError: (@Sendable (String, VoiceHUDActionKind?) -> Void)? = nil,
        onShowReadyNotice: (@Sendable (String) -> Void)? = nil,
        onPreflightTerminal: (@Sendable (VoiceTerminalDiagnostic) -> Void)? = nil,
        targetBundleIdentifierOverride: (@Sendable (NSRunningApplication?) -> String?)? = nil,
        onShowMutedAppNotice: (@Sendable (String?) -> Void)? = nil,
        onPerformAITextDelivery: (@MainActor (String, NSRunningApplication?, SelectionReplacement?) -> Void)? = nil,
        aiTransformRouter: AITransformRouter? = nil,
        sourceBundleIDOverride: String? = nil,
        insertionService: VoiceInsertionService? = nil,
        onUpdateVoiceAIHUD: (@Sendable (VoiceHUDState) -> Void)? = nil,
        onDeliverAITextGate: ((
            @escaping (SelectionReader.SourceUnavailability) -> Void,
            @escaping (@escaping @Sendable () -> Bool) -> Void
        ) -> Void)? = nil,
        onInjectAIText: ((String, SelectionReplacement?) -> Void)? = nil
    ) -> VoiceDictationController {
        let controller = VoiceDictationController(muteStore: muteStore)
        controller.cancelCoordinatorSessionForTesting = onCancelCoordinatorSession
        controller.hideHUDForTesting = onHideHUD
        controller.closeRecoveryPopoverForTesting = onCloseRecoveryPopover
        controller.continuePostConsentForTesting = onContinuePostConsent
        controller.preflight = preflight
        controller.beginSessionForTesting = onBeginSession
        controller.showErrorForTesting = onShowError
        controller.showReadyNoticeForTesting = onShowReadyNotice
        controller.preflightTerminalForTesting = onPreflightTerminal
        controller.targetBundleIdentifierOverrideForTesting = targetBundleIdentifierOverride
        controller.showMutedAppNoticeForTesting = onShowMutedAppNotice
        controller.performAITextDeliveryForTesting = onPerformAITextDelivery
        controller.aiTransformRouterForTesting = aiTransformRouter
        controller.sourceBundleIDOverrideForTesting = sourceBundleIDOverride
        controller.insertionServiceForTesting = insertionService
        controller.updateVoiceAIHUDForTesting = onUpdateVoiceAIHUD
        controller.deliverAITextGateForTesting = onDeliverAITextGate
        controller.injectAITextForTesting = onInjectAIText
        return controller
    }

    /// Runs preflight with an explicit engine, so permission tests do not have to write the user's
    /// voice preferences or go through the speech handoff.
    func startPreflightForTesting(
        mode: DictationMode,
        engine: TranscriptionEngine,
        liveRecognitionRequested: Bool = false
    ) {
        let begun: VoiceDictationLifecycle.Attempt? = lock.withLock {
            guard let attempt = lifecycle.beginIfIdle() else { return nil }
            activeDictationMode = mode
            return attempt
        }
        guard let begun else { return }
        startDictation(
            attempt: begun,
            app: nil,
            mode: mode,
            engine: engine,
            liveRecognitionRequested: liveRecognitionRequested
        )
    }

    var lifecyclePhaseForTesting: VoiceDictationLifecycle.Phase {
        lock.withLock { lifecycle.phase }
    }

    var activeDictationModeForTesting: DictationMode {
        lock.withLock { activeDictationMode }
    }

    var hasPendingRecoverableMetadataForTesting: Bool {
        lock.withLock { pendingRecoverableMetadata != nil }
    }

    var hasLastRetryableAICommandForTesting: Bool {
        lock.withLock { lastRetryableAICommand != nil }
    }

    func seedRecoveryStateForTesting() {
        lock.withLock {
            pendingRecoverableMetadata = RecoveredVoiceActivityMetadata(
                sessionID: VoiceSessionID(),
                timestamp: Date(),
                characterCount: 12
            )
            lastRetryableAICommand = RetryableVoiceAICommand(
                command: VoiceAICommand(
                    kind: .proofread,
                    triggerPhrase: "proofread",
                    target: .spoken("hello")
                ),
                input: "hello",
                replacing: nil,
                destination: nil
            )
        }
    }

    var activeAITransformOperationForTesting: VoiceAITransformLifecycle.Operation? {
        lock.withLock { aiTransformLifecycle.activeOperation }
    }

    func mutateLifecycleForTesting(_ body: (inout VoiceDictationLifecycle) -> Void) {
        lock.withLock { body(&lifecycle) }
    }

    func mutateAITransformLifecycleForTesting(_ body: (inout VoiceAITransformLifecycle) -> Void) {
        lock.withLock { body(&aiTransformLifecycle) }
    }

    @MainActor
    func runAITransformForTesting(
        _ command: VoiceAICommand,
        input: String,
        replacing: SelectionReplacement? = nil,
        restoringOnFailure fallback: String? = nil
    ) {
        runAITransform(
            command,
            input: input,
            replacing: replacing,
            restoringOnFailure: fallback
        )
    }

    func interceptVoiceCommandForTesting(_ transcript: String) async -> Bool {
        await interceptVoiceCommand(transcript)
    }

    @MainActor
    func restoreForTesting(_ text: String?, to destination: NSRunningApplication? = nil) {
        restore(text, to: destination)
    }

    // MARK: - Launch

    /// Housekeeping for the on-disk session store, run once at launch off the main thread.
    ///
    /// Two jobs. **Prune**: every dictation writes a directory containing its audio, so
    /// without a retention policy the store grows without bound. **Recover**: a session that
    /// produced text but never delivered it (the app was killed, or the target app quit
    /// mid-insert) is the only copy of something the user said — activity history gets only
    /// an opaque reference to the retained session so the text is revealed on explicit review.
    public func performLaunchRecovery() {
        DispatchQueue.global(qos: .utility).async {
            let service = VoiceRecoveryService.shared
            // Prune according to independent audio retention, transcript retention, session cap
            // (VoicePreferences.historyMaxSessions, default 50) and disk-size cap preferences.
            // Activity Center surfaces only the newest `maxEvents` undelivered rows; the older
            // retained ones are no longer stranded, because the Dictation History browser lists
            // every retained session (recentHistory).
            let pruneReport = service.pruneWithPreferences()
            let pending = service.recoverableUndelivered()
                .prefix(ActivityHistoryStore.maxEvents)
                .map { session in
                    RecoveredVoiceActivityMetadata(
                        sessionID: session.id,
                        timestamp: session.snapshot.createdAt,
                        characterCount: VoiceRecoveryService.recoveredText(session).count
                    )
                }

            // LocalizationManager owns mutable language state and UI observers expect activity
            // notifications on main. Build the content-free rows there, then persist them in one
            // batch so launch never performs 25 atomic JSON rewrites on the UI thread.
            DispatchQueue.main.async {
                let events = pending.map { metadata in
                    return ActivityHistoryStore.ActivityEvent(
                        timestamp: metadata.timestamp,
                        signal: .voiceRecovery(
                            sessionID: metadata.sessionID,
                            characterCount: metadata.characterCount,
                            recordedAt: metadata.timestamp
                        )
                    )
                }
                let result = ActivityHistoryStore.shared.recordBatch(events)
                let surfaced = result == .persisted ? events.count : 0
                let unsurfaced = events.count - surfaced
                if pruneReport.removedSessions > 0
                    || pruneReport.removedAudioFiles > 0
                    || surfaced > 0
                    || unsurfaced > 0 {
                    DevTypeLog.app.info(
                        "[Voice] launch recovery: surfaced=\(surfaced) unsurfaced=\(unsurfaced) prunedSessions=\(pruneReport.removedSessions) prunedAudio=\(pruneReport.removedAudioFiles)"
                    )
                }
            }
        }
    }

    // MARK: - Entry points

    /// Starts dictation, or stops it if a session is already running.
    public func toggleDictation(sourceApp: NSRunningApplication? = nil) {
        let decision: VoiceDictationLifecycle.ToggleDecision = lock.withLock {
            let now = DispatchTime.now()
            if let lastToggleTime,
               now.uptimeNanoseconds - lastToggleTime.uptimeNanoseconds < 150_000_000 {
                return .ignore // 150ms debounce against hotkey chatter
            }
            lastToggleTime = now
            let result = lifecycle.toggle()
            if case .begin = result {
                activeDictationMode = .handsFree
            } else if case .cancelPreparation = result {
                carbonChordPressedAt = nil
            }
            return result
        }

        switch decision {
        case .begin(let attempt):
            beginDictationAttempt(attempt: attempt, mode: .handsFree, sourceApp: sourceApp)
        case .cancelPreparation:
            EventTapEngine.shared.setVoiceSessionActive(false)
        case .stop(let attempt):
            finishCoordinatorSession(attempt: attempt, cancel: false)
        case .ignore:
            break
        }
    }

    /// Starts dictation in `.hold` mode if idle (used by EventTap push-to-talk and Carbon hold).
    public func startHoldDictation(sourceApp: NSRunningApplication? = nil) {
        beginDictationIfIdle(mode: .hold, sourceApp: sourceApp)
    }

    /// Releases a held dictation trigger. Stops capture only while still in `.hold` mode;
    /// if the user locked into `.handsFree`, releasing the key leaves capture running.
    /// During modal preflight, records the release so confirming the alert promotes to `.handsFree`.
    public func releaseHoldDictation() {
        let decision: VoiceDictationLifecycle.FinishDecision = lock.withLock {
            guard activeDictationMode == .hold else { return .none }
            return lifecycle.requestHoldRelease()
        }
        switch decision {
        case .stop(let attempt):
            finishCoordinatorSession(attempt: attempt, cancel: false)
        case .cancelPreparation:
            EventTapEngine.shared.setVoiceSessionActive(false)
        case .none, .alreadyFinishing:
            break
        }
    }

    /// Starts dictation directly in `.handsFree` mode if idle (used by Hybrid quick-tap and Toggle).
    public func startHandsFreeDictation(sourceApp: NSRunningApplication? = nil) {
        beginDictationIfIdle(mode: .handsFree, sourceApp: sourceApp)
    }

    private func beginDictationIfIdle(mode: DictationMode, sourceApp: NSRunningApplication?) {
        let attempt: UInt64? = lock.withLock {
            guard let attempt = lifecycle.beginIfIdle() else { return nil }
            activeDictationMode = mode
            return attempt
        }
        guard let attempt else { return }
        beginDictationAttempt(attempt: attempt, mode: mode, sourceApp: sourceApp)
    }

    /// Shared start transition for toggle, hold, and hands-free entry points so recovery state,
    /// active AI transforms, recovery popovers, and speech handoff are always cleaned up before
    /// preflight checks run.
    private func beginDictationAttempt(
        attempt: VoiceDictationLifecycle.Attempt,
        mode: DictationMode,
        sourceApp: NSRunningApplication?
    ) {
        let app = sourceApp ?? NSWorkspace.shared.frontmostApplication
        guard !refuseDictationIfMuted(attempt: attempt, app: app) else { return }

        EventTapEngine.shared.setVoiceSessionActive(true)
        discardActiveAITransform()
        lock.withLock {
            pendingRecoverableMetadata = nil
            lastRetryableAICommand = nil
        }
        if let closeRecoveryPopoverForTesting {
            closeRecoveryPopoverForTesting()
        } else {
            Task { @MainActor in VoiceHUDPanel.shared.closeRecoveryPopover() }
        }
        Task { @MainActor in
            DictationHistoryWindowController.stopActivePlayback()
            NotificationCenter.default.post(name: .devTypeVoiceLiveDictationWillStart, object: nil)
        }
        let engine = VoicePreferences.effectiveEngine
        let liveRecognitionRequested = VoicePreferences.liveDeliveryMode.usesLiveRecognition
        // Speech output must be fully handed off before preflight can open the microphone.
        Task { [weak self] in
            guard let self else { return }
            await self.performSpeechHandoff()
            if self.skipsHardwareDictationStartForTesting {
                return
            }
            guard self.lock.withLock({ self.lifecycle.isPreparing(attempt: attempt) }) else {
                return
            }
            self.startDictation(
                attempt: attempt,
                app: app,
                mode: mode,
                engine: engine,
                liveRecognitionRequested: liveRecognitionRequested
            )
        }
    }

    /// Stops an active `.handsFree` session.
    public func stopHandsFreeDictation() {
        let decision: VoiceDictationLifecycle.FinishDecision = lock.withLock {
            guard activeDictationMode == .handsFree else { return .none }
            return lifecycle.requestStop()
        }
        switch decision {
        case .stop(let attempt):
            finishCoordinatorSession(attempt: attempt, cancel: false)
        case .cancelPreparation:
            EventTapEngine.shared.setVoiceSessionActive(false)
        case .none, .alreadyFinishing:
            break
        }
    }

    /// Transitions an active `.hold` session to `.handsFree` so the user can release the key
    /// without stopping capture.
    public func lockInHandsFree() {
        let transitioned = lock.withLock { () -> Bool in
            guard lifecycle.phase != .idle, activeDictationMode == .hold else { return false }
            activeDictationMode = .handsFree
            return true
        }
        guard transitioned else { return }
        EventTapEngine.shared.notifyVoiceSessionLockedHandsFree()
        Task {
            _ = await VoiceSessionCoordinator.shared.lockInHandsFree()
        }
        DispatchQueue.main.async {
            VoiceHUDPanel.shared.updateDictationMode(.handsFree)
        }
    }

    /// Handles a Carbon hotkey press according to `VoicePreferences.activationMode`.
    public func handleCarbonVoiceHotkeyPressed(sourceApp: NSRunningApplication? = nil) {
        switch VoicePreferences.activationMode {
        case .toggle:
            toggleDictation(sourceApp: sourceApp)
        case .holdToTalk:
            startHoldDictation(sourceApp: sourceApp)
        case .hybrid:
            let shouldStartHold = lock.withLock { () -> Bool in
                if lifecycle.phase == .idle {
                    carbonChordPressedAt = DispatchTime.now()
                    return true
                }
                carbonChordPressedAt = nil
                return false
            }
            if shouldStartHold {
                startHoldDictation(sourceApp: sourceApp)
            } else {
                stopHandsFreeDictation()
            }
        }
    }

    /// Handles a Carbon hotkey release (`kEventHotKeyReleased`) according to `VoicePreferences.activationMode`.
    public func handleCarbonVoiceHotkeyReleased() {
        switch VoicePreferences.activationMode {
        case .toggle:
            break
        case .holdToTalk:
            releaseHoldDictation()
        case .hybrid:
            let pressedAt = lock.withLock { () -> DispatchTime? in
                let timestamp = carbonChordPressedAt
                carbonChordPressedAt = nil
                return timestamp
            }
            guard let pressedAt else { return }
            let elapsed = DispatchTime.now().uptimeNanoseconds - pressedAt.uptimeNanoseconds
            if elapsed < Self.hybridTapThresholdNanos {
                lockInHandsFree()
            } else {
                releaseHoldDictation()
            }
        }
    }

    /// Abandons the session and erases anything progressive typing already inserted.
    ///
    /// Pass `discardedByUser` only when the user asked to cancel: an interruption (sleep, lock,
    /// user switch) leaves audio they may still want, which cleanup then keeps.
    public func cancelDictation(discardedByUser: Bool = false) {
        let hadActiveTransform = discardActiveAITransform()
        let decision = lock.withLock { () -> VoiceDictationLifecycle.FinishDecision in
            carbonChordPressedAt = nil
            return lifecycle.requestCancel()
        }
        EventTapEngine.shared.setVoiceSessionActive(false)
        switch decision {
        case .stop(let attempt):
            finishCoordinatorSession(attempt: attempt, cancel: true, discardedByUser: discardedByUser)
        case .cancelPreparation:
            Task { @MainActor in VoiceHUDPanel.shared.hide() }
        case .none:
            if hadActiveTransform {
                Task { @MainActor in VoiceHUDPanel.shared.hide() }
            }
        case .alreadyFinishing:
            break
        }
    }

    /// Synchronously tears down active or pending voice sessions during `applicationWillTerminate(_:)`.
    /// Main-actor cleanup runs before waiting on a bounded semaphore for coordinator and audio
    /// capture teardown so the main thread cannot deadlock on a `MainActor.run` hop.
    @MainActor
    @discardableResult
    public func cancelForTermination(
        timeout: TimeInterval = DurableVoiceCapture.drainJoinTimeout
    ) -> Bool {
        cancelForTermination(timeout: timeout) {
            await VoiceSessionCoordinator.shared.cancelSessionForTermination()
        }
    }

    @MainActor
    @discardableResult
    func cancelForTermination(
        timeout: TimeInterval,
        cancelCoordinator: @escaping @Sendable () async -> Bool
    ) -> Bool {
        _ = discardActiveAITransform()
        let pendingStart = lock.withLock { () -> Task<Void, Never>? in
            carbonChordPressedAt = nil
            _ = lifecycle.requestCancel()
            let task = coordinatorStartTask?.task
            coordinatorStartTask = nil
            lifecycle.finishCurrentSession()
            return task
        }
        pendingStart?.cancel()
        EventTapEngine.shared.setVoiceSessionActive(false)

        _ = VoiceInsertionService.shared.rollback()
        VoiceHUDPanel.shared.hide()

        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            _ = await cancelCoordinator()
            semaphore.signal()
        }
        let boundedTimeout = max(0, timeout)
        let waitResult = semaphore.wait(timeout: .now() + boundedTimeout)
        if waitResult == .timedOut {
            DevTypeLog.app.error(
                "[Voice] termination cancel timed out after \(boundedTimeout, privacy: .public)s"
            )
        }
        return waitResult == .success
    }


    /// Cancels an active voice dictation session or in-flight voice AI transform if one is running,
    /// because the user pressed Escape.
    ///
    /// Safe to call synchronously from the event-tap thread: returns `false` immediately when idle
    /// so Escape passes through untouched (including while a passive `.success`/`.error` HUD is
    /// visible), and dispatches coordinator/HUD cleanup asynchronously when active.
    @discardableResult
    public func cancelActiveDictationIfNeeded() -> Bool {
        enum CancelAction {
            case idle
            case stop(attempt: VoiceDictationLifecycle.Attempt)
            case discardAndHide
        }

        let (action, becameIdle): (CancelAction, Bool) = lock.withLock {
            guard lifecycle.phase != .idle || aiTransformLifecycle.activeOperation != nil else {
                return (.idle, false)
            }
            carbonChordPressedAt = nil
            let action: CancelAction
            switch lifecycle.requestCancel() {
            case .stop(let attempt):
                action = .stop(attempt: attempt)
            case .cancelPreparation, .none, .alreadyFinishing:
                action = .discardAndHide
            }
            return (action, lifecycle.phase == .idle)
        }
        // A preparing session cancelled here goes straight to idle without passing through
        // `finishAttempt`, so clear the tap's push-to-talk session flag the same way
        // `cancelDictation()` does; otherwise the modifier trigger keeps treating the next
        // tap as "stop the session that is already gone".
        if becameIdle {
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        switch action {
        case .idle:
            return false
        case .stop(let attempt):
            if let cancelCoordinatorSessionForTesting {
                cancelCoordinatorSessionForTesting(attempt)
            } else {
                finishCoordinatorSession(attempt: attempt, cancel: true, discardedByUser: true)
            }
            return true
        case .discardAndHide:
            discardActiveAITransform()
            if let hideHUDForTesting {
                hideHUDForTesting()
            } else {
                Task { @MainActor in VoiceHUDPanel.shared.hide() }
            }
            return true
        }
    }

    // MARK: - Read Aloud (Speech Synthesis)

    /// Cancels any tracked local Read Aloud task handle without spawning a competing task.
    private func cancelLocalSynthesisTask() {
        let task: Task<Void, Never>? = lock.withLock {
            synthesisCommandID &+= 1
            let current = synthesisTask
            synthesisTask = nil
            return current
        }
        task?.cancel()
        onSynthesisCancelled?()
    }

    /// Cancels any in-flight Read Aloud readiness probe, HTTP synthesis request, and audio
    /// playback through the unified `SpeechOutputCoordinator`.
    public func cancelActiveSynthesis() {
        cancelLocalSynthesisTask()
        let outputCoordinator = speechOutputCoordinator
        Task {
            await outputCoordinator.cancelActiveOutput()
        }
    }

    /// Speaks plain text through the configured synthesis provider, surfacing any typed
    /// `VoiceFailure` with its actionable remedy in `VoiceHUDPanel`.
    @discardableResult
    public func readAloud(
        text: String,
        privacyRoute: PrivacyRoute = .localNetworkOnly,
        preferredProviderID: String? = SynthesisProviderRegistry.ProviderID.localNeuralTTS
    ) -> Task<Void, Never> {
        let coordinator = synthesisCoordinator
        return enqueueReadAloud(preferredProviderID: preferredProviderID) {
            try await coordinator.speak(
                text: text,
                privacyRoute: privacyRoute,
                preferredProviderID: preferredProviderID
            )
        }
    }

    /// Speaks a snippet after fail-closed secret and Secure Event Input checks.
    @discardableResult
    public func readAloud(
        snippet: SnippetModel,
        privacyRoute: PrivacyRoute = .localNetworkOnly,
        preferredProviderID: String? = SynthesisProviderRegistry.ProviderID.localNeuralTTS
    ) -> Task<Void, Never> {
        let coordinator = synthesisCoordinator
        return enqueueReadAloud(preferredProviderID: preferredProviderID) {
            try await coordinator.speak(
                snippet: snippet,
                privacyRoute: privacyRoute,
                preferredProviderID: preferredProviderID
            )
        }
    }

    /// Always refuses Touch ID secrets fail-closed and reports the refusal in `VoiceHUDPanel`.
    @discardableResult
    public func readAloud(secret: SecretModel) -> Task<Void, Never> {
        let coordinator = synthesisCoordinator
        return enqueueReadAloud(preferredProviderID: nil, reportsFallbackError: false) {
            try await coordinator.speak(secret: secret)
        }
    }

    /// Enqueues a Read Aloud command without spawning a competing unstructured cancel task.
    /// The superseded task handle is cancelled synchronously before the new task starts, and
    /// `SpeechOutputCoordinator` atomically supersedes any active playback generation.
    private func enqueueReadAloud(
        preferredProviderID: String?,
        reportsFallbackError: Bool = true,
        operation: @escaping @Sendable () async throws -> Void
    ) -> Task<Void, Never> {
        let (commandID, previousTask) = lock.withLock { () -> (UInt64, Task<Void, Never>?) in
            synthesisCommandID &+= 1
            return (synthesisCommandID, synthesisTask)
        }
        previousTask?.cancel()

        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            guard let self, self.lock.withLock({ self.synthesisCommandID == commandID }) else {
                return
            }
            defer {
                self.lock.withLock {
                    if self.synthesisCommandID == commandID {
                        self.synthesisTask = nil
                    }
                }
            }

            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch let failure as VoiceFailure {
                guard !Task.isCancelled else { return }
                let message = Self.message(for: failure)
                let action = Self.setupAction(for: failure.code)
                await MainActor.run {
                    VoiceHUDPanel.shared.updateState(.error(message: message, action: action))
                }
            } catch {
                guard reportsFallbackError, !Task.isCancelled else { return }
                let failure = VoiceFailure(
                    stage: .synthesis,
                    code: .endpointUnreachable,
                    providerID: preferredProviderID,
                    retryClass: .afterUserAction,
                    userAction: .configureEndpoint
                )
                let message = Self.message(for: failure)
                let action = Self.setupAction(for: failure.code)
                await MainActor.run {
                    VoiceHUDPanel.shared.updateState(.error(message: message, action: action))
                }
            }
        }
        lock.withLock {
            if synthesisCommandID == commandID {
                synthesisTask = task
            } else {
                task.cancel()
            }
        }
        return task
    }

    // MARK: - Start

    private func startDictation(
        attempt: UInt64,
        app: NSRunningApplication?,
        mode: DictationMode,
        engine: TranscriptionEngine,
        liveRecognitionRequested: Bool
    ) {
        guard lock.withLock({ lifecycle.isPreparing(attempt: attempt) }) else { return }
        guard !refuseDictationIfMuted(attempt: attempt, app: app) else { return }
        lock.withLock { sessionSourceApp = app }

        // Fail before recording rather than after, so the user is not left speaking into
        // a session that cannot possibly produce a transcript. The key comes before the consent
        // prompt too: agreeing to uploads and then learning they cannot run is backwards.
        if engine == .gemini {
            switch preflight.geminiKeyState() {
            case .available(let key) where !key.isEmpty:
                break
            case .unavailable:
                guard finishAttempt(attempt) != nil else { return }
                recordPreflightTerminal(.preflightFailure(
                    code: .credentialUnavailable,
                    stage: .recognition,
                    provider: .gemini,
                    locality: .cloud
                ))
                showError(
                    LocalizationManager.shared.s("voice.error.keychainUnavailable"),
                    action: .setup(.voicePreferences),
                    attempt: attempt
                )
                return
            case .available, .missing:
                guard finishAttempt(attempt) != nil else { return }
                recordPreflightTerminal(.preflightFailure(
                    code: .missingAPIKey,
                    stage: .recognition,
                    provider: .gemini,
                    locality: .cloud
                ))
                showError(
                    LocalizationManager.shared.s("voice.error.geminiKeyMissing"),
                    action: .setup(.voicePreferences),
                    attempt: attempt
                )
                return
            }
        }

        if engine.uploadsRecordedAudio && !VoicePreferences.hasCloudAudioConsent {
            guard lock.withLock({ lifecycle.enterModalPreflight(attempt: attempt) }) else { return }
            DevTypeLog.permission.notice(
                "[Permission] voice start paused — Gemini cloud audio consent not granted"
            )
            DevTypeAlert.confirm(
                title: LocalizationManager.shared.s("voice.cloudConsent.title"),
                message: LocalizationManager.shared.s("voice.cloudConsent.message"),
                confirmTitle: LocalizationManager.shared.s("voice.cloudConsent.allow"),
                style: .informational,
                onCancel: { [weak self] in
                    guard let self,
                          self.finishAttempt(attempt) != nil else {
                        return
                    }
                    self.recordPreflightTerminal(VoiceTerminalDiagnostic(
                        outcome: .cancelled,
                        code: .cancelled,
                        stage: .recognition,
                        provider: .gemini,
                        locality: .cloud,
                        recoverability: .notApplicable
                    ))
                },
                onConfirm: { [weak self] in
                    guard let self,
                          let resolution = self.lock.withLock({ () -> (mode: DictationMode, promotedToHandsFree: Bool)? in
                              guard let holdReleased = self.lifecycle.exitModalPreflight(attempt: attempt) else {
                                  return nil
                              }
                              var promotedToHandsFree = false
                              if holdReleased && self.activeDictationMode == .hold {
                                  self.activeDictationMode = .handsFree
                                  promotedToHandsFree = true
                              }
                              return (self.activeDictationMode, promotedToHandsFree)
                          }) else {
                        return
                    }
                    VoicePreferences.hasCloudAudioConsent = true
                    PreferencesWindowController.shared.refreshPermissionState()
                    if resolution.promotedToHandsFree {
                        EventTapEngine.shared.notifyVoiceSessionLockedHandsFree()
                    }
                    self.startDictation(
                        attempt: attempt,
                        app: app,
                        mode: resolution.mode,
                        engine: engine,
                        liveRecognitionRequested: liveRecognitionRequested
                    )
                }
            )
            return
        }

        if let continuePostConsentForTesting {
            continuePostConsentForTesting(attempt, mode, engine)
            return
        }

        // An existence check only. A file that is present but fails verification still reaches the
        // registry, which may use Apple Speech and says so in the HUD.
        if engine == .whisperLocal, !preflight.whisperModelIsPresent() {
            guard finishAttempt(attempt) != nil else { return }
            recordPreflightTerminal(.preflightFailure(
                code: .modelNotFound,
                stage: .recognition,
                provider: .whisperCpp,
                locality: .onDevice
            ))
            Task { @MainActor in
                let loc = LocalizationManager.shared
                self.showError(
                    self.preflight.whisperModelIsDownloading()
                        ? loc.s("voice.error.whisperModelDownloading")
                        : loc.s("voice.error.whisperModelMissing"),
                    action: .setup(.voicePreferences),
                    attempt: attempt
                )
            }
            return
        }

        let continueToSpeechPreflight: @Sendable (_ releasedDuringPrompt: Bool) -> Void = { released in
            self.preflightSpeechRecognition(
                attempt: attempt,
                app: app,
                mode: mode,
                engine: engine,
                liveRecognitionRequested: liveRecognitionRequested,
                releasedDuringPrompt: released
            )
        }

        let microphoneStatus = preflight.microphoneStatus()
        switch microphoneStatus {
        case .authorized:
            continueToSpeechPreflight(false)
        case .denied, .restricted:
            failMicrophonePreflight(attempt: attempt, status: microphoneStatus)
        case .notDetermined:
            // A push-to-talk user has to let go of the key to click Allow. Suspending the attempt
            // keeps that release from cancelling it, so the answer always gets a response.
            guard lock.withLock({ lifecycle.enterModalPreflight(attempt: attempt) }) else { return }
            Task {
                let granted = await self.preflight.requestMicrophone()
                guard let released = self.exitPermissionPrompt(attempt: attempt) else { return }
                if granted {
                    continueToSpeechPreflight(released)
                } else {
                    self.failMicrophonePreflight(
                        attempt: attempt,
                        status: self.preflight.microphoneStatus()
                    )
                }
            }
        }
    }

    /// Speech recognition is separate from microphone capture. Apple-backed final providers
    /// require it; Gemini and Local Whisper need it only for the optional live preview. A
    /// denied preview therefore degrades instead of blocking a final provider that can work.
    private func preflightSpeechRecognition(
        attempt: UInt64,
        app: NSRunningApplication?,
        mode: DictationMode,
        engine: TranscriptionEngine,
        liveRecognitionRequested: Bool,
        releasedDuringPrompt: Bool
    ) {
        let speechStatus = preflight.speechStatus()
        let permissionDecision = VoicePermissionPolicy.decision(
            engine: engine,
            liveRecognitionRequested: liveRecognitionRequested,
            speechStatus: speechStatus
        )
        switch permissionDecision {
        case .proceed(let enabled):
            if liveRecognitionRequested && !enabled {
                DevTypeLog.permission.notice(
                    "[Permission] voice proceeding without Apple live recognition engine=\(engine.rawValue, privacy: .public) speech=\(speechStatus.diagnosticLabel, privacy: .public)"
                )
            }
            completePreflight(
                attempt: attempt,
                app: app,
                mode: mode,
                engine: engine,
                enableLiveRecognition: enabled,
                releasedDuringPrompt: releasedDuringPrompt
            )
        case .requestAuthorization:
            guard lock.withLock({ lifecycle.enterModalPreflight(attempt: attempt) }) else { return }
            Task {
                let requestedStatus = await self.preflight.requestSpeech()
                guard let released = self.exitPermissionPrompt(attempt: attempt) else { return }
                if requestedStatus != .authorized, engine.usesAppleSpeechForFinalTranscript {
                    self.failSpeechPreflight(attempt: attempt, status: requestedStatus)
                    return
                }
                // Some managed systems can remain not-determined after a request. Do not
                // reprompt in a loop: only the optional Apple preview is unavailable.
                self.completePreflight(
                    attempt: attempt,
                    app: app,
                    mode: mode,
                    engine: engine,
                    enableLiveRecognition: requestedStatus == .authorized && liveRecognitionRequested,
                    releasedDuringPrompt: releasedDuringPrompt || released
                )
            }
        case .blocked:
            failSpeechPreflight(attempt: attempt, status: speechStatus)
        }
    }

    /// Starts the session, unless the key was let go while macOS was asking. Recording then would
    /// open the microphone with nobody holding the key, so the user is told to press it again.
    private func completePreflight(
        attempt: UInt64,
        app: NSRunningApplication?,
        mode: DictationMode,
        engine: TranscriptionEngine,
        enableLiveRecognition: Bool,
        releasedDuringPrompt: Bool
    ) {
        if releasedDuringPrompt {
            guard finishAttempt(attempt) != nil else { return }
            showReadyNotice(attempt: attempt)
            return
        }
        if let beginSessionForTesting {
            beginSessionForTesting(attempt, mode)
            return
        }
        beginSession(
            attempt: attempt,
            app: app,
            mode: mode,
            engine: engine,
            enableLiveRecognition: enableLiveRecognition
        )
    }

    /// Resumes an attempt after a system permission prompt. Returns whether a held key was let go
    /// meanwhile, or `nil` if the attempt was cancelled. A quick tap in hybrid mode has already
    /// switched to hands-free, so its release does not count.
    private func exitPermissionPrompt(attempt: UInt64) -> Bool? {
        lock.withLock { () -> Bool? in
            guard let released = lifecycle.exitModalPreflight(attempt: attempt) else { return nil }
            return released && activeDictationMode == .hold
        }
    }

    private func failMicrophonePreflight(
        attempt: UInt64,
        status: DurableVoiceCapture.MicrophonePermissionStatus
    ) {
        guard finishAttempt(attempt) != nil else { return }
        recordPreflightTerminal(.preflightFailure(
            code: .microphonePermissionDenied,
            stage: .audioCapture,
            provider: .audioCapture,
            locality: .onDevice
        ))
        showError(.microphone(status), attempt: attempt)
    }

    private func failSpeechPreflight(attempt: UInt64, status: SpeechAuthorization.Status) {
        guard finishAttempt(attempt) != nil else { return }
        recordPreflightTerminal(.preflightFailure(
            code: .speechRecognitionPermissionDenied,
            stage: .recognition,
            provider: .appleSpeech,
            locality: .onDevice
        ))
        showError(.speechRecognition(status), attempt: attempt)
    }

    private func beginSession(
        attempt: UInt64,
        app: NSRunningApplication?,
        mode: DictationMode,
        engine: TranscriptionEngine,
        enableLiveRecognition: Bool
    ) {
        let localizedModelName = LocalizationManager.shared.s(engine.localizationKey)
        guard let generation = lock.withLock({ () -> SessionGeneration? in
            guard let generation = lifecycle.beginCoordinatorStart(attempt: attempt) else {
                return nil
            }
            currentModelName = localizedModelName
            return generation
        }) else { return }

        let snapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: app?.bundleIdentifier,
            processIdentifier: app?.processIdentifier ?? 0,
            generation: generation,
            engine: engine
        )

        // Create and publish the task while holding the same lock Stop uses to retrieve it. The
        // task's first gate also takes this lock, so Stop can never observe "starting" with no
        // task and race a no-op stop ahead of the eventual coordinator start.
        lock.withLock {
            guard lifecycle.mayEnterCoordinator(attempt: attempt) else { return }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.runCoordinatorStart(
                    attempt: attempt,
                    snapshot: snapshot,
                    mode: mode,
                    enableLiveRecognition: enableLiveRecognition
                )
            }
            coordinatorStartTask = (attempt, task)
        }
    }

    // MARK: - Session callbacks

    /// Runs the start after the callback barrier and rejects a stop/cancelled attempt immediately
    /// before entering the actor. If Stop wins after that gate, it waits for this task before
    /// asking the coordinator to finalize, preserving start-before-stop ordering.
    private func runCoordinatorStart(
        attempt: UInt64,
        snapshot: VoiceSessionSnapshot,
        mode: DictationMode,
        enableLiveRecognition: Bool
    ) async {
        let wiring = callbackWiringOperation()
        await wiring.value
        guard lock.withLock({ lifecycle.mayEnterCoordinator(attempt: attempt) }) else {
            clearCoordinatorStartTask(attempt: attempt)
            return
        }

        do {
            let effectiveMode = lock.withLock { activeDictationMode }
            // Single active audio owner: stop any speech synthesis before opening the microphone
            // so spoken output cannot leak into the dictation transcript.
            await performSpeechHandoff()
            guard lock.withLock({ lifecycle.mayEnterCoordinator(attempt: attempt) }) else {
                clearCoordinatorStartTask(attempt: attempt)
                return
            }

            try await VoiceSessionCoordinator.shared.startSession(
                snapshot: snapshot,
                mode: effectiveMode,
                enableLiveRecognition: enableLiveRecognition
            )
            _ = mode
            _ = lock.withLock {
                lifecycle.coordinatorDidStart(attempt: attempt)
            }
        } catch is CancellationError {
            clearCoordinatorStartTask(attempt: attempt)
        } catch is CloudAudioConsentRequiredError {
            let previous = finishAttempt(attempt)
            guard previous != nil, previous != .finishing(attempt: attempt) else { return }
            // The coordinator already persisted/published the typed consent diagnostic.
            showError(
                LocalizationManager.shared.s("voice.cloudConsent.message"),
                action: .setup(.voicePreferences),
                attempt: attempt
            )
        } catch let failure as VoiceFailure {
            let previous = finishAttempt(attempt)
            guard previous != nil, previous != .finishing(attempt: attempt) else { return }
            // `VoiceSessionCoordinator` already persisted and published this exact diagnostic
            // before throwing. Keep the HUD actionable without duplicating it.
            showError(for: failure, attempt: attempt)
        } catch {
            let previous = finishAttempt(attempt)
            guard previous != nil, previous != .finishing(attempt: attempt) else { return }
            let failure = VoiceFailure(stage: .audioCapture, code: .noMicrophone)
            recordPreflightTerminal(VoiceTerminalDiagnostic(failure: failure, snapshot: snapshot))
            showError(for: failure, attempt: attempt)
        }
    }

    private func finishCoordinatorSession(attempt: UInt64, cancel: Bool, discardedByUser: Bool = false) {
        let pendingStart = lock.withLock {
            coordinatorStartTask?.attempt == attempt ? coordinatorStartTask?.task : nil
        }
        if cancel {
            pendingStart?.cancel()
        }
        Task {
            if cancel {
                let accepted = discardedByUser
                    ? await VoiceSessionCoordinator.shared.discardSession()
                    : await VoiceSessionCoordinator.shared.cancelSession()
                if !accepted {
                    _ = self.finishAttempt(attempt)
                    await MainActor.run { VoiceHUDPanel.shared.hide() }
                }
            } else {
                await pendingStart?.value
                let accepted = await VoiceSessionCoordinator.shared.stopSession()
                // A pre-coordinator cancellation has no terminal phase callback to release the
                // finishing state. A real Stop stays single-flight until its terminal phase.
                if !accepted { _ = self.finishAttempt(attempt) }
            }
        }
    }

    @discardableResult
    private func finishAttempt(_ attempt: UInt64) -> VoiceDictationLifecycle.Phase? {
        let result: (previous: VoiceDictationLifecycle.Phase?, becameIdle: Bool) = lock.withLock {
            let previous = lifecycle.finish(attempt: attempt)
            if coordinatorStartTask?.attempt == attempt {
                coordinatorStartTask = nil
            }
            if lifecycle.phase == .idle {
                carbonChordPressedAt = nil
            }
            return (previous, lifecycle.phase == .idle)
        }
        if result.becameIdle {
            EventTapEngine.shared.setVoiceSessionActive(false)
        }
        return result.previous
    }

    private func clearCoordinatorStartTask(attempt: UInt64) {
        lock.withLock {
            if coordinatorStartTask?.attempt == attempt {
                coordinatorStartTask = nil
            }
        }
    }

    /// Installs the phase, terminal, segment and audio-level handlers exactly once. Retaining the
    /// installation task makes concurrent callers await the whole sequence instead of treating a
    /// Boolean set before the first actor hop as proof that every callback is ready.
    private func callbackWiringOperation() -> Task<Void, Never> {
        lock.withLock {
            if let callbackWiringTask { return callbackWiringTask }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.installCallbacks()
            }
            callbackWiringTask = task
            return task
        }
    }

    private func installCallbacks() async {
        await VoiceSessionCoordinator.shared.setOnPhaseChangeWithGeneration { [weak self] phase, generation in
            self?.handlePhase(phase, attempt: generation.rawValue)
        }
        await VoiceSessionCoordinator.shared.setOnTerminalDiagnostic { diagnostic in
            ActivityHistoryStore.publish(.voiceTerminal(diagnostic))
        }
        await VoiceSessionCoordinator.shared.setOnRecoverableSessionSaved { [weak self] sessionID, characterCount, recordedAt in
            let metadata = RecoveredVoiceActivityMetadata(
                sessionID: sessionID,
                timestamp: recordedAt,
                characterCount: characterCount
            )
            self?.lock.withLock {
                self?.pendingRecoverableMetadata = metadata
            }
            ActivityHistoryStore.publish(
                .voiceRecovery(
                    sessionID: sessionID,
                    characterCount: characterCount,
                    recordedAt: recordedAt
                )
            )
        }
        await VoiceSessionCoordinator.shared.setOnSpeechEngineFallback { [weak self] engine, generation in
            self?.handleSpeechEngineFallback(to: engine, attempt: generation.rawValue)
        }
        await VoiceSessionCoordinator.shared.setOnAudioLevel { level in
            DispatchQueue.main.async {
                VoiceHUDPanel.shared.updateAudioLevel(level)
            }
        }
        await VoiceSessionCoordinator.shared.setOnDeliveryIntercept { transcript in
            await VoiceDictationController.shared.interceptVoiceCommand(transcript)
        }
        await VoiceSessionCoordinator.shared.setOnLiveSegment { segment in
            // What the recognizer heard, not what was typed. In `previewInHUD` nothing is
            // typed at all, and a HUD reading the typed text would stay blank all session.
            DispatchQueue.main.async {
                let transcript = VoiceInsertionService.shared.recognizedText
                if !transcript.isEmpty {
                    VoiceHUDPanel.shared.updateStreamingTranscript(transcript)
                }
                _ = segment
            }
        }
    }

    /// The selected engine was not ready and another one is transcribing. Later phases reuse
    /// `currentModelName`, so the real engine stays named until the session ends.
    private func handleSpeechEngineFallback(to descriptor: SpeechProviderDescriptor, attempt: UInt64) {
        let isAppleSpeech = descriptor.id == VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy
            || descriptor.id == VoiceSessionSnapshotFactory.ProviderID.appleSpeechAnalyzer
        let modelName = isAppleSpeech
            ? LocalizationManager.shared.s(TranscriptionEngine.appleSpeech.localizationKey)
            : descriptor.displayName
        lock.withLock {
            guard lifecycle.phase.attempt == attempt else { return }
            currentModelName = modelName
        }
        DispatchQueue.main.async {
            guard self.lock.withLock({ self.lifecycle.phase.attempt == attempt }) else { return }
            VoiceHUDPanel.shared.showFallbackEngine(modelName)
        }
    }

    private func handlePhase(_ phase: SessionPhase, attempt: UInt64) {
        let transition: (modelName: String, mode: DictationMode, becameIdle: Bool)? = lock.withLock {
            guard lifecycle.phase.attempt == attempt else { return nil }
            var becameIdle = false
            switch phase {
            case .capturing(let mode):
                activeDictationMode = mode
            case .completed, .failed, .cancelled, .recoverable:
                _ = lifecycle.finish(attempt: attempt)
                if coordinatorStartTask?.attempt == attempt {
                    coordinatorStartTask = nil
                }
                carbonChordPressedAt = nil
                becameIdle = lifecycle.phase == .idle
            default:
                break
            }
            return (currentModelName, activeDictationMode, becameIdle)
        }
        guard let transition else { return }
        if transition.becameIdle {
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        let modelName = transition.modelName
        let mode = transition.mode
        DispatchQueue.main.async {
            guard self.lock.withLock({ self.lifecycle.isLatestAttempt(attempt) }) else { return }
            switch phase {
            case .preparing:
                VoiceHUDPanel.shared.updateState(.listening(modelName: modelName, mode: mode))

            case .capturing(let captureMode):
                if VoiceHUDPanel.shared.isVisible && captureMode == .handsFree && VoiceHUDPanel.shared.currentDictationMode == .hold {
                    VoiceHUDPanel.shared.updateDictationMode(captureMode)
                } else {
                    VoiceHUDPanel.shared.updateState(.listening(modelName: modelName, mode: captureMode))
                }

            case .finalizingAudio, .recognizing, .validatingRaw, .correcting, .validatingCorrection:
                VoiceHUDPanel.shared.updateState(.transcribing(modelName: modelName))

            case .readyForDelivery, .delivering:
                break

            case .completed(let outcome):
                switch outcome {
                case .inserted:
                    let text = VoiceInsertionService.shared.ownedText
                    if text.isEmpty {
                        VoiceHUDPanel.shared.updateState(
                            .error(message: LocalizationManager.shared.s("voice.error.noSpeech"))
                        )
                    } else {
                        VoiceHUDPanel.shared.updateState(.success(text: text))
                        self.showCorrectionDiff(for: text, attempt: attempt)
                    }
                case .savedButNotInserted:
                    let recoveryAction: VoiceHUDActionKind? = self.lock.withLock {
                        guard let metadata = self.pendingRecoverableMetadata else { return nil }
                        self.pendingRecoverableMetadata = nil
                        return .recoverTranscript(
                            sessionID: metadata.sessionID,
                            characterCount: metadata.characterCount,
                            recordedAt: metadata.timestamp
                        )
                    }
                    VoiceHUDPanel.shared.updateState(
                        .error(
                            message: LocalizationManager.shared.s("voice.error.targetChanged"),
                            action: recoveryAction
                        )
                    )
                case .copiedToClipboard(let count):
                    VoiceHUDPanel.shared.updateState(.success(
                        text: LocalizationManager.shared.s("voice.result.copiedCharacters", count)
                    ))
                case .voiceCommandExecuted:
                    // The intercept owns its in-progress/result HUD. Replacing it with the raw
                    // spoken command briefly exposed user content and hid the AI progress state.
                    break
                }

            case .failed(let failure):
                let presentation = self.errorPresentation(for: failure)
                VoiceHUDPanel.shared.updateState(
                    .error(message: presentation.message, action: presentation.action)
                )

            case .cancelled:
                VoiceHUDPanel.shared.hide()

            case .recoverable:
                break
            }
        }
    }

    /// Shows which words cleanup removed, so a bad correction is visible rather than
    /// silent. Fetched after the success state is already on screen: the diff is a
    /// refinement, and waiting on the actor for it would delay the result the user cares
    /// about.
    private func showCorrectionDiff(for finalText: String, attempt: UInt64) {
        let request = VoiceCorrectionDiffRequest(attempt: attempt, finalText: finalText)
        Task { [weak self] in
            guard let self,
                  let segments = await request.prepare(
                    transcriptLookup: { generation in
                        await VoiceSessionCoordinator.shared.transcripts(for: generation)
                    },
                    isLatestAttempt: { [weak self] candidate in
                        guard let self else { return false }
                        return self.lock.withLock {
                            self.lifecycle.isLatestAttempt(candidate)
                        }
                    },
                    onDiffMeasured: { diffMs in
                        Task {
                            await VoiceSessionCoordinator.shared.recordDiffLatency(
                                diffMs,
                                for: request.generation
                            )
                        }
                    }
                  ) else { return }
            await MainActor.run {
                // Keep the final freshness check and HUD write under the same lock. Toggle handling
                // may arrive off-main, so checking and then releasing the lock before the write
                // would leave one last interleaving window for a newer attempt.
                self.lock.withLock {
                    guard self.lifecycle.isLatestAttempt(request.attempt) else { return }
                    VoiceHUDPanel.shared.updateState(
                        .success(text: request.finalText, diffSegments: segments)
                    )
                }
            }
        }
    }

    // MARK: - Spoken AI commands

    /// Claims the transcript when it opens with an AI trigger phrase ("rewrite this",
    /// "summarise this", …). Returns `true` when the command was handled, so the session
    /// completes without typing the transcript verbatim.
    fileprivate func interceptVoiceCommand(_ transcript: String) async -> Bool {
        guard let command = VoiceAITriggerParser.parse(transcript: transcript) else {
            return false
        }

        let erasedFromDocument: String? = await MainActor.run {
            // Checked before the rollback: a command that cannot run must leave everything
            // already typed where it is.
            guard AIPreferences.isEnabled else {
                self.updateVoiceAIHUD(
                    .error(message: LocalizationManager.shared.s("ai.alert.disabled.message"))
                )
                return nil
            }

            // Whatever progressive typing put on screen was the spoken command, not content
            // the user wants kept. What a failed transform must put back is only what rollback
            // actually *removed from the document*: in the modes that do not type while speaking
            // that is empty, and restoring the transcript would insert text the user never had
            // on screen.
            let insertion = self.insertionServiceForTesting ?? VoiceInsertionService.shared
            let ownedText = insertion.ownedText
            // Rollback can decline to erase (the app changed, or a write is still pending).
            // Nothing left the document then, so there is nothing to put back.
            return insertion.rollback() > 0 ? ownedText : ""
        }
        guard let erasedFromDocument else { return true }

        let input: String
        // Selection and last-insertion results overwrite their source; spoken text inserts at the
        // caret.
        var replacing: SelectionReplacement?
        switch command.target {
        case .spoken(let text):
            input = text

        case .lastInsertion:
            // "proofread final insertion" — what the previous dictation typed. This session's
            // own transcript is the command itself, so with no record there is nothing to act on.
            let record = await MainActor.run {
                (self.insertionServiceForTesting ?? VoiceInsertionService.shared).lastInsertion
            }
            replacing = Self.lastInsertionReplacement(
                record: record,
                destinationPID: lock.withLock { sessionSourceApp?.processIdentifier }
            )
            input = replacing?.original ?? ""
            if replacing != nil, let field = record?.field {
                let wasLeft = await MainActor.run { () -> Bool in
                    guard VoiceInsertionField.wasLeft(field) else { return false }
                    self.showLastInsertionFieldLeft()
                    return true
                }
                if wasLeft { return true }
            }

        case .selection:
            // Awaited, not read inside `MainActor.run`: the read runs off main and can spend its
            // whole budget on AX IPC and the Chromium settle poll.
            let outcome = await withCheckedContinuation { continuation in
                SelectionReader.readSelectionForExplicitAIAction { continuation.resume(returning: $0) }
            }
            switch outcome {
            case .selection(let resolved):
                input = resolved.text
                replacing = resolved.replacement
            case .failure(let failure):
                await MainActor.run {
                    VoiceHUDPanel.shared.updateState(.error(message: failure.message(loc: .shared)))
                }
                return true
            }
        }

        return await MainActor.run { [replacing] in
            guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                VoiceHUDPanel.shared.updateState(
                    .error(message: self.emptyTargetMessage(for: command))
                )
                return true
            }

            // A spoken payload was rolled back off screen with its command, so a failed transform
            // would destroy it. Hand it over as the thing to put back — an AI that declines must
            // cost the user nothing. The other targets erased only the command phrase: the text
            // they work on is still in the document.
            var fallback: String?
            if case .spoken = command.target, !erasedFromDocument.isEmpty {
                fallback = erasedFromDocument
            }
            self.runAITransform(
                command,
                input: input,
                replacing: replacing,
                restoringOnFailure: fallback
            )
            return true
        }
    }

    /// The previous insertion as a verified replacement, or `nil` when there is none in the app
    /// this command was spoken to.
    ///
    /// The text is not selected, so the pipeline has to find it and select it before writing.
    /// `SelectionReplacementGuard` refuses when it was edited, is ambiguous, or cannot be read,
    /// which is why evidence is required here: inserting a corrected second copy is wrong too.
    static func lastInsertionReplacement(
        record: VoiceInsertionService.LastInsertion?,
        destinationPID: pid_t?
    ) -> SelectionReplacement? {
        guard let record, let destinationPID, destinationPID > 0,
              record.processIdentifier == destinationPID else { return nil }
        return SelectionReplacement(original: record.text, capturedElement: record.field?.element)
    }

    @MainActor
    private func showLastInsertionFieldLeft() {
        VoiceHUDPanel.shared.updateState(
            .error(message: LocalizationManager.shared.s("recovery.refuse.selectionSource"))
        )
    }

    /// Names what was missing, so "nothing happened" is never the whole story.
    private func emptyTargetMessage(for command: VoiceAICommand) -> String {
        let action = LocalizationManager.shared.s(command.kind.localizationKey)
        switch command.target {
        case .lastInsertion:
            return LocalizationManager.shared.s("voice.ai.empty.lastInsertion", action)
        case .selection:
            return LocalizationManager.shared.s("voice.ai.empty.selection", action)
        case .spoken:
            return LocalizationManager.shared.s("voice.ai.empty.spoken", action)
        }
    }

    @MainActor
    private func runAITransform(
        _ command: VoiceAICommand,
        input: String,
        replacing: SelectionReplacement? = nil,
        restoringOnFailure fallback: String? = nil
    ) {
        let action = LocalizationManager.shared.s(command.kind.localizationKey)
        updateVoiceAIHUD(.transcribing(
            modelName: LocalizationManager.shared.s("voice.ai.working", action)
        ))
        // Read before the transform is started, not after it answers: by then focus may have
        // moved, and the app that is frontmost then is not the one the user spoke to.
        let destination = lock.withLock { sessionSourceApp }
        let targetBundleID = destination?.bundleIdentifier ?? sourceBundleIDOverrideForTesting
        let operation = beginAITransform()
        let handle = (aiTransformRouterForTesting ?? AITransformRouter.shared).transformStreaming(
            kind: command.kind,
            input: input,
            bundleID: targetBundleID,
            sourceAppBundleID: targetBundleID,
            priority: .explicit,
            onPartial: nil,
            completionQueue: .main
        ) { result in
            DispatchQueue.main.async {
                guard self.claimAITransformCompletion(operation) else { return }
                switch result {
                case .success(let output) where !output.isEmpty:
                    self.lock.withLock { self.lastRetryableAICommand = nil }
                    self.updateVoiceAIHUD(.success(text: output))
                    self.deliverAIText(
                        output,
                        to: destination,
                        replacing: replacing,
                        undoOriginal: input,
                        insertionField: command.target == .lastInsertion
                            ? replacing?.capturedElement.map(AXElementHandle.init)
                            : nil
                    )
                case .success:
                    self.lock.withLock { self.lastRetryableAICommand = nil }
                    self.updateVoiceAIHUD(.error(
                        message: LocalizationManager.shared.s("voice.ai.emptyOutput")
                    ))
                    self.restore(fallback, to: destination)
                case .failure(let error):
                    if case .discarded = error { return }
                    let loc = LocalizationManager.shared
                    let message = Self.aiFailureMessage(error, loc: loc)
                    let canRetry = Self.isRetryableAIError(error)
                    self.lock.withLock {
                        self.lastRetryableAICommand = canRetry
                            ? RetryableVoiceAICommand(
                                command: command,
                                input: input,
                                replacing: replacing,
                                destination: destination
                            )
                            : nil
                    }
                    self.updateVoiceAIHUD(
                        .error(
                            message: message,
                            action: .aiErrorDetails(
                                title: loc.s("ai.alert.failed.title"),
                                message: message,
                                canRetry: canRetry
                            )
                        )
                    )
                    self.restore(fallback, to: destination)
                }
            }
        }
        retainAITransformHandle(handle, operation: operation)
    }

    /// Maps all actionable `AITransformError` cases through `AITransformFlow.localizedError(_:loc:)`
    /// so spoken AI failures surface specific guidance and remedies in the Voice HUD and popover.
    static func aiFailureMessage(
        _ error: AITransformError,
        loc: LocalizationManager = .shared
    ) -> String {
        switch error {
        case .discarded:
            return loc.s("voice.ai.failed")
        default:
            return AITransformFlow.localizedError(error, loc: loc)
        }
    }

    /// Transient or model-output errors where retrying the same spoken AI command can succeed.
    static func isRetryableAIError(_ error: AITransformError) -> Bool {
        switch error {
        case .rateLimited, .deferredBySystem, .busy, .concurrentRequests,
             .decodingFailure, .languageDrift, .unexpectedRewrite, .promptEcho:
            return true
        default:
            return false
        }
    }

    /// Re-runs the most recent retryable spoken AI command from the recovery popover.
    @MainActor
    public func retryLastAITransform() {
        guard let retryable = lock.withLock({ () -> RetryableVoiceAICommand? in
            let saved = lastRetryableAICommand
            lastRetryableAICommand = nil
            if let destination = saved?.destination {
                sessionSourceApp = destination
            }
            return saved
        }) else { return }

        runAITransform(
            retryable.command,
            input: retryable.input,
            replacing: retryable.replacing
        )
    }

    /// Starts a new spoken-command transform and invalidates any older result before its provider
    /// can reach the HUD or injection pipeline. Discard fires a `.discarded` completion, but that
    /// completion carries the old operation identity and therefore fails the claim below.
    private func beginAITransform() -> VoiceAITransformLifecycle.Operation {
        let state = lock.withLock { () -> (
            operation: VoiceAITransformLifecycle.Operation,
            previous: AITransformDiscardHandle?
        ) in
            let previous = aiTransformHandle?.handle
            aiTransformHandle = nil
            _ = aiTransformLifecycle.invalidate()
            return (aiTransformLifecycle.begin(), previous)
        }
        state.previous?.discard()
        return state.operation
    }

    private func retainAITransformHandle(
        _ handle: AITransformDiscardHandle,
        operation: VoiceAITransformLifecycle.Operation
    ) {
        let retained = lock.withLock { () -> Bool in
            guard aiTransformLifecycle.isActive(operation) else { return false }
            aiTransformHandle = (operation, handle)
            return true
        }
        if !retained { handle.discard() }
    }

    private func claimAITransformCompletion(
        _ operation: VoiceAITransformLifecycle.Operation
    ) -> Bool {
        lock.withLock {
            guard aiTransformLifecycle.claimCompletion(operation) else { return false }
            if aiTransformHandle?.operation == operation {
                aiTransformHandle = nil
            }
            return true
        }
    }

    @discardableResult
    private func discardActiveAITransform() -> Bool {
        let (invalidated, handle) = lock.withLock { () -> (Bool, AITransformDiscardHandle?) in
            let invalidated = aiTransformLifecycle.invalidate() != nil
            let handle = aiTransformHandle?.handle
            aiTransformHandle = nil
            return (invalidated, handle)
        }
        handle?.discard()
        return invalidated || handle != nil
    }

    @MainActor
    private func updateVoiceAIHUD(_ state: VoiceHUDState) {
        if let updateVoiceAIHUDForTesting {
            updateVoiceAIHUDForTesting(state)
            return
        }
        VoiceHUDPanel.shared.updateState(state)
    }

    /// Puts back text that was rolled back for a transform that then failed.
    @MainActor
    private func restore(_ text: String?, to destination: NSRunningApplication?) {
        guard let text else { return }
        deliverAIText(text, to: destination)
    }

    /// Hands AI output back to the app the dictation was aimed at, and to no other.
    ///
    /// The pipeline's legacy entry point captures whatever is frontmost when the work is
    /// enqueued and cannot be given a continuation predicate, so a completion that lands after
    /// the user switched apps delivers there instead. That output is the user's own selected or
    /// dictated text. Going through `SourceAppDelivery` reactivates the original process, refuses
    /// to deliver if a third app has taken over, and carries a predicate that keeps the pipeline's
    /// own later stages — the clipboard wait, the paste, the restore — bound to that same process.
    ///
    /// `replacing` is the text a `.selection` or `.lastInsertion` result must overwrite; the
    /// pipeline confirms it is selected (or selects it) before writing, and refuses rather than
    /// landing the result beside it. Spoken text inserts, so `nil`.
    ///
    /// `insertionField` is where a `.lastInsertion` text was typed. The user can change documents
    /// while the model works, and the text check alone would accept the same words there.
    @MainActor
    func deliverAIText(
        _ text: String,
        to destination: NSRunningApplication?,
        replacing: SelectionReplacement? = nil,
        undoOriginal: String? = nil,
        insertionField: AXElementHandle? = nil
    ) {
        guard !text.isEmpty else { return }
        let destinationBundleID = resolvedBundleIdentifier(for: destination)
        if muteStore.isMutedInCurrentContext(destinationBundleID) {
            DevTypeLog.voice.notice(
                "[Voice] AI delivery refused — target app is muted (\(DevTypeLog.boundedPublicIdentifier(destinationBundleID, label: "bundleID"), privacy: .public))"
            )
            showMutedAppNotice(bundleID: destinationBundleID)
            return
        }
        if let performAITextDeliveryForTesting {
            performAITextDeliveryForTesting(text, destination, replacing)
            return
        }
        let onUnavailable: (SelectionReader.SourceUnavailability) -> Void = { _ in
            self.updateVoiceAIHUD(.error(
                message: LocalizationManager.shared.s("voice.ai.targetUnavailable")
            ))
        }
        let operation: (@escaping @Sendable () -> Bool) -> Void = { shouldContinue in
            if let insertionField, VoiceInsertionField.wasLeft(insertionField) {
                self.showLastInsertionFieldLeft()
                return
            }
            if let undoOriginal {
                AIUndoStore.stash(
                    undoOriginal,
                    transformedText: text,
                    sourcePID: destination?.processIdentifier
                )
            }
            if let injectAITextForTesting = self.injectAITextForTesting {
                injectAITextForTesting(text, replacing)
                return
            }
            let processIdentifier = destination?.processIdentifier ?? 0
            TextInjectionPipeline.shared.inject(
                snippet: SnippetModel(title: "Voice AI", triggerKeyword: "", replacementText: text),
                triggerLength: 0,
                swallowed: .notSwallowed,
                eraseCountOverride: 0,
                preResolvedText: text,
                secureClipboardPaste: false,
                shouldContinue: shouldContinue,
                replacingSelection: replacing,
                completion: { outcome in
                    switch outcome {
                    case .succeeded, .degradedAXOnly, .postedUnverified:
                        Task { @MainActor in
                            VoiceInsertionService.shared.recordInsertion(
                                text, processIdentifier: processIdentifier
                            )
                        }
                    case .refused, .failedSilent:
                        break
                    }
                }
            )
        }
        if let deliverAITextGateForTesting {
            deliverAITextGateForTesting(onUnavailable, operation)
            return
        }
        SourceAppDelivery.perform(sourceApp: destination, onUnavailable: onUnavailable, operation: operation)
    }

    private func resolvedBundleIdentifier(for app: NSRunningApplication?) -> String? {
        if let targetBundleIdentifierOverrideForTesting {
            return targetBundleIdentifierOverrideForTesting(app)
        }
        return app?.bundleIdentifier
    }

    private func refuseDictationIfMuted(
        attempt: VoiceDictationLifecycle.Attempt,
        app: NSRunningApplication?
    ) -> Bool {
        let bundleID = resolvedBundleIdentifier(for: app)
        guard muteStore.isMutedInCurrentContext(bundleID) else { return false }
        _ = finishAttempt(attempt)
        EventTapEngine.shared.setVoiceSessionActive(false)
        DevTypeLog.voice.notice(
            "[Voice] dictation start refused — target app is muted (\(DevTypeLog.boundedPublicIdentifier(bundleID, label: "bundleID"), privacy: .public))"
        )
        showMutedAppNotice(bundleID: bundleID)
        return true
    }

    private func showMutedAppNotice(bundleID: String?) {
        let message = LocalizationManager.shared.s("palette.delivery.mutedRefused")
        if let showMutedAppNoticeForTesting {
            showMutedAppNoticeForTesting(bundleID)
            return
        }
        ToastPanel.show(
            message,
            symbol: "speaker.slash.fill",
            tone: .warning,
            preempt: true
        )
    }

    // MARK: - Messaging

    private func recordPreflightTerminal(_ diagnostic: VoiceTerminalDiagnostic) {
        if let preflightTerminalForTesting {
            preflightTerminalForTesting(diagnostic)
            return
        }
        _ = VoiceDiagnosticsRecorder.shared.recordTerminal(diagnostic)
        ActivityHistoryStore.publish(.voiceTerminal(diagnostic))
    }

    private func showError(_ message: String, action: VoiceHUDActionKind? = nil, attempt: UInt64) {
        DispatchQueue.main.async {
            guard self.lock.withLock({ self.lifecycle.isLatestAttempt(attempt) }) else { return }
            if let showErrorForTesting = self.showErrorForTesting {
                showErrorForTesting(message, action)
                return
            }
            VoiceHUDPanel.shared.updateState(.error(message: message, action: action))
        }
    }

    private func showError(_ presentation: VoicePermissionFailurePresentation, attempt: UInt64) {
        showError(
            LocalizationManager.shared.s(presentation.messageKey),
            action: presentation.destination.map { VoiceHUDActionKind.setup($0) },
            attempt: attempt
        )
    }

    private func showError(for failure: VoiceFailure, attempt: UInt64) {
        let presentation = errorPresentation(for: failure)
        showError(presentation.message, action: presentation.action, attempt: attempt)
    }

    private func showReadyNotice(attempt: UInt64) {
        DispatchQueue.main.async {
            guard self.lock.withLock({ self.lifecycle.isLatestAttempt(attempt) }) else { return }
            let loc = LocalizationManager.shared
            let message: String
            if let shortcut = HotkeyPreferences.voiceShortcut {
                message = loc.s("voice.permission.microphoneReady", shortcut.displayString)
            } else {
                message = loc.s("voice.permission.microphoneReady.noShortcut")
            }
            if let showReadyNoticeForTesting = self.showReadyNoticeForTesting {
                showReadyNoticeForTesting(message)
                return
            }
            ToastPanel.show(message, symbol: "mic.fill")
        }
    }

    /// Message and button for a structured failure. The permission codes re-read the live status,
    /// because a restricted Mac needs different advice from a denied one and the code covers both.
    private func errorPresentation(
        for failure: VoiceFailure
    ) -> (message: String, action: VoiceHUDActionKind?) {
        let permission: VoicePermissionFailurePresentation
        switch failure.code {
        case .microphonePermissionDenied:
            permission = .microphone(preflight.microphoneStatus())
        case .speechRecognitionPermissionDenied:
            permission = .speechRecognition(preflight.speechStatus())
        default:
            return (Self.message(for: failure), Self.setupAction(for: failure.code))
        }
        return (
            LocalizationManager.shared.s(permission.messageKey),
            permission.destination.map { VoiceHUDActionKind.setup($0) }
        )
    }

    /// Where a failure can be fixed, or `nil` when no setting would help.
    static func setupDestination(for code: FailureCode) -> VoiceSetupDestination? {
        switch code {
        case .microphonePermissionDenied: return .systemSettings(.microphone)
        case .speechRecognitionPermissionDenied: return .systemSettings(.speechRecognition)
        case .accessibilityPermissionDenied: return .systemSettings(.accessibility)
        case .noMicrophone, .microphoneStalled: return .soundSettings
        case .missingAPIKey, .credentialUnavailable, .authFailed, .cloudAudioConsentRequired,
             .modelNotFound, .modelLoadFailed, .modelDigestMismatch,
             .noReadyProvider, .endpointUnreachable:
            return .voicePreferences
        default:
            return nil
        }
    }

    static func setupAction(for code: FailureCode) -> VoiceHUDActionKind? {
        setupDestination(for: code).map { VoiceHUDActionKind.setup($0) }
    }

    /// Codes whose own sentence already names the remedy that `userAction` would repeat.
    ///
    /// "Allow microphone access in System Settings" followed by the `.grantMicrophonePermission`
    /// remedy would say the same thing twice. Everything *not* listed here gets its remedy
    /// appended — which is the whole point: `manifestWriteFailed` carries `.freeDiskSpace` and
    /// used to reach the user as "Could not save the session", naming the fault and no fix.
    ///
    /// `RefusalRemedyTests` walks every `FailureCode` × `UserAction` pair and holds this honest:
    /// a code either names its own remedy or is given one.
    static let codesNamingTheirOwnRemedy: Set<FailureCode> = [
        .microphonePermissionDenied,
        .speechRecognitionPermissionDenied,
        .accessibilityPermissionDenied,
        .missingAPIKey,
        .credentialUnavailable,
        .authFailed,
        .diskFull,
        .modelNotFound,
        .modelLoadFailed,
        .cloudAudioConsentRequired,
        .buildLacksSpeechAnalyzer,
        .microphoneStalled
    ]

    /// Maps a structured failure to something the user can act on. The failure already
    /// carries a `userAction`, so the message names the fix rather than the fault.
    static func message(
        for failure: VoiceFailure,
        localization: LocalizationManager = .shared
    ) -> String {
        let sentence = baseMessage(for: failure, localization: localization)
        guard let action = failure.userAction,
              !codesNamingTheirOwnRemedy.contains(failure.code) else { return sentence }
        return sentence + " " + localization.s(action.remedyKey)
    }

    /// The fault half — what happened, with no remedy attached. Callers want `message(for:)`.
    private static func baseMessage(
        for failure: VoiceFailure,
        localization: LocalizationManager
    ) -> String {
        switch failure.code {
        case .noMicrophone: return localization.s("voice.error.noMicrophone")
        case .microphonePermissionDenied: return localization.s("voice.error.microphoneDenied")
        case .accessibilityPermissionDenied: return localization.s("voice.error.accessibilityDenied")
        case .speechNoSpeech: return localization.s("voice.error.noSpeech")
        case .zeroFramesCaptured: return localization.s("voice.error.noAudioCaptured")
        case .microphoneStalled: return localization.s("voice.error.microphoneStalled")
        case .captureProtocolViolation: return localization.s("voice.error.sessionInternal")
        case .captureBackpressure, .deviceChangeInterrupted:
            return localization.s("voice.error.audioInterrupted")
        case .diskFull: return localization.s("voice.error.diskFull")
        case .audioEncodingFailed: return localization.s("voice.error.audioEncoding")
        case .missingAPIKey: return localization.s("voice.error.geminiKeyMissing")
        case .credentialUnavailable: return localization.s("voice.error.keychainUnavailable")
        case .cloudAudioConsentRequired: return localization.s("voice.cloudConsent.message")
        case .speechRecognitionPermissionDenied:
            return localization.s("voice.error.speechRecognitionDenied")
        case .authFailed: return localization.s("voice.error.invalidAPIKey")
        case .endpointUnreachable: return localization.s("voice.error.endpointUnreachable")
        case .noReadyProvider: return localization.s("voice.error.noReadyProvider")
        case .buildLacksSpeechAnalyzer: return localization.s("prefs.voice.speechModels.status.buildLacksSpeech")
        case .modelNotFound, .modelLoadFailed: return localization.s("voice.error.modelUnavailable")
        case .modelDigestMismatch: return localization.s("voice.error.modelIntegrity")
        case .rateLimited: return localization.s("voice.error.rateLimited")
        case .quotaExhausted: return localization.s("voice.error.quotaExhausted")
        case .requestTimeout, .correctionTimeout: return localization.s("voice.error.timeout")
        case .speechCoverageGap, .speechRepeatedLoop, .speechProtocolViolation:
            return localization.s("voice.error.transcriptValidation")
        case .correctionRefusal, .correctionHallucination,
             .correctionProtectedSpanAltered, .correctionUnsupportedEdit:
            return localization.s("voice.error.correctionRejected")
        case .targetLeaseExpired, .targetAppTerminated:
            return localization.s("voice.error.targetChanged")
        case .secureInputActive: return localization.s("voice.error.secureInput")
        case .manifestWriteFailed: return localization.s("voice.error.sessionSave")
        case .staleGeneration: return localization.s("voice.error.superseded")
        case .synthesisDisabled: return localization.s("voice.error.synthesisDisabled")
        case .synthesisSecretRefused: return localization.s("voice.error.synthesisSecretRefused")
        case .synthesisInputTooLarge: return localization.s("voice.error.synthesisInputTooLarge")
        case .synthesisVoiceNotPermitted: return localization.s("voice.error.synthesisVoiceNotPermitted")
        case .synthesisFailed: return localization.s("voice.error.synthesisFailed")
        }
    }
}
