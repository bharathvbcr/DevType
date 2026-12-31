import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

/// §8.1 / §1.7: the whole clipboard snapshot → paste → restore invariant, in one place.
///
/// The invariant this type exists to protect: **the user's clipboard must survive an expansion.**
/// That is harder than it looks, because the payload has to stay on the pasteboard long enough for
/// the target app to read it, which means restore is always deferred, which means two expansions
/// can overlap. Before §1.7 the second expansion snapshotted the *first* expansion's payload as
/// "the user's clipboard" and later restored it — so a back-to-back expand could leave a previous
/// snippet, including the concealed secure-clipboard password payload, on the clipboard forever.
///
/// Ownership is therefore explicit: a `ClipboardTicket` records what we replaced and the
/// generation token that decides whether our restore is still the current one, and a new expansion
/// *inherits* the pending ticket's contents when it finds its own payload still on the board.
public final class PasteboardBroker {
    public static let shared = PasteboardBroker()

    // MARK: - Types

    /// Outcome of one clipboard paste after optional operation-specific AX verification.
    public enum PasteDeliveryResult: Equatable {
        /// Cmd+V could not be posted (Post Events denied / CGEvent create failed).
        case notPosted
        /// AX confirmed the expected text landed.
        case delivered
        /// Legacy input retained for compatibility; current delivery treats readable misses as unavailable.
        case failed
        /// Cmd+V was posted but AX cannot confirm (normal for Chrome / Electron / many terminals).
        case unavailable
    }

    /// Why an unverified clipboard paste ended without AX confirmation.
    public enum UnverifiedPasteReason: Equatable, Sendable {
        /// AX could not read the focused field (normal for Chrome, Electron, terminals),
        /// or no text verification was requested.
        case axUnreadable
        /// AX was readable during the hold window, but did not yet observe the pasted text.
        case axReadableMiss
    }

    /// Rich outcome of one clipboard paste carrying both the compatibility `result` and, when
    /// unverified, whether AX was unreadable vs. readable-but-missed.
    public struct PasteDeliveryReport: Equatable {
        public let result: PasteDeliveryResult
        public let unverifiedReason: UnverifiedPasteReason?

        public init(result: PasteDeliveryResult, unverifiedReason: UnverifiedPasteReason? = nil) {
            self.result = result
            self.unverifiedReason = unverifiedReason
        }
    }

    /// Pure classification of why an unverified paste hold loop ended without delivery proof.
    public static func classifyUnverifiedReason(
        lastDelivery: DeliveryVerifier.TextDeliveryVerification,
        observedReadableMiss: Bool
    ) -> UnverifiedPasteReason {
        if lastDelivery == .failed || observedReadableMiss {
            return .axReadableMiss
        }
        return .axUnreadable
    }

    /// Pure policy for the post-Cmd+V clipboard-hold loop (unit-tested without AppKit paste).
    public enum PasteHoldDecision: Equatable {
        case succeed
        case failConfirmed
        case retryPaste
        case waitMore
        case giveUpUnverified
    }

    public typealias PasteboardSnapshot = [[NSPasteboard.PasteboardType: Data]]

    /// Exact result of a deliberate user clipboard write. The public UI contract is the
    /// `didWrite` boolean; the richer internal result keeps tests and diagnostics from collapsing
    /// "write failed but the old board was recovered" into either success or silent data loss.
    enum UserClipboardWriteOutcome: Equatable {
        case written
        case writeFailedPriorRestored
        case writeFailedNoPriorSnapshot
        case writeFailedRestoreFailed
        case ownershipLost

        var didWrite: Bool { self == .written }

        fileprivate var diagnosticLabel: String {
            switch self {
            case .written: return "written"
            case .writeFailedPriorRestored: return "writeFailedPriorRestored"
            case .writeFailedNoPriorSnapshot: return "writeFailedNoPriorSnapshot"
            case .writeFailedRestoreFailed: return "writeFailedRestoreFailed"
            case .ownershipLost: return "ownershipLost"
            }
        }
    }

    enum UserClipboardRestoreOutcome: Equatable {
        case restored
        case ownershipLost
        case failed
    }

    /// Fault-injectable boundary around AppKit's boolean-returning pasteboard writes. Production
    /// supplies closures over `NSPasteboard.general`; tests can force each refusal and ownership
    /// race without touching the user's real clipboard.
    struct UserClipboardWriteOperations {
        let clearContents: () -> Int
        let currentChangeCount: () -> Int
        let setString: (String) -> Bool
        let restoreSnapshot: (PasteboardSnapshot, Int) -> UserClipboardRestoreOutcome
    }

    enum ClipboardPublicationOutcome: Equatable {
        case published(ownedChangeCount: Int)
        case writeFailed(ownedChangeCount: Int)
        case ownershipLost
        case notPrepared
    }

    /// The original clear count is the only ownership authority. Steps contain already
    /// prepared representations; every write and every continuation is checked. This lock
    /// serializes our publishers, not external processes, which remain inherently concurrent.
    private static let publicationLock = NSLock()

    static func publishClipboard(
        policy: PasteboardWritePolicy,
        prepareForNewContents: (NSPasteboard.ContentsOptions) -> Int,
        currentChangeCount: () -> Int,
        writes: [() -> Bool],
        expectedChangeCount: Int? = nil
    ) -> ClipboardPublicationOutcome {
        publishPreparedClipboard(
            prepareContents: { prepareForNewContents(policy.contentsOptions) },
            currentChangeCount: currentChangeCount,
            writes: writes,
            expectedChangeCount: expectedChangeCount
        )
    }

    static func publishClipboard(
        on writer: SecretPasteboardWriting,
        policy: PasteboardWritePolicy,
        writes: [() -> Bool],
        expectedChangeCount: Int? = nil
    ) -> ClipboardPublicationOutcome {
        publishClipboard(
            policy: policy,
            prepareForNewContents: { writer.prepareForNewContents(with: $0) },
            currentChangeCount: { writer.changeCount },
            writes: writes,
            expectedChangeCount: expectedChangeCount
        )
    }

    private static func publishPreparedClipboard(
        prepareContents: () -> Int,
        currentChangeCount: () -> Int,
        writes: [() -> Bool],
        expectedChangeCount: Int? = nil
    ) -> ClipboardPublicationOutcome {
        guard !writes.isEmpty, writes.count <= 16 else { return .notPrepared }
        publicationLock.lock()
        defer { publicationLock.unlock() }
        if let expectedChangeCount, currentChangeCount() != expectedChangeCount {
            return .ownershipLost
        }
        let owned = prepareContents()
        for write in writes {
            guard currentChangeCount() == owned else { return .ownershipLost }
            let wrote = write()
            guard currentChangeCount() == owned else { return .ownershipLost }
            guard wrote else { return .writeFailed(ownedChangeCount: owned) }
        }
        return .published(ownedChangeCount: owned)
    }

    /// nspasteboard.org markers: tell clipboard managers not to record our payload.
    public static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    public static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    public static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    /// The writes that publish a payload representation by representation, in the only order that
    /// never exposes it unmarked: the policy's markers, then `payload`.
    ///
    /// A clipboard manager reacts to the change count moving at `prepareForNewContents(with:)` and
    /// reads the board a moment later. The markers are what make it skip the entry, so they must
    /// already be on the board when the first payload byte is. Written after the payload, each
    /// marker is one more pasteboard round trip during which a secret sits readable and unmarked.
    static func markedPublication(
        on writer: SecretPasteboardWriting,
        policy: PasteboardWritePolicy,
        payload: [() -> Bool]
    ) -> [() -> Bool] {
        policy.markerTypes.map { marker in
            { writer.setData(Data(), forType: marker) }
        } + payload
    }

    static func concealedPublication(
        on writer: SecretPasteboardWriting,
        payload: [() -> Bool]
    ) -> [() -> Bool] {
        markedPublication(on: writer, policy: .secret, payload: payload)
    }

    /// §1.7: `oldItems` used to eagerly materialise **every** representation of **every** item on
    /// the main thread. A 20-image clipboard is tens of megabytes of copying on the keystroke path,
    /// and a lazily-provided item (a file promise, a Photos drag) is either paid for in full or
    /// silently lost. Bounded instead, with the tradeoff stated explicitly: we restore the first
    /// `snapshotMaxItems` items up to `snapshotMaxBytes`, and we do **not** attempt to preserve
    /// promised-file representations at all — forcing a promise here can block main indefinitely.
    /// Anything skipped is logged, so a user who loses a promise sees why.
    public static let snapshotMaxItems = 8
    public static let snapshotMaxBytes = 4 * 1024 * 1024
    public static let snapshotSkippedTypes: Set<String> = [
        "com.apple.pasteboard.promised-file-content-type",
        "com.apple.pasteboard.promised-file-url",
        "com.apple.pasteboard.promised-suggested-file-name",
        "com.apple.pasteboard.PasteboardName",
        "NSPromiseContentsPboardType"
    ]

    /// One expansion's ownership of the pasteboard.
    struct ClipboardTicket {
        let pasteboard: NSPasteboard
        let oldItems: PasteboardSnapshot?
        let generation: UInt64
        /// The `changeCount` we produced. Anything else means someone else wrote the board.
        var targetChangeCount: Int
        var bundleID: String?
    }

    /// One outer clipboard save/restore session spanning multiple sequential text segments.
    /// Captures the user's clipboard once before the first segment, tracks the latest residency
    /// deadline across all published segments, and restores the user's clipboard once when
    /// `endClipboardSession` runs after the final segment (or on cancellation).
    final class ClipboardSession {
        private let lock = NSLock()
        fileprivate let userSnapshot: PasteboardSnapshot?
        fileprivate var lastTicket: ClipboardTicket?
        fileprivate var lastResidency: PayloadResidency?
        fileprivate var lastResult: PasteDeliveryResult = .notPosted
        fileprivate var latestResidencyDeadline: TimeInterval?
        fileprivate var pendingUnverifiedDeadline: TimeInterval?
        fileprivate var isEnded = false

        fileprivate init(userSnapshot: PasteboardSnapshot?) {
            self.userSnapshot = userSnapshot
        }

        /// The latest unverified residency deadline recorded across all segments in this session.
        var currentLatestResidencyDeadline: TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            return latestResidencyDeadline
        }

        fileprivate func record(
            ticket: ClipboardTicket,
            result: PasteDeliveryResult,
            residency: PayloadResidency?
        ) {
            lock.lock()
            defer { lock.unlock() }
            guard !isEnded else { return }
            lastTicket = ticket
            lastResult = result
            lastResidency = residency
            if let residency, result != .delivered, result != .notPosted {
                let holdDeadline = residency.postedAt + residency.unverifiedHold
                if let existing = latestResidencyDeadline {
                    latestResidencyDeadline = max(existing, holdDeadline)
                } else {
                    latestResidencyDeadline = holdDeadline
                }
                pendingUnverifiedDeadline = residency.postedAt
                    + min(residency.unverifiedHold, InjectTiming.unverifiedPayloadResidencyCeiling)
            } else {
                pendingUnverifiedDeadline = nil
            }
        }

        fileprivate func publicationGateSnapshot() -> (ticket: ClipboardTicket?, deadline: TimeInterval?) {
            lock.lock()
            defer { lock.unlock() }
            return (lastTicket, pendingUnverifiedDeadline)
        }

        fileprivate func markEnded() -> (
            ticket: ClipboardTicket,
            result: PasteDeliveryResult,
            residency: PayloadResidency?,
            latestDeadline: TimeInterval?
        )? {
            lock.lock()
            defer { lock.unlock() }
            guard !isEnded else { return nil }
            isEnded = true
            guard let ticket = lastTicket else { return nil }
            return (ticket, lastResult, lastResidency, latestResidencyDeadline)
        }
    }

    /// §8.12: everything the release decision needs, captured at the moment ⌘V was posted.
    ///
    /// Residency is a property of the *keystroke*, not of whichever code path happens to finish
    /// first, so the deadline is absolute. The previous `deferBy:` delay was measured from wherever
    /// the caller stood: an outcome reached in 0 ms and one reached in 300 ms both waited the same
    /// extra interval, so the actual time the bytes spent on the board was never a stated number.
    struct PayloadResidency {
        /// When ⌘V finished posting.
        let postedAt: TimeInterval
        /// Minimum time on the board when nothing proves the host read it.
        let unverifiedHold: TimeInterval
        /// Hard cap including stall extensions. Never below `unverifiedHold`.
        let ceiling: TimeInterval
        /// Process the ⌘V was aimed at, for the stall probe. `nil` disables the probe.
        let targetPID: pid_t?
        /// Whether that process was answering AX when we posted. Without a positive baseline a
        /// silent app is just an app that never speaks AX, not a stalled one, and extending on
        /// that would hold every expansion in an AX-dead host to the ceiling.
        let hostRespondedAtPaste: Bool
        let bundleID: String?
        /// How long past the hold's answer a caller that keeps judging the field needs the payload
        /// to stay (`residencyAfterHold`); 0 for every other paste.
        var afterAnswer: TimeInterval = 0

        var hardDeadline: TimeInterval { postedAt + max(ceiling, unverifiedHold) }

    }

    // MARK: - State

    private static let signposter = OSSignposter(logger: DevTypeLog.inject)

    private let hid: HIDKeyPoster
    private let verifier: DeliveryVerifier
    private let timing: InjectTimingStore
    private let policyStore: AppInjectionPolicyStore
    private let telemetry: InjectTelemetryLog
    private let now: () -> TimeInterval
    private let environment: Environment

    /// Everything the text paste asks the machine instead of its arguments: which board it
    /// writes, whether ⌘V may be posted, whether Secure Input is on, whether the target is still
    /// the target, and how the user's clipboard is read. Production uses `.live`; a test hands in
    /// a named pasteboard and fixed answers, so the whole publish → ⌘V → hold → release sequence
    /// runs against a board that is not the user's clipboard.
    struct Environment {
        var pasteboard: () -> NSPasteboard = { .general }
        var canPostEvents: () -> Bool = { CGPreflightPostEventAccess() }
        var secureInputActive: () -> Bool = { AXContextChecker.isSecureEventInputEnabledLive() }
        /// The process a paste's target is captured against.
        var frontmostPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var targetCurrent: (PasteTarget, _ checkRange: Bool, _ checkElement: Bool) -> Bool = {
            target, checkRange, checkElement in
            target.isCurrent(checkRange: checkRange, checkElement: checkElement)
        }
        var snapshot: (NSPasteboard) -> PasteboardSnapshot? = { PasteboardBroker.snapshotPasteboard($0) }
        var prepareForNewContents: (NSPasteboard, NSPasteboard.ContentsOptions) -> Int = {
            $0.prepareForNewContents(with: $1)
        }
        var appRespondsToAX: (pid_t) -> Bool = { AXContextChecker.appRespondsToAX(pid: $0) }

        static let live = Environment()
    }

    /// Record of the most recent clipboard restore published by this broker onto its pasteboard.
    ///
    /// Restored items carry synthetic `.transient` and `.autoGenerated` markers so third-party
    /// clipboard managers skip them. Binding the restore's `changeCount` to the `originalMarkers`
    /// observed on the snapshot before restore markers were prepended lets DevType's own readers
    /// and subsequent snapshots distinguish DevType-injected markers from externally marked items
    /// without relying on spoofable pasteboard markers.
    private struct RestoredClipboardRecord: Equatable {
        let changeCount: Int
        let originalMarkers: ClipboardPrivacyMarkers
    }

    /// §2.4: `os_unfair_lock` rather than `NSLock` — taken from the inject path.
    private let restoreLock = UnfairLock()
    private var restoreGeneration: UInt64 = 0
    private var pendingTicket: ClipboardTicket?
    /// Until when `pendingTicket`'s payload is still inside its residency, i.e. may still be waiting
    /// to be read. Set when ⌘V goes out (that is when a read becomes possible), cleared with the
    /// ticket. A following paste waits on it — see `publicationGateWait`.
    private var pendingLeaseDeadline: TimeInterval?
    private var lastRestoredClipboard: RestoredClipboardRecord?

    /// Native expansion bytes only. Keyed by standardized path + mtime + size,
    /// one entry per path, oldest insertion first. Not the TIFF+PNG fallback.
    private struct NativeImageCacheEntry {
        let path: String
        let modifiedAt: Date
        let byteCount: Int
        let type: NSPasteboard.PasteboardType
        let data: Data
    }

    private let nativeImageCacheLock = UnfairLock()
    private var nativeImageCache: [NativeImageCacheEntry] = []
    private static let nativeImageCacheEntryLimit = 4

    public convenience init(
        hid: HIDKeyPoster = HIDKeyPoster.shared,
        verifier: DeliveryVerifier = DeliveryVerifier.shared,
        timing: InjectTimingStore = InjectTimingStore.shared,
        policyStore: AppInjectionPolicyStore = AppInjectionPolicyStore.shared,
        telemetry: InjectTelemetryLog = InjectTelemetryLog.shared,
        now: @escaping () -> TimeInterval = InputClock.monotonicNow
    ) {
        self.init(
            hid: hid,
            verifier: verifier,
            timing: timing,
            policyStore: policyStore,
            telemetry: telemetry,
            now: now,
            environment: .live
        )
    }

    init(
        hid: HIDKeyPoster,
        verifier: DeliveryVerifier = DeliveryVerifier.shared,
        timing: InjectTimingStore = InjectTimingStore.shared,
        policyStore: AppInjectionPolicyStore = AppInjectionPolicyStore.shared,
        telemetry: InjectTelemetryLog = InjectTelemetryLog.shared,
        now: @escaping () -> TimeInterval = InputClock.monotonicNow,
        environment: Environment
    ) {
        self.hid = hid
        self.verifier = verifier
        self.timing = timing
        self.policyStore = policyStore
        self.telemetry = telemetry
        self.now = now
        self.environment = environment
    }

    // MARK: - Generation tokens

    /// Next restore generation token. Pure helper for tests; production uses `beginRestoreGeneration()`.
    public static func nextRestoreGeneration(current: UInt64) -> UInt64 {
        current &+ 1
    }

    @discardableResult
    public func beginRestoreGeneration() -> UInt64 {
        restoreLock.lock()
        restoreGeneration = PasteboardBroker.nextRestoreGeneration(current: restoreGeneration)
        let token = restoreGeneration
        restoreLock.unlock()
        return token
    }

    /// Abandon scheduled restoration and paste work when a deliberate copy supersedes it.
    /// Clipboard handling markers are shared conventions and never establish ownership.
    public func invalidatePendingRestore() {
        _ = suspendPendingRestoreKeepingUserSnapshot()
    }

    /// A secret copy must supersede the expansion's scheduled restore without discarding
    /// the user clipboard that restore was going to put back. The generation bump makes
    /// `releaseWhenDue` bail; clearing the ticket stops it from firing later.
    public func suspendPendingRestoreKeepingUserSnapshot() -> PasteboardSnapshot? {
        _ = beginRestoreGeneration()
        restoreLock.lock()
        let snapshot = pendingTicket?.oldItems
        pendingTicket = nil
        pendingLeaseDeadline = nil
        restoreLock.unlock()
        return snapshot
    }

    /// Quitting: put the user's clipboard back now, if our payload is still the board's content.
    ///
    /// Nothing else can. The release timers die with the process, and AppKit materialises every
    /// promised representation when an app terminates (verified against `NSApplication.terminate`:
    /// a lazily provided payload nobody read is provided then and stays on the board), so a quit
    /// inside a hold would leave the snippet — not the user's clipboard — behind. A crash leaves
    /// worse: the types stay advertised with no data behind them (verified: the board then answers
    /// every read with nothing) and no code of ours runs to repair it.
    ///
    /// Guarded exactly like any restore: a board someone else has written since is not touched.
    /// One attempt and no retry timer, because nothing runs after `applicationWillTerminate`.
    public func restorePendingClipboardForTermination() {
        restoreLock.lock()
        let ticket = pendingTicket
        restoreLock.unlock()
        guard let ticket else { return }
        restore(ticket, attempt: InjectTiming.maxPasteboardRestoreAttempts - 1)
    }

    /// Pure policy: may the contents currently on the board be adopted as "the user's clipboard"
    /// and restored after an expansion?
    ///
    /// Not when they are concealed. A concealed payload is either a secret the user copied or a
    /// leftover of ours; restoring either one later would put a password back on the pasteboard
    /// *after* `SecretClipboard` cleared it, with nothing left to clear it again.
    public static func mayAdoptAsUserClipboard(types: [NSPasteboard.PasteboardType]?) -> Bool {
        guard let types else { return true }
        return !types.contains(concealedType)
    }

    public func currentRestoreGeneration() -> UInt64 {
        restoreLock.lock()
        defer { restoreLock.unlock() }
        return restoreGeneration
    }

    // MARK: - Delays

    /// Blind size-only restore delay — the pre-§3.4 behaviour, kept for callers (and tests) that
    /// ask for the delay without an app to adapt to.
    public func calculateRestoreDelay(payloadBytes: Int) -> TimeInterval {
        InjectTimingStore.blindRestoreDelay(payloadBytes: payloadBytes)
    }

    /// §3.4: adaptive when we have measured this app, identical to `calculateRestoreDelay` when not.
    public func restoreDelay(bundleID: String?, payloadBytes: Int) -> TimeInterval {
        timing.restoreDelay(bundleID: bundleID, payloadBytes: payloadBytes)
    }

    public func calculateImageRestoreDelay(payloadBytes: Int) -> TimeInterval {
        InjectTimingStore.imageRestoreDelay(payloadBytes: payloadBytes)
    }

    internal static func hasBinaryAttachmentRepresentation(
        _ representations: [(NSPasteboard.PasteboardType, Data)]
    ) -> Bool {
        representations.contains { type, _ in
            type == .rtfd || type == .png || type == .tiff
        }
    }

    internal static func effectiveRestoreDelay(
        for representations: [(NSPasteboard.PasteboardType, Data)],
        baseDelay: TimeInterval
    ) -> TimeInterval {
        guard hasBinaryAttachmentRepresentation(representations) else { return baseDelay }
        let payloadBytes = representations.reduce(0) { $0 + $1.1.count }
        return max(baseDelay, InjectTimingStore.imageRestoreDelay(payloadBytes: payloadBytes))
    }

    internal static func effectiveHoldTimeout(
        for representations: [(NSPasteboard.PasteboardType, Data)],
        baseHoldTimeout: TimeInterval,
        restoreDelay: TimeInterval
    ) -> TimeInterval {
        let floor = hasBinaryAttachmentRepresentation(representations)
            ? max(restoreDelay, InjectTiming.imageDeliveryHoldTimeout)
            : restoreDelay
        return max(baseHoldTimeout, floor)
    }

    internal static func effectiveUnverifiedResidencyFloor(
        for representations: [(NSPasteboard.PasteboardType, Data)],
        restoreDelay: TimeInterval
    ) -> TimeInterval {
        guard hasBinaryAttachmentRepresentation(representations) else { return restoreDelay }
        return max(restoreDelay, InjectTiming.unverifiedPayloadResidencyFloor)
    }

    // MARK: - Hold policy

    /// Historical counts and host trust are not proof that this asynchronous paste
    /// cannot still arrive. Keep this public adapter for existing clients; its former
    /// retry arguments cannot authorize a corrective write.
    public static let requiredFailureConfirmations = 2

    public static func decidePasteHold(
        delivery: DeliveryVerifier.TextDeliveryVerification,
        pasteAttemptsCompleted: Int,
        maxAttempts: Int = InjectTiming.pasteDeliveryMaxAttempts,
        elapsed: TimeInterval,
        holdTimeout: TimeInterval = InjectTiming.pasteDeliveryHoldTimeout,
        consecutiveFailures: Int = .max,
        trustFailureVerdict: Bool = true
    ) -> PasteHoldDecision {
        decidePasteHold(delivery: delivery, elapsed: elapsed, holdTimeout: holdTimeout)
    }

    public static func decidePasteHold(
        delivery: DeliveryVerifier.TextDeliveryVerification,
        elapsed: TimeInterval,
        holdTimeout: TimeInterval = InjectTiming.pasteDeliveryHoldTimeout
    ) -> PasteHoldDecision {
        if delivery == .delivered { return .succeed }
        return elapsed < holdTimeout ? .waitMore : .giveUpUnverified
    }

    // MARK: - Payload residency policy (§8.12)

    /// How much longer our payload must stay on the pasteboard, given how the paste ended.
    ///
    /// The question this answers is **not** "did the text arrive" but "has the host read the
    /// bytes yet" — and only one outcome answers it:
    ///
    /// - `.delivered`: AX found the text in the field, so the host demonstrably read the board.
    ///   Restore immediately; the user gets their clipboard back as fast as ever.
    /// - `.notPosted`: no ⌘V exists, so there is nothing to be consumed. Restore immediately.
    /// - `.unavailable`: ⌘V went out and AX could tell us nothing. This is the Electron/Chromium
    ///   case, the majority of real pastes, and it is *zero* evidence — hold for the full residency.
    /// - `.failed`: AX is readable and the text is absent. That is evidence about the *field*, not
    ///   about the pasteboard: a host that has not yet dequeued the keystroke reads exactly the
    ///   same. Hold.
    ///
    /// Returns 0 rather than a negative interval when the residency has already elapsed — by the
    /// time a slow verification ladder finishes, it usually has.
    public static func remainingPayloadResidency(
        result: PasteDeliveryResult,
        elapsedSincePaste: TimeInterval,
        unverifiedHold: TimeInterval
    ) -> TimeInterval {
        switch result {
        case .delivered, .notPosted:
            return 0
        case .failed, .unavailable:
            return max(0, unverifiedHold - max(0, elapsedSincePaste))
        }
    }

    /// May an unverified paste keep the payload *past* its residency because the target app has
    /// stopped answering AX?
    ///
    /// A frozen host is the failure mode a fixed residency cannot cover: our ⌘V sits in its event
    /// queue for as long as its main thread is busy, and no timer chosen in advance is long enough.
    /// An app that is not servicing AX is not servicing its event queue either, so "still stalled"
    /// is a live reason to believe the keystroke has not been consumed.
    ///
    /// Three conditions, all required, because the cost of a false extension is the user's
    /// clipboard staying wrong:
    /// 1. the host answered AX when we posted — otherwise silence is its normal state and proves
    ///    nothing (a check that could not run must not read as a check that ran);
    /// 2. it is not answering now;
    /// 3. we are still inside the hard ceiling.
    public static func shouldExtendResidencyForStalledHost(
        hostRespondedAtPaste: Bool,
        hostRespondsNow: Bool,
        elapsedSincePaste: TimeInterval,
        ceiling: TimeInterval = InjectTiming.unverifiedPayloadResidencyCeiling
    ) -> Bool {
        guard hostRespondedAtPaste, !hostRespondsNow else { return false }
        return elapsedSincePaste < ceiling
    }

    public static func label(for result: PasteDeliveryResult) -> String {
        switch result {
        case .notPosted: return "notPosted"
        case .delivered: return "delivered"
        case .failed: return "failed"
        case .unavailable: return "unavailable"
        }
    }

    // MARK: - User clipboard write

    /// Writes a string the user intends to keep (e.g. Preview → Copy).
    ///
    /// Invalidates any in-flight expansion restore so a later restore cannot clobber
    /// the copied text, and so `changeCount` tracking stays coherent with ownership.
    @discardableResult
    public func writeUserClipboardString(_ string: String, pasteboard: NSPasteboard = .general) -> Bool {
        writeUserClipboard(representations: [(.string, Data(string.utf8))], pasteboard: pasteboard)
    }

    /// A deliberate image copy uses the same checked publication and recovery as a text copy.
    @discardableResult
    public func writeUserClipboardImage(_ image: NSImage, pasteboard: NSPasteboard = .general) -> Bool {
        writeUserClipboard(representations: Self.imageRepresentations(image), pasteboard: pasteboard)
    }

    private static func imageRepresentations(_ image: NSImage) -> [(NSPasteboard.PasteboardType, Data)] {
        var representations: [(NSPasteboard.PasteboardType, Data)] = []
        if let tiff = image.tiffRepresentation { representations.append((.tiff, tiff)) }
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) {
            representations.append((.png, png))
        }
        return representations
    }

    /// Stat of a stored attachment. Tests inject this so they never touch Application Support.
    struct NativeImageFileAttributes: Equatable {
        var byteCount: Int
        var modifiedAt: Date
    }

    /// Image bytes that will be published, without the empty clipboard-manager markers.
    struct ExpansionImageRepresentations {
        var items: [(NSPasteboard.PasteboardType, Data)]
        var payloadBytes: Int
    }

    /// Expansion paste publishes stored PNG/JPEG/GIF/TIFF bytes under one native type.
    /// `NSImage` re-encoding flattens animated GIF and replaces the file with TIFF+PNG.
    /// bmp, webp, heic, unknown extensions, containment failures, and over-cap files
    /// keep that fallback. The cache holds only native payloads and is not taken across file IO.
    func expansionImageRepresentations(
        image: NSImage,
        imagePath: String?,
        imagesDirectory: URL? = nil,
        attributes: ((URL) -> NativeImageFileAttributes?)? = nil,
        read: ((URL) -> Data?)? = nil
    ) -> ExpansionImageRepresentations {
        let attributeOf = attributes ?? { Self.nativeImageFileAttributes(at: $0) }
        let readBytes = read ?? { Self.readNativeImageFile(at: $0) }
        guard let imagePath, !imagePath.isEmpty,
              let pasteboardType = Self.nativeImagePasteboardType(for: imagePath) else {
            return fallbackExpansionImageRepresentations(image)
        }
        guard let url = ImageAttachmentStore.shared.resolvedURL(forImagePath: imagePath, in: imagesDirectory) else {
            return fallbackExpansionImageRepresentations(image)
        }
        guard let stat = attributeOf(url),
              stat.byteCount >= 0,
              stat.byteCount <= ImageAttachmentStore.maxImportedImageBytes else {
            return fallbackExpansionImageRepresentations(image)
        }
        let cachePath = url.standardizedFileURL.path
        if let cached = cachedNativeImage(path: cachePath, modifiedAt: stat.modifiedAt, byteCount: stat.byteCount) {
            return ExpansionImageRepresentations(
                items: [(cached.type, cached.data)],
                payloadBytes: cached.data.count
            )
        }
        guard let data = readBytes(url) else {
            return fallbackExpansionImageRepresentations(image)
        }
        guard data.count <= ImageAttachmentStore.maxImportedImageBytes else {
            return fallbackExpansionImageRepresentations(image)
        }
        if data.count == stat.byteCount {
            storeNativeImage(path: cachePath, modifiedAt: stat.modifiedAt, type: pasteboardType, data: data)
        }
        return ExpansionImageRepresentations(items: [(pasteboardType, data)], payloadBytes: data.count)
    }

    func nativeImagePayloadCacheSnapshot() -> (entryCount: Int, payloadBytes: Int) {
        nativeImageCacheLock.lock()
        defer { nativeImageCacheLock.unlock() }
        return (nativeImageCache.count, nativeImageCache.reduce(0) { $0 + $1.data.count })
    }

    private func fallbackExpansionImageRepresentations(_ image: NSImage) -> ExpansionImageRepresentations {
        let items = Self.imageRepresentations(image)
        return ExpansionImageRepresentations(
            items: items,
            payloadBytes: items.reduce(0) { $0 + $1.1.count }
        )
    }

    private static func nativeImagePasteboardType(for path: String) -> NSPasteboard.PasteboardType? {
        switch (path as NSString).pathExtension.lowercased() {
        case "png":
            return .png
        case "jpg", "jpeg":
            return NSPasteboard.PasteboardType("public.jpeg")
        case "gif":
            return NSPasteboard.PasteboardType("public.gif")
        case "tiff":
            return .tiff
        default:
            return nil
        }
    }

    private static func nativeImageFileAttributes(at url: URL) -> NativeImageFileAttributes? {
        let values: [FileAttributeKey: Any]
        do {
            values = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            return nil
        }
        guard (values[.type] as? FileAttributeType) == .typeRegular,
              let modifiedAt = values[.modificationDate] as? Date else {
            return nil
        }
        let byteCount: Int64?
        if let size = values[.size] as? Int64 {
            byteCount = size
        } else if let size = values[.size] as? Int {
            byteCount = Int64(size)
        } else if let size = values[.size] as? NSNumber {
            byteCount = size.int64Value
        } else {
            byteCount = nil
        }
        guard let byteCount, byteCount >= 0, byteCount <= Int64(Int.max) else { return nil }
        return NativeImageFileAttributes(byteCount: Int(byteCount), modifiedAt: modifiedAt)
    }

    /// Reads at most one byte past the import cap so an over-cap file is discarded
    /// without a re-encode and without caching those bytes.
    private static func readNativeImageFile(at url: URL) -> Data? {
        let cap = ImageAttachmentStore.maxImportedImageBytes
        let limit = cap >= Int.max ? Int.max : max(0, cap) + 1
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try handle.read(upToCount: limit)
        } catch {
            return nil
        }
    }

    private func cachedNativeImage(
        path: String,
        modifiedAt: Date,
        byteCount: Int
    ) -> (type: NSPasteboard.PasteboardType, data: Data)? {
        nativeImageCacheLock.lock()
        defer { nativeImageCacheLock.unlock() }
        guard let entry = nativeImageCache.first(where: {
            $0.path == path && $0.modifiedAt == modifiedAt && $0.byteCount == byteCount
        }) else { return nil }
        return (entry.type, entry.data)
    }

    private func storeNativeImage(
        path: String,
        modifiedAt: Date,
        type: NSPasteboard.PasteboardType,
        data: Data
    ) {
        nativeImageCacheLock.lock()
        defer { nativeImageCacheLock.unlock() }
        nativeImageCache.removeAll { $0.path == path }
        let cap = ImageAttachmentStore.maxImportedImageBytes
        guard cap >= 0, data.count <= cap else { return }
        while nativeImageCache.count >= Self.nativeImageCacheEntryLimit
            || Self.nativeImageCacheExceeds(nativeImageCache, adding: data.count, cap: cap) {
            guard !nativeImageCache.isEmpty else { break }
            nativeImageCache.removeFirst()
        }
        guard nativeImageCache.count < Self.nativeImageCacheEntryLimit,
              !Self.nativeImageCacheExceeds(nativeImageCache, adding: data.count, cap: cap) else { return }
        nativeImageCache.append(NativeImageCacheEntry(
            path: path,
            modifiedAt: modifiedAt,
            byteCount: data.count,
            type: type,
            data: data
        ))
    }

    private static func nativeImageCacheExceeds(
        _ entries: [NativeImageCacheEntry],
        adding: Int,
        cap: Int
    ) -> Bool {
        var used = 0
        for entry in entries {
            if used > cap - entry.data.count { return true }
            used += entry.data.count
        }
        return adding > cap - used
    }

    private func writeUserClipboard(
        representations: [(NSPasteboard.PasteboardType, Data)], pasteboard: NSPasteboard
    ) -> Bool {
        guard !representations.isEmpty else { return false }
        // Snapshot before invalidation so an in-flight expansion retains the original clipboard.
        let priorSnapshot = acquireUserClipboardSnapshot(pasteboard: pasteboard)
        return performUserClipboardWrite(
            priorSnapshot: priorSnapshot,
            clearContents: { environment.prepareForNewContents(pasteboard, []) },
            currentChangeCount: { pasteboard.changeCount },
            writes: representations.map { type, data in { pasteboard.setData(data, forType: type) } },
            restoreSnapshot: { snapshot, owned in
                Self.restoreUserClipboardSnapshot(
                    snapshot,
                    ownedChangeCount: owned,
                    prepareForNewContents: { environment.prepareForNewContents(pasteboard, $0) },
                    currentChangeCount: { pasteboard.changeCount },
                    writeObjects: { pasteboard.writeObjects($0) },
                    onRestored: { restoredChangeCount in
                        self.recordRestoredClipboard(
                            snapshot: snapshot,
                            changeCount: restoredChangeCount,
                            on: pasteboard
                        )
                    }
                )
            }
        ).didWrite
    }

    /// One canonical clear → write → conditional recovery transaction.
    ///
    /// Recovery is deliberately immediate and single-attempt: returning `false` must be truthful
    /// now, while retrying later would extend the interval in which another process can claim the
    /// pasteboard. The snapshot itself is capped by `snapshotMaxItems` / `snapshotMaxBytes`.
    @discardableResult
    func performUserClipboardWrite(
        _ string: String,
        priorSnapshot: PasteboardSnapshot?,
        operations: UserClipboardWriteOperations
    ) -> UserClipboardWriteOutcome {
        performUserClipboardWrite(
            priorSnapshot: priorSnapshot, clearContents: operations.clearContents,
            currentChangeCount: operations.currentChangeCount,
            writes: [{ operations.setString(string) }], restoreSnapshot: operations.restoreSnapshot
        )
    }

    @discardableResult
    func performUserClipboardWrite(
        priorSnapshot: PasteboardSnapshot?,
        clearContents: () -> Int,
        currentChangeCount: () -> Int,
        writes: [() -> Bool],
        restoreSnapshot: (PasteboardSnapshot, Int) -> UserClipboardRestoreOutcome
    ) -> UserClipboardWriteOutcome {
        guard !writes.isEmpty, writes.count <= 16 else { return .writeFailedNoPriorSnapshot }
        invalidatePendingRestore()
        let publication = Self.publishPreparedClipboard(
            prepareContents: clearContents,
            currentChangeCount: currentChangeCount,
            writes: writes
        )

        let outcome: UserClipboardWriteOutcome
        switch publication {
        case .published:
            outcome = .written
        case .ownershipLost:
            outcome = .ownershipLost
        case .notPrepared:
            outcome = .writeFailedNoPriorSnapshot
        case .writeFailed(let ownedClearChangeCount):
            if let priorSnapshot, !priorSnapshot.isEmpty {
                switch restoreSnapshot(priorSnapshot, ownedClearChangeCount) {
                case .restored: outcome = .writeFailedPriorRestored
                case .ownershipLost: outcome = .ownershipLost
                case .failed: outcome = .writeFailedRestoreFailed
                }
            } else {
                outcome = .writeFailedNoPriorSnapshot
            }
        }

        let representationCount = writes.count
        let snapshotItemCount = priorSnapshot?.count ?? 0
        if outcome.didWrite {
            DevTypeLog.inject.info(
                "[Clipboard] user write outcome=written representations=\(representationCount, privacy: .public)"
            )
        } else {
            DevTypeLog.inject.error(
                "[Clipboard] user write outcome=\(outcome.diagnosticLabel, privacy: .public) representations=\(representationCount, privacy: .public) boundedSnapshotItems=\(snapshotItemCount, privacy: .public)"
            )
        }
        return outcome
    }

    /// Only a successful publication can reach the paste scheduler. A partial write
    /// may recover the previous snapshot while its original clear count is still ours.
    private func ticketAfterPublication(
        _ outcome: ClipboardPublicationOutcome,
        pasteboard: NSPasteboard,
        oldItems: PasteboardSnapshot?,
        generation: UInt64
    ) -> ClipboardTicket? {
        switch outcome {
        case .published(let owned):
            let ticket = ClipboardTicket(pasteboard: pasteboard, oldItems: oldItems,
                                         generation: generation, targetChangeCount: owned)
            registerPendingTicket(ticket)
            return ticket
        case .writeFailed(let owned):
            restore(ClipboardTicket(pasteboard: pasteboard, oldItems: oldItems,
                                    generation: generation, targetChangeCount: owned))
        case .ownershipLost, .notPrepared:
            // The board is no longer ours. Do not write oldItems over whoever took it.
            clearPendingTicket(generation: generation)
        }
        DevTypeLog.inject.error("[Clipboard] automatic publication failed — paste not posted")
        return nil
    }

    /// A paste's way of following a control that was replaced under it. `vouch` is the caller's
    /// own judgement — the pipeline asks the same continuation policy the erase uses — and returns
    /// the replacement it accepts, or nil. Main-thread only, like every check that reads it.
    final class PasteTargetFollower {
        let vouch: () -> PasteTarget?
        /// The replacement this paste now follows; nil while the captured target still holds.
        var adopted: PasteTarget?
        init(vouch: @escaping () -> PasteTarget?) { self.vouch = vouch }
    }

    struct PasteTarget {
        let pid: pid_t?
        let element: AXUIElement?
        let range: NSRange?

        /// The target identity every later re-check compares against. `focus` lets an expansion
        /// that already resolved its element hand it over instead of paying another query.
        static func capture(
            focus: FocusedElementSource,
            baseline: DeliveryVerifier.FocusedTextObservation? = nil,
            frontmostPID: pid_t? = NSWorkspace.shared.frontmostApplication?.processIdentifier
        ) -> Self {
            let element = baseline?.target ?? focus.element
            return Self(pid: frontmostPID,
                        element: element,
                        range: baseline?.selectedRange ?? element.flatMap { DeliveryVerifier.selectedRange(for: $0) })
        }

        /// Which half of the comparison failed. `isCurrent` is this collapsed to a Bool, so the
        /// gate and the reason it reports can never disagree — the same shape
        /// `continuationBlock` / `allowsContinuation` use for the continuation gate.
        ///
        /// Kept as distinct cases because each is a different bug, and "Target element or
        /// selection changed before insertion" is the same sentence for all of them. A report
        /// that cannot tell `.elementChanged` (focus moved to another field) from
        /// `.focusArrived` (the target was captured before the app published a focused element
        /// at all) sends whoever reads it after the wrong cause — which is how a delivery race
        /// survives a round of fixes.
        enum Mismatch: String, Equatable {
            /// Nothing was captured to compare against; a target with no process fails closed.
            case noCapturedProcess
            case processChanged
            /// Captured a focused element, and now there is none.
            case focusLost
            /// Captured no focused element, and now there is one — focus *arriving*, not moving.
            case focusArrived
            case elementChanged
            case rangeChanged
        }

        func mismatch(
            pid currentPID: pid_t?,
            element current: AXUIElement?,
            range currentRange: NSRange?,
            checkRange: Bool,
            checkElement: Bool = true
        ) -> Mismatch? {
            guard let pid, pid > 0 else { return .noCapturedProcess }
            guard pid == currentPID else { return .processChanged }
            if checkElement {
                switch (element, current) {
                case (let original?, let observed?):
                    guard CFEqual(original, observed) else { return .elementChanged }
                case (nil, nil): break
                case (_?, nil): return .focusLost
                case (nil, _?): return .focusArrived
                }
            }
            guard !checkRange || range == nil || range == currentRange else { return .rangeChanged }
            return nil
        }

        func matches(
            pid currentPID: pid_t?,
            element current: AXUIElement?,
            range currentRange: NSRange?,
            checkRange: Bool,
            checkElement: Bool = true
        ) -> Bool {
            mismatch(pid: currentPID, element: current, range: currentRange,
                     checkRange: checkRange, checkElement: checkElement) == nil
        }

        /// Compare against live AX state, keeping the mismatch that decided it.
        ///
        /// One read answers both questions on purpose. The refuse path used to re-read focus to
        /// explain a decision a *previous* read had already made, so the label it printed could
        /// describe a different instant from the refusal it was labelling.
        ///
        /// §2.2: a documented re-check. It exists to catch the user moving between the capture
        /// and a mutation, so it must read focus live — never a threaded element.
        ///
        /// Focus is only read when the answer can depend on it: with neither `checkElement` nor
        /// `checkRange` the comparison is pid-only, and an N-character erase would otherwise pay
        /// N full focus queries for an element nothing looks at. `observeFocus` and `currentPID`
        /// are the test seam; production uses the live defaults.
        func liveMismatch(
            checkRange: Bool,
            checkElement: Bool = true,
            observeFocus: () -> AXUIElement? = { AXContextChecker.shared.focusedElement() },
            currentPID: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        ) -> Mismatch? {
            mismatch(observing: (checkElement || checkRange) ? observeFocus() : nil,
                     pid: currentPID(),
                     checkRange: checkRange,
                     checkElement: checkElement)
        }

        /// Compare against a focus reading the caller just took, reading the range through it.
        /// For the one caller whose fresh reading *is* the inject's focus resolution — the entry
        /// gate — so the comparison and the element the inject then uses are the same instant.
        func mismatch(
            observing current: AXUIElement?,
            pid currentPID: pid_t?,
            checkRange: Bool,
            checkElement: Bool = true
        ) -> Mismatch? {
            mismatch(pid: currentPID,
                     element: current,
                     range: checkRange ? current.flatMap { DeliveryVerifier.selectedRange(for: $0) } : nil,
                     checkRange: checkRange,
                     checkElement: checkElement)
        }

        func isCurrent(checkRange: Bool, checkElement: Bool = true) -> Bool {
            liveMismatch(checkRange: checkRange, checkElement: checkElement) == nil
        }
    }

    /// When AX `selectedRange` is a trustworthy same-caret signal.
    ///
    /// `beforeMutation` is the expand/erase gate: a proven native writer (`trusted`) can
    /// still stop an expansion if the caret moved; unknown and false-success hosts cannot
    /// — their range flickers, and treating that as a moved caret refuses a valid expand.
    /// A process we cannot name fails closed (check the range).
    ///
    /// `afterMutation` is clipboard paste after HID erase (and the 15 ms settle before ⌘V).
    /// Our own backspaces *are* supposed to move the caret; Electron then reports a
    /// different or nil range for tens of milliseconds. Pid + focused element still catch
    /// an app or field switch. Cursor 0.1.7 (165) aborted here with `notPosted` after a
    /// successful erase and restored `` `push ``.
    enum SelectionRangeGate: Equatable {
        case beforeMutation
        case afterMutation
    }

    static func verifySelectionRange(
        verdict: AXWriteCapabilityStore.Verdict?,
        bundleKnown: Bool,
        phase: SelectionRangeGate
    ) -> Bool {
        switch phase {
        case .afterMutation:
            return false
        case .beforeMutation:
            guard bundleKnown else { return true }
            return verdict == .trusted
        }
    }

    static func verifySelectionRange(
        bundleID: String?,
        role: String?,
        phase: SelectionRangeGate,
        store: AXWriteCapabilityStore = .shared
    ) -> Bool {
        guard let bundleID, !bundleID.isEmpty else {
            return verifySelectionRange(verdict: nil, bundleKnown: false, phase: phase)
        }
        return verifySelectionRange(
            verdict: store.verdict(for: bundleID, role: role),
            bundleKnown: true,
            phase: phase
        )
    }

    /// Whether paste/erase continue-guards should require `CFEqual` of the focused AX node.
    ///
    /// Combo boxes and menus retarget that node (dropdown, inner text field) while HID
    /// backspaces land. Requiring identity after mutation is the GitPulse refuse: the trigger
    /// was already deleted, then expand aborted because the combo box opened a list.
    /// Before mutation we still require identity so a click into a different field cannot
    /// authorize deleting that field's contents.
    static func verifyFocusedElement(role: String?, phase: SelectionRangeGate) -> Bool {
        switch phase {
        case .beforeMutation:
            return true
        case .afterMutation:
            return !AXWriteCapabilityStore.isAXWriteUnstableRole(role)
        }
    }

    /// Why Cmd+V was not posted after the clipboard payload was published. Distinct from the
    /// immediate pre-paste guards so a settle-delay abort is not silent in diagnostics.
    enum CmdVAbortReason: Equatable {
        case superseded
        case clipboardOwnershipLost
        case cancelled
        case postEventsDenied
        case secureInput
        case targetChanged

        var logSuffix: String {
            switch self {
            case .superseded, .cancelled:
                return "cancelled or superseded"
            case .clipboardOwnershipLost:
                return "clipboard ownership lost before Cmd+V"
            case .postEventsDenied:
                return "Post Events denied at paste time"
            case .secureInput:
                return "Secure Input active at paste time"
            case .targetChanged:
                return "target element or selection changed before paste"
            }
        }
    }

    static func cmdVAbortReason(
        generationMatches: Bool,
        clipboardOwned: Bool,
        shouldContinue: Bool,
        canPost: Bool,
        secureInputBlocked: Bool,
        targetCurrent: Bool
    ) -> CmdVAbortReason? {
        if !generationMatches { return .superseded }
        if !clipboardOwned { return .clipboardOwnershipLost }
        if !shouldContinue { return .cancelled }
        if !canPost { return .postEventsDenied }
        if secureInputBlocked { return .secureInput }
        if !targetCurrent { return .targetChanged }
        return nil
    }

    private func pasteContinuation(
        ticket: ClipboardTicket, target: PasteTarget, checkRange: Bool,
        checkElement: Bool = true, follower: PasteTargetFollower? = nil,
        allowSecureInput: Bool, shouldContinue: () -> Bool
    ) -> Bool {
        cmdVAbortReason(ticket: ticket, target: target, checkRange: checkRange,
                        checkElement: checkElement, follower: follower,
                        allowSecureInput: allowSecureInput, shouldContinue: shouldContinue) == nil
    }

    private func cmdVAbortReason(
        ticket: ClipboardTicket, target: PasteTarget, checkRange: Bool,
        checkElement: Bool = true, follower: PasteTargetFollower? = nil,
        allowSecureInput: Bool, shouldContinue: () -> Bool
    ) -> CmdVAbortReason? {
        Self.cmdVAbortReason(
            generationMatches: currentRestoreGeneration() == ticket.generation,
            clipboardOwned: ticket.pasteboard.changeCount == ticket.targetChangeCount,
            shouldContinue: shouldContinue(),
            canPost: environment.canPostEvents(),
            secureInputBlocked: !allowSecureInput && environment.secureInputActive(),
            targetCurrent: targetIsCurrent(
                target, follower: follower, checkRange: checkRange, checkElement: checkElement
            )
        )
    }

    /// Whether `target` is still the focused control — or, when the caller vouches for a
    /// replacement of it, whether *that* is. `environment.targetCurrent` stays the only judge of
    /// what is focused: an offered replacement is checked against the live focus exactly like the
    /// captured target, so a caller can narrow what the paste follows but never widen it.
    private func targetIsCurrent(
        _ target: PasteTarget, follower: PasteTargetFollower?, checkRange: Bool, checkElement: Bool
    ) -> Bool {
        let tracked = follower?.adopted ?? target
        if environment.targetCurrent(tracked, checkRange, checkElement) { return true }
        guard let follower, let replacement = follower.vouch(),
              environment.targetCurrent(replacement, checkRange, checkElement) else {
            return false
        }
        follower.adopted = replacement
        return true
    }

    private func logCmdVNotPosted(
        prefix: String,
        ticket: ClipboardTicket,
        target: PasteTarget,
        checkRange: Bool,
        checkElement: Bool = true,
        follower: PasteTargetFollower? = nil,
        allowSecureInput: Bool,
        shouldContinue: () -> Bool
    ) {
        let suffix = cmdVAbortReason(
            ticket: ticket, target: target, checkRange: checkRange,
            checkElement: checkElement, follower: follower,
            allowSecureInput: allowSecureInput, shouldContinue: shouldContinue
        )?.logSuffix ?? "Cmd+V was not posted"
        DevTypeLog.inject.error("\(prefix, privacy: .public) — \(suffix, privacy: .public)")
    }

    // MARK: - Multi-segment clipboard session

    /// Starts an outer clipboard save/restore session for a multi-segment expansion, snapshotting
    /// the user's clipboard once before any segment publishes.
    func beginClipboardSession() -> ClipboardSession {
        let pasteboard = environment.pasteboard()
        let snapshot = acquireUserClipboardSnapshot(pasteboard: pasteboard)
        return ClipboardSession(userSnapshot: snapshot)
    }

    /// Ends an outer clipboard session, restoring the user's original clipboard once after the
    /// latest residency deadline across all published segments expires (or immediately if no
    /// clipboard segment ever published).
    func endClipboardSession(_ session: ClipboardSession, completion: (() -> Void)? = nil) {
        guard let state = session.markEnded() else {
            completion?()
            return
        }
        releaseOwnership(
            state.ticket,
            result: state.result,
            residency: state.residency,
            notBefore: state.latestDeadline,
            onReleased: completion
        )
    }

    // MARK: - Text paste

    public func pasteViaClipboard(text: String, completion: ((Bool) -> Void)? = nil) {
        pasteViaClipboard(text: text, expectedText: nil, baseline: nil, focus: .live) { result in
            completion?(result != .notPosted)
        }
    }

    /// Clipboard paste that holds our payload until AX confirms delivery or the hold timeout
    /// expires (unverified). No ambiguous outcome authorizes another paste.
    ///
    /// - Parameters:
    ///   - bundleID: frontmost app, used for §3.4 timing adaptation and for whether AX
    ///     selectedRange is a trustworthy same-caret signal before ⌘V. Captured by the caller at
    ///     paste time rather than read here, so an app switch mid-paste cannot mislabel the sample.
    ///   - focusedRole: AX role of the original field, used with `bundleID` for delivery-trust
    ///     (range gate and confirmation). Historical confirmation counts never authorize replay.
    ///   - leaveClipboardOnFailure: When true, skip immediate restore on `.notPosted` / `.failed` so the
    ///     concealed payload remains for a manual ⌘V (secure clipboard paste under Secure Input).
    ///   - holdTimeoutOverride: Optional longer hold (e.g. secure clipboard paste under SI).
    ///   - completeBeforeRestore: When true and no `expectedText`, report `.unavailable` right after
    ///     Cmd+V so callers are not blocked for the full hold window.
    ///   - followVouchedReplacement: Asked only when the captured target is no longer the focused
    ///     control. Returns the control that replaced it if the caller can vouch it is the same
    ///     one (WebKit swaps the text node under a typed expansion), nil otherwise. The answer is
    ///     still checked against the live focus before ⌘V; nil keeps the target pinned.
    ///   - publicationGate: Whether this paste waits out a previous payload's residency before it
    ///     publishes — see `PublicationGate` and `publicationGateRemaining()`. The pending restore
    ///     of the user's real clipboard is inherited whichever it is.
    ///   - residencyAfterHold: For a caller that keeps judging the field after the hold loop has
    ///     answered (the replace witness): the payload stays on the board at least this long past
    ///     the hold's answer, so a host that pastes late in that window reads the payload, not the
    ///     user's restored clipboard, and the caller's verdict is reached while the board is still
    ///     ours. Never past the payload's hard deadline (`answerHoldDeadline`).
    func pasteViaClipboard(
        text: String,
        expectedText: String?,
        baseline: DeliveryVerifier.FocusedTextObservation?,
        focus: FocusedElementSource,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        focusedRole: String? = nil,
        leaveClipboardOnFailure: Bool = false,
        holdTimeoutOverride: TimeInterval? = nil,
        completeBeforeRestore: Bool = false,
        allowSecureInput: Bool = false,
        followVouchedReplacement: (() -> PasteTarget?)? = nil,
        publicationGate: PublicationGate = .wait,
        residencyAfterHold: TimeInterval = 0,
        additionalRepresentations: [(NSPasteboard.PasteboardType, Data)] = [],
        clipboardSession: ClipboardSession? = nil,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (PasteDeliveryResult) -> Void
    ) {
        pasteViaClipboardDetailed(
            text: text,
            expectedText: expectedText,
            baseline: baseline,
            focus: focus,
            bundleID: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            focusedRole: focusedRole,
            leaveClipboardOnFailure: leaveClipboardOnFailure,
            holdTimeoutOverride: holdTimeoutOverride,
            completeBeforeRestore: completeBeforeRestore,
            allowSecureInput: allowSecureInput,
            followVouchedReplacement: followVouchedReplacement,
            publicationGate: publicationGate,
            residencyAfterHold: residencyAfterHold,
            additionalRepresentations: additionalRepresentations,
            clipboardSession: clipboardSession,
            shouldContinue: shouldContinue,
            completion: { completion($0.result) }
        )
    }

    func pasteViaClipboardDetailed(
        text: String,
        expectedText: String?,
        baseline: DeliveryVerifier.FocusedTextObservation?,
        focus: FocusedElementSource,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        focusedRole: String? = nil,
        leaveClipboardOnFailure: Bool = false,
        holdTimeoutOverride: TimeInterval? = nil,
        completeBeforeRestore: Bool = false,
        allowSecureInput: Bool = false,
        followVouchedReplacement: (() -> PasteTarget?)? = nil,
        publicationGate: PublicationGate = .wait,
        residencyAfterHold: TimeInterval = 0,
        additionalRepresentations: [(NSPasteboard.PasteboardType, Data)] = [],
        clipboardSession: ClipboardSession? = nil,
        trace: ExpansionTraceRecorder? = nil,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (PasteDeliveryReport) -> Void
    ) {
        // Re-check Post Events at paste time.
        if let holdTimeoutOverride,
           !holdTimeoutOverride.isFinite || holdTimeoutOverride < 0
            || holdTimeoutOverride > InjectTiming.secureClipboardPasteHoldTimeout {
            DevTypeLog.inject.error("[Inject] paste refused — invalid hold timeout override")
            completion(PasteDeliveryReport(result: .notPosted))
            return
        }
        let target = PasteTarget.capture(focus: focus, baseline: baseline, frontmostPID: environment.frontmostPID())
        let follower = followVouchedReplacement.map { PasteTargetFollower(vouch: $0) }
        // HID erase (or a no-AX secure paste) has already happened; AX selectedRange is settling.
        let verifySelection = Self.verifySelectionRange(
            bundleID: bundleID, role: focusedRole, phase: .afterMutation
        )
        let checkElement = Self.verifyFocusedElement(role: focusedRole, phase: .afterMutation)
        guard shouldContinue() else {
            DevTypeLog.inject.error("[Inject] paste refused — cancelled or superseded")
            completion(PasteDeliveryReport(result: .notPosted))
            return
        }
        guard environment.canPostEvents() else {
            DevTypeLog.inject.error("[Inject] paste refused — Post Events denied at paste time")
            completion(PasteDeliveryReport(result: .notPosted))
            return
        }
        guard allowSecureInput || !environment.secureInputActive() else {
            DevTypeLog.inject.error("[Inject] paste refused — Secure Input active at paste time")
            completion(PasteDeliveryReport(result: .notPosted))
            return
        }
        guard targetIsCurrent(target, follower: follower, checkRange: verifySelection, checkElement: checkElement) else {
            DevTypeLog.inject.error("[Inject] paste refused — target element or selection changed before paste")
            completion(PasteDeliveryReport(result: .notPosted))
            return
        }

        // Every refusal above comes first, and is made again after any wait: a refused paste must
        // not sit behind another payload's residency, and a paste that waits is judged at the
        // moment it publishes, not at the moment it asked.
        if deferForPublicationGate(publicationGate, clipboardSession: clipboardSession, {
            self.pasteViaClipboardDetailed(
                text: text, expectedText: expectedText, baseline: baseline, focus: focus,
                bundleID: bundleID, windowTitle: windowTitle, browserURL: browserURL,
                focusedRole: focusedRole,
                leaveClipboardOnFailure: leaveClipboardOnFailure,
                holdTimeoutOverride: holdTimeoutOverride,
                completeBeforeRestore: completeBeforeRestore,
                allowSecureInput: allowSecureInput,
                followVouchedReplacement: followVouchedReplacement,
                publicationGate: publicationGate,
                residencyAfterHold: residencyAfterHold,
                additionalRepresentations: additionalRepresentations,
                clipboardSession: clipboardSession,
                trace: trace,
                shouldContinue: shouldContinue,
                completion: completion
            )
        }) {
            return
        }

        let pasteboard = environment.pasteboard()
        let representations: [(NSPasteboard.PasteboardType, Data)]
        if additionalRepresentations.isEmpty {
            representations = [(.string, Data(text.utf8))]
        } else {
            var reps = additionalRepresentations.filter { $0.0 != .string }
            reps.append((.string, Data(text.utf8)))
            representations = reps
        }
        trace?.beginClipboardSnapshot()
        let publishedTicket = publishPayload(
            on: pasteboard,
            representations: representations,
            sessionSnapshot: clipboardSession?.userSnapshot,
            useSessionSnapshot: clipboardSession != nil
        )
        trace?.endClipboardSnapshot()
        guard var mutableTicket = publishedTicket else {
            completion(PasteDeliveryReport(result: .notPosted))
            return
        }
        mutableTicket.bundleID = bundleID
        let ticket = mutableTicket
        trace?.beginPasteHold()

        let payloadBytes = representations.reduce(0) { $0 + $1.1.count }
        let baseRestoreDelay = Self.effectiveRestoreDelay(
            for: representations,
            baseDelay: restoreDelay(bundleID: bundleID, payloadBytes: payloadBytes)
        )
        let restoreDelayValue = holdTimeoutOverride ?? baseRestoreDelay
        let holdTimeoutValue = holdTimeoutOverride
            ?? Self.effectiveHoldTimeout(
                for: representations,
                baseHoldTimeout: timing.holdTimeout(bundleID: bundleID),
                restoreDelay: restoreDelayValue
            )
        // §8.12: the board must stay readable for the *host*, which is a different and longer
        // question than how long we keep interrogating AX. `atLeast` keeps an explicit caller
        // override (the 8 s secure-clipboard window) from being clamped down to the ceiling.
        let unverifiedHoldFloor = Self.effectiveUnverifiedResidencyFloor(
            for: representations,
            restoreDelay: restoreDelayValue
        )
        let unverifiedHold = timing.unverifiedPayloadResidency(
            bundleID: bundleID,
            payloadBytes: payloadBytes,
            atLeast: unverifiedHoldFloor
        )
        // The ⌘V goes to whoever is frontmost when it is posted; resolving the pid here rather
        // than at release time means a later app switch cannot re-point the stall probe at an
        // innocent process.
        let targetPID = target.pid
        // Responsiveness baseline: if `baseline` was captured, the focused element already answered
        // AX. When `baseline == nil` (AX-unreadable hosts like Electron/Chromium/terminals), probe
        // app-level AX responsiveness so a live app that later stalls mid-paste still gets stall
        // residency extension, while a process that never answers AX stays disarmed.
        let hostRespondedAtPaste = baseline != nil
            || (targetPID.map { environment.appRespondsToAX($0) } ?? false)

        let pasteShortcut = policyStore.resolvedPolicy(
            for: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        ).pasteShortcut
        DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.prePasteSettleDelay) {
            self.hid.postPasteChordAsync(shortcut: pasteShortcut, shouldContinue: {
                self.pasteContinuation(ticket: ticket, target: target, checkRange: verifySelection,
                                       checkElement: checkElement, follower: follower,
                                       allowSecureInput: allowSecureInput, shouldContinue: shouldContinue)
            }) { posted in
                guard posted else {
                    // No ⌘V exists, so nothing is waiting to read the board — only an explicit
                    // manual-paste window can keep the payload up.
                    self.logCmdVNotPosted(
                        prefix: "[Inject] paste refused",
                        ticket: ticket, target: target, checkRange: verifySelection,
                        checkElement: checkElement, follower: follower,
                        allowSecureInput: allowSecureInput, shouldContinue: shouldContinue
                    )
                    if let clipboardSession {
                        clipboardSession.record(ticket: ticket, result: .notPosted, residency: nil)
                    } else {
                        self.releaseOwnership(
                            ticket,
                            result: .notPosted,
                            residency: nil,
                            notBefore: leaveClipboardOnFailure
                                ? (self.now() + restoreDelayValue)
                                : nil
                        )
                    }
                    completion(PasteDeliveryReport(result: .notPosted))
                    return
                }

                let residency = PayloadResidency(
                    postedAt: self.now(),
                    unverifiedHold: unverifiedHold,
                    ceiling: max(InjectTiming.unverifiedPayloadResidencyCeiling, unverifiedHold),
                    targetPID: targetPID,
                    hostRespondedAtPaste: hostRespondedAtPaste,
                    bundleID: bundleID,
                    afterAnswer: residencyAfterHold
                )
                self.registerPendingLease(for: ticket, residency: residency)

                guard let expectedText, !expectedText.isEmpty else {
                    // Nothing to verify, so this paste can never produce read evidence: it always
                    // owes the full residency.
                    let report = PasteDeliveryReport(result: .unavailable, unverifiedReason: .axUnreadable)
                    if let clipboardSession {
                        clipboardSession.record(ticket: ticket, result: .unavailable, residency: residency)
                        completion(report)
                    } else if completeBeforeRestore {
                        completion(report)
                        self.releaseOwnership(ticket, result: .unavailable, residency: residency)
                    } else {
                        self.releaseOwnership(
                            ticket,
                            result: .unavailable,
                            residency: residency,
                            onReleased: { completion(report) }
                        )
                    }
                    return
                }

                self.runPasteHoldLoop(
                    expectedText: expectedText,
                    baseline: baseline,
                    bundleID: bundleID,
                    focusedRole: focusedRole,
                    pasteAttemptsCompleted: 1,
                    holdStarted: self.now(),
                    holdTimeout: holdTimeoutValue,
                    observedReadableMiss: false,
                    ticket: ticket,
                    residency: residency,
                    clipboardSession: clipboardSession,
                    shouldContinue: {
                        self.pasteContinuation(ticket: ticket, target: target, checkRange: false,
                                               checkElement: checkElement, follower: follower,
                                               allowSecureInput: allowSecureInput, shouldContinue: shouldContinue)
                    },
                    completion: completion
                )
            }
        }
    }

    private func runPasteHoldLoop(
        expectedText: String,
        baseline: DeliveryVerifier.FocusedTextObservation?,
        bundleID: String?,
        focusedRole: String?,
        pasteAttemptsCompleted: Int,
        holdStarted: TimeInterval,
        holdTimeout: TimeInterval,
        observedReadableMiss: Bool,
        ticket: ClipboardTicket,
        residency: PayloadResidency,
        clipboardSession: ClipboardSession? = nil,
        shouldContinue: @escaping () -> Bool,
        completion: @escaping (PasteDeliveryReport) -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.pasteDeliverySettleDelay) {
            guard shouldContinue() else {
                let reason: UnverifiedPasteReason = observedReadableMiss ? .axReadableMiss : .axUnreadable
                if let clipboardSession {
                    clipboardSession.record(ticket: ticket, result: .unavailable, residency: residency)
                } else {
                    self.releaseOwnership(ticket, result: .unavailable, residency: residency)
                }
                completion(PasteDeliveryReport(result: .unavailable, unverifiedReason: reason))
                return
            }
            let reading = self.verifier.readFocusedTextDelivery(
                expectedText: expectedText,
                baseline: baseline
            )
            let delivery = reading.verification
            // The verifier stopped answering `.failed`; "readable and nothing landed" is now its
            // own unavailable reason, and it is the only evidence of a readable miss.
            let sawReadableMiss = observedReadableMiss || delivery == .failed
                || reading.unavailableReason == .fieldUnchanged
            let elapsed = (self.now() - holdStarted)
            let decision = PasteboardBroker.decidePasteHold(
                delivery: delivery, elapsed: elapsed, holdTimeout: holdTimeout
            )

            switch decision {
            case .succeed:
                // §3.4: this is the one moment the system actually *measures* how long this app
                // takes to consume a paste. Everything else in `InjectTiming` is a guess.
                self.timing.recordDeliveryLatency(elapsed, bundleID: bundleID)
                // Record only an attributed in-window confirmation. Historical confirmation
                // counts remain diagnostic and cannot authorize replay of a later operation.
                AXWriteCapabilityStore.shared.recordDeliveryConfirmed(
                    bundleID: bundleID,
                    role: focusedRole
                )
                // §8.12: the one outcome that proves the host read the board. Restore at once
                // (or defer to the outer multi-segment session).
                if let clipboardSession {
                    clipboardSession.record(ticket: ticket, result: .delivered, residency: residency)
                } else {
                    self.releaseOwnership(ticket, result: .delivered, residency: residency)
                }
                completion(PasteDeliveryReport(result: .delivered))

            case .giveUpUnverified, .failConfirmed, .retryPaste:
                // Legacy verdict cases also fail closed. No observation-only outcome
                // can post a second Cmd+V or restore text into the target.
                let reason = PasteboardBroker.classifyUnverifiedReason(
                    lastDelivery: delivery,
                    observedReadableMiss: sawReadableMiss
                )
                if let clipboardSession {
                    clipboardSession.record(ticket: ticket, result: .unavailable, residency: residency)
                } else {
                    self.releaseOwnership(ticket, result: .unavailable, residency: residency)
                }
                completion(PasteDeliveryReport(result: .unavailable, unverifiedReason: reason))

            case .waitMore:
                self.runPasteHoldLoop(
                    expectedText: expectedText,
                    baseline: baseline,
                    bundleID: bundleID,
                    focusedRole: focusedRole,
                    pasteAttemptsCompleted: pasteAttemptsCompleted,
                    holdStarted: holdStarted,
                    holdTimeout: holdTimeout,
                    observedReadableMiss: sawReadableMiss,
                    ticket: ticket,
                    residency: residency,
                    clipboardSession: clipboardSession,
                    shouldContinue: shouldContinue,
                    completion: completion
                )
            }
        }
    }

    // MARK: - Image paste

    /// Clipboard-pastes an image with the same snapshot/restore discipline as
    /// `pasteViaClipboard`. Used by image snippets only. PNG, JPEG, GIF, and TIFF
    /// attachments publish the stored file bytes; other paths keep TIFF + PNG.
    ///
    /// §3.4: two fixes here. The restore delay no longer runs image bytes through the *text*
    /// formula (a 1 MB image computed 25 s and clamped to 0.45 s, i.e. the number was noise), and
    /// the paste is no longer fire-and-forget — the payload is held while AX is polled for
    /// evidence the field changed, exactly like the text hold loop.
    ///
    /// Deliberately **no** automatic re-paste: unlike text there is no expected string to look for,
    /// and several hosts (Slack, Mail) attach an image without changing the focused element's
    /// `AXValue` at all. Re-pasting on that evidence would insert the image twice, which is worse
    /// than reporting `postedUnverified`. Verification here is reporting-only.
    public func pasteImageViaClipboard(
        image: NSImage,
        imagePath: String? = nil,
        imagesDirectory: URL? = nil,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        focus: FocusedElementSource,
        publicationGate: PublicationGate = .wait,
        trace: ExpansionTraceRecorder? = nil,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (PasteDeliveryResult) -> Void
    ) {
        let target = PasteTarget.capture(focus: focus, frontmostPID: environment.frontmostPID())
        let imageRole = target.element.flatMap { AXContextChecker.shared.focusedElementRole(element: $0) }
        let verifySelection = Self.verifySelectionRange(
            bundleID: bundleID, role: imageRole, phase: .afterMutation
        )
        let checkElement = Self.verifyFocusedElement(role: imageRole, phase: .afterMutation)
        guard shouldContinue() else {
            DevTypeLog.inject.error("[Inject] image paste refused — cancelled or superseded")
            completion(.notPosted)
            return
        }
        guard environment.canPostEvents() else {
            DevTypeLog.inject.error("[Inject] image paste refused — Post Events denied at paste time")
            completion(.notPosted)
            return
        }
        guard !environment.secureInputActive() else {
            DevTypeLog.inject.error("[Inject] image paste refused — Secure Input active at paste time")
            completion(.notPosted)
            return
        }
        guard environment.targetCurrent(target, verifySelection, checkElement) else {
            DevTypeLog.inject.error("[Inject] image paste refused — target element or selection changed before paste")
            completion(.notPosted)
            return
        }

        // Same gate as a text paste, after the same refusals: an image written over a text payload
        // still inside its residency makes that host paste the image.
        if deferForPublicationGate(publicationGate, {
            self.pasteImageViaClipboard(
                image: image, imagePath: imagePath, imagesDirectory: imagesDirectory,
                bundleID: bundleID, windowTitle: windowTitle, browserURL: browserURL, focus: focus,
                publicationGate: publicationGate, trace: trace,
                shouldContinue: shouldContinue, completion: completion
            )
        }) {
            return
        }

        // Prepare before acquiring the board: no partially prepared image may clear it.
        let prepared = expansionImageRepresentations(
            image: image,
            imagePath: imagePath,
            imagesDirectory: imagesDirectory
        )
        let representations = prepared.items
        guard !representations.isEmpty else {
            completion(.notPosted)
            return
        }
        let payloadBytes = prepared.payloadBytes
        // Published exactly like a text payload: one item with the markers first (the board must
        // not hold image bytes a clipboard manager could read before it holds the markers that
        // tell it to skip them), re-snapshotted if the user copies mid-publication.
        trace?.beginClipboardSnapshot()
        let publishedTicket = publishPayload(on: environment.pasteboard(), representations: representations)
        trace?.endClipboardSnapshot()
        guard var mutableTicket = publishedTicket else {
            completion(.notPosted)
            return
        }
        mutableTicket.bundleID = bundleID
        let ticket = mutableTicket
        trace?.beginPasteHold()
        let restoreDelayValue = calculateImageRestoreDelay(payloadBytes: payloadBytes)
        let holdTimeoutValue = max(restoreDelayValue, InjectTiming.imageDeliveryHoldTimeout)
        // §8.12: an image snippet that pastes the user's old clipboard is the same defect wearing
        // a different payload type, so it gets the same residency floor. Image bytes are a poor
        // proxy for host read time, hence `max` with the size-derived delay rather than a swap.
        let unverifiedHold = max(restoreDelayValue, InjectTiming.unverifiedPayloadResidencyFloor)
        let targetPID = target.pid

        let pasteShortcut = policyStore.resolvedPolicy(
            for: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        ).pasteShortcut
        DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.prePasteSettleDelay) {
            // The target's own element: the pre-⌘V check below re-verifies it is still focused.
            let baseline = self.verifier.captureFocusedTextObservation(focus: .resolved(target.element))
            self.hid.postPasteChordAsync(shortcut: pasteShortcut, shouldContinue: {
                self.pasteContinuation(ticket: ticket, target: target, checkRange: verifySelection,
                                       checkElement: checkElement,
                                       allowSecureInput: false, shouldContinue: shouldContinue)
            }) { posted in
                guard posted else {
                    self.logCmdVNotPosted(
                        prefix: "[Inject] image paste refused",
                        ticket: ticket, target: target, checkRange: verifySelection,
                        checkElement: checkElement,
                        allowSecureInput: false, shouldContinue: shouldContinue
                    )
                    self.releaseOwnership(ticket, result: .notPosted, residency: nil)
                    completion(.notPosted)
                    return
                }
                let hostRespondedAtPaste = baseline != nil
                    || (targetPID.map { self.environment.appRespondsToAX($0) } ?? false)
                let residency = PayloadResidency(
                    postedAt: self.now(),
                    unverifiedHold: unverifiedHold,
                    ceiling: max(InjectTiming.unverifiedPayloadResidencyCeiling, unverifiedHold),
                    targetPID: targetPID,
                    hostRespondedAtPaste: hostRespondedAtPaste,
                    bundleID: bundleID
                )
                self.registerPendingLease(for: ticket, residency: residency)
                self.runImageHoldLoop(
                    holdStarted: self.now(),
                    holdTimeout: holdTimeoutValue,
                    ticket: ticket,
                    residency: residency,
                    shouldContinue: {
                        self.pasteContinuation(ticket: ticket, target: target, checkRange: false,
                                               checkElement: checkElement,
                                               allowSecureInput: false, shouldContinue: shouldContinue)
                    },
                    completion: completion
                )
            }
        }
    }

    private func runImageHoldLoop(
        holdStarted: TimeInterval,
        holdTimeout: TimeInterval,
        ticket: ClipboardTicket,
        residency: PayloadResidency,
        shouldContinue: @escaping () -> Bool,
        completion: @escaping (PasteDeliveryResult) -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.pasteDeliverySettleDelay) {
            if shouldContinue(), (self.now() - holdStarted) < holdTimeout {
                self.runImageHoldLoop(holdStarted: holdStarted, holdTimeout: holdTimeout,
                    ticket: ticket, residency: residency, shouldContinue: shouldContinue, completion: completion)
                return
            }
            // Text changes cannot attribute an image paste. Retain full unverified
            // residency and do not train latency on unrelated field edits.
            self.releaseOwnership(ticket, result: .unavailable, residency: residency)
            completion(.unavailable)
        }
    }

    // MARK: - Ownership

    /// §1.7 step 1: work out what the *user's* clipboard actually is, before we overwrite it.
    ///
    /// If our own payload from a previous, still-pending expansion is on the board, then the user's
    /// real clipboard is whatever that expansion was holding — not what we can read right now.
    /// Snapshotting the board here is exactly the bug: expansion #2 would adopt expansion #1's
    /// snippet as "the user's clipboard" and faithfully restore it later.
    private func acquireUserClipboardSnapshot(pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        restoreLock.lock()
        let pending = pendingTicket
        let restored = lastRestoredClipboard
        restoreLock.unlock()

        let changeCountBefore = pasteboard.changeCount
        if let pending, pending.targetChangeCount == changeCountBefore {
            DevTypeLog.inject.notice(
                "[Inject] §1.7 clipboard still holds our previous payload — inheriting the pending restore instead of snapshotting it"
            )
            return pending.oldItems
        }
        if pending != nil {
            // The board moved on: either the user copied something (their content is what we are
            // about to snapshot, correctly) or the previous restore already ran. Either way the
            // stale ticket must not fire later — the generation bump below guarantees that.
            DevTypeLog.inject.debug(
                "[Inject] §1.7 abandoning stale clipboard ticket — pasteboard changed since our last paste"
            )
        }
        guard PasteboardBroker.mayAdoptAsUserClipboard(types: pasteboard.types) else {
            DevTypeLog.inject.info(
                "[Inject] clipboard holds a concealed payload — not adopting it as the user's clipboard"
            )
            return nil
        }
        guard let snapshot = environment.snapshot(pasteboard) else { return nil }
        if pasteboard === environment.pasteboard(),
           let restored,
           restored.changeCount == changeCountBefore,
           pasteboard.changeCount == changeCountBefore {
            return Self.strippingSyntheticRestoreMarkers(
                from: snapshot,
                originalMarkers: restored.originalMarkers
            )
        }
        return snapshot
    }

    private static func strippingSyntheticRestoreMarkers(
        from snapshot: PasteboardSnapshot,
        originalMarkers: ClipboardPrivacyMarkers
    ) -> PasteboardSnapshot {
        var keysToStrip: [NSPasteboard.PasteboardType] = []
        if !originalMarkers.isTransient {
            keysToStrip.append(transientType)
        }
        if !originalMarkers.isAutoGenerated {
            keysToStrip.append(autoGeneratedType)
        }
        guard !keysToStrip.isEmpty else { return snapshot }
        return snapshot.compactMap { itemDict in
            var stripped = itemDict
            for key in keysToStrip {
                stripped.removeValue(forKey: key)
            }
            return stripped.isEmpty ? nil : stripped
        }
    }

    /// Most times one paste re-reads the user's clipboard because it changed under the snapshot.
    private static let maxPublicationAttempts = 3

    /// The payload as one pasteboard item with the three nspasteboard.org markers in it, so a
    /// clipboard manager that notices the change never reads the payload without them. `nil` when
    /// the item cannot be built, so the write reports failure instead of publishing an unmarked
    /// payload.
    ///
    /// The data is concrete, not promised. A lazily provided payload (tried: an
    /// `NSPasteboardItemDataProvider` as a proof of the host's read) is fulfilled by *this
    /// process's main thread* — measured: a reader waits exactly as long as main is busy, and main
    /// makes synchronous AX calls into the very app that is reading; a crash or `exit` leaves the
    /// types advertised with no data behind them; and `NSApplication.terminate` materialises it
    /// at quit. What it bought (a hold past the residency floor for a host that reads late) was
    /// never observed in the field, so a paste must not depend on our main thread to be readable.
    ///
    /// The order of the types inside the item is the order a reader can first see them in: the
    /// board's types become visible one at a time, in item order. Measured from a separate reader
    /// process sampling `types` while this sequence ran about a thousand times a run, payload type
    /// first: 3,385 of 139,353 string-bearing samples (2.4 %) showed the payload type with no
    /// marker or only some of them — a window in which a manager that reads at once records the
    /// entry. Markers first: 0 of 167,009. So the markers go in first, and the payload after them.
    static func payloadItem(
        representations: [(NSPasteboard.PasteboardType, Data)],
        policy: PasteboardWritePolicy = .transientExpansion
    ) -> NSPasteboardItem? {
        guard !representations.isEmpty else { return nil }
        let item = NSPasteboardItem()
        for marker in policy.markerTypes {
            guard item.setData(Data(), forType: marker) else { return nil }
        }
        for (type, data) in representations {
            guard item.setData(data, forType: type) else { return nil }
        }
        return item
    }

    /// Takes the board for one paste: snapshot the user's clipboard, then publish `representations`
    /// (text, or an image's types).
    ///
    /// The snapshot is only the user's clipboard if nothing wrote the board between reading it and
    /// clearing it. `expectedChangeCount` makes that a checked condition: a copy that lands in
    /// that gap is not overwritten with a stale restore later — the board is re-read, and the new
    /// copy is what gets snapshotted. Bounded, so a board that never stops changing fails the
    /// paste rather than spinning.
    func publishPayload(
        on pasteboard: NSPasteboard,
        representations: [(NSPasteboard.PasteboardType, Data)],
        sessionSnapshot: PasteboardSnapshot? = nil,
        useSessionSnapshot: Bool = false
    ) -> ClipboardTicket? {
        for attempt in 1...Self.maxPublicationAttempts {
            let boardBefore = pasteboard.changeCount
            let oldItems = useSessionSnapshot
                ? sessionSnapshot
                : acquireUserClipboardSnapshot(pasteboard: pasteboard)
            let generation = beginRestoreGeneration()
            let publication = Self.publishClipboard(
                policy: .transientExpansion,
                prepareForNewContents: { environment.prepareForNewContents(pasteboard, $0) },
                currentChangeCount: { pasteboard.changeCount },
                writes: [{
                    guard let item = Self.payloadItem(
                        representations: representations,
                        policy: .transientExpansion
                    ) else { return false }
                    return pasteboard.writeObjects([item])
                }],
                expectedChangeCount: boardBefore
            )
            if case .ownershipLost = publication, attempt < Self.maxPublicationAttempts {
                DevTypeLog.inject.notice(
                    "[Clipboard] the clipboard changed under the snapshot — re-reading it (attempt \(attempt, privacy: .public))"
                )
                clearPendingTicket(generation: generation)
                continue
            }
            return ticketAfterPublication(
                publication, pasteboard: pasteboard, oldItems: oldItems, generation: generation
            )
        }
        return nil
    }

    func registerPendingTicket(_ ticket: ClipboardTicket) {
        restoreLock.lock()
        pendingTicket = ticket
        pendingLeaseDeadline = nil
        restoreLock.unlock()
    }

    /// ⌘V for `ticket`'s payload has gone out, so a host may read it until its residency is over.
    /// Capped at the residency ceiling: an explicit manual-paste window (the 8 s secure clipboard
    /// paste) is not a reason to stall every following expansion behind it.
    private func registerPendingLease(for ticket: ClipboardTicket, residency: PayloadResidency) {
        let deadline = residency.postedAt
            + min(residency.unverifiedHold, InjectTiming.unverifiedPayloadResidencyCeiling)
        restoreLock.lock()
        if pendingTicket?.generation == ticket.generation {
            pendingLeaseDeadline = deadline
        }
        restoreLock.unlock()
    }

    private func clearPendingTicket(generation: UInt64) {
        restoreLock.lock()
        if pendingTicket?.generation == generation {
            pendingTicket = nil
            pendingLeaseDeadline = nil
        }
        restoreLock.unlock()
    }

    /// How long a new paste must hold off before it may write over the board.
    ///
    /// The previous expansion's ⌘V is already in the host's queue, and the host reads the board
    /// when it gets to it. Until the payload's residency is over, a second expansion that
    /// publishes makes that host paste the second expansion's text and loses the first. Once the
    /// lease runs out the board may be taken; an inherited pending restore keeps the user's real
    /// clipboard for the end.
    ///
    /// Zero when there is nothing to protect: no pending payload, the board has moved on (the
    /// user copied, or the payload was already released), or ⌘V never went out. Bounded by the
    /// lease, which is itself bounded by the residency ceiling.
    ///
    /// What this does not do: it does not know whether the host has read. Nothing in this process
    /// can (a read is invisible to `changeCount`, and the lazily provided payload that could see it
    /// was removed — see `payloadItem`), so the protection is the residency floor and no more. A
    /// host slower than the lease still reads the next expansion's text.
    static func publicationGateWait(
        boardStillOurs: Bool,
        leaseDeadline: TimeInterval?,
        now: TimeInterval
    ) -> TimeInterval {
        guard boardStillOurs, let leaseDeadline else { return 0 }
        return max(0, leaseDeadline - now)
    }

    /// How long a paste started now must wait before it may publish over the previous
    /// expansion's payload — a `changeCount` read and a lock, cheap enough to call from a
    /// pipeline stage.
    ///
    /// The pipeline erases the trigger *before* it pastes, so waiting here, inside the paste, leaves
    /// the field without its trigger for that long (and type-ahead keys landing ahead of the
    /// paste). A caller that can wait earlier — before it erases — should wait this long first;
    /// the paste still honours the gate itself, and re-checks every refusal after waiting, unless
    /// the caller hands it `.waivedBeforeErase` — the record that it already waited its share.
    public func publicationGateRemaining() -> TimeInterval {
        currentPublicationGateWait(pasteboard: environment.pasteboard())
    }

    /// Whether a paste waits out a previous payload's residency before it publishes.
    public enum PublicationGate: Equatable, Sendable {
        /// Wait: publishing now would make the previous expansion's host paste this text.
        case wait
        /// This paste replaces the payload the *same expansion* published (restoring the trigger
        /// after a failed paste); waiting out that payload's residency would only stall the restore.
        case supersedesOwnPayload
        /// The inject already waited its bounded share before erasing (`BoardHoldOff`) and chose to
        /// publish over a payload still unread rather than outlast the held type-ahead. Waiting
        /// again here, after the erase, is the stall that hold exists to keep out of the field.
        case waivedBeforeErase
    }

    /// After the paste's refusals and before it publishes: when the gate says a previous payload
    /// is still inside its residency, `retry` runs once that is over instead (so every check it
    /// makes — target, focus, Secure Input — is made again at the moment of publication) and this
    /// returns `true`. `.wait` waits on any active broker lease; `.supersedesOwnPayload` waits
    /// only when pacing behind an earlier unverified segment inside the same `ClipboardSession`.
    private func deferForPublicationGate(
        _ policy: PublicationGate,
        clipboardSession: ClipboardSession? = nil,
        _ retry: @escaping () -> Void
    ) -> Bool {
        let gate: TimeInterval
        switch policy {
        case .wait:
            gate = publicationGateRemaining()
        case .supersedesOwnPayload:
            gate = sessionPublicationGateWait(clipboardSession: clipboardSession)
        case .waivedBeforeErase:
            return false
        }
        guard gate > 0 else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + gate, execute: retry)
        return true
    }

    private func sessionPublicationGateWait(clipboardSession: ClipboardSession?) -> TimeInterval {
        guard let clipboardSession else { return 0 }
        let snapshot = clipboardSession.publicationGateSnapshot()
        let boardStillOurs = snapshot.ticket.map {
            $0.targetChangeCount == environment.pasteboard().changeCount
        } ?? false
        return Self.publicationGateWait(
            boardStillOurs: boardStillOurs,
            leaseDeadline: snapshot.deadline,
            now: now()
        )
    }

    /// When a payload whose caller keeps judging the field after the hold's answer may leave the
    /// board: `afterAnswer` past `answeredAt`, never past the payload's hard deadline. Measured from
    /// the answer, not from ⌘V — the caller's window starts when the hold answers, and a hold can
    /// answer anywhere between its first tick and its timeout. Nothing extra for a non-finite or
    /// non-positive `afterAnswer`.
    static func answerHoldDeadline(
        answeredAt: TimeInterval,
        afterAnswer: TimeInterval,
        hardDeadline: TimeInterval
    ) -> TimeInterval? {
        guard afterAnswer.isFinite, afterAnswer > 0, answeredAt.isFinite, hardDeadline.isFinite else { return nil }
        return min(answeredAt + afterAnswer, hardDeadline)
    }

    /// Whether the board still holds the payload of the last paste, unreplaced and unrestored.
    /// A caller about to call a delivery a miss asks this first: once the user's clipboard is
    /// back, a host that pastes now pastes *that*, and nothing seen in the field says which.
    public func holdsPublishedPayload() -> Bool {
        restoreLock.lock()
        let pending = pendingTicket
        restoreLock.unlock()
        guard let pending else { return false }
        return pending.targetChangeCount == environment.pasteboard().changeCount
    }

    private func currentPublicationGateWait(pasteboard: NSPasteboard) -> TimeInterval {
        restoreLock.lock()
        let pending = pendingTicket
        let lease = pendingLeaseDeadline
        restoreLock.unlock()
        return Self.publicationGateWait(
            boardStillOurs: pending.map { $0.targetChangeCount == pasteboard.changeCount } ?? false,
            leaseDeadline: lease,
            now: now()
        )
    }

    /// §8.1 / §8.12: the single pasteboard release. Every path that finishes with our payload on
    /// the board goes through here, and none of them decides its own timing.
    ///
    /// - Parameters:
    ///   - result: how the paste ended — the only input that can authorise an immediate release.
    ///   - residency: the ⌘V's residency, `nil` when no ⌘V was ever posted.
    ///   - notBefore: an independent floor, used by `leaveClipboardOnFailure` to keep a concealed
    ///     payload up for a manual ⌘V. Composed with residency by `max`, never by replacement —
    ///     a caller asking for an 8 s secure-paste window must not shorten it to the residency,
    ///     and the residency must not be shortened to a caller's smaller number either.
    ///   - onReleased: run after the user's clipboard is back, for callers whose contract is
    ///     "tell me when the board is theirs again".
    func releaseOwnership(
        _ ticket: ClipboardTicket,
        result: PasteDeliveryResult,
        residency: PayloadResidency?,
        notBefore: TimeInterval? = nil,
        onReleased: (() -> Void)? = nil
    ) {
        var deadline = notBefore ?? now()
        if let residency {
            let remaining = PasteboardBroker.remainingPayloadResidency(
                result: result,
                elapsedSincePaste: (now() - residency.postedAt),
                unverifiedHold: residency.unverifiedHold
            )
            deadline = max(deadline, (now() + remaining))
            // A caller that keeps judging the field after this answer needs the payload on the
            // board for its whole window; a delivered (or never-posted) paste leaves nothing to judge.
            if result == .unavailable || result == .failed,
               let answerHold = Self.answerHoldDeadline(
                   answeredAt: now(), afterAnswer: residency.afterAnswer, hardDeadline: residency.hardDeadline
               ) {
                deadline = max(deadline, answerHold)
            }
        }
        releaseWhenDue(
            ticket,
            result: result,
            residency: residency,
            notBefore: deadline,
            onReleased: onReleased
        )
    }

    /// Independent work bound in addition to the monotonic residency deadline.
    public static let maxStallExtensions = 16

    /// Waits out the deadline, then re-asks the stall question before letting go.
    private func releaseWhenDue(
        _ ticket: ClipboardTicket,
        result: PasteDeliveryResult,
        residency: PayloadResidency?,
        notBefore: TimeInterval,
        extensionsUsed: Int = 0,
        onReleased: (() -> Void)?
    ) {
        // A newer expansion (or a deliberate user-clipboard write) owns the board now. Bail before
        // spending an AX round trip on a ticket `restore` would refuse anyway.
        guard currentRestoreGeneration() == ticket.generation else {
            onReleased?()
            return
        }

        let wait = notBefore - now()
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                self.releaseWhenDue(
                    ticket,
                    result: result,
                    residency: residency,
                    notBefore: notBefore,
                    extensionsUsed: extensionsUsed,
                    onReleased: onReleased
                )
            }
            return
        }

        if let residency,
           extensionsUsed < Self.maxStallExtensions,
           Self.wantsStallExtension(result: result, residency: residency) {
            let elapsed = (now() - residency.postedAt)
            if PasteboardBroker.shouldExtendResidencyForStalledHost(
                hostRespondedAtPaste: residency.hostRespondedAtPaste,
                hostRespondsNow: residency.targetPID.map { environment.appRespondsToAX($0) } ?? true,
                elapsedSincePaste: elapsed,
                ceiling: max(residency.ceiling, residency.unverifiedHold)
            ) {
                InjectTelemetryLog.shared.recordClipboardHoldExtension(bundleID: residency.bundleID)
                let safeBundleID = DevTypeLog.boundedPublicIdentifier(
                    residency.bundleID,
                    label: "bundleID"
                )
                DevTypeLog.inject.notice(
                    """
                    [Inject] §8.12 holding the payload past its \
                    \(Int(residency.unverifiedHold * 1000), privacy: .public)ms residency — \
                    \(safeBundleID, privacy: .public) has stopped answering AX, \
                    so it has not consumed ⌘V yet \
                    (elapsed=\(Int(elapsed * 1000), privacy: .public)ms)
                    """
                )
                let next = min(
                    (now() + InjectTiming.stalledHostResidencyProbeInterval),
                    residency.hardDeadline
                )
                releaseWhenDue(
                    ticket,
                    result: result,
                    residency: residency,
                    notBefore: next,
                    extensionsUsed: extensionsUsed + 1,
                    onReleased: onReleased
                )
                return
            }
        }

        if let residency, result != .delivered, result != .notPosted {
            InjectTelemetryLog.shared.recordUnverifiedClipboardHold(
                bundleID: residency.bundleID,
                heldFor: (now() - residency.postedAt)
            )
        }
        var restoreTicket = ticket
        if restoreTicket.bundleID == nil {
            restoreTicket.bundleID = residency?.bundleID
        }
        restore(restoreTicket)
        onReleased?()
    }

    /// Only outcomes with no read evidence can be extended — `.delivered` already proved the read
    /// and `.notPosted` has nothing to be read.
    private static func wantsStallExtension(
        result: PasteDeliveryResult,
        residency: PayloadResidency
    ) -> Bool {
        guard residency.targetPID != nil, residency.hostRespondedAtPaste else { return false }
        switch result {
        case .delivered, .notPosted: return false
        case .failed, .unavailable: return true
        }
    }

    func resolveHostRespondedAtPaste(
        baselinePresent: Bool,
        targetPID: pid_t?
    ) -> Bool {
        if baselinePresent { return true }
        guard let targetPID, targetPID > 0 else { return false }
        return environment.appRespondsToAX(targetPID)
    }

    // MARK: - Copy capture (clipboard-fallback selection read)

    /// How long to wait for the target app to answer a synthetic ⌘C with a pasteboard write,
    /// and how often to look. Copies are near-instant in practice; the timeout exists for apps
    /// that write the board from a secondary thread after the key event round-trips.
    public static let copyCaptureTimeout: TimeInterval = 0.30
    public static let copyCapturePollInterval: TimeInterval = 0.02

    /// What a `captureSelectionViaCopy` attempt produced. The label is recorded in the selection
    /// diagnostics — a fallback that ran and found the board untouched is a different bug report
    /// from one that never posted.
    public enum CopyCaptureOutcome: Equatable, Sendable {
        /// The app answered ⌘C with a string. May still be blank — the *reader* owns blankness.
        case captured(String, markers: ClipboardPrivacyMarkers = [])
        /// ⌘C was posted and the pasteboard never changed: nothing selected, or the app ignores
        /// the chord. Indistinguishable from outside, and both mean "no selection to use".
        case boardUnchanged
        /// The app wrote the board but with no string representation (an image, a file).
        case noStringOnBoard
        /// The copied payload carried `org.nspasteboard.ConcealedType` and was refused before
        /// reading `.string` bytes into memory.
        case concealedPayload
        /// The key events could not be posted (Post Events revoked mid-session).
        case postFailed
        /// The app that owned the selection lost focus before ⌘C could be posted.
        case sourceAppChanged
        /// Secure Event Input became active after the reader's earlier preflight.
        case secureInputActive
        /// A second clipboard publication superseded the observed copy before its text was read.
        case clipboardChanged

        public var diagnosticLabel: String {
            switch self {
            case .captured: return "captured"
            case .boardUnchanged: return "unchanged"
            case .noStringOnBoard: return "noString"
            case .concealedPayload: return "concealed"
            case .postFailed: return "postFailed"
            case .sourceAppChanged: return "sourceChanged"
            case .secureInputActive: return "secureInput"
            case .clipboardChanged: return "clipboardChanged"
            }
        }
    }

    /// Pure identity check shared by the reader's early gate and the broker's immediate pre-post
    /// gate. Unknown and non-process ids fail closed; equality alone is insufficient for pid 0.
    public static func frontmostProcessMatches(expectedPID: pid_t, actualPID: pid_t?) -> Bool {
        expectedPID > 0 && actualPID == expectedPID
    }

    /// Pure: restore only when the board still shows the copy we observed. Anything else means
    /// another writer got there after our capture, and writing over them would eat *their* data
    /// to clean up after ours.
    public static func shouldRestoreAfterCopyCapture(
        changeCountNow: Int,
        changeCountAfterCopy: Int
    ) -> Bool {
        changeCountNow == changeCountAfterCopy
    }

    /// Finishes an earlier expansion's pending restore before a copy capture reads its baseline.
    ///
    /// The capture recognises the answer to its ⌘C by `changeCount` moving. A restore left
    /// scheduled would move it too, and the user's *old clipboard* would come back as their
    /// selection. Restoring now, rather than inheriting the ticket, also leaves every later exit of
    /// the capture with nothing of the expansion's to put back.
    ///
    /// Waits out the payload's residency first — the previous host may not have read it yet, and
    /// ⌘C would replace it. Returns false when our payload is still on the board or its restore is
    /// owed a retry: the capture could then mistake either for the user's clipboard or selection.
    private func settlePendingRestore(on pasteboard: NSPasteboard) -> Bool {
        let gate = min(
            currentPublicationGateWait(pasteboard: pasteboard),
            InjectTiming.unverifiedPayloadResidencyCeiling
        )
        if gate > 0 { Thread.sleep(forTimeInterval: gate) }
        restoreLock.lock()
        let pending = pendingTicket
        restoreLock.unlock()
        guard let pending, pending.targetChangeCount == pasteboard.changeCount else { return true }
        restore(pending)
        restoreLock.lock()
        let stillPending = pendingTicket?.generation == pending.generation
        restoreLock.unlock()
        return !stillPending && pasteboard.changeCount != pending.targetChangeCount
    }

    /// The user's clipboard and the `changeCount` it was read at, or nil when other writers kept
    /// changing the board. Taking `publicationLock` first waits out a restore that was already
    /// writing on another thread, which would otherwise be read half-written.
    private func copyCaptureBaseline(
        on pasteboard: NSPasteboard
    ) -> (snapshot: PasteboardSnapshot?, changeCount: Int)? {
        for _ in 1...Self.maxPublicationAttempts {
            Self.publicationLock.lock()
            let changeCount = pasteboard.changeCount
            Self.publicationLock.unlock()
            let snapshot = acquireUserClipboardSnapshot(pasteboard: pasteboard)
            if pasteboard.changeCount == changeCount { return (snapshot, changeCount) }
        }
        return nil
    }

    /// Last-resort selection read: snapshot the board, post ⌘C, wait briefly for the target app
    /// to write, read the string, put the user's clipboard back.
    ///
    /// This is the one sanctioned synthetic-copy path — `SelectionReader`'s "no unmanaged ⌘C"
    /// rule is about clipboard *ownership*, and this method is the owner: the same snapshot /
    /// changeCount / verified-restore machinery every paste already goes through. A still-pending
    /// expansion restore is completed first (`settlePendingRestore`), so our own payload is never
    /// adopted as "the user's clipboard" and the restore cannot fire mid-capture.
    ///
    /// Costs up to `copyCaptureTimeout` of calling-thread wait, plus what is left of a previous
    /// paste's residency (at most `unverifiedPayloadResidencyCeiling`), so it is only for explicit user
    /// gestures, and only after every AX tier has failed. Two limits it cannot remove: a clipboard
    /// manager will see the transient copy (the *target app* writes the board, so nspasteboard.org
    /// markers cannot be attached), and an app that treats ⌘C-with-no-selection as "copy the
    /// current line" will report that line as the selection — which is why the caller only runs
    /// this when AX could not even resolve a focused element, never on a readable-but-empty
    /// selection.
    ///
    /// - Parameters:
    ///   - expectedFrontmostPID: Process that owned the selection before AX probing. Required so
    ///     callers cannot accidentally post an unpinned copy.
    ///   - frontmostPIDProvider: Live process lookup immediately before posting; injectable only
    ///     so the focus-theft branch can be tested without moving the user's real focus.
    ///   - secureInputProvider: Live Secure Input lookup at the same boundary.
    ///   - postCopy: The ⌘C itself, injectable so tests can simulate the target app.
    public func captureSelectionViaCopy(
        pasteboard: NSPasteboard = .general,
        expectedFrontmostPID: pid_t,
        timeout: TimeInterval = copyCaptureTimeout,
        pollInterval: TimeInterval = copyCapturePollInterval,
        frontmostPIDProvider: () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        secureInputProvider: () -> Bool = {
            AXContextChecker.isSecureEventInputEnabledLive()
        },
        postCopy: (() -> Bool)? = nil
    ) -> CopyCaptureOutcome {
        // Validate before any clipboard access or keyboard event. The poll count also bounds
        // this loop if an injected clock stalls or unexpectedly moves backward.
        guard timeout.isFinite, timeout > 0, timeout <= 5,
              pollInterval.isFinite, pollInterval >= 0.001, pollInterval <= 0.1 else {
            return .postFailed
        }
        let pollMicroseconds = useconds_t(pollInterval * 1_000_000)
        let maximumPolls = Int(ceil(timeout / pollInterval))

        func boundaryFailure() -> CopyCaptureOutcome? {
            if secureInputProvider() { return .secureInputActive }
            if !Self.frontmostProcessMatches(
                expectedPID: expectedFrontmostPID, actualPID: frontmostPIDProvider()
            ) { return .sourceAppChanged }
            return nil
        }

        // A capture that is already refused must not cut a pending expansion's payload short.
        if let failure = boundaryFailure() { return failure }
        guard settlePendingRestore(on: pasteboard),
              let (snapshot, baseline) = copyCaptureBaseline(on: pasteboard) else {
            return .clipboardChanged
        }

        // Snapshotting can traverse several clipboard representations. Re-check both volatile
        // gates after that work and immediately before input posting, not merely on reader entry.
        if let failure = boundaryFailure() { return failure }

        let posted: Bool
        if let postCopy {
            posted = postCopy()
        } else {
            posted = hid.postCmdCKeyEvents {
                !secureInputProvider()
                    && Self.frontmostProcessMatches(
                        expectedPID: expectedFrontmostPID,
                        actualPID: frontmostPIDProvider()
                    )
            }
        }
        guard posted else {
            if secureInputProvider() { return .secureInputActive }
            if !Self.frontmostProcessMatches(
                expectedPID: expectedFrontmostPID,
                actualPID: frontmostPIDProvider()
            ) {
                return .sourceAppChanged
            }
            return .postFailed
        }

        var observedPostCopyCount: Int?
        defer {
            let currentCount = pasteboard.changeCount
            if currentCount != baseline {
                let expectedCount = observedPostCopyCount ?? currentCount
                if Self.shouldRestoreAfterCopyCapture(
                    changeCountNow: currentCount,
                    changeCountAfterCopy: expectedCount
                ) {
                    if let snapshot, !snapshot.isEmpty {
                        writeCopyCaptureRestore(
                            snapshot,
                            to: pasteboard,
                            ownedChangeCount: expectedCount,
                            attempt: 0
                        )
                    } else {
                        // An empty snapshot restores to an empty board: leaving the captured selection up
                        // would hand it to every clipboard manager watching the board.
                        _ = environment.prepareForNewContents(
                            pasteboard,
                            PasteboardWritePolicy.clipboardRestore.contentsOptions
                        )
                    }
                } else {
                    DevTypeLog.inject.notice(
                        "[Inject] copy-capture restore abandoned — another owner wrote the pasteboard during capture"
                    )
                }
            }
        }

        let deadline = now() + timeout
        for _ in 0..<maximumPolls {
            if let failure = boundaryFailure() { return failure }
            guard pasteboard.changeCount == baseline, now() < deadline else { break }
            usleep(pollMicroseconds)
        }
        if let failure = boundaryFailure() { return failure }
        guard pasteboard.changeCount != baseline else {
            // Nothing was written, so nothing needs restoring — the board was never touched.
            return .boardUnchanged
        }

        let afterCopy = pasteboard.changeCount
        observedPostCopyCount = afterCopy

        // One extra poll interval: apps that declare types first and provide data second bump
        // `changeCount` before the string is actually there.
        usleep(pollMicroseconds)
        return Self.readObservedCopy(
            expectedChangeCount: afterCopy,
            currentChangeCount: { pasteboard.changeCount },
            boundaryFailure: boundaryFailure,
            readTypes: {
                var types = pasteboard.types ?? []
                if let items = pasteboard.pasteboardItems {
                    for item in items {
                        types.append(contentsOf: item.types)
                    }
                }
                return types
            },
            readString: { pasteboard.string(forType: .string) }
        )
    }

    /// Pure check: true when `org.nspasteboard.ConcealedType` appears either in top-level board
    /// types or on any individual item of a multi-item board. Inspects declared types only so
    /// lazy data providers are never materialized.
    static func hasConcealedPayload(
        types: [NSPasteboard.PasteboardType]?,
        itemTypes: [[NSPasteboard.PasteboardType]]? = nil
    ) -> Bool {
        if let types, types.contains(concealedType) {
            return true
        }
        if let itemTypes, itemTypes.contains(where: { $0.contains(concealedType) }) {
            return true
        }
        return false
    }

    static func hasConcealedPayload(on pasteboard: NSPasteboard) -> Bool {
        hasConcealedPayload(
            types: pasteboard.types,
            itemTypes: pasteboard.pasteboardItems?.map(\.types)
        )
    }

    /// A lazy string read can run target-app code. Check origin, clipboard ownership, and
    /// nspasteboard.org privacy markers on both sides of that I/O so concealed payloads are
    /// refused before any bytes enter memory (and also if a lazy provider adds concealed markers
    /// during the read), and text from a superseding writer is never attributed to the source.
    static func readObservedCopy(
        expectedChangeCount: Int,
        currentChangeCount: () -> Int,
        boundaryFailure: () -> CopyCaptureOutcome?,
        readTypes: () -> [NSPasteboard.PasteboardType]? = { nil },
        hasConcealedType: () -> Bool = { false },
        readString: () -> String?
    ) -> CopyCaptureOutcome {
        if let failure = boundaryFailure() { return failure }
        guard currentChangeCount() == expectedChangeCount else { return .clipboardChanged }
        let preReadMarkers = ClipboardPrivacyMarkers.from(types: readTypes())
        if let failure = boundaryFailure() { return failure }
        guard currentChangeCount() == expectedChangeCount else { return .clipboardChanged }
        if preReadMarkers.isConcealed || hasConcealedType() {
            return .concealedPayload
        }
        let text = readString()
        if let failure = boundaryFailure() { return failure }
        guard currentChangeCount() == expectedChangeCount else { return .clipboardChanged }
        let postReadMarkers = ClipboardPrivacyMarkers.from(types: readTypes())
        if postReadMarkers.isConcealed || hasConcealedType() {
            return .concealedPayload
        }
        guard let text else { return .noStringOnBoard }
        return .captured(text, markers: preReadMarkers.union(postReadMarkers))
    }

    /// §1.7: bounded pasteboard snapshot. See `snapshotMaxItems` for the tradeoff.
    ///
    /// Representations that cannot be restored are not materialized. AppKit has no size
    /// query, so the first type that exceeds the remaining budget can still be read once.
    static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        guard let items = pasteboard.pasteboardItems else { return nil }
        return snapshotRepresentations(itemTypes: items.map(\.types)) { index, type in
            items[index].data(forType: type)
        }
    }

    /// Per item, then per type: skip promised types, skip a TIFF that sits beside PNG, JPEG,
    /// or GIF, and once the budget is already spent do not read this type or any later one.
    static func snapshotRepresentations(
        itemTypes: [[NSPasteboard.PasteboardType]],
        budget: Int = snapshotMaxBytes,
        maxItems: Int = snapshotMaxItems,
        read: (Int, NSPasteboard.PasteboardType) -> Data?
    ) -> PasteboardSnapshot {
        let jpeg = NSPasteboard.PasteboardType("public.jpeg")
        let gif = NSPasteboard.PasteboardType("public.gif")
        let legacyTIFF = NSPasteboard.PasteboardType("NeXT TIFF v4.0 pasteboard type")
        var result: PasteboardSnapshot = []
        var remaining = budget
        var skipped = 0

        for (index, types) in itemTypes.enumerated() where index < maxItems {
            let hasCompressedImage = types.contains { $0 == .png || $0 == jpeg || $0 == gif }
            var dict = [NSPasteboard.PasteboardType: Data]()
            for type in types {
                if snapshotSkippedTypes.contains(type.rawValue) {
                    skipped += 1
                    continue
                }
                if hasCompressedImage && (type == .tiff || type == legacyTIFF) {
                    skipped += 1
                    continue
                }
                if remaining <= 0 {
                    skipped += 1
                    continue
                }
                guard let data = read(index, type) else { continue }
                if data.count > remaining {
                    skipped += 1
                    continue
                }
                remaining -= data.count
                dict[type] = data
            }
            if !dict.isEmpty {
                result.append(dict)
            }
        }
        if itemTypes.count > maxItems {
            skipped += itemTypes.count - maxItems
        }
        if skipped > 0 {
            DevTypeLog.inject.notice(
                "[Inject] §1.7 clipboard snapshot bounded — \(skipped, privacy: .public) representation(s) not preserved (promised files and payloads over \(snapshotMaxBytes, privacy: .public) bytes are skipped)"
            )
        }
        return result
    }

    /// Rebuilds `NSPasteboardItem`s from a bounded snapshot, atomically at the item-set level.
    /// `NSPasteboardItem.setData` can refuse an individual representation. Returning an item with
    /// only the successful flavors would let an outer `writeObjects` report success for an
    /// incomplete restore, so one refusal rejects the entire reconstruction before any item is
    /// published to the pasteboard.
    ///
    /// Prepends `PasteboardWritePolicy.clipboardRestore.markerTypes` (`transientType`,
    /// `autoGeneratedType`) before user flavors so clipboard managers skip restored snapshots
    /// without marking non-secret user content as `concealedType`.
    static func makeRestoredItems(
        _ snapshot: PasteboardSnapshot,
        setData: (NSPasteboardItem, Data, NSPasteboard.PasteboardType) -> Bool = {
            item, data, type in item.setData(data, forType: type)
        }
    ) -> [NSPasteboardItem]? {
        guard !snapshot.isEmpty else { return nil }
        let restoreMarkers = PasteboardWritePolicy.clipboardRestore.markerTypes
        var restoredItems: [NSPasteboardItem] = []
        restoredItems.reserveCapacity(snapshot.count)
        for itemDict in snapshot {
            guard !itemDict.isEmpty else { return nil }
            let newItem = NSPasteboardItem()
            for marker in restoreMarkers {
                let markerData = itemDict[marker] ?? Data()
                guard newItem.setData(markerData, forType: marker) else { return nil }
            }
            for (type, data) in itemDict where !restoreMarkers.contains(type) {
                guard setData(newItem, data, type) else { return nil }
            }
            restoredItems.append(newItem)
        }
        return restoredItems
    }

    /// Records a successful DevType clipboard restore on this broker's pasteboard so DevType's own
    /// readers and chained snapshots can distinguish DevType-injected restore suppressors from
    /// externally marked transient payloads strictly by `changeCount`.
    func recordRestoredClipboard(
        snapshot: PasteboardSnapshot,
        changeCount: Int,
        on pasteboard: NSPasteboard
    ) {
        guard pasteboard === environment.pasteboard() else { return }
        let originalMarkers = ClipboardPrivacyMarkers.from(types: snapshot.flatMap(\.keys))
        restoreLock.lock()
        lastRestoredClipboard = RestoredClipboardRecord(
            changeCount: changeCount,
            originalMarkers: originalMarkers
        )
        restoreLock.unlock()
    }

    /// Conditional complete-snapshot restore used by the deliberate user-write transaction.
    /// Fault injection lives here so a representation refusal is tested through the same
    /// ownership checks and outcome type as production.
    static func restoreUserClipboardSnapshot(
        _ snapshot: PasteboardSnapshot,
        ownedChangeCount: Int,
        prepareForNewContents: (NSPasteboard.ContentsOptions) -> Int,
        currentChangeCount: () -> Int,
        setData: (NSPasteboardItem, Data, NSPasteboard.PasteboardType) -> Bool = {
            item, data, type in item.setData(data, forType: type)
        },
        writeObjects: @escaping ([NSPasteboardItem]) -> Bool,
        onRestored: ((Int) -> Void)? = nil
    ) -> UserClipboardRestoreOutcome {
        // Check both before and after rebuilding local items. Clipboard data providers can be
        // non-trivial, and a newer external owner that arrives during reconstruction stays put.
        guard currentChangeCount() == ownedChangeCount else { return .ownershipLost }
        guard let restoredItems = makeRestoredItems(snapshot, setData: setData) else {
            DevTypeLog.inject.error(
                "[Clipboard] bounded snapshot reconstruction failed — no partial representation set was written"
            )
            return .failed
        }
        // writeObjects appends to an existing item set. Clear only after reconstruction,
        // through the same original-owner publication policy, so no partial payload survives.
        switch publishClipboard(
            policy: .clipboardRestore,
            prepareForNewContents: prepareForNewContents,
            currentChangeCount: currentChangeCount,
            writes: [{ writeObjects(restoredItems) }],
            expectedChangeCount: ownedChangeCount
        ) {
        case .published(let restoredChangeCount):
            onRestored?(restoredChangeCount)
            return .restored
        case .ownershipLost: return .ownershipLost
        case .writeFailed, .notPrepared: return .failed
        }
    }

    /// Retries only while the original clear count is still owned. A failed write
    /// never adopts a newer count, even when the new clipboard has privacy markers.
    private func writeCopyCaptureRestore(
        _ snapshot: PasteboardSnapshot,
        to pasteboard: NSPasteboard,
        ownedChangeCount: Int,
        attempt: Int
    ) {
        var recoveryOwnedCount = ownedChangeCount
        let outcome = Self.restoreUserClipboardSnapshot(
            snapshot,
            ownedChangeCount: ownedChangeCount,
            prepareForNewContents: { options in
                recoveryOwnedCount = environment.prepareForNewContents(pasteboard, options)
                return recoveryOwnedCount
            },
            currentChangeCount: { pasteboard.changeCount },
            writeObjects: { pasteboard.writeObjects($0) },
            onRestored: { restoredChangeCount in
                self.recordRestoredClipboard(
                    snapshot: snapshot,
                    changeCount: restoredChangeCount,
                    on: pasteboard
                )
            }
        )
        switch outcome {
        case .restored: return
        case .ownershipLost:
            DevTypeLog.inject.notice("[Inject] copy-capture restoration superseded by another writer")
            return
        case .failed: break
        }
        guard attempt + 1 < InjectTiming.maxPasteboardRestoreAttempts else {
            DevTypeLog.inject.error(
                "[Inject] copy-capture clipboard restore failed after \(InjectTiming.maxPasteboardRestoreAttempts, privacy: .public) attempts — the user's clipboard was not restored"
            )
            return
        }
        DevTypeLog.inject.notice(
            "[Inject] copy-capture clipboard restore write failed — retry \(attempt + 1, privacy: .public)"
        )
        let retryOwnedCount = recoveryOwnedCount
        DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.pasteboardRestoreRetryDelay) { [weak self] in
            self?.writeCopyCaptureRestore(
                snapshot,
                to: pasteboard,
                ownedChangeCount: retryOwnedCount,
                attempt: attempt + 1
            )
        }
    }

    func restore(_ ticket: ClipboardTicket, attempt: Int = 0) {
        guard currentRestoreGeneration() == ticket.generation else { return }
        let pasteboard = ticket.pasteboard
        guard pasteboard.changeCount == ticket.targetChangeCount else {
            DevTypeLog.inject.notice("[Inject] clipboard restoration superseded by another writer")
            clearPendingTicket(generation: ticket.generation)
            return
        }
        let restoreSignpostID = Self.signposter.makeSignpostID()
        let restoreSignpostState = Self.signposter.beginInterval("ExpansionClipboardRestore", id: restoreSignpostID)
        let restoreStartedAt = now()
        defer {
            let elapsed = max(0, now() - restoreStartedAt)
            Self.signposter.endInterval("ExpansionClipboardRestore", restoreSignpostState)
            telemetry.recordClipboardRestoreDuration(elapsed, bundleID: ticket.bundleID)
        }
        guard let oldItems = ticket.oldItems, !oldItems.isEmpty else {
            Self.publicationLock.lock()
            defer { Self.publicationLock.unlock() }
            if currentRestoreGeneration() == ticket.generation,
               pasteboard.changeCount == ticket.targetChangeCount {
                _ = environment.prepareForNewContents(
                    pasteboard,
                    PasteboardWritePolicy.clipboardRestore.contentsOptions
                )
            }
            clearPendingTicket(generation: ticket.generation)
            return
        }
        // Reconstruct locally before clearing. A refused representation must not
        // erase the current payload or publish a partial snapshot.
        guard let restoredItems = Self.makeRestoredItems(oldItems) else {
            DevTypeLog.inject.error("[Inject] clipboard snapshot reconstruction failed")
            clearPendingTicket(generation: ticket.generation)
            return
        }
        guard currentRestoreGeneration() == ticket.generation else { return }
        let outcome = Self.publishClipboard(
            policy: .clipboardRestore,
            prepareForNewContents: { environment.prepareForNewContents(pasteboard, $0) },
            currentChangeCount: { pasteboard.changeCount },
            writes: [{ pasteboard.writeObjects(restoredItems) }],
            expectedChangeCount: ticket.targetChangeCount
        )
        switch outcome {
        case .writeFailed(let owned):
            if attempt + 1 < InjectTiming.maxPasteboardRestoreAttempts {
                var retryTicket = ticket
                retryTicket.targetChangeCount = owned
                DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.pasteboardRestoreRetryDelay) {
                    self.restore(retryTicket, attempt: attempt + 1)
                }
                return
            }
            DevTypeLog.inject.error("[Inject] clipboard restoration exhausted its write attempts")
        case .ownershipLost:
            DevTypeLog.inject.notice("[Inject] clipboard restoration lost ownership during publication")
        case .published(let restoredChangeCount):
            recordRestoredClipboard(
                snapshot: oldItems,
                changeCount: restoredChangeCount,
                on: pasteboard
            )
        case .notPrepared:
            break
        }
        clearPendingTicket(generation: ticket.generation)
    }

    // MARK: - User Clipboard Read

    /// Snapshot of clipboard ownership state used by caches (such as inline search) so they
    /// invalidate when either the pasteboard change count or broker ownership changes.
    public struct UserClipboardReadState: Equatable, Sendable {
        public let changeCount: Int
        public let holdsPublishedPayload: Bool

        public init(changeCount: Int, holdsPublishedPayload: Bool) {
            self.changeCount = changeCount
            self.holdsPublishedPayload = holdsPublishedPayload
        }
    }

    /// Returns the pasteboard's current `changeCount` and whether an active `PasteboardBroker`
    /// ticket currently owns it.
    public func currentUserClipboardState() -> UserClipboardReadState {
        let pasteboard = environment.pasteboard()
        restoreLock.lock()
        let pending = pendingTicket
        restoreLock.unlock()
        let changeCount = pasteboard.changeCount
        let owned = pending.map { $0.targetChangeCount == changeCount } ?? false
        return UserClipboardReadState(changeCount: changeCount, holdsPublishedPayload: owned)
    }

    /// Returns nspasteboard.org privacy markers for the user's clipboard without materializing
    /// payload bytes. When an active ticket owns the pasteboard, inspects the saved `oldItems`
    /// types rather than DevType's in-flight expansion payload. When `pasteboard.changeCount`
    /// matches this broker's most recent restore, returns the pre-restore `originalMarkers` unless
    /// a concealed marker is observed on the live board.
    public func userClipboardPrivacyMarkers() -> ClipboardPrivacyMarkers {
        let pasteboard = environment.pasteboard()
        restoreLock.lock()
        let pending = pendingTicket
        let restored = lastRestoredClipboard
        restoreLock.unlock()

        let changeCount = pasteboard.changeCount
        if let pending, pending.targetChangeCount == changeCount {
            return ClipboardPrivacyMarkers.from(types: pending.oldItems?.flatMap(\.keys))
        }
        return Self.effectivePrivacyMarkers(
            on: pasteboard,
            changeCount: changeCount,
            restored: restored
        )
    }

    /// Reads the user's plain-text clipboard through the broker with privacy filtering.
    ///
    /// - When an active `pendingTicket` still owns the pasteboard (`targetChangeCount ==
    ///   pasteboard.changeCount`), decodes the UTF-8 `.string` representation from
    ///   `pendingTicket.oldItems` in memory without reading the live pasteboard or waiting on
    ///   `BoardHoldOff`.
    /// - Otherwise, inspects effective `ClipboardPrivacyMarkers` from declared pasteboard types
    ///   (and the broker's restore record when `changeCount` matches) before and after reading
    ///   string bytes, returning `nil` when concealed, when transient with `rejectTransient`, or
    ///   if `changeCount` moves across the read.
    public func readUserClipboardString(rejectTransient: Bool = false) -> String? {
        let pasteboard = environment.pasteboard()
        restoreLock.lock()
        let pending = pendingTicket
        let restored = lastRestoredClipboard
        restoreLock.unlock()

        let countBefore = pasteboard.changeCount
        if let pending, pending.targetChangeCount == countBefore {
            return Self.stringFromSnapshot(pending.oldItems, rejectTransient: rejectTransient)
        }

        let markersBefore = Self.effectivePrivacyMarkers(
            on: pasteboard,
            changeCount: countBefore,
            restored: restored
        )
        if markersBefore.isConcealed || (rejectTransient && markersBefore.isTransient) {
            return nil
        }
        guard pasteboard.changeCount == countBefore else {
            return nil
        }
        let text = pasteboard.string(forType: .string)
        let countAfter = pasteboard.changeCount
        guard countAfter == countBefore else {
            return nil
        }
        let markersAfter = Self.effectivePrivacyMarkers(
            on: pasteboard,
            changeCount: countAfter,
            restored: restored
        )
        if markersAfter.isConcealed || (rejectTransient && markersAfter.isTransient) {
            return nil
        }
        return text
    }

    private static func effectivePrivacyMarkers(
        on pasteboard: NSPasteboard,
        changeCount: Int,
        restored: RestoredClipboardRecord?
    ) -> ClipboardPrivacyMarkers {
        let liveMarkers = ClipboardPrivacyMarkers.from(types: declaredTypes(on: pasteboard))
        guard let restored,
              restored.changeCount == changeCount,
              pasteboard.changeCount == changeCount else {
            return liveMarkers
        }
        if liveMarkers.isConcealed {
            return liveMarkers
        }
        return restored.originalMarkers
    }

    private static func declaredTypes(on pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        (pasteboard.types ?? []) + (pasteboard.pasteboardItems?.flatMap(\.types) ?? [])
    }

    private static func stringFromSnapshot(
        _ snapshot: PasteboardSnapshot?,
        rejectTransient: Bool
    ) -> String? {
        guard let snapshot, !snapshot.isEmpty else { return nil }
        let markers = ClipboardPrivacyMarkers.from(types: snapshot.flatMap(\.keys))
        if markers.isConcealed || (rejectTransient && markers.isTransient) {
            return nil
        }
        for item in snapshot {
            if let data = item[.string],
               let text = String(data: data, encoding: .utf8) {
                return text
            }
        }
        return nil
    }
}
