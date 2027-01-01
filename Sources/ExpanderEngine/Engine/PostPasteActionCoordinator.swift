import Foundation

/// Single owner of post-paste cursor placement, trailing key dispatch, and deferred AX
/// re-verification after a clipboard paste completes.
///
/// Unifies what used to be split between `TextInjectionPipeline.finishPasteDelivery` and
/// `TextInjectionPipeline.scheduleDeferredPasteReverify`:
/// - Confirmed `.delivered` pastes dispatch cursor placement and trailing keys immediately.
/// - AX-unreadable `.unavailable` pastes (Chrome, Electron, terminals) consult the resolved
///   `PostPasteActionMode` from `AppInjectionPolicyStore` (honoring the legacy
///   `actionsAfterUnverifiedPasteDefaultsKey` UserDefaults override when explicitly set):
///   - `.disabled` (global default): post nothing after the paste. Without proof the text
///     landed, a trailing `%key:enter%` or `%key:tab%` can submit or leave a field that never
///     received the snippet, so this keeps the behaviour every earlier build had.
///   - `.cursorOnly`: wait the host-aware settle interval from `InjectTimingStore`,
///     re-verify `canContinue`, and run bounded cursor placement while keeping trailing keys blocked.
///   - `.cursorAndTrailingKeys`: wait the host-aware settle interval, re-verify `canContinue`, and
///     dispatch both cursor placement and trailing keys.
/// - AX-readable misses (`.axReadableMiss`) hold cursor placement and trailing keys until the
///   deferred re-verification check (`InjectTiming.pasteReverifyDelay`), executing them only if
///   late AX verification confirms delivery while `canContinue` still holds.
public final class PostPasteActionCoordinator {
    public typealias DelayedScheduler = (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void

    /// Describes the post-paste actions requested by an expansion.
    public struct ActionRequest: Equatable, Sendable {
        public let bundleID: String?
        public let cursorOffset: Int?
        public let totalUTF16Length: Int
        public let trailingKeys: [String]
        /// Window title and page address, so a site or window delivery rule applies here too.
        public let sourceContext: AppSourceContext

        public init(
            bundleID: String?,
            cursorOffset: Int?,
            totalUTF16Length: Int,
            trailingKeys: [String],
            sourceContext: AppSourceContext = .unknown
        ) {
            self.bundleID = bundleID
            self.cursorOffset = cursorOffset
            self.totalUTF16Length = totalUTF16Length
            self.trailingKeys = trailingKeys
            self.sourceContext = sourceContext
        }

        /// True when the expansion requested a mid-text caret move.
        public var needsCursorPlacement: Bool {
            guard let offset = cursorOffset else { return false }
            return offset >= 0 && offset < totalUTF16Length
        }

        /// True when the expansion requested trailing key macros.
        public var hasTrailingKeys: Bool {
            !trailingKeys.isEmpty
        }

        /// True when the expansion requested either a mid-text caret move or trailing key macros.
        public var hasDeferredActions: Bool {
            needsCursorPlacement || hasTrailingKeys
        }
    }

    /// Callbacks bridging the coordinator to `TextInjectionPipeline`'s live focus, AX, HID, and
    /// completion seams. Kept explicit so unit tests can drive every branch without a live tap.
    public struct Hooks {
        /// Strict continuation guard (focus, user keystroke, operation cancellation, Secure Input).
        public let canContinue: () -> Bool
        /// Operation-only continuation guard used for observation-only deferred re-verification.
        public let operationIsCurrent: () -> Bool
        /// Performs deferred AX delivery reading (with replacement vouching enabled).
        public let readDeferredDelivery: () -> DeliveryVerifier.FocusedDeliveryReading
        /// Dispatches cursor placement and invokes its completion when arrow posting finishes.
        public let positionCursor: (_ shouldContinue: @escaping () -> Bool, _ completion: @escaping () -> Void) -> Void
        /// Dispatches trailing key macros (respecting `shouldContinue`).
        public let postTrailingKeys: (_ keys: [String], _ shouldContinue: @escaping () -> Bool) -> Void
        /// Records a late-confirmed `.succeeded` outcome upgrade from deferred re-verification.
        public let recordDeferredConfirmation: (_ reading: DeliveryVerifier.FocusedDeliveryReading) -> Void
        /// Logs an unconfirmed deferred re-verification reading.
        public let logDeferredUnconfirmed: (_ reading: DeliveryVerifier.FocusedDeliveryReading) -> Void
        /// Finishes the expansion with the terminal outcome.
        public let finish: (_ outcome: PermissionCoordinator.InjectOutcome) -> Void

        public init(
            canContinue: @escaping () -> Bool,
            operationIsCurrent: @escaping () -> Bool,
            readDeferredDelivery: @escaping () -> DeliveryVerifier.FocusedDeliveryReading,
            positionCursor: @escaping (_ shouldContinue: @escaping () -> Bool, _ completion: @escaping () -> Void) -> Void,
            postTrailingKeys: @escaping (_ keys: [String], _ shouldContinue: @escaping () -> Bool) -> Void,
            recordDeferredConfirmation: @escaping (_ reading: DeliveryVerifier.FocusedDeliveryReading) -> Void,
            logDeferredUnconfirmed: @escaping (_ reading: DeliveryVerifier.FocusedDeliveryReading) -> Void,
            finish: @escaping (_ outcome: PermissionCoordinator.InjectOutcome) -> Void
        ) {
            self.canContinue = canContinue
            self.operationIsCurrent = operationIsCurrent
            self.readDeferredDelivery = readDeferredDelivery
            self.positionCursor = positionCursor
            self.postTrailingKeys = postTrailingKeys
            self.recordDeferredConfirmation = recordDeferredConfirmation
            self.logDeferredUnconfirmed = logDeferredUnconfirmed
            self.finish = finish
        }
    }

    /// Legacy override key (`defaults write <bundle-id> devtype.inject.actionsAfterUnverifiedPaste -bool YES|NO`).
    /// When explicitly set in `UserDefaults`, `YES` forces `.cursorAndTrailingKeys` and `NO` forces `.disabled`.
    /// When unset (the normal case), `PostPasteActionCoordinator` resolves `PostPasteActionMode` per bundle ID
    /// from `AppInjectionPolicyStore` (defaulting to `.disabled`).
    public static let actionsAfterUnverifiedPasteDefaultsKey = "devtype.inject.actionsAfterUnverifiedPaste"

    private let timing: InjectTimingStore
    private let policyStore: AppInjectionPolicyStore
    private let schedule: DelayedScheduler
    private let legacyActionsAfterUnverifiedPasteOverride: () -> Bool?

    public init(
        timing: InjectTimingStore = .shared,
        policyStore: AppInjectionPolicyStore = .shared,
        schedule: @escaping DelayedScheduler = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        },
        legacyActionsAfterUnverifiedPasteOverride: @escaping () -> Bool? = {
            UserDefaults.standard.object(forKey: PostPasteActionCoordinator.actionsAfterUnverifiedPasteDefaultsKey) != nil
                ? UserDefaults.standard.bool(forKey: PostPasteActionCoordinator.actionsAfterUnverifiedPasteDefaultsKey)
                : nil
        }
    ) {
        self.timing = timing
        self.policyStore = policyStore
        self.schedule = schedule
        self.legacyActionsAfterUnverifiedPasteOverride = legacyActionsAfterUnverifiedPasteOverride
    }

    /// Convenience initializer for callers supplying an explicit legacy boolean override.
    public convenience init(
        timing: InjectTimingStore = .shared,
        policyStore: AppInjectionPolicyStore = .shared,
        schedule: @escaping DelayedScheduler = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        },
        allowsActionsAfterUnverifiedPaste: @escaping () -> Bool
    ) {
        self.init(
            timing: timing,
            policyStore: policyStore,
            schedule: schedule,
            legacyActionsAfterUnverifiedPasteOverride: { allowsActionsAfterUnverifiedPaste() }
        )
    }

    /// Resolves the effective `PostPasteActionMode` for an `.axUnreadable` paste.
    public func effectivePostPasteActionMode(
        for bundleID: String?,
        windowTitle: String? = nil,
        browserURL: String? = nil
    ) -> PostPasteActionMode {
        if let legacyOverride = legacyActionsAfterUnverifiedPasteOverride() {
            return legacyOverride ? .cursorAndTrailingKeys : .disabled
        }
        return policyStore.resolvedPolicy(
            for: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        ).postPasteActions
    }

    /// Coordinates post-paste cursor placement, trailing key dispatch, and deferred AX
    /// re-verification for a posted clipboard paste (`.delivered` or `.unavailable`).
    public func handlePostedPaste(
        report: PasteboardBroker.PasteDeliveryReport,
        request: ActionRequest,
        hooks: Hooks
    ) {
        // A readable miss cannot prove an already-posted asynchronous paste will never arrive;
        // normalize legacy `.failed` to `.unavailable` with `.axReadableMiss`.
        let effectiveResult: PasteboardBroker.PasteDeliveryResult = report.result == .failed ? .unavailable : report.result
        let effectiveReason: PasteboardBroker.UnverifiedPasteReason = report.unverifiedReason
            ?? (report.result == .failed ? .axReadableMiss : .axUnreadable)

        switch effectiveResult {
        case .delivered:
            dispatchActions(request: request, hooks: hooks) {
                hooks.finish(.succeeded)
            }

        case .unavailable:
            guard request.hasDeferredActions else {
                hooks.finish(.postedUnverified)
                scheduleObservationReverify(
                    operationIsCurrent: hooks.operationIsCurrent,
                    readDeferredDelivery: hooks.readDeferredDelivery,
                    recordDeferredConfirmation: hooks.recordDeferredConfirmation,
                    logDeferredUnconfirmed: hooks.logDeferredUnconfirmed
                )
                return
            }

            switch effectiveReason {
            case .axUnreadable:
                let mode = effectivePostPasteActionMode(
                    for: request.bundleID,
                    windowTitle: request.sourceContext.windowTitle,
                    browserURL: request.sourceContext.browserURL
                )
                switch mode {
                case .disabled:
                    hooks.finish(.postedUnverified)
                    scheduleObservationReverify(
                        operationIsCurrent: hooks.operationIsCurrent,
                        readDeferredDelivery: hooks.readDeferredDelivery,
                        recordDeferredConfirmation: hooks.recordDeferredConfirmation,
                        logDeferredUnconfirmed: hooks.logDeferredUnconfirmed
                    )
                case .cursorOnly:
                    guard request.needsCursorPlacement else {
                        hooks.finish(.postedUnverified)
                        scheduleObservationReverify(
                            operationIsCurrent: hooks.operationIsCurrent,
                            readDeferredDelivery: hooks.readDeferredDelivery,
                            recordDeferredConfirmation: hooks.recordDeferredConfirmation,
                            logDeferredUnconfirmed: hooks.logDeferredUnconfirmed
                        )
                        return
                    }
                    handleAXUnreadableActions(request: request, hooks: hooks, includeTrailingKeys: false)
                case .cursorAndTrailingKeys:
                    handleAXUnreadableActions(request: request, hooks: hooks, includeTrailingKeys: true)
                }
            case .axReadableMiss:
                handleAXReadableMissActions(request: request, hooks: hooks)
            }

        case .notPosted, .failed:
            hooks.finish(.failedSilent)
        }
    }

    /// Schedules observation-only deferred AX re-verification (writes nothing, posts no keys).
    /// Used both for abandoned pastes and after unverified pastes that have no held actions.
    public func scheduleObservationReverify(
        operationIsCurrent: @escaping () -> Bool,
        readDeferredDelivery: @escaping () -> DeliveryVerifier.FocusedDeliveryReading,
        recordDeferredConfirmation: @escaping (_ reading: DeliveryVerifier.FocusedDeliveryReading) -> Void,
        logDeferredUnconfirmed: @escaping (_ reading: DeliveryVerifier.FocusedDeliveryReading) -> Void
    ) {
        schedule(InjectTiming.pasteReverifyDelay) {
            guard operationIsCurrent() else { return }
            let reading = readDeferredDelivery()
            switch reading.verification {
            case .delivered:
                recordDeferredConfirmation(reading)
            case .failed, .unavailable:
                logDeferredUnconfirmed(reading)
            }
        }
    }

    /// Multi-segment expansions: may the inline `%key:` macro that follows a text segment whose
    /// delivery could not be confirmed (a Unicode post, or a paste AX could not read back) still
    /// be pressed?
    ///
    /// Decoupled from the global `.disabled` `postPasteActions` default (which remains the gate for
    /// single-segment trailing keys): explicit multi-segment key macros proceed after the host-aware
    /// settle delay and a fresh `canContinue` check when the prior text segment was `.axUnreadable`
    /// (including `.unicode` posts). When an AX-readable host reports a delivery miss
    /// (`.axReadableMiss`), this still stops immediately without pressing the key.
    public func continueAfterUnverifiedSegment(
        bundleID: String?,
        unverifiedReason: PasteboardBroker.UnverifiedPasteReason = .axUnreadable,
        canContinue: @escaping () -> Bool,
        proceed: @escaping () -> Void,
        stop: @escaping () -> Void
    ) {
        guard unverifiedReason == .axUnreadable else {
            stop()
            return
        }
        schedule(timing.postPasteSettleDelay(bundleID: bundleID)) {
            guard canContinue() else {
                stop()
                return
            }
            proceed()
        }
    }

    // MARK: - Private state machine branches

    /// AX-unreadable host (Chrome, Electron, terminals): wait the host-aware settle interval,
    /// re-verify `canContinue`, dispatch cursor placement (and trailing keys when permitted), then finish.
    private func handleAXUnreadableActions(
        request: ActionRequest,
        hooks: Hooks,
        includeTrailingKeys: Bool
    ) {
        let settleDelay = timing.postPasteSettleDelay(bundleID: request.bundleID)
        schedule(settleDelay) {
            guard hooks.canContinue() else {
                // Focus switched, user typed, Secure Input activated, or operation cancelled.
                // Never post synthetic arrows or trailing keys after the guard fails.
                hooks.finish(.postedUnverified)
                return
            }
            self.dispatchActions(request: request, hooks: hooks, includeTrailingKeys: includeTrailingKeys) {
                hooks.finish(.postedUnverified)
                self.scheduleObservationReverify(
                    operationIsCurrent: hooks.operationIsCurrent,
                    readDeferredDelivery: hooks.readDeferredDelivery,
                    recordDeferredConfirmation: hooks.recordDeferredConfirmation,
                    logDeferredUnconfirmed: hooks.logDeferredUnconfirmed
                )
            }
        }
    }

    /// AX-readable miss: hold cursor placement and trailing keys until deferred re-verification
    /// runs, executing them only if late AX verification confirms delivery while `canContinue` holds.
    private func handleAXReadableMissActions(request: ActionRequest, hooks: Hooks) {
        schedule(InjectTiming.pasteReverifyDelay) {
            guard hooks.operationIsCurrent() else {
                hooks.finish(.postedUnverified)
                return
            }
            let reading = hooks.readDeferredDelivery()
            switch reading.verification {
            case .delivered:
                hooks.recordDeferredConfirmation(reading)
                guard hooks.canContinue() else {
                    hooks.finish(.postedUnverified)
                    return
                }
                self.dispatchActions(request: request, hooks: hooks) {
                    hooks.finish(.succeeded)
                }
            case .failed, .unavailable:
                hooks.logDeferredUnconfirmed(reading)
                hooks.finish(.postedUnverified)
            }
        }
    }

    private func dispatchActions(
        request: ActionRequest,
        hooks: Hooks,
        includeTrailingKeys: Bool = true,
        completion: @escaping () -> Void
    ) {
        guard hooks.canContinue() else {
            completion()
            return
        }
        hooks.positionCursor(hooks.canContinue) {
            if includeTrailingKeys, !request.trailingKeys.isEmpty, hooks.canContinue() {
                hooks.postTrailingKeys(request.trailingKeys, hooks.canContinue)
            }
            completion()
        }
    }
}
