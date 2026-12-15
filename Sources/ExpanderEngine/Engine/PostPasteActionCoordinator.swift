import Foundation

/// Single owner of post-paste cursor placement, trailing key dispatch, and deferred AX
/// re-verification after a clipboard paste completes.
///
/// Unifies what used to be split between `TextInjectionPipeline.finishPasteDelivery` and
/// `TextInjectionPipeline.scheduleDeferredPasteReverify`:
/// - Confirmed `.delivered` pastes dispatch cursor placement and trailing keys immediately.
/// - AX-unreadable `.unavailable` pastes (Chrome, Electron, terminals) post nothing after the
///   paste unless `actionsAfterUnverifiedPasteDefaultsKey` is on. With it on, they wait a
///   host-aware settle interval from `InjectTimingStore`, re-verify `canContinue`, and then
///   dispatch cursor placement and trailing keys.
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

        public init(
            bundleID: String?,
            cursorOffset: Int?,
            totalUTF16Length: Int,
            trailingKeys: [String]
        ) {
            self.bundleID = bundleID
            self.cursorOffset = cursorOffset
            self.totalUTF16Length = totalUTF16Length
            self.trailingKeys = trailingKeys
        }

        /// True when the expansion requested either a mid-text caret move or trailing key macros.
        public var hasDeferredActions: Bool {
            let needsCursor: Bool
            if let offset = cursorOffset, offset >= 0, offset < totalUTF16Length {
                needsCursor = true
            } else {
                needsCursor = false
            }
            return needsCursor || !trailingKeys.isEmpty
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

    /// Opt-in (hidden, default off) for moving the caret and pressing trailing keys after a paste
    /// whose delivery Accessibility cannot read. Without proof the text landed, a trailing
    /// `%key:enter%` or `%key:tab%` can submit or leave a field that never received the snippet,
    /// so the default keeps the behaviour every earlier build had: the paste is reported
    /// unverified and no synthetic keys follow it. Set with
    /// `defaults write <bundle-id> devtype.inject.actionsAfterUnverifiedPaste -bool YES`.
    public static let actionsAfterUnverifiedPasteDefaultsKey = "devtype.inject.actionsAfterUnverifiedPaste"

    private let timing: InjectTimingStore
    private let schedule: DelayedScheduler
    private let allowsActionsAfterUnverifiedPaste: () -> Bool

    public init(
        timing: InjectTimingStore = .shared,
        schedule: @escaping DelayedScheduler = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        },
        allowsActionsAfterUnverifiedPaste: @escaping () -> Bool = {
            UserDefaults.standard.bool(forKey: PostPasteActionCoordinator.actionsAfterUnverifiedPasteDefaultsKey)
        }
    ) {
        self.timing = timing
        self.schedule = schedule
        self.allowsActionsAfterUnverifiedPaste = allowsActionsAfterUnverifiedPaste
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
                guard allowsActionsAfterUnverifiedPaste() else {
                    // No evidence the paste landed and no opt-in: post nothing after it.
                    hooks.finish(.postedUnverified)
                    scheduleObservationReverify(
                        operationIsCurrent: hooks.operationIsCurrent,
                        readDeferredDelivery: hooks.readDeferredDelivery,
                        recordDeferredConfirmation: hooks.recordDeferredConfirmation,
                        logDeferredUnconfirmed: hooks.logDeferredUnconfirmed
                    )
                    return
                }
                handleAXUnreadableActions(request: request, hooks: hooks)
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

    // MARK: - Private state machine branches

    /// AX-unreadable host (Chrome, Electron, terminals): wait the host-aware settle interval,
    /// re-verify `canContinue`, dispatch cursor placement + trailing keys, then finish.
    private func handleAXUnreadableActions(request: ActionRequest, hooks: Hooks) {
        let settleDelay = timing.postPasteSettleDelay(bundleID: request.bundleID)
        schedule(settleDelay) {
            guard hooks.canContinue() else {
                // Focus switched, user typed, Secure Input activated, or operation cancelled.
                // Never post synthetic arrows or trailing keys after the guard fails.
                hooks.finish(.postedUnverified)
                return
            }
            self.dispatchActions(request: request, hooks: hooks) {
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
        completion: @escaping () -> Void
    ) {
        guard hooks.canContinue() else {
            completion()
            return
        }
        hooks.positionCursor(hooks.canContinue) {
            if !request.trailingKeys.isEmpty, hooks.canContinue() {
                hooks.postTrailingKeys(request.trailingKeys, hooks.canContinue)
            }
            completion()
        }
    }
}
