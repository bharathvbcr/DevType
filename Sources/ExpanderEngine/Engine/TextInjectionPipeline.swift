import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// The policy coordinator for text injection.
///
/// §8.1: the mechanics live in five collaborators this type owns — `HIDKeyPoster` (every CGEvent),
/// `PasteboardBroker` (the clipboard snapshot/restore invariant), `AXTextWriter` (the only code
/// touching `kAXSelectedText*`), `DeliveryVerifier` (did it land?) and `EraseExecutor` (what gets
/// deleted, and proving that is safe). What is left here is the decision-making: which path to
/// take, when to refuse, and what to tell the user afterwards.
///
/// The safety contract, unchanged:
/// * fail closed when AX is unavailable,
/// * refuse inside secure text fields, during IME composition, and in muted apps,
/// * the trigger key is swallowed only after a sync-safe planner allow; an asynchronous refuse
///   reinjects it unless input/focus changes made replay unsafe.
public final class TextInjectionPipeline {
    public static let shared = TextInjectionPipeline()

    /// Terminal result delivered to an inject caller after the pipeline has restored or retained
    /// the pasteboard. Callers must use this result for side effects; completion is not a synonym
    /// for success because refusals and delivery failures also need to release their state.
    public typealias InjectionCompletion = (PermissionCoordinator.InjectOutcome) -> Void

    /// §3.1: what the last delivered expansion did, so the user can take it back.
    ///
    /// Every competing expander reverts to the trigger when you press backspace right after an
    /// expansion. All the machinery for it already existed — `ErasePlan` knows the trigger text and
    /// both unit counts, and `restoreTriggerAfterFailedPaste` is a working "put the trigger back"
    /// implementation — it simply was not reachable by the user.
    public struct LastExpansion {
        /// The erase that made room for the expansion (i.e. the trigger side).
        public let erasePlan: ErasePlan
        /// Exactly what was injected. Undo erases this.
        public let injectedText: String
        /// What the user typed, restored by undo. This is the erased text plus the swallowed key,
        /// because the swallowed key never reached the field but the user did type it.
        public let triggerText: String
        public let bundleID: String?
        public let timestamp: Date
        /// UTF-16 offset within `injectedText` where cursor placement actually parked the caret,
        /// or `nil` when the caret sits at the end of `injectedText`.
        public let cursorOffset: Int?
        /// True when the expansion pasted an image attachment instead of text.
        public let isImageExpansion: Bool

        public init(
            erasePlan: ErasePlan,
            injectedText: String,
            triggerText: String,
            bundleID: String?,
            timestamp: Date = Date(),
            cursorOffset: Int? = nil,
            isImageExpansion: Bool = false
        ) {
            self.erasePlan = erasePlan
            self.injectedText = injectedText
            self.triggerText = triggerText
            self.bundleID = bundleID
            self.timestamp = timestamp
            self.cursorOffset = cursorOffset
            self.isImageExpansion = isImageExpansion
        }

        /// UTF-16 distance from the parked mid-text caret to the end of `injectedText`, or `0`
        /// when the caret sits at the end (or for image expansions).
        var utf16AfterCursor: Int {
            guard !isImageExpansion, let offset = cursorOffset else { return 0 }
            let total = injectedText.utf16.count
            guard offset >= 0, offset < total else { return 0 }
            return total - offset
        }

        public func isFresh(
            now: Date = Date(),
            window: TimeInterval = InjectTiming.effectiveUndoWindow
        ) -> Bool {
            let age = now.timeIntervalSince(timestamp)
            return window.isFinite && window > 0 && age >= 0
                && age <= min(window, InjectTiming.undoWindowCeiling)
        }
    }

    // MARK: - Collaborators

    /// Serializes inject + pasteboard restore so back-to-back expands cannot contaminate clipboard.
    private let injectQueue = DispatchQueue(label: "com.devtype.inject", qos: .userInteractive)
    private let planner = InjectionPlanner()

    private let hid: HIDKeyPoster
    private let ax: AXTextWriter
    private let verifier: DeliveryVerifier
    private let clipboard: PasteboardBroker
    /// Whether this app's AX mirror may be believed when it says a replace did not land
    /// (`AXWriteCapabilityStore.mayTrustDeliveryMirror`). A seam so a test's verdict is its own,
    /// not whatever this Mac learned about the test host's bundle.
    private let deliveryTrust: (_ bundleID: String?, _ role: String?) -> Bool
    /// What this machine says about trust, Secure Input, the frontmost app and the focused element.
    private let environment: Environment
    private let eraser: EraseExecutor
    private let timing: InjectTimingStore
    private let postPasteCoordinator: PostPasteActionCoordinator
    private let telemetry: InjectTelemetryLog
    private let policyStore: AppInjectionPolicyStore
    private let imageStore: ImageAttachmentStore
    private let richTextStore: RichTextDocumentStore

    /// §2.4 + §3.1: the undo record, the input revision and the current operation. One owner,
    /// one lock — the pipeline holds none of that state itself.
    private let ledger: ExpansionLedger

    public static let expansionUndoEnabledDefaultsKey = "DevTypeExpansionUndoEnabled"

    /// Enabled by default for existing installations. Disabling consumes every outstanding
    /// record and invalidates queued undo, including when the switch is re-enabled immediately.
    public var expansionUndoEnabled: Bool {
        get { ledger.undoEnabled }
        set { ledger.undoEnabled = newValue }
    }

    struct UndoAttempt {
        let record: LastExpansion
        let target: PasteboardBroker.PasteTarget
        let inputEvents: Int
        let inputRevision: UInt64
        let generation: UInt64
    }

    private enum InjectionPurpose {
        case expansion
        case undo(UndoAttempt)

        func deliveryPath(_ path: String) -> String {
            guard case .undo = self else { return path }
            switch path {
            case "axRange", "axOnlyRange": return "undoAXRange"
            case "axDirect": return "undoAXDirect"
            default: return "undoPaste"
            }
        }

        var eraseIntent: EraseExecutor.Intent {
            switch self {
            case .expansion: return .expansion
            case .undo(let attempt): return .undo(inputEventsSinceExpansion: attempt.inputEvents)
            }
        }

        /// A new expansion replaces the undo point; an undo's own inject must not consume the
        /// record it is undoing.
        var consumesUndo: Bool {
            if case .expansion = self { return true }
            return false
        }
    }

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(
            defaults: defaults,
            selectionConfirmer: SelectionReplacementGuard.Confirmer(),
            keepRefusedReplacement: { PasteboardBroker.shared.writeUserClipboardString($0) }
        )
    }

    /// Tests supply the selection confirmer (so a lost selection can be scripted without a live
    /// field), where a refused replace's payload goes (so a test never writes the real clipboard),
    /// and the broker and verifier that paste and then read the field back (so a ⌘V and its
    /// aftermath run against a private pasteboard and a scripted field, not the user's).
    init(
        defaults: UserDefaults,
        selectionConfirmer: SelectionReplacementGuard.Confirmer,
        keepRefusedReplacement: @escaping (String) -> Bool,
        focusQuery: @escaping (@escaping (AXContextChecker.FocusQueryResult) -> Void) -> Void = {
            AXContextChecker.shared.queryFocusedElement(completion: $0)
        },
        clipboard: PasteboardBroker = .shared,
        verifier: DeliveryVerifier = .shared,
        deliveryTrust: @escaping (_ bundleID: String?, _ role: String?) -> Bool = {
            AXWriteCapabilityStore.shared.mayTrustDeliveryMirror(bundleID: $0, role: $1)
        },
        environment: Environment = .live,
        hid: HIDKeyPoster = .shared,
        ax: AXTextWriter = .shared,
        eraser: EraseExecutor = .shared,
        telemetry: InjectTelemetryLog = .shared,
        policyStore: AppInjectionPolicyStore = .shared,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        timing: InjectTimingStore = .shared
    ) {
        self.focusQuery = focusQuery
        self.deliveryTrust = deliveryTrust
        self.environment = environment
        ledger = ExpansionLedger(defaults: defaults)
        self.hid = hid
        self.ax = ax
        self.verifier = verifier
        self.clipboard = clipboard
        self.eraser = eraser
        self.timing = timing
        postPasteCoordinator = PostPasteActionCoordinator(timing: timing, policyStore: policyStore)
        self.telemetry = telemetry
        self.policyStore = policyStore
        self.imageStore = imageStore
        self.richTextStore = richTextStore
        self.selectionConfirmer = selectionConfirmer
        self.keepRefusedReplacement = keepRefusedReplacement
    }

    /// Localization key (Permissions.strings) of the hint shown when secure clipboard paste cannot
    /// confirm delivery under Secure Input — the concealed payload stays on the pasteboard for a
    /// manual ⌘V.
    public static let secureClipboardManualPasteHintKey = "inject.secureClipboardManualPaste"

    /// Optional UI hook when secure clipboard paste leaves the payload for manual ⌘V.
    public var onSecureClipboardManualPasteHint: (() -> Void)?

    /// Localization keys (Permissions.strings) of the toast shown when a replace is refused
    /// because its selection was gone: with the result copied to the clipboard, and without.
    public static let selectionReplaceRefusedHintKey = "inject.selectionReplaceRefused"
    public static let selectionReplaceRefusedNoCopyHintKey = "inject.selectionReplaceRefusedNoCopy"

    /// Optional UI hook when a replace was refused rather than pasted beside the original.
    /// `copied` says whether the payload made it onto the clipboard.
    public var onSelectionReplaceRefused: ((_ copied: Bool) -> Void)?

    /// Localization keys (Permissions.strings) of the toast shown when a replace's ⌘V went out but
    /// the result may not be in the field — read back unchanged, or never posted: with the result
    /// kept on the clipboard, and without.
    public static let replaceNotLandedHintKey = "inject.replaceNotLanded"
    public static let replaceNotLandedNoCopyHintKey = "inject.replaceNotLandedNoCopy"

    /// Optional UI hook for the above. Separate from `onSelectionReplaceRefused` because the
    /// sentence differs: that one says the selection changed, which here is not what was seen.
    public var onReplaceNotLanded: ((_ copied: Bool) -> Void)?

    /// Optional UI hook invoked asynchronously on the main queue when a Backspace expansion undo
    /// completes (`true`) or is refused/fails (`false`).
    public var onUndoCompleted: ((Bool) -> Void)?

    private let selectionConfirmer: SelectionReplacementGuard.Confirmer
    /// Resolves the focused element asynchronously. The live query in production; a test scripts
    /// it to see what the entry gate is shown after a confirm that waited.
    private let focusQuery: (@escaping (AXContextChecker.FocusQueryResult) -> Void) -> Void
    /// Where a refused replace's already-generated payload is kept. Returns whether it was kept.
    private let keepRefusedReplacement: (String) -> Bool

    /// How a delimiter that triggered an expansion should be handled after the expansion text is
    /// prepared. Pure so unit tests can verify every branch without a live event tap or field.
    public enum KeptDelimiterAction: Equatable, Sendable {
        /// Do not re-insert the delimiter (`.immediate`, `.abandonDelimiter`, or empty terminator).
        case none
        /// Append the printable delimiter directly to the expansion text so delivery and single-step
        /// undo remain atomic.
        case appendText(String)
        /// Replay the swallowed delimiter key after delivery (used for Return, Tab, or when a
        /// mid-text `{{cursor}}` offset repositions the caret before the end of the text).
        case replaySwallowedKey

        public static func plan(
            mode: ExpansionDelimiterMode,
            terminator: String,
            swallowed: SwallowedKey,
            cursorOffset: Int?,
            totalUTF16Length: Int
        ) -> KeptDelimiterAction {
            guard mode == .keepDelimiter, !terminator.isEmpty else {
                return .none
            }
            let isControlTerminator = terminator.contains("\n")
                || terminator.contains("\r")
                || terminator.contains("\t")
            let hasMidTextCursor = cursorOffset.map { $0 < totalUTF16Length } ?? false
            if !isControlTerminator && !hasMidTextCursor {
                return .appendText(terminator)
            }
            if swallowed.hasPayload {
                return .replaySwallowedKey
            }
            return isControlTerminator ? .none : .appendText(terminator)
        }
    }

    // MARK: - Entry points

    /// Async inject on a dedicated queue. Calls `completion` with the terminal outcome only after
    /// clipboard restore settles (or immediately when no pasteboard path was used). Never blocks
    /// the event-tap run loop.
    /// Result returned by a deferred macro render closure executed inside `injectOnMain` after
    /// `BoardHoldOff.untilFree` completes.
    public enum DeferredMacroRenderOutcome {
        case ready(DeferredMacroPayload)
        case refuse(reason: String, path: String)
    }

    /// Rendered payload produced by a deferred macro render closure after `BoardHoldOff.untilFree`.
    public struct DeferredMacroPayload {
        public let text: String
        public let cursorOffset: Int?
        public let literalRanges: [NSRange]
        public let segments: [ExpansionSegment]?
        public let trailingKeys: [String]
        public let clipboardText: String
        public let renderContext: MacroRenderContext?
        public let plan: InjectionPlan?
        public let replayKeptDelimiter: Bool

        public init(
            text: String,
            cursorOffset: Int? = nil,
            literalRanges: [NSRange] = [],
            segments: [ExpansionSegment]? = nil,
            trailingKeys: [String] = [],
            clipboardText: String,
            renderContext: MacroRenderContext? = nil,
            plan: InjectionPlan? = nil,
            replayKeptDelimiter: Bool = false
        ) {
            self.text = text
            self.cursorOffset = cursorOffset
            self.literalRanges = literalRanges
            self.segments = segments
            self.trailingKeys = trailingKeys
            self.clipboardText = clipboardText
            self.renderContext = renderContext
            self.plan = plan
            self.replayKeptDelimiter = replayKeptDelimiter
        }
    }

    /// Remaining seconds until `PasteboardBroker`'s active paste lease expires, or `0` when free.
    public func publicationGateRemaining() -> TimeInterval {
        clipboard.publicationGateRemaining()
    }

    // MARK: - Type-ahead delivery budget

    /// Computes the expected erase settle duration for `backspaceCount` deletes with optional
    /// per-backspace pacing (`backspaceDelayMs`).
    public static func expectedEraseSettleBudget(
        backspaceCount: Int,
        backspaceDelayMs: Int = 0
    ) -> TimeInterval {
        guard backspaceCount > 0 else { return 0 }
        let clampedMs = InjectTiming.clampedBackspaceDelayMs(backspaceDelayMs)
        let perKey = max(InjectTiming.backspacePerKeyDelay, Double(clampedMs) / 1_000.0)
        return Double(backspaceCount) * perKey + InjectTiming.backspaceTrailingDelay
    }

    /// Computes the expected HID cursor-arrow wait for `arrowCount` left-arrow presses.
    public static func expectedCursorArrowBudget(arrowCount: Int) -> TimeInterval {
        guard InjectTiming.allowsCursorArrows(count: arrowCount) else { return 0 }
        return InjectTiming.preArrowSettleDelay
            + Double(arrowCount) * InjectTiming.arrowPerKeyDelay
            + InjectTiming.arrowTrailingDelay
    }

    /// Computes the expected delivery duration for a committed paste or paced keystroke delivery.
    ///
    /// Sums erase settle, `prePasteSettleDelay`, `2 * cmdVModifierGap`, the resolved `holdTimeout`
    /// (plus one `pasteDeliverySettleDelay` poll margin), `postPasteSettleDelay`, and any paced
    /// keystroke or cursor-arrow wait. Used to extend `TypeAheadBuffer.deadline` up to
    /// `TypeAheadBuffer.maxExtendedHoldWindow` so normal paste holds do not surrender prematurely.
    public static func expectedPasteDeliveryBudget(
        backspaceCount: Int,
        backspaceDelayMs: Int = 0,
        holdTimeout: TimeInterval = InjectTiming.pasteDeliveryHoldTimeout,
        postPasteSettleDelay: TimeInterval = 0,
        cursorArrowCount: Int = 0,
        pacedKeystrokeCount: Int = 0,
        keystrokeDelayMs: Int = 0
    ) -> TimeInterval {
        let erase = expectedEraseSettleBudget(
            backspaceCount: backspaceCount,
            backspaceDelayMs: backspaceDelayMs
        )
        let safeHold = holdTimeout.isFinite ? max(0, holdTimeout) : InjectTiming.pasteDeliveryHoldTimeout
        let safePostPaste = postPasteSettleDelay.isFinite ? max(0, postPasteSettleDelay) : 0
        let paste = InjectTiming.prePasteSettleDelay
            + 2 * InjectTiming.cmdVModifierGap
            + safeHold
            + InjectTiming.pasteDeliverySettleDelay
            + safePostPaste
        let clampedKeyMs = InjectTiming.clampedKeystrokeDelayMs(keystrokeDelayMs)
        let paced = pacedKeystrokeCount > 0 && clampedKeyMs > 0
            ? Double(pacedKeystrokeCount) * Double(clampedKeyMs) / 1_000.0
            : 0
        let arrows = expectedCursorArrowBudget(arrowCount: cursorArrowCount)
        return erase + max(paste, paced) + arrows
    }

    ///
    /// §8.2: `swallowed` is the one description of the key the event tap ate on this inject's
    /// behalf; the four-parameter legacy list it replaced is gone.
    public func inject(
        snippet: SnippetModel,
        triggerLength: Int,
        swallowed: SwallowedKey,
        clipboardOverride: String? = nil,
        lastEventCharacterCount: Int = 1,
        plan: InjectionPlan? = nil,
        terminator: String = "",
        eraseCountOverride: Int? = nil,
        erasePlan: ErasePlan? = nil,
        preResolvedText: String? = nil,
        preResolvedCursorOffset: Int? = nil,
        preResolvedLiteralRanges: [NSRange] = [],
        preResolvedSegments: [ExpansionSegment]? = nil,
        trailingKeys: [String] = [],
        snippetLookup: ((String) -> String?)? = nil,
        richSnippetLookup: ((String) -> NSAttributedString?)? = nil,
        fillValues: [Int: String] = [:],
        renderContext: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:],
        secureClipboardPaste: Bool = false,
        eraseCaretVouched: Bool = true,
        shouldContinue: @escaping @Sendable () -> Bool = { true },
        /// §2.2: where the target identity comes from. A typed expansion hands over the element its
        /// expand gate already resolved; explicit inserts resolve it here.
        targetFocus: FocusedElementSource = .live,
        /// Set when this delivery must *replace* a selection read earlier rather than insert at
        /// the caret. The selection is confirmed (or put back) on the live field before anything
        /// is posted, and the delivery is refused rather than pasted beside the original.
        replacingSelection: SelectionReplacement? = nil,
        /// When true, the expansion succeeded under `.keepDelimiter` with a control delimiter
        /// (Return/Tab) or mid-text cursor offset, so `swallowed` must be replayed after delivery.
        replayKeptDelimiter: Bool = false,
        /// Stage-latency recorder for a typed expansion (`EventTapEngine+Expansion`); `nil`
        /// for every other caller.
        trace: ExpansionTraceRecorder? = nil,
        /// Optional deferred macro render closure run on main inside `injectOnMain` after
        /// `BoardHoldOff.untilFree` completes. Receives `""` when the hold-off was waived so
        /// DevType never reads its own in-flight paste payload.
        deferredMacroRender: ((_ clipboardText: String) -> DeferredMacroRenderOutcome)? = nil,
        /// Optional clipboard reader used when `deferredMacroRender` runs after a non-waived
        /// `BoardHoldOff`; defaults to `environment.readClipboardString`.
        deferredClipboardReader: (() -> String?)? = nil,
        /// Optional hook invoked once the delivery plan commits with the expected delivery budget
        /// in seconds, allowing `EventTapEngine` to extend its active type-ahead hold deadline.
        onDeliveryBudgetCommitted: ((TimeInterval) -> Void)? = nil,
        /// Cached active window title for context-aware delivery policy resolution.
        windowTitle: String? = nil,
        /// Cached active browser tab URL for context-aware delivery policy resolution.
        browserURL: String? = nil,
        completion: InjectionCompletion? = nil
    ) {
        enqueueInjection(
            snippet: snippet, triggerLength: triggerLength, swallowed: swallowed,
            clipboardOverride: clipboardOverride, lastEventCharacterCount: lastEventCharacterCount,
            plan: plan, terminator: terminator, eraseCountOverride: eraseCountOverride,
            erasePlan: erasePlan, preResolvedText: preResolvedText,
            preResolvedCursorOffset: preResolvedCursorOffset,
            preResolvedLiteralRanges: preResolvedLiteralRanges,
            preResolvedSegments: preResolvedSegments, trailingKeys: trailingKeys,
            snippetLookup: snippetLookup, richSnippetLookup: richSnippetLookup,
            fillValues: fillValues, renderContext: renderContext,
            caseShape: caseShape, captures: captures, secureClipboardPaste: secureClipboardPaste,
            eraseCaretVouched: eraseCaretVouched, shouldContinue: shouldContinue, targetFocus: targetFocus,
            replacingSelection: replacingSelection,
            replayKeptDelimiter: replayKeptDelimiter,
            trace: trace,
            deferredMacroRender: deferredMacroRender,
            deferredClipboardReader: deferredClipboardReader,
            onDeliveryBudgetCommitted: onDeliveryBudgetCommitted,
            windowTitle: windowTitle,
            browserURL: browserURL,
            completion: completion
        )
    }

    /// Builds a rich-text lookup closure backed by this pipeline's `RichTextDocumentStore`
    /// for resolving nested RTFD `%snippet:` and `{{snippet:...}}` references.
    public func richSnippetLookup(using resolver: NestedSnippetResolver) -> (String) -> NSAttributedString? {
        resolver.richLookup(using: richTextStore)
    }

    private func enqueueInjection(
        snippet: SnippetModel,
        triggerLength: Int,
        swallowed: SwallowedKey,
        clipboardOverride: String? = nil,
        lastEventCharacterCount: Int = 1,
        plan: InjectionPlan? = nil,
        terminator: String = "",
        eraseCountOverride: Int? = nil,
        erasePlan: ErasePlan? = nil,
        preResolvedText: String? = nil,
        preResolvedCursorOffset: Int? = nil,
        preResolvedLiteralRanges: [NSRange] = [],
        preResolvedSegments: [ExpansionSegment]? = nil,
        trailingKeys: [String] = [],
        snippetLookup: ((String) -> String?)? = nil,
        richSnippetLookup: ((String) -> NSAttributedString?)? = nil,
        fillValues: [Int: String] = [:],
        renderContext: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:],
        secureClipboardPaste: Bool = false,
        eraseCaretVouched: Bool = true,
        shouldContinue: @escaping @Sendable () -> Bool = { true },
        targetFocus: FocusedElementSource = .live,
        purpose: InjectionPurpose = .expansion,
        replacingSelection: SelectionReplacement? = nil,
        replayKeptDelimiter: Bool = false,
        trace: ExpansionTraceRecorder? = nil,
        deferredMacroRender: ((_ clipboardText: String) -> DeferredMacroRenderOutcome)? = nil,
        deferredClipboardReader: (() -> String?)? = nil,
        onDeliveryBudgetCommitted: ((TimeInterval) -> Void)? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        completion: InjectionCompletion? = nil
    ) {
        let operation = InjectCompletionGuard(shouldContinue: shouldContinue)
        let revision = ledger.claim(operation, consumingUndo: purpose.consumesUndo)
        let target: PasteboardBroker.PasteTarget
        switch purpose {
        case .expansion:
            // `.live` is read through the same seam the entry gate re-reads, so the capture and
            // the comparison cannot describe two different focus sources.
            let captureFocus: FocusedElementSource
            if case .live = targetFocus {
                captureFocus = .resolved(environment.focusedElement())
            } else {
                captureFocus = targetFocus
            }
            target = PasteboardBroker.PasteTarget.capture(
                focus: captureFocus, frontmostPID: environment.frontmostApp().processIdentifier
            )
        case .undo(let attempt): target = attempt.target
        }
        injectQueue.async {
            // Prefer the fully-specified plan. Fall back to count-only planning for callers that
            // cannot supply the matched text (tests, Test Expansion Lab, physical Hangul overrides);
            // those degrade to `.unavailable` in the precondition guard rather than blocking.
            let resolvedPlan: ErasePlan
            if let erasePlan {
                resolvedPlan = erasePlan
            } else if let eraseCountOverride {
                resolvedPlan = .counted(eraseCountOverride)
            } else {
                resolvedPlan = .counted(
                    EraseExecutor.eraseCountForMatch(
                        triggerUTF16Length: triggerLength,
                        terminator: terminator,
                        swallowedFinalKey: swallowed.didSwallow,
                        lastEventCharacterCount: lastEventCharacterCount
                    )
                )
            }

            // §1.3: `injectQueue` is serial and `group.wait()` had no timeout. One inject path that
            // failed to call its completion — most plausibly the fill-in panel being closed by
            // another route — blocked this queue forever *and* left `EventTapEngine._isExpanding`
            // set, so every keystroke was passed straight through. DevType stopped expanding until
            // relaunch, silently, with no log line. Both halves are now bounded and logged.
            let group = DispatchGroup()
            let completionGuard = operation
            group.enter()

            let request = InjectRequest(
                snippet: snippet,
                erasePlan: resolvedPlan,
                clipboardOverride: clipboardOverride,
                plan: plan,
                swallowed: swallowed,
                preResolvedText: preResolvedText,
                preResolvedCursorOffset: preResolvedCursorOffset,
                preResolvedLiteralRanges: preResolvedLiteralRanges,
                preResolvedSegments: preResolvedSegments,
                trailingKeys: trailingKeys,
                snippetLookup: snippetLookup,
                richSnippetLookup: richSnippetLookup,
                fillValues: fillValues,
                renderContext: renderContext,
                caseShape: caseShape,
                captures: captures,
                secureClipboardPaste: secureClipboardPaste,
                eraseCaretVouched: eraseCaretVouched,
                operation: operation, inputRevision: revision, target: target, purpose: purpose,
                replacing: replacingSelection, replacesSelection: replacingSelection != nil,
                replayKeptDelimiter: replayKeptDelimiter,
                trace: trace,
                deferredMacroRender: deferredMacroRender,
                deferredClipboardReader: deferredClipboardReader,
                onDeliveryBudgetCommitted: onDeliveryBudgetCommitted,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
            DispatchQueue.main.async {
                self.injectOnMain(request) { outcome in
                    let invocation = completionGuard.markCompleted(outcome)
                    if invocation == 1 {
                        group.leave()
                    } else {
                        // §1.3: the other way a completion corrupts this queue — leaving a
                        // DispatchGroup twice traps, so this must be caught rather than forwarded.
                        DevTypeLog.inject.error(
                            "[Inject] §1.3 inject completion invoked \(invocation, privacy: .public)× — ignoring the duplicate (an inject path is calling completion on more than one exit)"
                        )
                    }
                    if completionGuard.didTimeOut {
                        DevTypeLog.inject.error(
                            "[Inject] §1.3 inject completed after the watchdog already fired — expansion state was force-cleared"
                        )
                    }
                }
            }

            let pacingPolicy = self.policyStore.resolvedPolicy(
                for: self.environment.frontmostApp().bundleIdentifier,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
            let expectedCharCount: Int
            if let preResolvedText {
                expectedCharCount = preResolvedText.count
            } else if let preResolvedSegments {
                expectedCharCount = preResolvedSegments.reduce(0) { total, segment in
                    switch segment {
                    case .text(let value, _): return total + value.count
                    case .key: return total
                    }
                }
            } else {
                expectedCharCount = snippet.replacementText.count
            }
            let expectedPacedDuration =
                Double(resolvedPlan.backspaceCount * pacingPolicy.backspaceDelayMs) / 1_000.0
                + Double(expectedCharCount * pacingPolicy.keystrokeDelayMs) / 1_000.0
            let completionTimeout = InjectTiming.injectCompletionTimeout(
                expectedPacedDuration: expectedPacedDuration
            )

            if group.wait(timeout: .now() + completionTimeout) == .timedOut {
                completionGuard.markTimedOut()
                DevTypeLog.inject.error(
                    "[Inject] §1.3 watchdog: inject did not complete within \(completionTimeout, privacy: .public)s — releasing the inject queue and force-clearing expansion state"
                )
                PermissionCoordinator.shared.recordInjectOutcome(
                    .failedSilent,
                    refuseContext: nil,
                    path: "watchdogTimeout"
                )
            }
            // Runs on either exit: the caller's completion is what clears `isExpanding`, so it must
            // not be conditional on the inject having finished. A missing terminal callback is
            // itself a failure, and the watchdog path remains explicit rather than looking like a
            // successful completion.
            trace?.cancel()
            completion?(completionGuard.terminalOutcome ?? .failedSilent)
        }
    }

    /// Restores a swallowed trigger key after refuse. Prefers HID post; falls back to AX insert.
    /// Call while `EventTapEngine.isExpanding` so the tap does not rematch the reinjected key.
    @discardableResult
    public func reinjectSwallowedKey(_ swallowed: SwallowedKey) -> Bool {
        guard swallowed.hasPayload else { return false }
        // A hold surrender may already have put this key back, ahead of the keys it released.
        // Posting it again here would type the terminator twice, after them.
        guard ledger.consumeTerminator(matching: swallowed) else { return false }
        return repostSettledKey(swallowed)
    }

    /// Posts `swallowed` unconditionally: the caller holds the debt for it already (the tap's
    /// hold surrender, which `ExpansionLedger.surrenderHold` handed the key to). Every other
    /// path goes through `reinjectSwallowedKey`, which refuses a key already put back.
    ///
    /// `allowAXFallback` false is for a caller on the event-tap thread: the AX insert resolves
    /// focus with a synchronous AX round trip, and the tap must never block on IPC (§1.1) — least
    /// of all when Post Events is revoked, which is exactly when the fallback would run.
    @discardableResult
    func repostSettledKey(_ swallowed: SwallowedKey, allowAXFallback: Bool = true) -> Bool {
        guard swallowed.hasPayload else { return false }

        if environment.canPostEvents() {
            if hid.postUnicodeKeyEvent(
                unicode: swallowed.unicode,
                keyCode: CGKeyCode(truncatingIfNeeded: swallowed.keyCode),
                flags: swallowed.flags
            ) {
                return true
            }
        }

        // AX-only hosts: insert the swallowed character at the caret (no Post Events). Live on
        // purpose: a refused key goes back wherever the user now is, which is what typing it would do.
        guard allowAXFallback else {
            DevTypeLog.inject.error("[TypeAhead] terminator not put back — Post Events unavailable on the tap thread")
            return false
        }
        if !swallowed.unicode.isEmpty {
            return ax.attemptAXDirectInjection(text: swallowed.unicode, focus: .live)
        }
        return false
    }

    // MARK: - §3.1 Undo

    /// The last delivered expansion, if any. Consumed when undo is claimed or invalidated.
    public var lastExpansion: LastExpansion? {
        ledger.record
    }

    public func canUndoLastExpansion(now: Date = Date()) -> Bool {
        ledger.canUndo(now: now, frontmostPID: EventTapEngine.shared.frontmostContext.processID)
    }

    /// Claims one fresh record on the tap thread; no AX or AppKit calls occur here.
    /// False leaves the original backspace untouched. Accepted work still needs live target,
    /// input, permission and cancellation checks before each mutation on the main thread.
    @discardableResult
    public func undoLastExpansion(now: Date = Date(), heldBackspace: SwallowedKey? = nil) -> Bool {
        guard let attempt = takeUndoAttempt(
            now: now, frontmostPID: EventTapEngine.shared.frontmostContext.processID
        ) else { return false }
        DispatchQueue.main.async {
            self.performUndo(attempt, heldBackspace: heldBackspace)
        }
        return true
    }

    func takeUndoAttempt(now: Date, frontmostPID: pid_t?) -> UndoAttempt? {
        ledger.takeUndoAttempt(now: now, frontmostPID: frontmostPID)
    }

    func undoAttemptIsCurrent(_ attempt: UndoAttempt) -> Bool {
        ledger.undoAttemptIsCurrent(attempt)
    }

    /// The undo target against this pipeline's focus and frontmost app — the same two reads
    /// `PasteTarget.isCurrent` makes in production, through the environment a test scripts.
    private func undoTargetIsCurrent(_ target: PasteboardBroker.PasteTarget) -> Bool {
        target.liveMismatch(
            checkRange: false,
            observeFocus: environment.focusedElement,
            currentPID: { self.environment.frontmostApp().processIdentifier }
        ) == nil
    }

    /// Caret changes also revoke an undo already dispatched to main.
    public func clearLastExpansion() {
        ledger.invalidateUndo()
    }

    public func clearLastExpansion(ifInjectedTextIs text: String) {
        ledger.invalidateUndo(ifInjectedTextIs: text)
    }

    /// §3.1: input landed in the field after the recorded expansion — a real keystroke observed by
    /// the tap, or characters a type-ahead replay posted. Cheap no-op while no record exists, so
    /// the tap's hot path can call it unconditionally.
    ///
    /// This count is what makes a *blind* undo (AX-opaque field) honest: with zero events the
    /// caret provably still sits right after `injectedText` (clicks clear the record outright),
    /// so erasing `injectedText` backwards from the caret is well-founded. With any events, the
    /// geometry is unknowable without AX and the undo must refuse instead of guessing — guessing
    /// is the "Sch`slm" corruption in hosts where no precondition read can catch it.
    public func noteInputAfterExpansion(units: Int = 1) {
        ledger.noteInputAfterExpansion(units: units)
    }

    // MARK: - §3.1d Delivery input window

    /// Opens the delivery-input window for one expansion. Called when the tap claims the inject
    /// critical section — before any key can pass through that delivery.
    ///
    /// Increments outside a delivery are discarded by the next `beginDeliveryWindow()`.
    /// During delivery, the counter guards both erases and the eventual undo record.
    public func beginDeliveryWindow() {
        ledger.beginDeliveryWindow()
    }

    /// One real, field-touching event was observed while an expansion is being delivered.
    /// See `ExpansionLedger`'s delivery count for why this must poison the record's blind-undo
    /// premise.
    public func noteDeliveryInput(units: Int = 1) {
        ledger.noteDeliveryInput(units: units)
    }

    /// The chord that just accepted an AI result, noted before the delivery it starts is claimed.
    /// See `DeliveryChord`: only its autorepeat, only while that delivery is in flight.
    public func noteAcceptChord(_ chord: DeliveryChord) {
        ledger.noteAcceptChord(chord)
    }

    /// Whether a key-repeat of `chord` is the continuation of the press that started the delivery
    /// in flight. The tap swallows such a repeat instead of passing it to the field and moving the
    /// input revision: the press that began the delivery was consumed by the panel, and a repeat
    /// that reached the field would be real input the delivery could not account for.
    func isRepeatOfDeliveryChord(_ chord: DeliveryChord) -> Bool {
        ledger.isDeliveryChord(chord)
    }

    /// Closes the window `beginDeliveryWindow` opened. Called on every path that ends the
    /// expansion (`EventTapEngine.endExpansion`).
    public func endDeliveryWindow() {
        ledger.endDeliveryWindow()
    }

    /// The tap swallowed `key` for the delivery whose window is open: it is owed back to the field
    /// exactly once — by a hold surrender (`surrenderHold`) or by whichever refusal gets there
    /// first (`reinjectSwallowedKey`), never both.
    public func oweSwallowedKey(_ key: SwallowedKey) {
        ledger.oweTerminator(key)
    }

    /// The type-ahead hold gave up on this delivery. See `ExpansionLedger.surrenderHold`.
    func surrenderHold() -> ExpansionLedger.HoldSurrender {
        ledger.surrenderHold()
    }

    /// A key reached the field mid-delivery that no unit count can describe. See
    /// `ExpansionLedger.noteUncountedDeliveryKey`.
    public func noteUncountedDeliveryKey() {
        ledger.noteUncountedDeliveryKey()
    }

    /// The gate in front of a field write that owns no claimed operation (the typed AI
    /// transform's trigger erase). `false` once the hold has surrendered.
    public func beginUnclaimedMutation() -> Bool {
        ledger.beginUnclaimedMutation()
    }

    /// Test seam: the pipeline's own `beginMutation`, for an operation claimed by
    /// `claimOperationForTesting`.
    func beginMutationForTesting(_ operation: InjectCompletionGuard, revision: UInt64) -> Bool {
        ledger.beginMutation(operation, revision: revision)
    }

    /// Invalidates queued work as well as callbacks already scheduled on main.
    public func cancelCurrentInjection() {
        ledger.cancelCurrent()
    }

    /// The operation half of `operationIsCurrent` — superseded, cancelled, timed out, the caller's
    /// own predicate, and (unless allowed) trust and Secure Input. Issues no focus query, so a
    /// caller that already holds a fresh focus reading compares the target against that instead.
    private func operationStateIsCurrent(
        _ operation: InjectCompletionGuard, revision: UInt64,
        allowSecureInput: Bool = false, observationOnly: Bool = false
    ) -> Bool {
        ledger.isCurrent(operation, revision: revision)
            && operation.allowsContinuation(observationOnly: observationOnly)
            && (allowSecureInput || (environment.isProcessTrusted()
                && !environment.secureInputActive()))
    }

    /// §2.2: a documented re-check — the target half is a live `PasteTarget.liveMismatch`.
    private func operationIsCurrent(
        _ operation: InjectCompletionGuard, revision: UInt64, target: PasteboardBroker.PasteTarget,
        allowSecureInput: Bool = false, observationOnly: Bool = false,
        checkElement: Bool = true, checkRange: Bool = false
    ) -> Bool {
        operationStateIsCurrent(operation, revision: revision, allowSecureInput: allowSecureInput,
                                observationOnly: observationOnly)
            && target.liveMismatch(
                checkRange: checkRange, checkElement: checkElement,
                observeFocus: environment.focusedElement,
                currentPID: { environment.frontmostApp().processIdentifier }
            ) == nil
    }

    private func canContinue(
        _ context: InjectContext,
        observationOnly: Bool = false,
        phase: PasteboardBroker.SelectionRangeGate = .beforeMutation,
        checkRange: Bool = false
    ) -> Bool {
        operationIsCurrent(
            context.operation, revision: context.inputRevision, target: context.target,
            observationOnly: observationOnly,
            checkElement: PasteboardBroker.verifyFocusedElement(role: context.focusedRole, phase: phase),
            checkRange: checkRange
        )
    }

    /// Pure policy: may a sequential multi-segment expansion continue after an inline key may have
    /// moved focus to another field inside the same application?
    ///
    /// Stops immediately if the user typed, pressed Escape, was cancelled/superseded, revoked Post
    /// Events permission, or switched to a different frontmost application PID or bundle. Moving
    /// focus between fields inside the same application is expected and permitted.
    static func canContinueMultiSegment(
        operationStateCurrent: Bool,
        canPostEvents: Bool,
        expectedPID: pid_t?,
        currentPID: pid_t?,
        expectedBundleID: String?,
        currentBundleID: String?
    ) -> Bool {
        guard operationStateCurrent, canPostEvents else { return false }
        if let expectedPID, currentPID != expectedPID { return false }
        if let expectedBundleID, !expectedBundleID.isEmpty, currentBundleID != expectedBundleID {
            return false
        }
        return true
    }

    /// Pure policy: whether `segments` requires the sequential multi-segment pipeline rather than
    /// the single-segment (or trailing-key-only) fast path.
    static func requiresMultiSegmentExecution(_ segments: [ExpansionSegment]) -> Bool {
        var sawKey = false
        var sawText = false
        for segment in segments {
            switch segment {
            case .key:
                sawKey = true
            case .text(let value, _):
                if sawKey { return true }
                if !value.isEmpty { sawText = true }
            }
        }
        // Key-only snippets (e.g. `%key:tab%` with no text) also run through the sequential runner.
        return sawKey && !sawText
    }

    /// The most `%key:` macros one expansion may press. A library snippet that asks for more is
    /// refused before the trigger is touched, so an imported body cannot drive an unbounded run
    /// of synthetic keys.
    static let maximumKeySegments = 32

    /// Pure policy: may the next text segment of a multi-segment expansion be delivered into the
    /// element focused after a key that can move focus (Tab, Shift-Tab, Return, Escape)?
    ///
    /// Must never deliver when Secure Input is active or the element is a secure (password) field.
    /// When an element is present, it must be an editable text element (AX says a text attribute is
    /// settable, or — when AX cannot answer — its role is a text-entry role). When no element is
    /// exposed (`elementPresent == false`), delivery is permitted only in an AX-opaque host whose
    /// frontmost process and continuation guards still pass (`allowOpaqueNilElement`).
    static func multiSegmentTextTargetAllowed(
        elementPresent: Bool,
        role: String?,
        isSecure: Bool,
        acceptsTextMutation: Bool?,
        allowOpaqueNilElement: Bool = false
    ) -> Bool {
        guard !isSecure else { return false }
        if !elementPresent {
            return allowOpaqueNilElement
        }
        if let role, AXContextChecker.secureFieldRoles.contains(role) { return false }
        switch acceptsTextMutation {
        case .some(let settable):
            return settable
        case .none:
            return AXWriteCapabilityStore.isTextEntryRole(role)
        }
    }

    /// Whether an expansion asks for more `%key:` presses than `maximumKeySegments`.
    static func exceedsKeySegmentLimit(segments: [ExpansionSegment], trailingKeys: [String]) -> Bool {
        max(segments.filter(\.isKey).count, trailingKeys.count) > maximumKeySegments
    }

    private func canContinueMultiSegment(_ context: InjectContext, allowSecureInput: Bool = false) -> Bool {
        let front = environment.frontmostApp()
        return Self.canContinueMultiSegment(
            operationStateCurrent: operationStateIsCurrent(
                context.operation,
                revision: context.inputRevision,
                allowSecureInput: allowSecureInput
            ),
            canPostEvents: environment.canPostEvents(),
            expectedPID: context.frontPID,
            currentPID: front.processIdentifier,
            expectedBundleID: context.frontBundleID,
            currentBundleID: front.bundleIdentifier
        )
    }

    /// Typed expansion with a vouched caret, and not a selection replace. Undo and voice pass
    /// the other values on purpose and must not follow an element swap.
    private func allowsEraseRetarget(_ request: InjectRequest) -> Bool {
        guard request.eraseCaretVouched, !request.replacesSelection else { return false }
        if case .expansion = request.purpose { return true }
        return false
    }

    /// The continue-check for everything after the erase: the plain check, and — only when that
    /// fails — the same vouched-replacement policy the erase and the verifier use. True means the
    /// work may go on against `context.target`, which `adoptVouchedContinuation` has re-pointed at
    /// the replacement when it was one. False leaves the refusal it stashed for the caller to record.
    private func followsVouchedReplacement(_ context: InjectContext) -> Bool {
        // A pid-only continue (unstable role, CFEqual skipped) is not permission. The same
        // adopt call decides it, so a different control in this process does not get the rest.
        let identityChecked = PasteboardBroker.verifyFocusedElement(
            role: context.focusedRole, phase: .afterMutation
        )
        if identityChecked, canContinue(context, phase: .afterMutation) { return true }
        switch adoptVouchedContinuation(
            context, rangeGate: .afterMutation, checkRange: false, continuation: .beforeInsertion
        ) {
        case .proceed, .retarget: return true
        case .refuse: return false
        }
    }

    /// What the paste is offered when its captured control is no longer focused: the control this
    /// inject now follows, if — and only if — the continuation policy vouches for it.
    private func vouchedPasteTarget(_ context: InjectContext) -> PasteboardBroker.PasteTarget? {
        followsVouchedReplacement(context) ? context.adopted.target : nil
    }

    /// Whether the field now holds exactly what the posted backspaces should have left, compared
    /// with the picture taken before the first one — see `EraseContinuation.partialEraseLanded`.
    private func partialEraseLanded(_ context: InjectContext, posted: Int) -> Bool {
        guard let element = context.focusedElement else { return false }
        return EraseContinuation.partialEraseLanded(
            anchor: context.adopted.eraseAnchor,
            live: eraseFieldPicture(element),
            expectedText: context.erasePlan.expectedText,
            caseInsensitive: context.erasePlan.caseInsensitive,
            posted: posted
        )
    }

    /// Whether the field shows part, but not yet all, of the deletion `posted` authorizes — see
    /// `EraseContinuation.partialEraseMayLag`.
    private func partialEraseMayLag(_ context: InjectContext, posted: Int) -> Bool {
        guard let element = context.focusedElement else { return false }
        return EraseContinuation.partialEraseMayLag(
            anchor: context.adopted.eraseAnchor,
            live: eraseFieldPicture(element),
            expectedText: context.erasePlan.expectedText,
            caseInsensitive: context.erasePlan.caseInsensitive,
            posted: posted
        )
    }

    /// `canContinue` failed, or is about to be asked again from a closure that must not refuse
    /// on its own. Returns `.retarget` only after the adopted box names the element this call
    /// just read. `.proceed` means a fresh reading matches again. `.refuse` stashes the label
    /// the caller records — this method does not record it, so a closure that only needs a Bool
    /// cannot double-refuse.
    private func adoptVouchedContinuation(
        _ context: InjectContext,
        rangeGate: PasteboardBroker.SelectionRangeGate,
        checkRange: Bool,
        continuation: EraseContinuationPhase,
        removedGraphemes: Int = 0
    ) -> EraseContinuationDecision {
        let revisionCurrent = ledger.isCurrent(context.operation, revision: context.inputRevision)
        let block = context.operation.continuationBlock()
        let secureInputBlocked = environment.secureInputActive()
        let axUntrusted = !environment.isProcessTrusted()
        let checkElement = PasteboardBroker.verifyFocusedElement(role: context.focusedRole, phase: rangeGate)
        let element = (checkElement || checkRange) ? environment.focusedElement() : nil
        let pid = environment.frontmostApp().processIdentifier
        let mismatch = context.target.mismatch(
            observing: element, pid: pid, checkRange: checkRange, checkElement: checkElement
        )
        // The authorizing mismatch stays pid-only when identity is not required. The live
        // element is still read, so a different control in this process is visible to `decide`.
        var uncheckedElement: AXUIElement?
        var observedMismatch: PasteboardBroker.PasteTarget.Mismatch?
        if !checkElement {
            let live = environment.focusedElement()
            uncheckedElement = live
            observedMismatch = context.target.mismatch(
                observing: live, pid: pid, checkRange: false, checkElement: true
            )
        }
        let allows = allowsEraseRetarget(context.request)
        let operationBlocked = !revisionCurrent || block != nil || secureInputBlocked || axUntrusted
        let elementOrRange = mismatch == .elementChanged || mismatch == .rangeChanged
        var livePrecondition: ErasePreconditionResult?
        var liveRole: String?
        var reading: EraseFieldReading?
        var deletionMatched = false
        var deletionLagging = false
        var identityContradicted = false
        if !operationBlocked, allows, elementOrRange {
            // Read once, for every phase: the live control's published identity against the one
            // this inject started in. A different control at the same place passes the text and
            // frame evidence below, so this is checked ahead of all of it.
            var liveAttributes = ControlIdentity.Attributes.none
            if mismatch == .elementChanged, let element {
                AXContextChecker.applyMessagingTimeout(to: element)
                liveAttributes = verifier.controlAttributes(of: element)
                identityContradicted = ControlIdentity.conflict(context.adopted.baseline, liveAttributes) != nil
            }
            switch continuation {
            case .beforeErase:
                if let element {
                    liveRole = environment.focusedRole(element)
                    // A secure field or a non-text role is not read. The voucher would be a
                    // comparison against that control's value, and a match must not retarget there.
                    if ControlIdentity.roleAllowsInsertionRetarget(liveRole) {
                        livePrecondition = EraseContinuation.substantivePrecondition(
                            eraser.evaluateErasePrecondition(
                                plan: context.erasePlan,
                                focus: .resolved(element),
                                retryOnMismatch: false,
                                insertionPointFollowsExpectedText: context.eraseCaretVouched,
                                intent: context.purpose.eraseIntent
                            ),
                            expectedText: context.erasePlan.expectedText
                        )
                    }
                } else {
                    livePrecondition = .unavailable("no focused element")
                }
            case .beforeInsertion, .duringErase:
                liveRole = element.flatMap { environment.focusedRole($0) }
                if mismatch == .elementChanged, ControlIdentity.roleAllowsInsertionRetarget(liveRole),
                   let element {
                    let live = eraseFieldPicture(element, attributes: liveAttributes)
                    let maxRemoved = continuation == .duringErase
                        ? removedGraphemes
                        : (context.erasePlan.expectedText?.count ?? 0)
                    deletionMatched = EraseContinuation.deletionConfirms(
                        phase: continuation,
                        anchor: context.adopted.eraseAnchor,
                        live: live,
                        expectedText: context.erasePlan.expectedText,
                        caseInsensitive: context.erasePlan.caseInsensitive,
                        maxRemovedGraphemes: maxRemoved
                    )
                    if continuation == .beforeInsertion {
                        deletionLagging = EraseContinuation.deletionIsLagging(
                            anchor: context.adopted.eraseAnchor,
                            live: live,
                            expectedText: context.erasePlan.expectedText,
                            caseInsensitive: context.erasePlan.caseInsensitive
                        )
                    }
                    reading = EraseContinuation.fieldReading(
                        expected: context.erasePlan.expectedText,
                        value: live.value,
                        caretLocation: live.caretLocation,
                        selectionLength: live.selectionLength,
                        caseInsensitive: context.erasePlan.caseInsensitive
                    )
                }
            }
        }
        var framesDisagree: Bool?
        if !checkElement, !operationBlocked, observedMismatch == .elementChanged, let live = uncheckedElement {
            AXContextChecker.applyMessagingTimeout(to: live)
            let liveAttributes = verifier.controlAttributes(of: live)
            identityContradicted = ControlIdentity.conflict(context.adopted.baseline, liveAttributes) != nil
            liveRole = environment.focusedRole(live)
            let picture = eraseFieldPicture(live, attributes: liveAttributes)
            if let anchor = context.adopted.eraseAnchor {
                if ControlIdentity.usableFrame(anchor.frame) != nil,
                   ControlIdentity.usableFrame(picture.frame) != nil {
                    framesDisagree = !ControlIdentity.framesMatch(anchor.frame, picture.frame)
                }
                let maxRemoved = continuation == .duringErase
                    ? removedGraphemes
                    : (context.erasePlan.expectedText?.count ?? 0)
                deletionMatched = EraseContinuation.deletionConfirms(
                    phase: continuation,
                    anchor: anchor,
                    live: picture,
                    expectedText: context.erasePlan.expectedText,
                    caseInsensitive: context.erasePlan.caseInsensitive,
                    maxRemovedGraphemes: maxRemoved
                )
                if continuation == .beforeInsertion {
                    deletionLagging = EraseContinuation.deletionIsLagging(
                        anchor: anchor,
                        live: picture,
                        expectedText: context.erasePlan.expectedText,
                        caseInsensitive: context.erasePlan.caseInsensitive
                    )
                }
                reading = EraseContinuation.fieldReading(
                    expected: context.erasePlan.expectedText,
                    value: picture.value,
                    caretLocation: picture.caretLocation,
                    selectionLength: picture.selectionLength,
                    caseInsensitive: context.erasePlan.caseInsensitive
                )
            }
        }
        let facts = EraseContinuationFacts(
            phase: continuation,
            revisionCurrent: revisionCurrent,
            continuationBlock: block,
            secureInputBlocked: secureInputBlocked,
            axUntrusted: axUntrusted,
            mismatch: mismatch,
            allowsRetarget: allows,
            deletionMatched: deletionMatched,
            livePrecondition: livePrecondition,
            liveRole: liveRole,
            fieldReading: reading,
            deletionLagging: deletionLagging,
            identityContradicted: identityContradicted,
            elementIdentityChecked: checkElement,
            observedElementMismatch: checkElement ? nil : observedMismatch,
            framesDisagree: framesDisagree
        )
        let decision = EraseContinuation.decide(facts)
        context.adopted.lastRefusalMayClear = false
        switch decision {
        case .proceed:
            context.adopted.lastRefusal = nil
        case .retarget:
            guard let element = element ?? uncheckedElement else {
                let refusal = EraseContinuation.unadoptedRefusal(continuation, mismatch)
                context.adopted.lastRefusal = refusal
                return .refuse(refusal)
            }
            let role = liveRole ?? environment.focusedRole(element)
            // `decide` already requires this. The second check is the adopt itself: a retarget
            // that arrived without a text-field role does not get written into the box.
            guard ControlIdentity.roleAllowsInsertionRetarget(role) else {
                let refusal = EraseContinuation.unadoptedRefusal(continuation, mismatch)
                context.adopted.lastRefusal = refusal
                return .refuse(refusal)
            }
            let range = DeliveryVerifier.selectedRange(for: element)
            context.adopted.target = PasteboardBroker.PasteTarget(pid: pid, element: element, range: range)
            context.adopted.element = element
            context.adopted.role = role
            context.adopted.lastRefusal = nil
        case .refuse(let refusal):
            context.adopted.lastRefusal = refusal
            context.adopted.lastRefusalMayClear = EraseContinuation.mayClearOnReread(facts)
        }
        return decision
    }

    /// Value, caret, selection, and screen frame of one element. The timeout is the same bound
    /// the undo read uses: a hung field must not stall the backspace loop for the default AX
    /// timeout. Called on the can-continue path once, to remember the field before any key, and
    /// again only when that continue-check has already failed.
    ///
    /// `attributes` is what the caller already knows the control publishes: the anchor passes the
    /// baseline read before the first key, a live read passes the attributes it just took. Without
    /// one, the element is asked.
    private func eraseFieldPicture(
        _ element: AXUIElement, attributes: ControlIdentity.Attributes? = nil
    ) -> EraseContinuation.EraseFieldPicture {
        AXContextChecker.applyMessagingTimeout(to: element)
        let observation = verifier.focusedTextObservation(for: element)
        return EraseContinuation.EraseFieldPicture(
            value: observation.value,
            caretLocation: observation.caretLocation,
            selectionLength: observation.selectedRange?.length,
            frame: verifier.controlFrame(of: element),
            attributes: attributes ?? verifier.controlAttributes(of: element)
        )
    }

    /// Internal test seam for the input-revision gate every post-erase continue-check consults:
    /// claims an operation the way an inject does, then answers whether it is still current.
    func claimOperationForTesting() -> (operation: InjectCompletionGuard, revision: UInt64) {
        let operation = InjectCompletionGuard()
        return (operation, ledger.claim(operation, consumingUndo: false))
    }

    func operationIsCurrentForTesting(_ operation: InjectCompletionGuard, revision: UInt64) -> Bool {
        ledger.isCurrent(operation, revision: revision)
    }

    /// Internal test reader for the delivery-window counter. Not public API.
    var deliveryInputUnitsForTesting: Int {
        ledger.currentDeliveryInputUnits
    }

    /// Re-check after asynchronous AX retries and immediately before erase. Clicks and
    /// pass-through keys already feed this counter through the event tap.
    func eraseContextIsCurrent(
        inputUnits: Int,
        targetPID: pid_t?,
        frontmostPID: pid_t? = NSWorkspace.shared.frontmostApplication?.processIdentifier
    ) -> Bool {
        guard let targetPID,
              frontmostPID == targetPID else { return false }
        return ledger.deliveryInputUnits(equal: inputUnits)
    }

    /// Reads AXValue + caret + selection length in one snapshot for the undo path. Returns all
    /// nils when unreadable. One consistent read: the precondition evaluation and the widening
    /// must judge the *same* field state, not two reads that an in-flight edit can split.
    private func readFieldForUndo() -> (value: String?, caret: Int?, selection: Int?) {
        guard let element = environment.focusedElement() else { return (nil, nil, nil) }
        AXContextChecker.applyMessagingTimeout(to: element)

        var value: String?
        var valueRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success {
            value = valueRef as? String
        }
        var caret: Int?
        var selection: Int?
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeValue = rangeRef,
           CFGetTypeID(rangeValue) == AXValueGetTypeID() {
            var range = CFRange(location: 0, length: 0)
            if AXValueGetValue(unsafeBitCast(rangeValue, to: AXValue.self), .cfRange, &range) {
                caret = range.location
                selection = range.length
            }
        }
        return (value, caret, selection)
    }

    private func notifyUndoCompleted(_ succeeded: Bool) {
        let handler = onUndoCompleted
        guard let handler else { return }
        DispatchQueue.main.async {
            handler(succeeded)
        }
    }

    private func finishRefusedUndo(
        _ reason: String, path: String, attempt: UndoAttempt, heldBackspace: SwallowedKey?
    ) {
        let safeReason = PermissionCoordinator.sanitizedRefusalReason(reason, path: path)
        PermissionCoordinator.shared.recordInjectOutcome(.refused(safeReason), refuseContext: nil, path: path)
        notifyUndoCompleted(false)
        guard ExpansionUndoPolicy.classifyUndoExit(accepted: false, heldBackspace: heldBackspace)
                == .refusedWithBackspaceReturned, undoAttemptIsCurrent(attempt),
              undoTargetIsCurrent(attempt.target),
              environment.isProcessTrusted(),
              !environment.secureInputActive(), environment.canPostEvents() else { return }
        if !hid.postUnicodeKeyEvent(unicode: "\u{7F}", keyCode: CGKeyCode(kVK_Delete), flags: []) {
            PermissionCoordinator.shared.recordInjectOutcome(.failedSilent, refuseContext: nil, path: "undoKeyReturn")
        }
    }

    func performUndo(_ attempt: UndoAttempt, heldBackspace: SwallowedKey? = nil) {
        switch ExpansionUndoPolicy.preflightUndo(
            fresh: attempt.record.isFresh(),
            attemptCurrent: undoAttemptIsCurrent(attempt),
            targetCurrent: undoTargetIsCurrent(attempt.target),
            processTrusted: environment.isProcessTrusted(),
            secureInputActive: environment.secureInputActive()
        ) {
        case .proceed:
            break
        case .refuse(let returnHeldBackspace):
            finishRefusedUndo(
                "context changed", path: "undoContextChanged", attempt: attempt,
                heldBackspace: returnHeldBackspace ? heldBackspace : nil
            )
            return
        }
        let field = readFieldForUndo()
        let record = attempt.record
        let plan: ErasePlan
        let restore: String
        switch ExpansionUndoPolicy.prepareUndo(record: record, originalRange: attempt.target.range,
                                inputEvents: attempt.inputEvents, field: field) {
        case .replacement(let preparedPlan, let text):
            plan = preparedPlan
            restore = text
        case .refused(let reason):
            finishRefusedUndo(reason.rawValue, path: reason.rawValue, attempt: attempt, heldBackspace: heldBackspace)
            return
        }
        // All mutation, timeout, cancellation, host capability learning, clipboard residency,
        // recovery and delivery evidence now have one owner. Undo never creates another undo.
        func enqueuePreparedUndo(field currentField: (value: String?, caret: Int?, selection: Int?)) {
            let target = PasteboardBroker.PasteTarget(
                pid: attempt.target.pid, element: attempt.target.element,
                range: currentField.caret.flatMap { caret in
                    currentField.selection.map { NSRange(location: caret, length: $0) }
                }
            )
            let prepared = UndoAttempt(
                record: record,
                target: target,
                inputEvents: attempt.inputEvents,
                inputRevision: attempt.inputRevision,
                generation: attempt.generation
            )
            enqueueInjection(
                snippet: SnippetModel(title: "Undo expansion", triggerKeyword: "", replacementText: restore),
                triggerLength: 0, swallowed: .notSwallowed, erasePlan: plan, preResolvedText: restore,
                eraseCaretVouched: false,
                shouldContinue: { self.undoAttemptIsCurrent(attempt) }, purpose: .undo(prepared),
                completion: { [weak self] outcome in
                    self?.notifyUndoCompleted(outcome.isConfirmedSuccess)
                }
            )
        }
        let utf16AfterCursor = record.utf16AfterCursor
        if utf16AfterCursor > 0, let cursorOffset = record.cursorOffset {
            let focus = FocusedElementSource.resolved(environment.focusedElement() ?? attempt.target.element)
            let undoBundleID = record.bundleID ?? environment.frontmostApp().bundleIdentifier
            if ax.attemptAXAdvanceCaret(byUTF16Offset: utf16AfterCursor, bundleID: undoBundleID, focus: focus) {
                enqueuePreparedUndo(field: readFieldForUndo())
                return
            }
            guard environment.canPostEvents() else {
                finishRefusedUndo(
                    "cannot advance caret for mid-text cursor undo",
                    path: "undoCursorAdvance",
                    attempt: attempt,
                    heldBackspace: heldBackspace
                )
                return
            }
            let arrowCount = HIDKeyPoster.rightArrowCount(text: record.injectedText, cursorOffset: cursorOffset)
            guard arrowCount > 0, InjectTiming.allowsCursorArrows(count: arrowCount) else {
                finishRefusedUndo(
                    "cursor advance exceeds arrow cap",
                    path: "undoCursorAdvance",
                    attempt: attempt,
                    heldBackspace: heldBackspace
                )
                return
            }
            hid.sendRightArrowsAsync(
                count: arrowCount,
                shouldContinue: {
                    self.undoAttemptIsCurrent(attempt)
                        && self.undoTargetIsCurrent(attempt.target)
                        && self.environment.isProcessTrusted()
                        && !self.environment.secureInputActive()
                },
                completion: {
                    guard self.undoAttemptIsCurrent(attempt),
                          self.undoTargetIsCurrent(attempt.target),
                          self.environment.isProcessTrusted(),
                          !self.environment.secureInputActive() else {
                        self.finishRefusedUndo(
                            "context changed",
                            path: "undoContextChanged",
                            attempt: attempt,
                            heldBackspace: nil
                        )
                        return
                    }
                    enqueuePreparedUndo(field: self.readFieldForUndo())
                }
            )
            return
        }
        enqueuePreparedUndo(field: field)
    }

    // MARK: - Inject (main thread)

    /// What one inject was asked to do, fixed at enqueue time. §8.2: one value through
    /// `injectOnMain` and its focus continuation instead of fifteen parameters.
    private struct InjectRequest {
        let snippet: SnippetModel
        let erasePlan: ErasePlan
        let clipboardOverride: String?
        let plan: InjectionPlan?
        let swallowed: SwallowedKey
        let preResolvedText: String?
        let preResolvedCursorOffset: Int?
        let preResolvedLiteralRanges: [NSRange]
        let preResolvedSegments: [ExpansionSegment]?
        let trailingKeys: [String]
        let snippetLookup: ((String) -> String?)?
        let richSnippetLookup: ((String) -> NSAttributedString?)?
        let fillValues: [Int: String]
        let renderContext: MacroRenderContext?
        let caseShape: TriggerCaseShape
        let captures: [String: String]
        let secureClipboardPaste: Bool
        /// False when the caller cannot promise the caret still sits immediately after
        /// `erasePlan.expectedText`. The expand path can (the tap just watched the trigger keys
        /// land); voice dictation cannot — segments arrive seconds apart and the user is free to
        /// click elsewhere in between. See `ErasePreconditionChecker.evaluate`.
        let eraseCaretVouched: Bool
        let operation: InjectCompletionGuard
        let inputRevision: UInt64
        let target: PasteboardBroker.PasteTarget
        let purpose: InjectionPurpose
        /// Non-nil until `injectWithFocus` has confirmed the selection; the confirmed request is
        /// re-entered with this cleared, so the check runs exactly once per inject.
        let replacing: SelectionReplacement?
        /// Stays true after `selectionConfirmed()` clears `replacing`. A confirmed replace must
        /// not borrow the typed-expansion retarget: the payload is an already-generated result,
        /// and a replaced AX node is not evidence the selection is still the one that was read.
        let replacesSelection: Bool
        /// True when a kept delimiter (Return, Tab, or mid-text cursor offset) should be replayed
        /// via `reinjectSwallowedKey` once delivery succeeds.
        let replayKeptDelimiter: Bool
        /// `.waivedBeforeErase` once `BoardHoldOff` spent its budget with a previous payload still
        /// unread: this inject publishes over it rather than wait again after the erase.
        var publicationGate: PasteboardBroker.PublicationGate = .wait
        /// Per-expansion stage latency trace and `os_signpost` recorder (nil for undo / direct calls).
        let trace: ExpansionTraceRecorder?
        /// Deferred macro render closure evaluated in `injectOnMain` after `BoardHoldOff.untilFree`.
        let deferredMacroRender: ((_ clipboardText: String) -> DeferredMacroRenderOutcome)?
        /// Optional clipboard reader used when `deferredMacroRender` runs on a free board.
        let deferredClipboardReader: (() -> String?)?
        /// Invoked when the delivery plan commits with the expected delivery duration in seconds.
        let onDeliveryBudgetCommitted: ((TimeInterval) -> Void)?
        /// Cached active window title for context-aware delivery policy resolution.
        let windowTitle: String?
        /// Cached active browser tab URL for context-aware delivery policy resolution.
        let browserURL: String?

        /// The request after its selection was confirmed. `target` is recaptured when the guard
        /// had to re-select: the range moved on purpose, and a range-gated host would otherwise
        /// refuse the paste as "selection changed" against the collapsed caret captured earlier.
        func selectionConfirmed(target newTarget: PasteboardBroker.PasteTarget? = nil) -> InjectRequest {
            copy(target: newTarget ?? target, replacing: nil)
        }

        /// The same request aimed at another element, its selection still to be confirmed — for a
        /// field whose node was replaced while the confirm waited.
        func retargeted(to newTarget: PasteboardBroker.PasteTarget) -> InjectRequest {
            copy(target: newTarget, replacing: replacing)
        }

        /// Applies the resolved output of `deferredMacroRender` and clears the deferred closures
        /// so re-entry (e.g. `selectionConfirmed`) never re-runs the render.
        func withDeferredRender(_ payload: DeferredMacroPayload) -> InjectRequest {
            InjectRequest(
                snippet: snippet, erasePlan: erasePlan, clipboardOverride: payload.clipboardText,
                plan: payload.plan ?? plan, swallowed: swallowed, preResolvedText: payload.text,
                preResolvedCursorOffset: payload.cursorOffset,
                preResolvedLiteralRanges: payload.literalRanges,
                preResolvedSegments: payload.segments, trailingKeys: payload.trailingKeys,
                snippetLookup: snippetLookup, richSnippetLookup: richSnippetLookup, fillValues: fillValues,
                renderContext: payload.renderContext ?? renderContext,
                caseShape: caseShape, captures: captures, secureClipboardPaste: secureClipboardPaste,
                eraseCaretVouched: eraseCaretVouched, operation: operation,
                inputRevision: inputRevision, target: target, purpose: purpose,
                replacing: replacing, replacesSelection: replacesSelection,
                replayKeptDelimiter: payload.replayKeptDelimiter,
                publicationGate: publicationGate,
                trace: trace,
                deferredMacroRender: nil,
                deferredClipboardReader: nil,
                onDeliveryBudgetCommitted: onDeliveryBudgetCommitted,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
        }

        private func copy(target newTarget: PasteboardBroker.PasteTarget, replacing newReplacing: SelectionReplacement?) -> InjectRequest {
            InjectRequest(
                snippet: snippet, erasePlan: erasePlan, clipboardOverride: clipboardOverride,
                plan: plan, swallowed: swallowed, preResolvedText: preResolvedText,
                preResolvedCursorOffset: preResolvedCursorOffset,
                preResolvedLiteralRanges: preResolvedLiteralRanges,
                preResolvedSegments: preResolvedSegments, trailingKeys: trailingKeys,
                snippetLookup: snippetLookup, richSnippetLookup: richSnippetLookup, fillValues: fillValues, renderContext: renderContext,
                caseShape: caseShape, captures: captures, secureClipboardPaste: secureClipboardPaste,
                eraseCaretVouched: eraseCaretVouched, operation: operation,
                inputRevision: inputRevision, target: newTarget, purpose: purpose,
                replacing: newReplacing, replacesSelection: replacesSelection,
                replayKeptDelimiter: replayKeptDelimiter,
                publicationGate: publicationGate,
                trace: trace,
                deferredMacroRender: deferredMacroRender,
                deferredClipboardReader: deferredClipboardReader,
                onDeliveryBudgetCommitted: onDeliveryBudgetCommitted,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
        }
    }

    /// One inject's focus, shared by every copy of `InjectContext`. Escaping continue-closures
    /// copy the struct and would otherwise keep comparing against the element captured at the
    /// start, so a retarget written here is what the next `canContinue` and the next AX write see.
    /// Mutated on main only: the inject runs there, and the backspace post calls its guard there.
    private final class AdoptedInjectTarget {
        var target: PasteboardBroker.PasteTarget
        var element: AXUIElement?
        var role: String?
        /// The refusal the pre-write guard records. `canProceed` already made the decision; a
        /// second live read in the guard could name a different instant.
        var lastRefusal: EraseContinuationRefusal?
        /// Whether `lastRefusal` was a `.beforeInsertion` reading a second look may clear
        /// (`EraseContinuation.mayClearOnReread`). Set with the refusal from the same facts, so
        /// the caller never re-derives it from a different instant.
        var lastRefusalMayClear = false
        /// The field when the first backspace was authorized. Later deletion math stays against
        /// this picture; adopting a mid-erase node must not replace it with the field the
        /// deletes have already changed, or a different control would match itself.
        var eraseAnchor: EraseContinuation.EraseFieldPicture?
        /// What the control this inject started in published about itself, read before anything
        /// could swap its node. Never replaced by an adopt: the control a swap must be judged
        /// against is the one the user typed in, not the last replacement.
        let baseline: ControlIdentity.Attributes
        init(
            target: PasteboardBroker.PasteTarget, element: AXUIElement?, role: String?,
            baseline: ControlIdentity.Attributes = .none
        ) {
            self.target = target
            self.element = element
            self.role = role
            self.baseline = baseline
        }
    }

    /// Everything the main-thread inject needs after the gates have passed. §8.2: bundling these
    /// keeps the post-precondition continuation to one parameter instead of eleven.
    private struct InjectContext {
        let request: InjectRequest
        let snapshot: PermissionSnapshot
        /// Keep the optional: a bundle-less frontmost app must not be learned under the literal
        /// key "nil", which would then disable AX writes for every other bundle-less app.
        let frontBundleID: String?
        let frontPID: pid_t?
        let deliveryInputUnits: Int
        /// §2.2: the focused element resolved once at inject time and threaded through every AX
        /// read and write of this inject. `nil` when focus was missing or unreadable — the
        /// HID-only path, where nothing below may query AX for a substitute. Held by `adopted`
        /// so a vouched element swap is what later reads and writes use.
        let adopted: AdoptedInjectTarget
        let gateDecision: AXContextChecker.ExpandGateDecision

        var focusedElement: AXUIElement? { adopted.element }
        var focusedRole: String? { adopted.role }
        var snippet: SnippetModel { request.snippet }
        var erasePlan: ErasePlan { request.erasePlan }
        var clipboardOverride: String? { request.clipboardOverride }
        var plan: InjectionPlan? { request.plan }
        var swallowed: SwallowedKey { request.swallowed }
        var preResolvedText: String? { request.preResolvedText }
        var preResolvedCursorOffset: Int? { request.preResolvedCursorOffset }
        var preResolvedLiteralRanges: [NSRange] { request.preResolvedLiteralRanges }
        var preResolvedSegments: [ExpansionSegment]? { request.preResolvedSegments }
        var trailingKeys: [String] { request.trailingKeys }
        var snippetLookup: ((String) -> String?)? { request.snippetLookup }
        var richSnippetLookup: ((String) -> NSAttributedString?)? { request.richSnippetLookup }
        var fillValues: [Int: String] { request.fillValues }
        var renderContext: MacroRenderContext? { request.renderContext }
        var caseShape: TriggerCaseShape { request.caseShape }
        var captures: [String: String] { request.captures }
        var eraseCaretVouched: Bool { request.eraseCaretVouched }
        var operation: InjectCompletionGuard { request.operation }
        var inputRevision: UInt64 { request.inputRevision }
        var target: PasteboardBroker.PasteTarget { adopted.target }
        var purpose: InjectionPurpose { request.purpose }
        var replacesSelection: Bool { request.replacesSelection }
        var replayKeptDelimiter: Bool { request.replayKeptDelimiter }
        var trace: ExpansionTraceRecorder? { request.trace }
        var windowTitle: String? { request.windowTitle }
        var browserURL: String? { request.browserURL }
        var frontBundle: String { frontBundleID ?? "nil" }
    }

    /// Resolves focus once for the whole inject, then continues in `injectWithFocus`.
    ///
    /// §8.3: the asynchronous query keeps the `.cannotComplete` retry available here on main by
    /// scheduling it; it used to be a 30 ms `Thread.sleep` inside the query, stalling the tap.
    ///
    /// §2.2 — the focus-query budget of one inject:
    /// * **this resolution**, the only query whose answer the inject uses as its element. The
    ///   entry gate, IME probe, expand gate, erase guard, AX writes, delivery baseline and caret
    ///   placement all receive it instead of asking again;
    /// * **documented re-checks**, which compare the live focus against the captured target and
    ///   must stay live because they exist to catch the user moving: `PasteTarget.liveMismatch`
    ///   (every `canContinue` before a mutation, and `PasteboardBroker`'s pre-⌘V and
    ///   continuation checks) and `DeliveryVerifier.verifyFocusedTextDelivery` (each paste-hold
    ///   tick and the deferred re-verify);
    /// * **the erase guard's settle retry**, which re-resolves on purpose after a mismatch,
    ///   because the element held before the settle may be the stale one;
    /// * **a confirmed replace that waited**, which resolves again before re-entering, because
    ///   the focus it was handed predates the wait (see `confirmReplacementSelection`).
    private func resolveDeferredRenderIfNeeded(
        _ request: InjectRequest,
        waived: Bool,
        completion: @escaping InjectionCompletion
    ) -> InjectRequest? {
        guard let render = request.deferredMacroRender else {
            return request
        }
        let clipboardText: String
        if waived {
            clipboardText = ""
        } else {
            clipboardText = (request.deferredClipboardReader ?? environment.readClipboardString)() ?? ""
        }
        request.trace?.markClipboardReadCompleted()
        let outcome = render(clipboardText)
        request.trace?.markMacroRenderCompleted()
        switch outcome {
        case .ready(let payload):
            return request.withDeferredRender(payload)
        case .refuse(let reason, let path):
            refuseInject(reason, path: path, swallowed: request.swallowed, completion: completion)
            return nil
        }
    }

    private func injectOnMain(_ request: InjectRequest, completion: @escaping InjectionCompletion) {
        // Something is about to be erased, and a previous expansion's payload may still be waiting
        // to be read: the paste's own gate would hold *this* one after the erase, past the point
        // the held type-ahead gives up. Wait first, while the field is untouched — every gate
        // below (focus, entry, precondition) then runs after the wait. See `BoardHoldOff`.
        guard !request.erasePlan.isEmpty, !request.secureClipboardPaste else {
            let boardBusy = clipboard.publicationGateRemaining() > 0
            guard let resolvedRequest = resolveDeferredRenderIfNeeded(
                request,
                waived: boardBusy,
                completion: completion
            ) else {
                return
            }
            focusQuery { focus in
                self.injectWithFocus(resolvedRequest, focus: focus, completion: completion)
            }
            return
        }
        request.trace?.beginBoardHoldOff()
        BoardHoldOff.untilFree(
            remaining: { self.clipboard.publicationGateRemaining() },
            stillCurrent: {
                self.operationStateIsCurrent(request.operation, revision: request.inputRevision)
            },
            schedule: { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) },
            proceed: { waived in
                request.trace?.endBoardHoldOff()
                var request = request
                if waived {
                    request.publicationGate = .waivedBeforeErase
                    DevTypeLog.inject.notice(
                        "[Inject] previous payload still unread after the pre-erase budget — publishing over it"
                    )
                }
                guard let resolvedRequest = self.resolveDeferredRenderIfNeeded(
                    request,
                    waived: waived,
                    completion: completion
                ) else {
                    return
                }
                self.focusQuery { focus in
                    self.injectWithFocus(resolvedRequest, focus: focus, completion: completion)
                }
            },
            abandon: {
                request.trace?.endBoardHoldOff()
                request.trace?.cancel()
                // Nothing was erased, so there is nothing to restore; the entry-gate refusal records
                // which condition ended the wait (input, cancellation, trust, Secure Input).
                self.refuseEntryGate(
                    operation: request.operation,
                    revision: request.inputRevision,
                    targetMismatch: nil,
                    allowSecureInput: false,
                    swallowed: request.swallowed,
                    completion: completion
                )
            }
        )
    }

    private func injectWithFocus(
        _ request: InjectRequest,
        focus: AXContextChecker.FocusQueryResult,
        completion: @escaping InjectionCompletion
    ) {
        let element = focus.element
        let frontApp = environment.frontmostApp()
        let frontBundleID = frontApp.bundleIdentifier
        let focusedRole = element.flatMap { environment.focusedRole($0) }
        let swallowed = request.swallowed
        // One reading of the target, shared by the decision below and by the label the refusal
        // reports. These used to be two readings taken at different moments under different
        // rules: the guard resolved the range gate inline, and `refuseEntryGate` — which could
        // not see it — took its own reading with the range gate off. So in an app whose AX
        // range is trusted (Notes, Xcode), a refusal *caused* by the caret moving re-checked
        // clean and was reported as `.unreproduced`, sending whoever read the report after a
        // condition that never fired. One reading cannot disagree with itself — and it is the
        // focus resolved above, so the gate does not pay a query of its own.
        let checkRange = PasteboardBroker.verifySelectionRange(
            bundleID: frontBundleID,
            role: focusedRole,
            phase: .beforeMutation
        )
        let targetMismatch = request.target.mismatch(
            observing: element,
            pid: frontApp.processIdentifier,
            checkRange: checkRange
        )
        guard operationStateIsCurrent(request.operation, revision: request.inputRevision,
                                      allowSecureInput: request.secureClipboardPaste),
              targetMismatch == nil else {
            // Never a bare `completion(.refused(…))`: this gate drops a payload that is already
            // generated — an AI transform the model has finished, a voice segment already
            // dictated — and recording nothing made that loss invisible to the user *and* to the
            // diagnostic report, which then showed a successful transform with no inject attempt
            // beside it and no way to tell which condition fired.
            //
            // `allowKeyReplay: false`: the premise of this refusal is that the operation or the
            // target moved, so posting the swallowed key would type it into whatever is frontmost
            // now rather than into the field that was matched.
            refuseEntryGate(
                operation: request.operation,
                revision: request.inputRevision,
                targetMismatch: targetMismatch,
                allowSecureInput: request.secureClipboardPaste,
                swallowed: swallowed,
                completion: completion
            )
            return
        }
        // A replace pastes over whatever is selected *now*. The entry gate above only proves the
        // target has not moved since it was captured — and it was captured after the source app
        // came back to the front, by which time a host like Messages has already collapsed the
        // selection. So the selection itself is checked against the text that was read, here,
        // before any branch below can post ⌘V.
        if let replacement = request.replacing {
            confirmReplacementSelection(
                replacement, request: request, focus: focus, element: element, completion: completion
            )
            return
        }
        // Re-check Secure Input / IME / focus at inject time (may have changed since match).
        let snapshot = environment.permissionSnapshot()

        // Probe IME only when focus is available — missing focus stays non-IME for the
        // explicit secure-clipboard intent (Chrome password fields often expose no AX focus).
        var hasIME = false
        if snapshot.canUseAX,
           environment.isProcessTrusted(),
           let element {
            hasIME = environment.hasActiveIMEMarkedText(element)
        }

        let allowSecureClipboard = AXContextChecker.mayAllowSecureClipboardPaste(
            intent: request.secureClipboardPaste,
            canPostEvents: snapshot.canPostEvents,
            eraseEmpty: request.erasePlan.isEmpty,
            hasIME: hasIME
        )

        if allowSecureClipboard {
            let operation = request.operation
            let revision = request.inputRevision
            let target = request.target
            injectSecureClipboardPasteOnMain(
                snippet: request.snippet,
                clipboardOverride: request.clipboardOverride,
                swallowed: swallowed,
                preResolvedText: request.preResolvedText,
                preResolvedCursorOffset: request.preResolvedCursorOffset,
                preResolvedLiteralRanges: request.preResolvedLiteralRanges,
                preResolvedSegments: request.preResolvedSegments,
                trailingKeys: request.trailingKeys,
                snippetLookup: request.snippetLookup,
                richSnippetLookup: request.richSnippetLookup,
                fillValues: request.fillValues,
                renderContext: request.renderContext,
                caseShape: request.caseShape,
                captures: request.captures,
                focus: .resolved(element),
                replacesSelection: request.replacesSelection,
                windowTitle: request.windowTitle,
                browserURL: request.browserURL,
                shouldContinue: { self.operationIsCurrent(operation, revision: revision, target: target, allowSecureInput: true) },
                operationIsCurrent: { self.operationStateIsCurrent(operation, revision: revision, allowSecureInput: true) },
                completion: completion
            )
            return
        }

        if environment.secureInputActive() {
            let decision = environment.evaluateExpandGate(
                canUseAX: snapshot.canUseAX,
                canPostEvents: snapshot.canPostEvents,
                focus: focus
            )
            refuseInject(
                AXContextChecker.secureInputActiveReason,
                path: "gateSecureInput",
                swallowed: swallowed,
                refuseContext: .capture(
                    reason: AXContextChecker.secureInputActiveReason,
                    decision: decision
                ),
                completion: completion
            )
            return
        }

        let decision = environment.evaluateExpandGate(
            canUseAX: snapshot.canUseAX,
            canPostEvents: snapshot.canPostEvents,
            focus: focus
        )
        let deliveryInputUnits = ledger.currentDeliveryInputUnits
        let frontBundle = frontBundleID ?? "nil"
        let erasePlan = request.erasePlan
        // #region agent log
        TextInjectionPipeline.debugLogInject(
            hypothesisId: "M1",
            message: "injectOnMain gate",
            data: [
                "frontmostBundle": frontBundle,
                "shouldBlock": decision.shouldBlock,
                "reason": decision.reason,
                "focusedAvailable": decision.snapshot.focusedAvailable,
                "isSecure": decision.snapshot.isSecureField.map { $0 ? "true" : "false" } ?? "nil",
                "hasIME": decision.snapshot.hasIMEMarkedText.map { $0 ? "true" : "false" } ?? "nil",
                "eraseUTF16": erasePlan.utf16Count,
                "eraseBackspaces": erasePlan.backspaceCount,
                "triggerLen": request.snippet.triggerKeyword.utf16.count,
                "textLen": (request.preResolvedText ?? request.snippet.replacementText).utf16.count
            ]
        )
        // #endregion
        if decision.shouldBlock {
            refuseInject(
                decision.reason,
                path: "gateBlocked",
                swallowed: swallowed,
                refuseContext: .capture(reason: decision.reason, decision: decision),
                completion: completion
            )
            return
        }

        let context = InjectContext(
            request: request,
            snapshot: snapshot,
            frontBundleID: frontBundleID,
            frontPID: frontApp.processIdentifier,
            deliveryInputUnits: deliveryInputUnits,
            adopted: AdoptedInjectTarget(
                target: request.target, element: element, role: focusedRole,
                // Only an inject that may follow a node swap ever compares it, so only that one
                // pays for the read. It is taken here, ahead of the erase, while the node is alive.
                baseline: allowsEraseRetarget(request)
                    ? element.map { verifier.controlAttributes(of: $0) } ?? .none : .none
            ),
            gateDecision: decision
        )

        // Backstop before anything destructive: if AX can read the field, the trigger must actually
        // be sitting left of the caret. A mismatch means our model of the field is wrong, and
        // erasing would eat the user's own text — refuse instead.
        //
        // §8.3: asynchronous, so the one-shot retry is available here (on main) without a 30 ms
        // `Thread.sleep` that would stall the event tap.
        let eraseCaretVouched = request.eraseCaretVouched
        let purpose = request.purpose
        eraser.evaluateErasePrecondition(plan: erasePlan, focus: .resolved(element),
                                          insertionPointFollowsExpectedText: eraseCaretVouched,
                                          intent: purpose.eraseIntent) { incoming in
            // One live re-check answers both questions two separate reads used to ask: the
            // operation is still current, and the target — with this host's range gate — has
            // not moved while the precondition may have waited out its settle. A failure here
            // is not yet a refusal: the same field's AX node (WebKit) or caret (a trusted app,
            // after the firing key) can change while the trigger is still at the caret. Only a
            // live `.ok` on that element may follow it. The captured element's reading is not
            // that voucher.
            let beforeEraseRangeCheck = PasteboardBroker.verifySelectionRange(
                bundleID: context.frontBundleID,
                role: context.focusedRole,
                phase: .beforeMutation
            )
            var eraseCheck = incoming
            if !self.canContinue(context, checkRange: beforeEraseRangeCheck) {
                switch self.adoptVouchedContinuation(
                    context,
                    rangeGate: .beforeMutation,
                    checkRange: beforeEraseRangeCheck,
                    continuation: .beforeErase
                ) {
                case .proceed:
                    break
                case .retarget:
                    eraseCheck = .ok
                case .refuse(let refusal):
                    self.refuseInject(
                        refusal.reason, path: refusal.path, swallowed: swallowed,
                        allowKeyReplay: false,
                        refuseContext: .capture(
                            reason: refusal.reason, decision: decision,
                            targetMismatch: refusal.recordedMismatch
                        ),
                        completion: completion
                    )
                    return
                }
            }
            // #region agent log
            if eraseCheck != .ok {
                let label: String
                switch eraseCheck {
                case .ok: label = "ok"
                case .unavailable(let why): label = "unavailable: \(why)"
                case .mismatch(let why): label = "mismatch: \(why)"
                }
                TextInjectionPipeline.debugLogInject(
                    hypothesisId: "M5",
                    message: "erase precondition",
                    data: [
                        "frontmostBundle": frontBundle,
                        "result": label,
                        "eraseUTF16": erasePlan.utf16Count,
                        "hasExpectedText": erasePlan.expectedText != nil
                    ]
                )
            }
            // #endregion
            if case .undo(let attempt) = request.purpose,
               let reason = ExpansionUndoPolicy.undoEraseRefusalReason(result: eraseCheck, inputEventsSinceExpansion: attempt.inputEvents) {
                let path: String
                if case .unavailable = eraseCheck { path = "undoUnverifiable" } else { path = "undo" }
                self.refuseInject(reason, path: path, swallowed: .notSwallowed, completion: completion)
                return
            }
            if case .mismatch(let why) = eraseCheck {
                DevTypeLog.inject.error(
                    "[Inject] erase precondition failed — \(why, privacy: .public)"
                )
                self.refuseInject(
                    "Erase precondition failed — \(why)",
                    path: "erasePrecondition",
                    swallowed: swallowed,
                    refuseContext: .capture(reason: "Erase precondition failed — \(why)", decision: decision),
                    completion: completion
                )
                return
            }
            self.performInject(context: context, eraseCheck: eraseCheck, completion: completion)
        }
    }

    /// Confirms a replace's selection on the live field, then re-enters `injectWithFocus` with the
    /// check cleared so every later gate runs exactly as it does for an insert.
    ///
    /// Re-entering re-runs the entry gate, but the gate compares `request.target` against the
    /// `focus` it is handed, and a confirm that waited (a settle, a re-select's read-back) hands it
    /// the focus resolved *before* the wait — or, when the confirmer refocused, the very element the
    /// target was just recaptured from. Either way the comparison is of a reading with itself, so it
    /// says nothing about the time the wait took. A confirm that waited therefore resolves focus
    /// afresh and re-enters with that, so the entry gate judges where focus is now; one that
    /// answered on its first reading has nothing to cover and keeps the focus it already has.
    private func confirmReplacementSelection(
        _ replacement: SelectionReplacement,
        request: InjectRequest,
        focus: AXContextChecker.FocusQueryResult,
        element: AXUIElement?,
        vouchedRetarget: Bool = false,
        completion: @escaping InjectionCompletion
    ) {
        let startedAt = Date()

        /// The payload is already generated — an AI result, a dictated rewrite. Refusing must not
        /// cost the user that work, so it goes to the clipboard for a manual ⌘V into a selection
        /// they can see.
        func refuse(_ refusal: SelectionReplacementGuard.Refusal, trail: SelectionReplacementGuard.Confirmer.Trail) {
            let payload = request.preResolvedText ?? request.snippet.replacementText
            let copied = keepRefusedReplacement(payload)
            // The roles are what tell "the host answered with the wrong element" apart from "the
            // right element answered blank" — the report cannot otherwise. `role` is the element
            // this inject started on; the trail names the one the settle ended on, which after a
            // refocus is a different element, and how many times it waited.
            let role = element.flatMap { environment.focusedRole($0) } ?? "none"
            let confirmMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            DevTypeLog.inject.notice(
                "[Inject] replace refused — \(refusal.rawValue, privacy: .public); role=\(role, privacy: .public) \(trail.summary, privacy: .public) confirmMs=\(confirmMs, privacy: .public) result copied=\(copied, privacy: .public)"
            )
            refuseInject(
                refusal.reason,
                path: SelectionReplacementGuard.refusalPath,
                swallowed: request.swallowed,
                allowKeyReplay: false,
                completion: completion
            )
            onSelectionReplaceRefused?(copied)
        }

        selectionConfirmer.confirm(
            replacement, element: element,
            isCurrent: {
                self.operationStateIsCurrent(
                    request.operation, revision: request.inputRevision,
                    allowSecureInput: request.secureClipboardPaste
                )
            }
        ) { verdict in
            let confirmMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            switch verdict {
            case .confirmed(let reselected, let refocusedOn, let trail):
                var confirmed = request.selectionConfirmed()
                var focus = focus
                if reselected {
                    DevTypeLog.inject.notice(
                        "[Inject] replace: selection was lost on return to the source app — re-selected the original before pasting"
                    )
                }
                if trail.settles > 0 {
                    DevTypeLog.inject.info(
                        "[Inject] replace: selection confirmed after \(confirmMs, privacy: .public) ms; \(trail.summary, privacy: .public)"
                    )
                }
                if let refocusedOn {
                    // The focus this inject resolved had no element; the confirmer found one
                    // while the host settled, and every later gate must judge that one.
                    focus = .available(refocusedOn)
                }
                if reselected || refocusedOn != nil {
                    confirmed = request.selectionConfirmed(
                        target: PasteboardBroker.PasteTarget.capture(
                            focus: .resolved(refocusedOn ?? element), frontmostPID: self.environment.frontmostApp().processIdentifier
                        )
                    )
                }
                guard reselected || trail.settles > 0 else {
                    self.injectWithFocus(confirmed, focus: focus, completion: completion)
                    return
                }
                // Taken now, while the node the confirm just read is certainly alive: a node swap
                // during the wait below leaves nothing to measure the replacement against.
                let confirmedElement = confirmed.target.element
                let confirmedIdentity = confirmedElement.map { self.verifier.controlIdentity(of: $0) }
                self.focusQuery { live in
                    // Judged here rather than left to the entry gate, which would drop the
                    // generated payload; a replace that cannot land keeps it on the clipboard.
                    let moved = confirmed.target.mismatch(
                        observing: live.element,
                        pid: self.environment.frontmostApp().processIdentifier,
                        checkRange: false
                    )
                    guard moved == nil else {
                        // WebKit swaps the focused text node under a selection change: same
                        // control, new element. That is the one move that is not the user's, and
                        // it is judged by `ControlIdentity`'s one same-control rule (same process,
                        // a text-entry role, the same on-screen frame, and no published identity
                        // attribute that disagrees) rather than a second one.
                        // Vouching proves the control, not the selection in it, so the replace is
                        // confirmed again on the new node — once: a second swap refuses.
                        if !vouchedRetarget, moved == .elementChanged,
                           let confirmedIdentity, let liveElement = live.element,
                           case let verdict = self.verifier.sameControlVerdict(
                               baseline: confirmedIdentity, live: liveElement
                           ), verdict.isSameControl {
                            DevTypeLog.inject.notice(
                                "[Inject] replace: the field's node was replaced while the confirm waited — confirming again on the replacement (\(verdict.label, privacy: .public))"
                            )
                            self.confirmReplacementSelection(
                                replacement,
                                request: request.retargeted(
                                    to: PasteboardBroker.PasteTarget.capture(
                                        focus: .resolved(liveElement), frontmostPID: self.environment.frontmostApp().processIdentifier
                                    )
                                ),
                                focus: live, element: liveElement, vouchedRetarget: true,
                                completion: completion
                            )
                            return
                        }
                        refuse(.focusMoved, trail: trail)
                        return
                    }
                    self.injectWithFocus(confirmed, focus: live, completion: completion)
                }
            case .unverified:
                DevTypeLog.inject.info(
                    "[Inject] replace: selection unreadable in an app read by copy — delivering unverified"
                )
                self.injectWithFocus(request.selectionConfirmed(), focus: focus, completion: completion)
            case .refused(let refusal, let trail):
                refuse(refusal, trail: trail)
            }
        }
    }

    private func performInject(
        context: InjectContext,
        eraseCheck: ErasePreconditionResult,
        completion: @escaping InjectionCompletion
    ) {
        // Element at entry. A vouched retarget writes `context.adopted` before the AX write,
        // and the `focus` read after that guard is the one those writes use.
        let initialFocus = FocusedElementSource.resolved(context.focusedElement)
        let swallowed = context.swallowed
        let erasePlan = context.erasePlan
        let frontBundle = context.frontBundle
        let canProceed = {
            if self.canContinue(context) { return true }
            switch self.adoptVouchedContinuation(
                context,
                rangeGate: .beforeMutation,
                checkRange: false,
                continuation: .beforeErase
            ) {
            case .proceed, .retarget:
                return true
            case .refuse:
                return false
            }
        }
        // After the erase the trigger is gone: a refusal here costs the user the trigger *and* the
        // expansion. So the check follows a replaced node the same way the erase did (one owner:
        // `EraseContinuation`, through `followsVouchedReplacement`) instead of re-pinning identity.
        let canProceedAfterMutation = {
            self.followsVouchedReplacement(context)
        }
        // How many times this closure has already returned true. `shouldContinue` runs before
        // each pair, so a failure is judged against keys already authorized, never against a
        // deletion this post has not sent. The anchor is `context.focusedElement`, the element
        // the box already accepted. A failed focus read is the replacement, and snapshotting
        // that read would let the replacement match itself.
        var postedBackspaces = 0
        // The claim "the field is about to be written", made at the instant a write is first
        // issued — never earlier. The tap's hold surrender reads it: before the claim a surrender
        // abandons this inject and puts the swallowed terminator back first; after it, the
        // expansion is already mutating and nothing changes. Claiming at an earlier gate left a
        // window (the erase precondition's reads and its settle) in which the field was untouched
        // yet no surrender could cancel, and the terminator was lost. Idempotent for this
        // operation and revision; `false` once input landed, the operation was superseded or the
        // hold has surrendered.
        let beginWrite: () -> Bool = {
            self.ledger.beginMutation(context.operation, revision: context.inputRevision)
        }
        let postingContinue: () -> Bool = {
            // The first backspace pair is the first write of an HID erase.
            if postedBackspaces == 0, !beginWrite() { return false }
            // Identity was required, and it still matches: keep posting. When it was skipped,
            // fall through to the adopt below instead of treating a pid match as permission.
            let identityChecked = PasteboardBroker.verifyFocusedElement(
                role: context.focusedRole, phase: .afterMutation
            )
            if identityChecked, self.canContinue(context, phase: .afterMutation) {
                if context.adopted.eraseAnchor == nil, let element = context.focusedElement {
                    context.adopted.eraseAnchor = self.eraseFieldPicture(element, attributes: context.adopted.baseline)
                }
                postedBackspaces += 1
                return true
            }
            if context.adopted.eraseAnchor == nil, let element = context.focusedElement {
                context.adopted.eraseAnchor = self.eraseFieldPicture(element, attributes: context.adopted.baseline)
            }
            guard context.adopted.eraseAnchor != nil else { return false }
            switch self.adoptVouchedContinuation(
                context,
                rangeGate: .afterMutation,
                checkRange: false,
                continuation: .duringErase,
                removedGraphemes: postedBackspaces
            ) {
            case .proceed, .retarget:
                postedBackspaces += 1
                return true
            case .refuse:
                return false
            }
        }

        let shellLike = environment.isFrontmostShellLikeContext(focus: initialFocus)
        let forcePlainText = policyStore.resolvedPolicy(
            for: context.frontBundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL
        ).forcePlainText

        if context.snippet.isImageSnippet {
            if shellLike || forcePlainText {
                let reason = shellLike
                    ? "Image snippets are unsupported in terminal or shell-like contexts"
                    : "Image snippets are disabled when force plain text is enabled"
                refuseInject(
                    reason,
                    path: "imagePaste",
                    swallowed: swallowed,
                    completion: completion
                )
                return
            }
            performImageInject(
                context: context, focus: initialFocus, beforeMutation: canProceed,
                afterMutation: canProceedAfterMutation, duringPost: postingContinue,
                completion: completion
            )
            return
        }

        guard let resolved = resolveText(context: context, completion: completion) else { return }
        let textToInject = resolved.text
        let cursorOffset = resolved.cursorOffset
        let keysToPress = resolved.trailingKeys
        let totalUTF16 = resolved.totalUTF16
        let needsCursor = InjectionPlanner.needsCursorHID(
            cursorOffset: cursorOffset,
            totalUTF16Length: totalUTF16
        )
        let isMultiLine = textToInject.contains(where: \.isNewline)

        let effectivePlan = context.plan ?? planner.plan(
            snapshot: context.snapshot,
            isTerminal: shellLike,
            needsCursorHID: needsCursor,
            isMultiLine: isMultiLine,
            hasKeySegments: resolved.hasKeySegments
        )

        // Key macros require synthetic HID events; refuse before any mutation so `.axOnly` never
        // concatenates multi-field text into a single field.
        if resolved.hasKeySegments, !context.snapshot.canPostEvents {
            refuseInject(
                "Post Events permission is required for key macros",
                path: "keyMacroNoPostEvents",
                swallowed: swallowed,
                completion: completion
            )
            return
        }

        // Shell-like + multi-line without Post: refuse (planner should already catch this).
        if shellLike, isMultiLine, !context.snapshot.canPostEvents {
            refuseInject(
                "Multi-line shell inject requires Post Events (clipboard paste)",
                path: "shellNoPostEvents",
                swallowed: swallowed,
                completion: completion
            )
            return
        }

        // #region agent log
        let planLabel: String
        switch effectivePlan {
        case .refuse: planLabel = "refuse"
        case .axOnly: planLabel = "axOnly"
        case .axPlusHID: planLabel = "axPlusHID"
        }
        TextInjectionPipeline.debugLogInject(
            hypothesisId: "M2",
            message: "injectOnMain plan",
            data: [
                "frontmostBundle": frontBundle,
                "shellLike": shellLike,
                "plan": planLabel,
                "isMultiLine": isMultiLine,
                "eraseUTF16": erasePlan.utf16Count,
                "eraseBackspaces": erasePlan.backspaceCount
            ]
        )
        // #endregion

        func refuseBeforeFirstWrite() {
            let refusal = context.adopted.lastRefusal ?? EraseContinuationRefusal(
                path: "eraseContextChanged",
                reason: "Expansion cancelled — input or target application changed before erase",
                recordedMismatch: nil
            )
            refuseInject(
                refusal.reason,
                path: refusal.path, swallowed: swallowed,
                allowKeyReplay: false,
                refuseContext: .capture(
                    reason: refusal.reason,
                    decision: context.gateDecision,
                    targetMismatch: refusal.recordedMismatch
                ),
                completion: completion
            )
        }
        guard canProceed() else {
            refuseBeforeFirstWrite()
            return
        }

        // An unverifiable precondition cannot license writing through those same AX coordinates.
        // Also skip apps/roles known to report successful writes without mutating. Read after the
        // guard: a retarget may have replaced the element and the role.
        let focus = FocusedElementSource.resolved(context.focusedElement)
        let focusedRole = context.focusedRole
        let isRichPaste = !resolved.richRepresentations.isEmpty
        let resolvedPolicy = policyStore.resolvedPolicy(
            for: context.frontBundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL
        )
        let resolvedBackend = resolvedPolicy.backend
        var preferHID = eraseCheck.requiresHID || isRichPaste || resolvedBackend != .auto || AXWriteCapabilityStore.shared.shouldSkipAXSelectedText(
            bundleID: frontBundle,
            role: focusedRole
        )
        // #region agent log
        if preferHID {
            TextInjectionPipeline.debugLogInject(
                hypothesisId: "M3",
                message: "skip AX range — unverified precondition or weak selected-text app",
                data: [
                    "frontmostBundle": frontBundle,
                    "preferHID": true,
                    "role": focusedRole ?? ""
                ]
            )
        }
        // #endregion

        switch effectivePlan {
        case .refuse(let reason):
            refuseInject(
                reason,
                path: "plannerRefuse",
                swallowed: swallowed,
                completion: completion
            )
            return

        case .axOnly:
            // AX only — no HID. Range replace + optional AX caret; never erase-less direct inject.
            // A known-lying app has no fallback here, so this correctly refuses rather than
            // pretending the expand happened.
            if !(shellLike || preferHID), !beginWrite() {
                refuseBeforeFirstWrite()
                return
            }
            let axOnlyOutcome = (shellLike || preferHID)
                ? AXTextWriter.AXReplaceOutcome.notAttempted(shellLike ? "shell-like context" : "weak AX app")
                : ax.performAXRangeReplace(
                    text: textToInject,
                    eraseCount: erasePlan.utf16Count,
                    bundleID: context.frontBundleID,
                    focus: focus
                )
            func finishAXOnly(_ outcome: AXTextWriter.AXReplaceOutcome) {
                if outcome == .replaced {
                    // #region agent log
                    TextInjectionPipeline.debugLogInject(
                        hypothesisId: "M3",
                        message: "inject path",
                        data: ["frontmostBundle": frontBundle, "path": "axOnlyRange", "outcome": "degradedAXOnly"]
                    )
                    // #endregion
                    positionCursorIfNeeded(
                        text: textToInject,
                        cursorOffset: cursorOffset,
                        totalUTF16Length: totalUTF16,
                        allowHID: false,
                        bundleID: context.frontBundleID,
                        focus: focus,
                        shouldContinue: canProceedAfterMutation
                    ) { placement in
                        self.finishSucceeded(
                            outcome: .degradedAXOnly,
                            path: "axOnlyRange",
                            context: context,
                            injectedText: textToInject,
                            undoable: resolved.undoable && placement.caretKnown,
                            cursorOffset: placement.offset,
                            completion: completion
                        )
                    }
                    return
                }
                refuseInject(
                    "AX-only inject failed — range replace required (no erase-less direct inject); Post Events needed for HID fallback",
                    path: "axOnlyRange",
                    swallowed: swallowed,
                    completion: completion
                )
            }
            // A first read that shows no change is not yet a verdict (see `.unconfirmed`): the
            // judgement, the selection restore and the capability verdict wait for the host to
            // settle, off the synchronous path.
            if case .unconfirmed(let pending) = axOnlyOutcome {
                AXSettleRetry.live.afterSettle {
                    finishAXOnly(self.ax.confirmRangeReplace(pending))
                }
                return
            }
            finishAXOnly(axOnlyOutcome)
            return

        case .axPlusHID:
            break
        }

        if resolved.isMultiSegment {
            executeMultiSegmentExpansion(
                context: context,
                resolved: resolved,
                shellLike: shellLike,
                focus: focus,
                beforeMutation: canProceed,
                afterMutation: canProceedAfterMutation,
                duringPost: postingContinue,
                completion: completion
            )
            return
        }

        // Tracks whether a text write actually *reached* the field. A non-`.replaced` outcome
        // does not prove nothing changed — some hosts mutate and then report a stale AXValue —
        // so the HID fallback below must not erase on unverifiable state. But the outcome's own
        // provenance decides: a `.notAttempted` return means the writer bailed before issuing
        // any write (no focused element, learned skip, unreadable range), and treating *that*
        // as "may have mutated" refused every expand in AX-opaque hosts — a Chrome PWA cannot
        // verify the field either, so the guard tripped on a write that never happened.
        var attemptedAXWrite = false
        func finishAXRange() {
            // #region agent log
            TextInjectionPipeline.debugLogInject(
                hypothesisId: "M3",
                message: "inject path",
                data: ["frontmostBundle": frontBundle, "path": "axRange", "outcome": "succeeded"]
            )
            // #endregion
            positionCursorIfNeeded(
                text: textToInject,
                cursorOffset: cursorOffset,
                totalUTF16Length: totalUTF16,
                allowHID: true,
                bundleID: context.frontBundleID,
                focus: focus,
                shouldContinue: canProceedAfterMutation
            ) { placement in
                self.hid.postTrailingKeys(keysToPress, shouldContinue: canProceedAfterMutation)
                self.finishSucceeded(
                    outcome: .succeeded,
                    path: "axRange",
                    context: context,
                    injectedText: textToInject,
                    undoable: resolved.undoable && placement.caretKnown,
                    cursorOffset: placement.offset,
                    completion: completion
                )
            }
        }
        // A write whose first read showed no change: not yet judged. The guarded erase below does
        // not start until the host has settled and `confirmRangeReplace` has said whether the
        // text landed (finish as an AX success) or provably did not (the HID fallback, as ever) —
        // an erase issued on the unsettled read would delete the end of an expansion that had
        // already landed.
        var unconfirmedAXWrite: AXTextWriter.PendingRangeReplace?
        if InjectionPlanner.mayWriteViaAX(shellLike: shellLike, preferHID: preferHID) {
            // The AX range replace is a write (a widened selection at the least).
            guard beginWrite() else {
                refuseBeforeFirstWrite()
                return
            }
            let axOutcome = ax.performAXRangeReplace(
                text: textToInject,
                eraseCount: erasePlan.utf16Count,
                bundleID: context.frontBundleID,
                focus: focus
            )
            attemptedAXWrite = axOutcome.fieldMayHaveMutated
            if axOutcome == .replaced {
                finishAXRange()
                return
            }
            if case .unconfirmed(let pending) = axOutcome {
                unconfirmedAXWrite = pending
            }
            // Range replace did not apply. If this call just condemned the control (falseSuccess)
            // or the role was already marked weak, skip AX direct after erase — that path can
            // report succeeded after deleting the trigger when verification is unverifiable.
            if case .falseSuccess = axOutcome {
                preferHID = true
            } else if AXWriteCapabilityStore.shared.shouldSkipAXSelectedText(
                bundleID: frontBundle,
                role: focusedRole
            ) {
                preferHID = true
            }
        }

        // Fallback: HID backspaces then AX set or paste.
        // The guarded erase collapses any stray selection and re-verifies the trigger is still left
        // of the caret, so a half-applied AX edit above cannot be swallowed by backspace #1 and turn
        // the remaining backspaces loose on the user's text.
        // The continuation after the erase is a local function, not the call's trailing closure,
        // so a refusal that a second look may clear can re-enter it after a settle.
        var restoredPartialErase = false
        var settledPartialErase = false
        func afterErase(_ erased: Bool, settleAttempt: Int) {
            guard erased else {
                // The burst stopped part-way: the keys already posted removed the end of the
                // trigger, so replaying the swallowed key below would put it after a truncated
                // head. Put the removed tail back first — only into a field the continue-check
                // still vouches for, and without replaying the key here: the refusal below does,
                // after the tail. `postedBackspaces` counts authorized pairs, one more than were
                // posted when a CGEvent could not be created, so the field must show exactly the
                // head that count implies; a restore on a wrong count writes text the user never
                // typed. An unreadable field gets no restore — the refusal is what it got before.
                //
                // A mirror one key behind the backspaces reads the same as an overstated count,
                // and neither is a verdict on one read. A field that verifiably shows *less*
                // deleted than the count says gets one look after the mirror settles: only a
                // lagging one has caught up to exactly the count by then, so the checks below run
                // unchanged on that second reading, and an overstated one is refused as before.
                // A keystroke in the wait fails `canProceedAfterMutation` on re-entry. That check
                // runs first here too: it is what adopts a vouched replacement, and the lag is
                // read from the adopted element, not from a node a swap has already killed.
                if !restoredPartialErase, !settledPartialErase, postedBackspaces > 0,
                   canProceedAfterMutation(),
                   self.partialEraseMayLag(context, posted: postedBackspaces) {
                    settledPartialErase = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + AXSettleRetry.settleDelay) {
                        afterErase(false, settleAttempt: settleAttempt)
                    }
                    return
                }
                if !restoredPartialErase, postedBackspaces > 0, canProceedAfterMutation(),
                   let tail = erasePlan.erasedTail(graphemes: postedBackspaces),
                   let head = erasePlan.keptHead(graphemes: postedBackspaces),
                   self.eraser.evaluateErasePrecondition(
                       plan: head,
                       focus: FocusedElementSource.resolved(context.focusedElement),
                       retryOnMismatch: false
                   ) == .ok,
                   // A second, independent signal: the head check is a suffix check and cannot
                   // see how many graphemes of a repeating head are gone. The whole field must be
                   // the pre-erase field minus exactly the posted graphemes.
                   self.partialEraseLanded(context, posted: postedBackspaces) {
                    restoredPartialErase = true
                    self.restoreTriggerAfterFailedPaste(
                        erasePlan: tail,
                        swallowed: .notSwallowed,
                        focus: FocusedElementSource.resolved(context.focusedElement),
                        bundleID: context.frontBundleID,
                        windowTitle: context.windowTitle,
                        browserURL: context.browserURL,
                        countsAsDuplicateRisk: false,
                        shouldContinue: canProceedAfterMutation
                    ) {
                        afterErase(false, settleAttempt: settleAttempt)
                    }
                    return
                }
                self.refuseInject(
                    "Trigger erase did not complete — field may hold a partial trigger",
                    path: "eraseIncomplete",
                    swallowed: swallowed,
                    allowKeyReplay: canProceedAfterMutation(),
                    refuseContext: .capture(
                        reason: "Trigger erase did not complete",
                        decision: context.gateDecision
                    ),
                    completion: completion
                )
                return
            }
            if !canProceedAfterMutation() {
                // `followsVouchedReplacement` just judged this and stashed why: reading the stash
                // keeps the label, and the second-look decision, from describing a different
                // instant than the refusal they explain.
                let refusal = context.adopted.lastRefusal
                    ?? EraseContinuation.unadoptedRefusal(.beforeInsertion, nil)
                // The trigger is already gone. A reading WebKit produces while it replaces
                // the node (focus nothing, a web area, an AX value still behind the keys)
                // gets a bounded second look before it stands — the vouchers are unchanged.
                if context.adopted.lastRefusalMayClear,
                   EraseContinuation.rereadBudgetRemains(attempt: settleAttempt) {
                    DevTypeLog.inject.info(
                        "[Inject] focus not yet vouched after the erase — re-reading after settle (attempt \(settleAttempt + 1, privacy: .public)/\(EraseContinuation.maxSettleRereads, privacy: .public))"
                    )
                    DispatchQueue.main.asyncAfter(deadline: .now() + AXSettleRetry.settleDelay) {
                        afterErase(true, settleAttempt: settleAttempt + 1)
                    }
                    return
                }
                self.refuseInject(
                    refusal.reason,
                    path: refusal.path,
                    swallowed: swallowed,
                    allowKeyReplay: false,
                    refuseContext: .capture(
                        reason: refusal.reason,
                        decision: context.gateDecision,
                        targetMismatch: refusal.recordedMismatch
                    ),
                    completion: completion
                )
                return
            }
            // The paste targets the element the continuation just adopted, not the one captured
            // before the backspaces.
            let focus = FocusedElementSource.resolved(context.focusedElement)
            let focusedRole = context.focusedRole
            // What the AX and clipboard recovery insert. A partial unicode post replaces this
            // with the events that did not land, so the prefix is not inserted twice.
            let continueAfterUnicode: (String) -> Void = { recoveryText in
                // Terminals and IDE shells take the clipboard path below unchanged — no AX direct set
                // (a terminal's AX mirror is a rendered screen, not an editable field), and no
                // synthesised bracketed-paste markers.
                //
                // Bracketed paste is a terminal→pty protocol, not clipboard content: when the shell
                // enables mode 2004 the *terminal emulator* wraps whatever is pasted, at paste time.
                // Delivery here is a synthetic ⌘V, so markers added to the payload land **inside** that
                // wrapper and the shell inserts them as literal text — `[200~…[201~` on the command
                // line, seen in cmux. A host that does not implement bracketed paste shows the same
                // garbage, and the pasted newline the markers were meant to neutralise executes anyway.
                // There is no receiver for which wrapping here is correct, so the payload is the
                // snippet text, byte for byte, everywhere.

                // Weak-AX apps and shells: skip direct AX set (same false-success class as range
                // replace, and the same predicate).
                if InjectionPlanner.mayWriteViaAX(shellLike: shellLike, preferHID: preferHID),
                   self.ax.attemptAXDirectInjection(
                       text: recoveryText,
                       bundleID: context.frontBundleID,
                       focus: focus
                   ) {
                    // #region agent log
                    TextInjectionPipeline.debugLogInject(
                        hypothesisId: "M3",
                        message: "inject path",
                        data: ["frontmostBundle": frontBundle, "path": "axDirect", "outcome": "succeeded"]
                    )
                    // #endregion
                    self.positionCursorIfNeeded(
                        text: textToInject,
                        cursorOffset: cursorOffset,
                        totalUTF16Length: totalUTF16,
                        allowHID: true,
                        bundleID: context.frontBundleID,
                        focus: focus,
                        shouldContinue: canProceedAfterMutation
                    ) { placement in
                        self.hid.postTrailingKeys(keysToPress, shouldContinue: canProceedAfterMutation)
                        self.finishSucceeded(
                            outcome: .succeeded,
                            path: "axDirect",
                            context: context,
                            injectedText: textToInject,
                            undoable: resolved.undoable && placement.caretKnown,
                            cursorOffset: placement.offset,
                            completion: completion
                        )
                    }
                    return
                }

                let hidPasteBaseline = self.verifier.captureFocusedTextObservation(focus: focus)
                self.clipboard.pasteViaClipboardDetailed(
                    text: recoveryText,
                    expectedText: recoveryText,
                    baseline: hidPasteBaseline,
                    focus: focus,
                    bundleID: context.frontBundleID,
                    windowTitle: context.windowTitle,
                    browserURL: context.browserURL,
                    focusedRole: focusedRole,
                    followVouchedReplacement: { self.vouchedPasteTarget(context) },
                    publicationGate: context.request.publicationGate,
                    additionalRepresentations: resolved.richRepresentations,
                    trace: context.trace,
                    shouldContinue: canProceedAfterMutation,
                    completion: { report in
                        context.trace?.endPasteHold()
                        // #region agent log
                        TextInjectionPipeline.debugLogInject(
                            hypothesisId: "M4",
                            message: "inject path",
                            data: [
                                "frontmostBundle": frontBundle,
                                "path": "hidPaste",
                                "result": TextInjectionPipeline.pasteResultLabel(report.result)
                            ]
                        )
                        // #endregion
                        self.finishPasteDelivery(
                            report: report,
                            expectedText: recoveryText,
                            undoText: textToInject,
                            baseline: hidPasteBaseline,
                            context: context,
                            focusedRole: focusedRole,
                            path: "hidPaste",
                            cursorOffset: cursorOffset,
                            totalUTF16Length: totalUTF16,
                            trailingKeys: keysToPress,
                            completion: completion
                        )
                    }
                )
            }
            let deliveryRoute = InjectionPlanner.deliveryRoute(
                bundleID: context.frontBundleID,
                text: textToInject,
                shellLike: shellLike,
                isRichPaste: isRichPaste,
                underSecureInput: false,
                policy: resolvedBackend
            )
            switch deliveryRoute.backend {
            case .nothing:
                self.finishSucceeded(
                    outcome: .succeeded,
                    path: "eraseOnly",
                    context: context,
                    injectedText: textToInject,
                    undoable: resolved.undoable,
                    completion: completion
                )
                return
            case .unicode:
                if let events = HIDKeyPoster.unicodeInsertEvents(for: textToInject) {
                    self.hid.postUnicodeInsertAsync(
                        events,
                        keystrokeDelayMs: resolvedPolicy.keystrokeDelayMs,
                        shouldContinue: canProceedAfterMutation
                    ) { posted in
                        // A full post that stays `postedUnverified` is the success path.
                        // `posted == 0` falls through with the whole expansion, same as a host that
                        // never took the unicode path. A partial post has already typed a prefix, so
                        // the recovery below inserts only the events that did not post.
                        if posted == events.count, posted > 0 {
                            self.positionCursorIfNeeded(
                                text: textToInject,
                                cursorOffset: deliveryRoute.allowsCursorPlacement ? cursorOffset : nil,
                                totalUTF16Length: totalUTF16,
                                allowHID: true,
                                bundleID: context.frontBundleID,
                                focus: focus,
                                shouldContinue: canProceedAfterMutation
                            ) { placement in
                                self.hid.postTrailingKeys(keysToPress, shouldContinue: canProceedAfterMutation)
                                self.finishSucceeded(
                                    outcome: .postedUnverified,
                                    path: "unicodeInsert",
                                    context: context,
                                    injectedText: textToInject,
                                    undoable: resolved.undoable && placement.caretKnown,
                                    cursorOffset: placement.offset,
                                    completion: completion
                                )
                            }
                            return
                        }
                        if posted > 0 {
                            guard let suffix = Self.unpostedUnicodeText(events, posted: posted) else {
                                // The tail is not clipboard text. Pasting the whole expansion would
                                // insert the landed prefix a second time, and undo of that string
                                // would not match the field. Record nothing.
                                PermissionCoordinator.shared.recordInjectOutcome(
                                    .failedSilent, refuseContext: nil, path: "unicodeInsert"
                                )
                                completion(.failedSilent)
                                return
                            }
                            continueAfterUnicode(suffix)
                            return
                        }
                        continueAfterUnicode(textToInject)
                    }
                    return
                }
                continueAfterUnicode(textToInject)
            case .clipboard:
                continueAfterUnicode(textToInject)
            }
        }

        func beginGuardedErase() {
            let resolvedHoldTimeout = PasteboardBroker.effectiveHoldTimeout(
                for: resolved.richRepresentations,
                baseHoldTimeout: timing.holdTimeout(bundleID: context.frontBundleID),
                restoreDelay: InjectTimingStore.blindRestoreDelay(payloadBytes: textToInject.utf8.count)
            )
            let postPasteSettle = timing.postPasteSettleDelay(bundleID: context.frontBundleID)
            let cursorArrowCount: Int
            if let offset = cursorOffset, offset >= 0, offset < totalUTF16 {
                cursorArrowCount = HIDKeyPoster.leftArrowCount(
                    text: textToInject,
                    utf16OffsetFromEnd: totalUTF16 - offset
                )
            } else {
                cursorArrowCount = 0
            }
            let pacedKeystrokeCount = resolvedPolicy.keystrokeDelayMs > 0 ? textToInject.count : 0
            let deliveryBudget = Self.expectedPasteDeliveryBudget(
                backspaceCount: erasePlan.backspaceCount,
                backspaceDelayMs: resolvedPolicy.backspaceDelayMs,
                holdTimeout: resolvedHoldTimeout,
                postPasteSettleDelay: postPasteSettle,
                cursorArrowCount: cursorArrowCount,
                pacedKeystrokeCount: pacedKeystrokeCount,
                keystrokeDelayMs: resolvedPolicy.keystrokeDelayMs
            )
            context.request.onDeliveryBudgetCommitted?(deliveryBudget)

            context.trace?.beginErase()
            eraser.performGuardedErase(
                plan: erasePlan,
                focus: focus,
                afterPossibleWrite: attemptedAXWrite,
                insertionPointFollowsExpectedText: context.eraseCaretVouched,
                intent: context.purpose.eraseIntent,
                backspaceDelayMs: resolvedPolicy.backspaceDelayMs,
                canProceed: canProceed,
                postingContinue: postingContinue,
                onUnverifiableAfterWrite: { why in
                    // Self-healing: an attempted AX write left the field unreadable even after the
                    // settle retry — the Chromium/Electron signature (a fresh web-app shell hits
                    // this on its very first expansion). Strikes escalate rather than condemn
                    // outright: a transient (focus stolen mid-inject) looks identical on one
                    // observation, and a wrong condemnation is effectively permanent. The second
                    // strike condemns, so a genuinely broken shell heals on the user's next retry
                    // and every expansion after that skips the AX write for the HID paste path.
                    // `.mismatch` never reaches here, so a moved caret cannot strike a healthy app.
                    guard let bundleID = context.frontBundleID, !bundleID.isEmpty else { return }
                    let safeBundleID = DevTypeLog.boundedPublicIdentifier(bundleID, label: "bundleID")
                    let safeWhy = DevTypeLog.boundedPublicIdentifier(why, label: "eraseOutcome")
                    switch AXWriteCapabilityStore.shared.recordUnverifiableAfterWrite(
                        bundleID: bundleID,
                        role: focusedRole
                    ) {
                    case .struck(let count):
                        DevTypeLog.inject.notice(
                            "[Inject] unverifiable after AX write (\(safeWhy, privacy: .public)) — strike \(count, privacy: .public)/\(AXWriteCapabilityStore.unverifiableStrikesToCondemn, privacy: .public) for \(safeBundleID, privacy: .public)"
                        )
                    case .condemned:
                        DevTypeLog.inject.notice(
                            "[Inject] unverifiable after AX write (\(safeWhy, privacy: .public)) — verdict learned for \(safeBundleID, privacy: .public); this expansion is refused, the next uses HID paste"
                        )
                    case .alreadyCondemned:
                        break
                    }
                },
                elementAfterContinue: { context.focusedElement }
            ) { erased in
                context.trace?.endErase()
                afterErase(erased, settleAttempt: 0)
            }
        }

        guard let pendingAXWrite = unconfirmedAXWrite else {
            beginGuardedErase()
            return
        }
        AXSettleRetry.live.afterSettle {
            switch self.ax.confirmRangeReplace(pendingAXWrite) {
            case .replaced:
                finishAXRange()
            default:
                // Provably did not land (the writer has restored the selection and recorded the
                // verdict): the same fallback a condemned write has always taken, without the AX
                // direct insert afterwards.
                preferHID = true
                beginGuardedErase()
            }
        }
    }

    private struct ResolvedSegment {
        enum Kind {
            case text(String, richRepresentations: [(NSPasteboard.PasteboardType, Data)])
            case key(String)
        }
        let kind: Kind
    }

    /// The text one inject delivers, resolved once: the caller's pre-resolved text or the
    /// rendered macros, the caret offset, the ordered segments, and the `%key:` keys.
    private struct ResolvedText {
        let text: String
        let cursorOffset: Int?
        let trailingKeys: [String]
        let richRepresentations: [(NSPasteboard.PasteboardType, Data)]
        let segments: [ResolvedSegment]
        let hasKeySegments: Bool
        let isMultiSegment: Bool

        init(
            text: String,
            cursorOffset: Int?,
            trailingKeys: [String],
            richRepresentations: [(NSPasteboard.PasteboardType, Data)] = [],
            segments: [ResolvedSegment] = [],
            hasKeySegments: Bool? = nil,
            isMultiSegment: Bool = false
        ) {
            self.text = text
            self.cursorOffset = cursorOffset
            self.trailingKeys = trailingKeys
            self.richRepresentations = richRepresentations
            self.segments = segments
            self.hasKeySegments = hasKeySegments ?? !trailingKeys.isEmpty
            self.isMultiSegment = isMultiSegment
        }

        var totalUTF16: Int { text.utf16.count }

        /// §3.1: whether the delivered end state supports an undo point at all.
        var undoable: Bool {
            ExpansionUndoPolicy.undoPointAllowed(
                trailingKeys: trailingKeys,
                cursorOffset: cursorOffset,
                totalUTF16: totalUTF16,
                hasKeySegments: hasKeySegments
            )
        }
    }

    private static func compileResolvedSegments(
        _ rawSegments: [ExpansionSegment],
        isMarkdownFormatted: Bool,
        forcePlainText: Bool
    ) -> [ResolvedSegment] {
        rawSegments.map { segment in
            switch segment {
            case .key(let name):
                return ResolvedSegment(kind: .key(name))
            case .text(let value, let ranges):
                if isMarkdownFormatted, !value.isEmpty, forcePlainText {
                    let plain = MarkdownRichTextCompiler.compilePlainTextWithOffsetMap(value, literalRanges: ranges)
                    return ResolvedSegment(kind: .text(plain.plainText, richRepresentations: []))
                }
                if isMarkdownFormatted, !value.isEmpty {
                    let compiled = MarkdownRichTextCompiler.compile(value, literalRanges: ranges)
                    return ResolvedSegment(
                        kind: .text(compiled.plainText, richRepresentations: compiled.richRepresentations)
                    )
                }
                return ResolvedSegment(kind: .text(value, richRepresentations: []))
            }
        }
    }

    /// Refusal reason kept for compatibility with structured refusal telemetry (`InjectRefusalKind`).
    public static var inlineKeyRefusalMessage: String {
        LocalizationManager.shared.s(inlineKeyRefusalMessageKey)
    }

    static let inlineKeyRefusalMessageKey = "inject.refused.inlineKey"

    /// Renders the snippet (unless the caller already did) and refuses an inject that cannot
    /// proceed: a macro failure, a fill-in that was never presented, or an empty body with no
    /// caret marker or key segments. `nil` means the inject was refused and `completion` already ran.
    private func resolveText(
        context: InjectContext,
        completion: @escaping InjectionCompletion
    ) -> ResolvedText? {
        let swallowed = context.swallowed
        // Snapshot clipboard before any paste mutate when macros need it.
        let clipboardArg = context.clipboardOverride

        if context.snippet.isRTFDFormatted {
            context.trace?.beginRTFDLoad()
            let loadedAttributed = richTextStore.loadAttributedString(
                path: context.snippet.rtfdPath,
                in: context.snippet.mountOrigin?.richTextDirectory
            )
            context.trace?.endRTFDLoad()
            guard let attributed = loadedAttributed else {
                refuseInject(
                    "Rich-text attachment missing or unreadable",
                    path: "rtfdLoad",
                    swallowed: swallowed,
                    completion: completion
                )
                return nil
            }
            context.trace?.beginRTFCompile()
            let compiled = RTFDRichTextCompiler.compile(
                attributedString: attributed,
                fillValues: context.fillValues,
                lookup: context.snippetLookup ?? { _ in nil },
                richLookup: context.richSnippetLookup ?? { _ in nil },
                clipboardText: clipboardArg,
                context: context.renderContext,
                caseShape: context.caseShape,
                captures: context.captures
            )
            context.trace?.endRTFCompile()
            if let failure = compiled.failure {
                refuseInject(failure.message, path: "macroPreparation", swallowed: swallowed, completion: completion)
                return nil
            }
            if compiled.needsFillIn {
                refuseInject(
                    "Fill-in required — present FillInPanel before inject",
                    path: "fillInRequired",
                    swallowed: swallowed,
                    completion: completion
                )
                return nil
            }
            if compiled.hasInlineKey {
                refuseInject(
                    Self.inlineKeyRefusalMessage,
                    path: InjectRefusalKind.inlineKeyRefusalPath,
                    swallowed: swallowed,
                    completion: completion
                )
                return nil
            }
            let forcePlainText = policyStore.resolvedPolicy(
                for: context.frontBundleID,
                windowTitle: context.windowTitle,
                browserURL: context.browserURL
            ).forcePlainText
            let isEmptyRTFD = (forcePlainText || compiled.attributedString.length == 0)
                && InjectionPlanner.emptyExpansionDecision(
                    text: compiled.plainText,
                    cursorOffset: compiled.cursorOffset
                ) == .refuse
            if isEmptyRTFD {
                refuseInject(
                    "Expansion resolved to empty text — leaving the trigger in place",
                    path: "emptyExpansion",
                    swallowed: swallowed,
                    completion: completion
                )
                return nil
            }
            return ResolvedText(
                text: compiled.plainText,
                cursorOffset: compiled.cursorOffset,
                trailingKeys: compiled.trailingKeys,
                richRepresentations: forcePlainText ? [] : compiled.richRepresentations
            )
        }

        let cursorOffset: Int?
        let textToInject: String
        let keysToPress: [String]
        let literalRanges: [NSRange]
        let rawSegments: [ExpansionSegment]
        if let preResolvedText = context.preResolvedText {
            textToInject = preResolvedText
            cursorOffset = context.preResolvedCursorOffset
            keysToPress = context.trailingKeys
            literalRanges = context.preResolvedLiteralRanges
            if let preSegments = context.preResolvedSegments {
                rawSegments = preSegments
            } else {
                var synthesized: [ExpansionSegment] = []
                if !preResolvedText.isEmpty {
                    synthesized.append(.text(preResolvedText, literalRanges: literalRanges))
                }
                for key in keysToPress {
                    synthesized.append(.key(key))
                }
                rawSegments = synthesized
            }
        } else {
            let lookup = context.snippetLookup ?? { _ in nil }
            let expanded = MacroRenderer.expand(
                content: context.snippet.replacementText,
                fillValues: [:],
                lookup: lookup,
                clipboardText: clipboardArg
            )
            if let failure = expanded.failure {
                refuseInject(failure.message, path: "macroPreparation", swallowed: swallowed, completion: completion)
                return nil
            }
            if expanded.needsFillIn {
                refuseInject(
                    "Fill-in required — present FillInPanel before inject",
                    path: "fillInRequired",
                    swallowed: swallowed,
                    completion: completion
                )
                return nil
            }
            textToInject = expanded.text
            cursorOffset = expanded.cursorOffset
            keysToPress = expanded.trailingKeys
            literalRanges = expanded.literalRanges
            rawSegments = expanded.segments
        }
        let hasKeySegments = rawSegments.contains(where: \.isKey) || !keysToPress.isEmpty
        if InjectionPlanner.emptyExpansionDecision(
            text: textToInject,
            cursorOffset: cursorOffset,
            hasKeySegments: hasKeySegments
        ) == .refuse {
            refuseInject(
                "Expansion resolved to empty text — leaving the trigger in place",
                path: "emptyExpansion",
                swallowed: swallowed,
                completion: completion
            )
            return nil
        }
        if Self.exceedsKeySegmentLimit(segments: rawSegments, trailingKeys: keysToPress) {
            refuseInject(
                "Snippet presses more than \(Self.maximumKeySegments) keys — leaving the trigger in place",
                path: "keyMacroLimit",
                swallowed: swallowed,
                completion: completion
            )
            return nil
        }
        let isMultiSegment = Self.requiresMultiSegmentExecution(rawSegments)
        // A secret is never typed segment by segment: a Tab could land the password in whatever
        // field takes focus next. Same refusal as the secure paste path.
        if isMultiSegment, context.snippet.isSecret {
            refuseInject(
                Self.inlineKeyRefusalMessage,
                path: InjectRefusalKind.inlineKeyRefusalPath,
                swallowed: swallowed,
                completion: completion
            )
            return nil
        }
        if isMultiSegment {
            if context.snippet.isMarkdownFormatted {
                context.trace?.beginRTFCompile()
            }
            let compiledSegments = Self.compileResolvedSegments(
                rawSegments,
                isMarkdownFormatted: context.snippet.isMarkdownFormatted,
                forcePlainText: context.snippet.isMarkdownFormatted
                    && policyStore.resolvedPolicy(
                        for: context.frontBundleID,
                        windowTitle: context.windowTitle,
                        browserURL: context.browserURL
                    ).forcePlainText
            )
            if context.snippet.isMarkdownFormatted {
                context.trace?.endRTFCompile()
            }
            return ResolvedText(
                text: textToInject,
                cursorOffset: cursorOffset,
                trailingKeys: keysToPress,
                richRepresentations: [],
                segments: compiledSegments,
                hasKeySegments: hasKeySegments,
                isMultiSegment: true
            )
        }
        if context.snippet.isMarkdownFormatted {
            let forcePlainText = policyStore.resolvedPolicy(
                for: context.frontBundleID,
                windowTitle: context.windowTitle,
                browserURL: context.browserURL
            ).forcePlainText
            context.trace?.beginRTFCompile()
            if forcePlainText {
                let compiled = MarkdownRichTextCompiler.compilePlainTextWithOffsetMap(
                    textToInject,
                    literalRanges: literalRanges
                )
                context.trace?.endRTFCompile()
                let projectedCursor = cursorOffset.map { compiled.projectCursorOffset($0) }
                return ResolvedText(
                    text: compiled.plainText,
                    cursorOffset: projectedCursor,
                    trailingKeys: keysToPress,
                    richRepresentations: []
                )
            }
            let compiled = MarkdownRichTextCompiler.compile(
                textToInject,
                literalRanges: literalRanges
            )
            context.trace?.endRTFCompile()
            let projectedCursor = cursorOffset.map { compiled.projectCursorOffset($0) }
            return ResolvedText(
                text: compiled.plainText,
                cursorOffset: projectedCursor,
                trailingKeys: keysToPress,
                richRepresentations: compiled.richRepresentations,
                hasKeySegments: hasKeySegments,
                isMultiSegment: false
            )
        }
        return ResolvedText(
            text: textToInject,
            cursorOffset: cursorOffset,
            trailingKeys: keysToPress,
            hasKeySegments: hasKeySegments,
            isMultiSegment: false
        )
    }

    /// Executes an ordered multi-segment expansion sequentially after a single guarded trigger erase.
    ///
    /// Each text segment re-resolves the currently focused element and delivers through the existing
    /// Unicode, AX direct, or clipboard path; clipboard segments share one outer `ClipboardSession`
    /// so the user's clipboard is saved once before the first clipboard segment and restored once
    /// after the final segment (or immediately on cancellation). Focus movement between fields inside
    /// the same application is allowed, while switching apps, typing, pressing Escape, or revoking
    /// Post Events stops execution immediately.
    ///
    /// Two rules keep a key from acting on text that may not be there:
    /// - A text segment whose delivery is not confirmed (a Unicode post, or a paste AX could not
    ///   read back) is followed by a key only when `PostPasteActionCoordinator` — the one owner of
    ///   "keys after a paste we cannot confirm" — allows it for this app. Otherwise the run stops.
    /// - After a key that can move focus, the next text segment goes in only when the newly focused
    ///   element is an editable, non-secure text element (`multiSegmentTextTargetAllowed`). A Tab
    ///   that lands on a button or a password field ends the run instead of pasting into it.
    ///
    /// Every stop before the last segment is an abandoned partial fill: it completes `.failedSilent`
    /// (never a success, never an undo point), which the expansion announcer reports.
    private func executeMultiSegmentExpansion(
        context: InjectContext,
        resolved: ResolvedText,
        shellLike: Bool,
        focus: FocusedElementSource,
        beforeMutation canProceed: @escaping () -> Bool,
        afterMutation canProceedAfterMutation: @escaping () -> Bool,
        duringPost postingContinue: @escaping () -> Bool,
        completion: @escaping InjectionCompletion
    ) {
        let swallowed = context.swallowed
        let segments = resolved.segments
        guard !segments.isEmpty else {
            context.trace?.cancel()
            refuseInject(
                "Expansion resolved to empty segments — leaving the trigger in place",
                path: "emptyExpansion",
                swallowed: swallowed,
                completion: completion
            )
            return
        }
        let resolvedPolicy = policyStore.resolvedPolicy(
            for: context.frontBundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL
        )
        let resolvedBackend = resolvedPolicy.backend
        let frontBundle = context.frontBundleID ?? ""
        let isAXOpaqueHost = context.focusedElement == nil
            || AXWriteCapabilityStore.shared.shouldSkipAXSelectedText(bundleID: frontBundle)
            || InjectTiming.postPasteHostClass(for: context.frontBundleID) != .generic
        _ = shellLike

        let multiSegmentBudget = expectedMultiSegmentDeliveryBudget(
            eraseBackspaceCount: context.erasePlan.backspaceCount,
            segments: segments,
            bundleID: context.frontBundleID,
            resolvedPolicy: resolvedPolicy
        )
        context.request.onDeliveryBudgetCommitted?(multiSegmentBudget)

        let startSegments = {
            var clipboardSession: PasteboardBroker.ClipboardSession?
            var anyUnverified = false
            var focusMayHaveMoved = false

            let segmentContinue: () -> Bool = {
                self.canContinueMultiSegment(context)
            }

            func conclude(
                outcome: PermissionCoordinator.InjectOutcome,
                path: String,
                abandoned: Bool = false
            ) {
                context.trace?.endPasteHold()
                let finalize = {
                    if abandoned {
                        context.trace?.cancel()
                        PermissionCoordinator.shared.recordInjectOutcome(
                            outcome,
                            refuseContext: nil,
                            path: context.purpose.deliveryPath(path)
                        )
                        completion(outcome)
                        return
                    }
                    if context.replayKeptDelimiter, case .expansion = context.purpose {
                        _ = self.reinjectSwallowedKey(context.swallowed)
                    }
                    let deliveryPath = context.purpose.deliveryPath(path)
                    PermissionCoordinator.shared.recordInjectOutcome(
                        outcome,
                        refuseContext: nil,
                        path: deliveryPath
                    )
                    if case .expansion = context.purpose,
                       outcome == .succeeded || outcome == .postedUnverified,
                       let durations = context.trace?.finishDelivery() {
                        self.telemetry.recordStageLatency(durations, bundleID: context.frontBundleID)
                        let safeBundle = DevTypeLog.boundedPublicIdentifier(context.frontBundleID, label: "bundleID")
                        let totalMs = Int((durations.total * 1_000).rounded())
                        let axGateMs = Int((durations.axGate * 1_000).rounded())
                        let clipMs = Int((durations.clipboardRead * 1_000).rounded())
                        let macroMs = Int((durations.macroRender * 1_000).rounded())
                        let eraseMs = Int((durations.erase * 1_000).rounded())
                        let pasteHoldMs = Int((durations.pasteHold * 1_000).rounded())
                        let inlineKeyWaitMs = Int((durations.inlineKeyWait * 1_000).rounded())
                        DevTypeLog.inject.info(
                            "[Inject] latency app=\(safeBundle, privacy: .public) path=\(deliveryPath, privacy: .public) total=\(totalMs, privacy: .public)ms axGate=\(axGateMs, privacy: .public)ms clip=\(clipMs, privacy: .public)ms macro=\(macroMs, privacy: .public)ms erase=\(eraseMs, privacy: .public)ms pasteHold=\(pasteHoldMs, privacy: .public)ms inlineKeyWait=\(inlineKeyWaitMs, privacy: .public)ms"
                        )
                    }
                    // Key-bearing expansions are never undoable (`ExpansionUndoPolicy.undoPointAllowed`).
                    completion(outcome)
                }
                if let session = clipboardSession {
                    self.clipboard.endClipboardSession(session, completion: finalize)
                } else {
                    finalize()
                }
            }

            /// Moves on after text segment `index`. A confirmed segment, or one with no key after
            /// it, moves on at once; an unconfirmed one reaches a key only with the coordinator's leave.
            func advance(
                afterText index: Int,
                confirmed: Bool,
                unverifiedReason: PasteboardBroker.UnverifiedPasteReason = .axUnreadable
            ) {
                let next = index + 1
                if !confirmed { anyUnverified = true }
                guard !confirmed, next < segments.count, case .key = segments[next].kind else {
                    runSegment(at: next)
                    return
                }
                context.trace?.beginPostPaste()
                self.postPasteCoordinator.continueAfterUnverifiedSegment(
                    bundleID: context.frontBundleID,
                    unverifiedReason: unverifiedReason,
                    canContinue: segmentContinue,
                    proceed: {
                        context.trace?.endPostPaste()
                        runSegment(at: next)
                    },
                    stop: {
                        context.trace?.endPostPaste()
                        conclude(outcome: .failedSilent, path: "multiSegmentUnverifiedStop", abandoned: true)
                    }
                )
            }

            func runSegment(at index: Int) {
                guard index < segments.count else {
                    guard segmentContinue() else {
                        conclude(outcome: .postedUnverified, path: "multiSegmentAbandoned", abandoned: true)
                        return
                    }
                    conclude(outcome: anyUnverified ? .postedUnverified : .succeeded, path: "multiSegment")
                    return
                }

                guard segmentContinue() else {
                    conclude(outcome: .failedSilent, path: "multiSegmentCancelled", abandoned: true)
                    return
                }

                switch segments[index].kind {
                case .key(let keyName):
                    context.trace?.beginInlineKeyWait()
                    self.hid.postKeySpecAsync(keyName, shouldContinue: segmentContinue) { posted in
                        guard posted else {
                            context.trace?.endInlineKeyWait()
                            conclude(outcome: .failedSilent, path: "multiSegmentKeyFailed", abandoned: true)
                            return
                        }
                        let movesFocus = HIDKeyPoster.isFocusMovingKey(keyName)
                        if movesFocus { focusMayHaveMoved = true }
                        let delay = movesFocus
                            ? self.environment.inlineKeyFocusSettleDelay()
                            : self.environment.inlineKeyPostDelay()
                        if delay > 0 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                context.trace?.endInlineKeyWait()
                                runSegment(at: index + 1)
                            }
                        } else {
                            context.trace?.endInlineKeyWait()
                            runSegment(at: index + 1)
                        }
                    }

                case .text(let segText, let segRich):
                    if segText.isEmpty && segRich.isEmpty {
                        runSegment(at: index + 1)
                        return
                    }

                    // Re-resolve the active focused element before each text segment so focus
                    // movement from preceding keys (e.g. Tab) targets the newly focused field.
                    let liveElement = self.environment.focusedElement()
                    let liveRole = liveElement.flatMap { self.environment.focusedRole($0) }
                    if focusMayHaveMoved {
                        let secureInputNow = self.environment.secureInputActive()
                        let elementSecure = liveElement.map { self.environment.focusedElementSecure($0) } ?? false
                        let allowed = Self.multiSegmentTextTargetAllowed(
                            elementPresent: liveElement != nil,
                            role: liveRole,
                            isSecure: secureInputNow || elementSecure,
                            acceptsTextMutation: liveElement.flatMap { self.environment.acceptsTextMutation($0) },
                            allowOpaqueNilElement: isAXOpaqueHost && segmentContinue()
                        )
                        guard allowed else {
                            conclude(outcome: .failedSilent, path: "multiSegmentAbandoned", abandoned: true)
                            return
                        }
                        focusMayHaveMoved = false
                    }
                    let liveFocus = FocusedElementSource.resolved(liveElement)
                    let segShellLike = self.environment.isFrontmostShellLikeContext(focus: liveFocus)
                    let segIsRich = !segRich.isEmpty
                    let segPreferHID = segIsRich || resolvedBackend != .auto
                        || AXWriteCapabilityStore.shared.shouldSkipAXSelectedText(bundleID: frontBundle, role: liveRole)

                    let deliveryRoute = InjectionPlanner.deliveryRoute(
                        bundleID: context.frontBundleID,
                        text: segText,
                        shellLike: segShellLike,
                        isRichPaste: segIsRich,
                        underSecureInput: false,
                        policy: resolvedBackend
                    )

                    let continueSegmentAfterUnicode = {
                        if InjectionPlanner.mayWriteViaAX(shellLike: segShellLike, preferHID: segPreferHID),
                           self.ax.attemptAXDirectInjection(
                               text: segText,
                               bundleID: context.frontBundleID,
                               focus: liveFocus
                           ) {
                            advance(afterText: index, confirmed: true)
                            return
                        }

                        let session: PasteboardBroker.ClipboardSession
                        if let existing = clipboardSession {
                            session = existing
                        } else {
                            let created = self.clipboard.beginClipboardSession()
                            clipboardSession = created
                            session = created
                        }

                        let baseline = self.verifier.captureFocusedTextObservation(focus: liveFocus)
                        self.clipboard.pasteViaClipboardDetailed(
                            text: segText,
                            expectedText: segText,
                            baseline: baseline,
                            focus: liveFocus,
                            bundleID: context.frontBundleID,
                            windowTitle: context.windowTitle,
                            browserURL: context.browserURL,
                            focusedRole: liveRole,
                            publicationGate: .supersedesOwnPayload,
                            additionalRepresentations: segRich,
                            clipboardSession: session,
                            trace: context.trace,
                            shouldContinue: segmentContinue
                        ) { report in
                            context.trace?.endPasteHold()
                            switch report.result {
                            case .delivered:
                                advance(afterText: index, confirmed: true)
                            case .unavailable:
                                advance(
                                    afterText: index,
                                    confirmed: false,
                                    unverifiedReason: report.unverifiedReason ?? .axUnreadable
                                )
                            case .notPosted, .failed:
                                conclude(outcome: .failedSilent, path: "multiSegmentPasteFailed", abandoned: true)
                            }
                        }
                    }

                    if deliveryRoute.backend == .unicode,
                       let events = HIDKeyPoster.unicodeInsertEvents(for: segText) {
                        self.hid.postUnicodeInsertAsync(
                            events,
                            keystrokeDelayMs: resolvedPolicy.keystrokeDelayMs,
                            shouldContinue: segmentContinue
                        ) { posted in
                            if posted == events.count, posted > 0 {
                                // A Unicode post is never read back: unconfirmed.
                                advance(afterText: index, confirmed: false, unverifiedReason: .axUnreadable)
                                return
                            }
                            if posted > 0 {
                                conclude(outcome: .failedSilent, path: "multiSegmentUnicodePartial", abandoned: true)
                                return
                            }
                            continueSegmentAfterUnicode()
                        }
                        return
                    }

                    continueSegmentAfterUnicode()
                }
            }

            context.trace?.beginPasteHold()
            runSegment(at: 0)
        }

        if context.erasePlan.isEmpty {
            guard canProceed() else {
                context.trace?.cancel()
                refuseInject(
                    "Expansion cancelled — input or target application changed before multi-segment inject",
                    path: "eraseContextChanged",
                    swallowed: swallowed,
                    allowKeyReplay: false,
                    completion: completion
                )
                return
            }
            startSegments()
            return
        }

        context.trace?.beginErase()
        eraser.performGuardedErase(
            plan: context.erasePlan,
            focus: focus,
            afterPossibleWrite: false,
            insertionPointFollowsExpectedText: context.eraseCaretVouched,
            intent: context.purpose.eraseIntent,
            backspaceDelayMs: resolvedPolicy.backspaceDelayMs,
            canProceed: canProceed,
            postingContinue: postingContinue,
            elementAfterContinue: { context.focusedElement },
            completion: { erased in
                context.trace?.endErase()
                guard erased else {
                    context.trace?.cancel()
                    self.refuseInject(
                        "Trigger erase did not complete — field may hold a partial trigger",
                        path: "eraseIncomplete",
                        swallowed: swallowed,
                        allowKeyReplay: canProceedAfterMutation(),
                        refuseContext: .capture(
                            reason: "Trigger erase did not complete",
                            decision: context.gateDecision
                        ),
                        completion: completion
                    )
                    return
                }
                guard self.canContinueMultiSegment(context) else {
                    context.trace?.cancel()
                    self.refuseInject(
                        "Expansion cancelled — input or target application changed after trigger erase",
                        path: "multiSegmentCancelled",
                        swallowed: swallowed,
                        allowKeyReplay: false,
                        completion: completion
                    )
                    return
                }
                startSegments()
            }
        )
    }

    /// Computes the expected delivery duration for a multi-segment expansion (erase settle,
    /// per-segment paste/paced waits, post-paste settles before inline keys, and inline key delays).
    private func expectedMultiSegmentDeliveryBudget(
        eraseBackspaceCount: Int,
        segments: [ResolvedSegment],
        bundleID: String?,
        resolvedPolicy: ResolvedInjectionPolicy
    ) -> TimeInterval {
        var total = Self.expectedEraseSettleBudget(
            backspaceCount: eraseBackspaceCount,
            backspaceDelayMs: resolvedPolicy.backspaceDelayMs
        )
        let baseHoldTimeout = timing.holdTimeout(bundleID: bundleID)
        let postPasteSettle = timing.postPasteSettleDelay(bundleID: bundleID)
        let clampedKeyMs = InjectTiming.clampedKeystrokeDelayMs(resolvedPolicy.keystrokeDelayMs)

        for (index, segment) in segments.enumerated() {
            switch segment.kind {
            case .text(let segText, let segRich):
                guard !segText.isEmpty || !segRich.isEmpty else { continue }
                let holdTimeout = PasteboardBroker.effectiveHoldTimeout(
                    for: segRich,
                    baseHoldTimeout: baseHoldTimeout,
                    restoreDelay: InjectTimingStore.blindRestoreDelay(payloadBytes: segText.utf8.count)
                )
                let pasteWait = InjectTiming.prePasteSettleDelay
                    + 2 * InjectTiming.cmdVModifierGap
                    + holdTimeout
                    + InjectTiming.pasteDeliverySettleDelay
                let pacedWait = clampedKeyMs > 0
                    ? Double(segText.count) * Double(clampedKeyMs) / 1_000.0
                    : 0
                total += max(pasteWait, pacedWait)
                if index + 1 < segments.count, case .key = segments[index + 1].kind {
                    total += postPasteSettle
                }
            case .key(let keyName):
                let movesFocus = HIDKeyPoster.isFocusMovingKey(keyName)
                total += movesFocus
                    ? environment.inlineKeyFocusSettleDelay()
                    : environment.inlineKeyPostDelay()
                if let chord = HIDKeyPoster.parseKeySpec(keyName), !chord.modifiers.isEmpty {
                    total += 2 * InjectTiming.cmdVModifierGap
                }
            }
        }
        return total
    }

    /// Image snippets bypass all text/AX paths: erase the trigger with HID backspaces, then
    /// paste the image through the clipboard.
    private func performImageInject(
        context: InjectContext,
        focus: FocusedElementSource,
        beforeMutation canProceed: @escaping () -> Bool,
        afterMutation canProceedAfterMutation: @escaping () -> Bool,
        duringPost postingContinue: @escaping () -> Bool,
        completion: @escaping InjectionCompletion
    ) {
        let swallowed = context.swallowed
        guard environment.canPostEvents() else {
            refuseInject(
                "Image expansion requires Post Events (clipboard paste)",
                path: "imagePaste",
                swallowed: swallowed,
                completion: completion
            )
            return
        }
        context.trace?.beginImageLoad()
        let loadedImage = imageStore.loadImage(
            path: context.snippet.imagePath,
            in: context.snippet.mountOrigin?.imagesDirectory
        )
        context.trace?.endImageLoad()
        guard let image = loadedImage else {
            refuseInject(
                "Image attachment missing or unreadable",
                path: "imagePaste",
                swallowed: swallowed,
                completion: completion
            )
            return
        }
        let resolvedBackspaceDelayMs = policyStore.resolvedPolicy(
            for: context.frontBundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL
        ).backspaceDelayMs
        let imageBudget = Self.expectedPasteDeliveryBudget(
            backspaceCount: context.erasePlan.backspaceCount,
            backspaceDelayMs: resolvedBackspaceDelayMs,
            holdTimeout: max(InjectTiming.imageDeliveryHoldTimeout, InjectTiming.imageRestoreDelayFloor)
        )
        context.request.onDeliveryBudgetCommitted?(imageBudget)
        context.trace?.beginErase()
        eraser.performGuardedErase(
            plan: context.erasePlan,
            focus: focus,
            backspaceDelayMs: resolvedBackspaceDelayMs,
            canProceed: canProceed,
            postingContinue: postingContinue,
            elementAfterContinue: { context.focusedElement },
            completion: { erased in
                context.trace?.endErase()
                guard erased else {
                    self.refuseInject(
                        "Trigger erase did not complete — field may hold a partial trigger",
                        path: "eraseIncomplete",
                        swallowed: swallowed,
                        allowKeyReplay: canProceedAfterMutation(),
                        refuseContext: .capture(
                            reason: "Trigger erase did not complete",
                            decision: context.gateDecision
                        ),
                        completion: completion
                    )
                    return
                }
                if !canProceedAfterMutation() {
                    switch self.adoptVouchedContinuation(
                        context,
                        rangeGate: .afterMutation,
                        checkRange: false,
                        continuation: .beforeInsertion
                    ) {
                    case .proceed, .retarget:
                        break
                    case .refuse(let refusal):
                        self.refuseInject(
                            refusal.reason,
                            path: refusal.path,
                            swallowed: swallowed,
                            allowKeyReplay: false,
                            refuseContext: .capture(
                                reason: refusal.reason,
                                decision: context.gateDecision,
                                targetMismatch: refusal.recordedMismatch
                            ),
                            completion: completion
                        )
                        return
                    }
                }
                let focus = FocusedElementSource.resolved(context.focusedElement)
                self.clipboard.pasteImageViaClipboard(
                    image: image,
                    imagePath: context.snippet.imagePath,
                    imagesDirectory: context.snippet.mountOrigin?.imagesDirectory,
                    bundleID: context.frontBundleID,
                    windowTitle: context.windowTitle,
                    browserURL: context.browserURL,
                    focus: focus,
                    publicationGate: context.request.publicationGate,
                    trace: context.trace,
                    shouldContinue: canProceedAfterMutation
                ) { result in
                    context.trace?.endPasteHold()
                    guard canProceedAfterMutation() else {
                        self.finishAbandonedPaste(result: result, path: "imagePasteAbandoned", completion: completion)
                        return
                    }
                    // §3.4: the image path now reports what it actually observed instead of
                    // "posted, therefore succeeded".
                    let outcome: PermissionCoordinator.InjectOutcome
                    switch result {
                    case .delivered:
                        outcome = .succeeded
                    case .unavailable:
                        outcome = .postedUnverified
                    case .notPosted, .failed:
                        outcome = .failedSilent
                    }
                    PermissionCoordinator.shared.recordInjectOutcome(
                        outcome,
                        refuseContext: nil,
                        path: "imagePaste"
                    )
                    if case .expansion = context.purpose,
                       outcome == .succeeded || outcome == .postedUnverified {
                        if !context.replayKeptDelimiter,
                           ExpansionUndoPolicy.imageUndoPointAllowed(outcome: outcome) {
                            self.rememberExpansion(
                                context: context,
                                injectedText: "",
                                isImageExpansion: true
                            )
                        }
                        if let durations = context.trace?.finishDelivery() {
                            self.telemetry.recordStageLatency(durations, bundleID: context.frontBundleID)
                            let safeBundle = DevTypeLog.boundedPublicIdentifier(context.frontBundleID, label: "bundleID")
                            let totalMs = Int((durations.total * 1_000).rounded())
                            let axGateMs = Int((durations.axGate * 1_000).rounded())
                            let imageLoadMs = Int((durations.imageLoad * 1_000).rounded())
                            let eraseMs = Int((durations.erase * 1_000).rounded())
                            let pasteHoldMs = Int((durations.pasteHold * 1_000).rounded())
                            DevTypeLog.inject.info(
                                "[Inject] latency app=\(safeBundle, privacy: .public) path=imagePaste total=\(totalMs, privacy: .public)ms axGate=\(axGateMs, privacy: .public)ms imageLoad=\(imageLoadMs, privacy: .public)ms erase=\(eraseMs, privacy: .public)ms pasteHold=\(pasteHoldMs, privacy: .public)ms"
                            )
                        }
                    }
                    completion(outcome)
                }
            }
        )
    }

    /// Explicit Inline Search / hotkey path: HID clipboard Cmd+V only (never AX).
    /// Bypasses live Secure Input, secure-field, and missing-focus-under-SI refuses.
    ///
    /// A selection replace (`replacesSelection`) is not left fire-and-forget: the selection was
    /// confirmed carefully, and the ⌘V that follows is the one step nothing used to watch. See
    /// `witnessReplacement`. `operationIsCurrent` is the operation half of `shouldContinue` — the
    /// part that says the user did not cancel, supersede or type, as opposed to focus moving.
    /// Internal rather than private so a test can drive it against a scripted field.
    func injectSecureClipboardPasteOnMain(
        snippet: SnippetModel,
        clipboardOverride: String?,
        swallowed: SwallowedKey,
        preResolvedText: String?,
        preResolvedCursorOffset: Int? = nil,
        preResolvedLiteralRanges: [NSRange] = [],
        preResolvedSegments: [ExpansionSegment]? = nil,
        trailingKeys: [String],
        snippetLookup: ((String) -> String?)?,
        richSnippetLookup: ((String) -> NSAttributedString?)? = nil,
        fillValues: [Int: String] = [:],
        renderContext: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:],
        focus: FocusedElementSource,
        replacesSelection: Bool,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        shouldContinue: @escaping () -> Bool,
        operationIsCurrent: @escaping () -> Bool,
        completion: @escaping InjectionCompletion
    ) {
        if snippet.isImageSnippet {
            refuseInject(
                "Secure clipboard paste does not support image snippets",
                path: "secureClipboardPaste",
                swallowed: swallowed,
                completion: completion
            )
            return
        }

        let clipboardArg = clipboardOverride
        // One operation for the plain expansion below and a rich-text compile further down, so a
        // counter or random value in an RTFD snippet is reserved once, not once per render.
        let operationContext = renderContext ?? MacroRenderContext(clipboardText: clipboardArg ?? "")
        let rawTextToInject: String
        let rawCursorOffset: Int?
        let keysToPress: [String]
        let literalRanges: [NSRange]
        let rawSegments: [ExpansionSegment]
        if let preResolvedText {
            rawTextToInject = preResolvedText
            rawCursorOffset = preResolvedCursorOffset
            keysToPress = trailingKeys
            literalRanges = preResolvedLiteralRanges
            if let preResolvedSegments {
                rawSegments = preResolvedSegments
            } else {
                var synthesized: [ExpansionSegment] = []
                if !preResolvedText.isEmpty {
                    synthesized.append(.text(preResolvedText, literalRanges: literalRanges))
                }
                for key in trailingKeys {
                    synthesized.append(.key(key))
                }
                rawSegments = synthesized
            }
        } else {
            let lookup = snippetLookup ?? { _ in nil }
            let expanded = MacroRenderer.expand(
                content: snippet.replacementText,
                fillValues: [:],
                lookup: lookup,
                clipboardText: clipboardArg,
                context: operationContext
            )
            if let failure = expanded.failure {
                refuseInject(failure.message, path: "macroPreparation", swallowed: swallowed, completion: completion)
                return
            }
            if expanded.needsFillIn {
                refuseInject(
                    "Fill-in required — present FillInPanel before inject",
                    path: "secureClipboardPaste",
                    swallowed: swallowed,
                    completion: completion
                )
                return
            }
            rawTextToInject = expanded.text
            rawCursorOffset = expanded.cursorOffset
            keysToPress = expanded.trailingKeys
            literalRanges = expanded.literalRanges
            rawSegments = expanded.segments
        }

        // The secure paste path (Inline Search, the palette, hotkeys, AI results) delivers one
        // payload with Secure Input allowed. A key between two pieces of it could move a password
        // into whatever field takes focus, so an inline `%key:` is refused here, before any
        // mutation; trailing keys keep working.
        if Self.requiresMultiSegmentExecution(rawSegments) {
            refuseInject(
                Self.inlineKeyRefusalMessage,
                path: InjectRefusalKind.inlineKeyRefusalPath,
                swallowed: swallowed,
                completion: completion
            )
            return
        }
        if Self.exceedsKeySegmentLimit(segments: rawSegments, trailingKeys: keysToPress) {
            refuseInject(
                "Snippet presses more than \(Self.maximumKeySegments) keys — refused",
                path: "keyMacroLimit",
                swallowed: swallowed,
                completion: completion
            )
            return
        }

        let underSecureInput = environment.secureInputActive()
        let frontBundleID = environment.frontmostApp().bundleIdentifier
        let frontBundle = frontBundleID ?? "nil"
        let resolvedPolicy = policyStore.resolvedPolicy(
            for: frontBundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        )

        let textToInject: String
        let cursorOffset: Int?
        let richRepresentations: [(NSPasteboard.PasteboardType, Data)]
        if snippet.isRTFDFormatted {
            guard let attributed = richTextStore.loadAttributedString(
                path: snippet.rtfdPath,
                in: snippet.mountOrigin?.richTextDirectory
            ) else {
                refuseInject(
                    "Rich-text attachment missing or unreadable",
                    path: "rtfdLoad",
                    swallowed: swallowed,
                    completion: completion
                )
                return
            }
            let compiled = RTFDRichTextCompiler.compile(
                attributedString: attributed,
                fillValues: fillValues,
                lookup: snippetLookup ?? { _ in nil },
                richLookup: richSnippetLookup ?? { _ in nil },
                clipboardText: clipboardArg,
                context: operationContext,
                caseShape: caseShape,
                captures: captures
            )
            if let failure = compiled.failure {
                refuseInject(failure.message, path: "macroPreparation", swallowed: swallowed, completion: completion)
                return
            }
            if compiled.needsFillIn {
                refuseInject(
                    "Fill-in required — present FillInPanel before inject",
                    path: "secureClipboardPaste",
                    swallowed: swallowed,
                    completion: completion
                )
                return
            }
            if compiled.hasInlineKey {
                refuseInject(
                    Self.inlineKeyRefusalMessage,
                    path: InjectRefusalKind.inlineKeyRefusalPath,
                    swallowed: swallowed,
                    completion: completion
                )
                return
            }
            textToInject = compiled.plainText
            cursorOffset = compiled.cursorOffset
            richRepresentations = resolvedPolicy.forcePlainText
                ? []
                : compiled.richRepresentations
        } else if snippet.isMarkdownFormatted {
            if resolvedPolicy.forcePlainText {
                let compiled = MarkdownRichTextCompiler.compilePlainTextWithOffsetMap(
                    rawTextToInject,
                    literalRanges: literalRanges
                )
                textToInject = compiled.plainText
                cursorOffset = rawCursorOffset.map { compiled.projectCursorOffset($0) }
                richRepresentations = []
            } else {
                let compiled = MarkdownRichTextCompiler.compile(
                    rawTextToInject,
                    literalRanges: literalRanges
                )
                textToInject = compiled.plainText
                cursorOffset = rawCursorOffset.map { compiled.projectCursorOffset($0) }
                richRepresentations = compiled.richRepresentations
            }
        } else {
            textToInject = rawTextToInject
            cursorOffset = rawCursorOffset
            richRepresentations = []
        }

        let shellLike = environment.isFrontmostShellLikeContext(focus: focus)
        let isRichPaste = !richRepresentations.isEmpty
        let deliveryRoute = InjectionPlanner.deliveryRoute(
            bundleID: frontBundleID,
            text: textToInject,
            shellLike: shellLike,
            isRichPaste: isRichPaste,
            underSecureInput: underSecureInput,
            policy: resolvedPolicy.backend
        )
        let effectiveCursorOffset = deliveryRoute.allowsCursorPlacement ? cursorOffset : nil
        let totalUTF16 = textToInject.utf16.count

        // #region agent log
        TextInjectionPipeline.debugLogInject(
            hypothesisId: "M4",
            message: "inject path",
            data: [
                "frontmostBundle": frontBundle,
                "path": "secureClipboardPaste",
                "underSecureInput": underSecureInput,
                "textLen": totalUTF16
            ]
        )
        // #endregion

        var pasteText = textToInject
        switch deliveryRoute.backend {
        case .nothing:
            guard shouldContinue() else {
                PermissionCoordinator.shared.recordInjectOutcome(
                    .failedSilent,
                    refuseContext: nil,
                    path: "secureClipboardPaste"
                )
                completion(.failedSilent)
                return
            }
            hid.postTrailingKeys(keysToPress, shouldContinue: shouldContinue)
            PermissionCoordinator.shared.recordInjectOutcome(
                .succeeded,
                refuseContext: nil,
                path: "secureClipboardPaste"
            )
            completion(.succeeded)
            return

        case .unicode:
            if let events = HIDKeyPoster.unicodeInsertEvents(for: textToInject) {
                let posted = hid.postUnicodeInsert(
                    events,
                    shouldContinue: shouldContinue
                )
                if posted == events.count, posted > 0 {
                    positionCursorIfNeeded(
                        text: textToInject,
                        cursorOffset: effectiveCursorOffset,
                        totalUTF16Length: totalUTF16,
                        allowHID: true,
                        bundleID: frontBundleID,
                        focus: focus,
                        shouldContinue: shouldContinue
                    ) { _ in
                        self.hid.postTrailingKeys(keysToPress, shouldContinue: shouldContinue)
                        PermissionCoordinator.shared.recordInjectOutcome(
                            .postedUnverified,
                            refuseContext: nil,
                            path: "secureUnicodeInsert"
                        )
                        completion(.postedUnverified)
                    }
                    return
                }
                if posted > 0 {
                    guard let suffix = Self.unpostedUnicodeText(events, posted: posted) else {
                        PermissionCoordinator.shared.recordInjectOutcome(
                            .failedSilent,
                            refuseContext: nil,
                            path: "secureUnicodeInsert"
                        )
                        completion(.failedSilent)
                        return
                    }
                    pasteText = suffix
                }
            }

        case .clipboard:
            break
        }

        // No AX verification for password fields (often unreadable). Longer hold under SI so
        // the user can press ⌘V if synthetic paste is dropped.
        //
        // §1.7: `completeBeforeRestore` releases the inject queue while our payload is still on the
        // pasteboard for up to `secureClipboardPasteHoldTimeout`. That is deliberate — the user may
        // need to press ⌘V themselves — and it is safe only because `PasteboardBroker` now tracks
        // ownership: the next expansion inherits this pending restore instead of snapshotting our
        // concealed payload as if it were the user's clipboard.
        //
        // A replace over a field AX can read is the exception to "no AX verification": the guard
        // proved the selection, and nothing proved the paste. With a baseline the broker runs its
        // hold loop (reads only, and a real answer releases the board at once), and the role it is
        // given is the field's own so the after-mutation gate treats a combo box as the unstable
        // node it is. Under Secure Input, or over a field that cannot be read, the call is the one
        // it always was: the fields that need this path are the ones AX cannot read.
        let focusedRole = focus.element.flatMap { environment.focusedRole($0) }
        let replaceBaseline = replacesSelection && !underSecureInput && pasteText == textToInject
            ? verifier.captureFocusedTextObservation(focus: focus).flatMap { observed in
                observed.target != nil && observed.value != nil && observed.selectedRange != nil ? observed : nil
            }
            : nil
        clipboard.pasteViaClipboard(
            text: pasteText,
            expectedText: replaceBaseline == nil ? nil : pasteText,
            baseline: replaceBaseline,
            focus: focus,
            bundleID: frontBundleID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            focusedRole: focusedRole,
            leaveClipboardOnFailure: underSecureInput,
            holdTimeoutOverride: underSecureInput ? InjectTiming.secureClipboardPasteHoldTimeout : nil,
            completeBeforeRestore: true,
            allowSecureInput: true,
            // The witness below keeps judging the field for the miss window after the hold has
            // answered; the payload stays on the board for that long, so a late paste reads the
            // result rather than the user's restored clipboard.
            // Two polls of slack past the window: the witness stops on its own clock at the window,
            // and its last read can land one poll late.
            residencyAfterHold: replaceBaseline == nil
                ? 0
                : InjectTiming.replacementMissWindow + 2 * InjectTiming.pasteDeliverySettleDelay,
            additionalRepresentations: richRepresentations,
            shouldContinue: shouldContinue
        ) { result in
            guard shouldContinue() else {
                // Focus moved while the operation is still the user's: the very shape a paste that
                // lands nowhere has. Whether it did is a question for the field, not for this gate.
                if let replaceBaseline, result != .notPosted, operationIsCurrent() {
                    self.witnessReplacement(
                        payload: textToInject, baseline: replaceBaseline, role: focusedRole,
                        bundleID: frontBundleID, trailingKeys: keysToPress,
                        shouldContinue: shouldContinue, operationIsCurrent: operationIsCurrent,
                        completion: completion
                    )
                    return
                }
                self.finishAbandonedPaste(result: result, path: "secureClipboardAbandoned", completion: completion)
                return
            }
            switch result {
            case .delivered:
                self.positionCursorIfNeeded(
                    text: textToInject,
                    cursorOffset: effectiveCursorOffset,
                    totalUTF16Length: totalUTF16,
                    allowHID: true,
                    bundleID: frontBundleID,
                    focus: focus,
                    shouldContinue: shouldContinue
                ) { _ in
                    self.hid.postTrailingKeys(keysToPress, shouldContinue: shouldContinue)
                    PermissionCoordinator.shared.recordInjectOutcome(
                        .succeeded,
                        refuseContext: nil,
                        path: "secureClipboardPaste"
                    )
                    completion(.succeeded)
                }

            case .unavailable:
                if let replaceBaseline {
                    self.witnessReplacement(
                        payload: textToInject, baseline: replaceBaseline, role: focusedRole,
                        bundleID: frontBundleID, trailingKeys: keysToPress,
                        shouldContinue: shouldContinue, operationIsCurrent: operationIsCurrent,
                        completion: completion
                    )
                    return
                }
                // Cmd+V posted; password fields usually cannot confirm via AX.
                if underSecureInput {
                    self.notifySecureClipboardManualPaste()
                    PermissionCoordinator.shared.recordInjectOutcome(
                        .postedUnverified,
                        refuseContext: nil,
                        path: "secureClipboardPaste"
                    )
                    completion(.postedUnverified)
                    return
                }
                // The field could not confirm the paste, so the caret move and the trailing keys
                // follow the same per-app post-paste action mode as an unverified paste on the
                // ordinary path: an arrow or a Return must not act on a field that may never have
                // received the text unless the user opted in.
                let postPasteMode = self.postPasteCoordinator.effectivePostPasteActionMode(
                    for: frontBundleID,
                    windowTitle: windowTitle,
                    browserURL: browserURL
                )
                let placesCursor = postPasteMode != .disabled
                let pressesTrailingKeys = postPasteMode == .cursorAndTrailingKeys
                self.positionCursorIfNeeded(
                    text: textToInject,
                    cursorOffset: placesCursor ? effectiveCursorOffset : nil,
                    totalUTF16Length: totalUTF16,
                    allowHID: true,
                    bundleID: frontBundleID,
                    focus: focus,
                    shouldContinue: shouldContinue
                ) { _ in
                    if pressesTrailingKeys {
                        self.hid.postTrailingKeys(keysToPress, shouldContinue: shouldContinue)
                    }
                    PermissionCoordinator.shared.recordInjectOutcome(
                        .postedUnverified,
                        refuseContext: nil,
                        path: "secureClipboardPaste"
                    )
                    completion(.postedUnverified)
                }

            case .notPosted, .failed:
                // No ⌘V went out, so the broker has restored the user's clipboard and the result
                // — generated, and not reproducible — would be gone. Under Secure Input the
                // broker already leaves the payload up for a manual ⌘V; everywhere else a
                // replace keeps it the way a refused selection does.
                var copied: Bool?
                if replacesSelection, !underSecureInput {
                    copied = self.keepRefusedReplacement(textToInject)
                    DevTypeLog.inject.notice(
                        "[Inject] replace not pasted — result copied=\(copied == true, privacy: .public)"
                    )
                }
                PermissionCoordinator.shared.recordInjectOutcome(
                    .failedSilent, refuseContext: nil, path: "secureClipboardPaste"
                )
                completion(.failedSilent)
                if let copied { self.onReplaceNotLanded?(copied) }
            }
        }
    }

    /// Reads a selection replace's field after its ⌘V and says what became of the result.
    ///
    /// The result is the only copy: the model produced it, the original is about to be (or
    /// has been) overwritten, and the broker restores the user's old clipboard moments after the
    /// paste. So a ⌘V that lands nowhere — focus slipped back to the window after the selection
    /// was confirmed — used to lose it silently as `postedUnverified`.
    ///
    /// - **landed**: `succeeded`, whether the node was replaced under the paste or not.
    /// - **not landed**, still true after `replacementMissWindow`: the result goes to the clipboard
    ///   through `keepRefusedReplacement` (invalidating the restore) and the outcome is a refusal
    ///   the report can name. **Nothing re-pastes**: a host that reads the board late would
    ///   duplicate the result, and the clipboard copy costs nothing if it did land.
    /// - anything else: `postedUnverified`, as before this existed.
    ///
    /// Bounded by attempt count, so a clock that stops cannot make it a loop, and by the clock, so
    /// a run loop that fires its polls late cannot stretch it past the window the broker keeps the
    /// payload on the board for (`residencyAfterHold`). The operation half of the continue-check
    /// ends it: a cancelled or superseded inject, or typing since, means the field is no longer
    /// ours to judge.
    private func witnessReplacement(
        payload: String,
        baseline: DeliveryVerifier.FocusedTextObservation,
        role: String?,
        bundleID: String?,
        trailingKeys: [String],
        shouldContinue: @escaping () -> Bool,
        operationIsCurrent: @escaping () -> Bool,
        attempt: Int = 0,
        startedAt: TimeInterval = InputClock.monotonicNow(),
        completion: @escaping InjectionCompletion
    ) {
        guard operationIsCurrent() else {
            finishAbandonedPaste(result: .unavailable, path: "secureClipboardAbandoned", completion: completion)
            return
        }
        let verdict = verifier.readReplacementOutcome(
            expectedText: payload, baseline: baseline,
            mirrorTrusted: deliveryTrust(bundleID, role)
        )
        if verdict == .landed {
            if shouldContinue() { hid.postTrailingKeys(trailingKeys, shouldContinue: shouldContinue) }
            PermissionCoordinator.shared.recordInjectOutcome(
                .succeeded, refuseContext: nil, path: "secureClipboardPaste"
            )
            completion(.succeeded)
            return
        }
        let budget = Int((InjectTiming.replacementMissWindow / InjectTiming.pasteDeliverySettleDelay).rounded(.up))
        let elapsed = InputClock.monotonicNow() - startedAt
        if attempt < budget, elapsed >= 0, elapsed < InjectTiming.replacementMissWindow {
            DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.pasteDeliverySettleDelay) {
                self.witnessReplacement(
                    payload: payload, baseline: baseline, role: role, bundleID: bundleID,
                    trailingKeys: trailingKeys, shouldContinue: shouldContinue,
                    operationIsCurrent: operationIsCurrent, attempt: attempt + 1,
                    startedAt: startedAt, completion: completion
                )
            }
            return
        }
        // A miss is only called while the result is still the board's content. Once the user's
        // clipboard is back, a host that pastes late pastes *that* over the selection, and copying
        // the result now would replace the user's clipboard for a paste that may yet land.
        guard verdict == .notLanded, clipboard.holdsPublishedPayload() else {
            if verdict == .notLanded {
                DevTypeLog.inject.notice(
                    "[Inject] replace unconfirmed — the board was already restored, so no miss is called"
                )
            }
            PermissionCoordinator.shared.recordInjectOutcome(
                .postedUnverified, refuseContext: nil, path: "secureClipboardPaste"
            )
            completion(.postedUnverified)
            return
        }
        let copied = keepRefusedReplacement(payload)
        DevTypeLog.inject.notice(
            "[Inject] replace not confirmed — field unchanged \(InjectTiming.replacementMissWindow, privacy: .public)s after ⌘V; result copied=\(copied, privacy: .public)"
        )
        refuseInject(
            SelectionReplacementGuard.Refusal.notLanded.reason,
            path: SelectionReplacementGuard.refusalPath,
            swallowed: .notSwallowed,
            allowKeyReplay: false,
            completion: completion
        )
        onReplaceNotLanded?(copied)
    }

    private func notifySecureClipboardManualPaste() {
        DevTypeLog.inject.notice(
            "[Inject] Secure clipboard paste unconfirmed — payload left on pasteboard for manual paste"
        )
        onSecureClipboardManualPasteHint?()
    }

    private static func pasteResultLabel(_ result: PasteboardBroker.PasteDeliveryResult) -> String {
        PasteboardBroker.label(for: result)
    }

    // MARK: - Terminal paths

    /// Records outcome, restores the erased trigger on confirmed paste failure, and hands off
    /// post-paste cursor placement, trailing keys, and deferred re-verification to
    /// `PostPasteActionCoordinator`.
    private func finishPasteDelivery(
        report: PasteboardBroker.PasteDeliveryReport,
        expectedText: String,
        undoText: String,
        baseline: DeliveryVerifier.FocusedTextObservation?,
        context: InjectContext,
        focusedRole: String? = nil,
        path: String,
        cursorOffset: Int?,
        totalUTF16Length: Int,
        trailingKeys: [String] = [],
        completion: @escaping InjectionCompletion
    ) {
        let result = report.result
        let safeBundleID = DevTypeLog.boundedPublicIdentifier(
            context.frontBundleID,
            label: "bundleID"
        )
        let deferredConfirm: (DeliveryVerifier.FocusedDeliveryReading) -> Void = { reading in
            if reading.replacementElement == nil {
                DevTypeLog.inject.info("[Inject] paste re-verify: text confirmed after settle delay")
            } else {
                DevTypeLog.inject.info("[Inject] paste re-verify: text confirmed on the replacement of the focused element")
            }
            PermissionCoordinator.shared.recordInjectOutcome(
                .succeeded,
                refuseContext: nil,
                path: context.purpose.deliveryPath(path)
            )
        }
        let deferredUnconfirmed: (DeliveryVerifier.FocusedDeliveryReading) -> Void = { reading in
            switch reading.unavailableReason {
            case .focusReplaced:
                DevTypeLog.inject.info(
                    "[Inject] paste re-verify: focused element was replaced and is not the same control — delivery stays unverified (app=\(safeBundleID, privacy: .public))"
                )
            case .noFocusedElement, .noBaselineTarget:
                DevTypeLog.inject.info(
                    "[Inject] paste re-verify: no focused element to read — delivery stays unverified (app=\(safeBundleID, privacy: .public))"
                )
            case .fieldUnchanged:
                DevTypeLog.inject.info(
                    "[Inject] paste re-verify: field still reads as before the paste — delivery stays unverified (app=\(safeBundleID, privacy: .public))"
                )
            case .fieldUnreadable, nil:
                DevTypeLog.inject.info(
                    "[Inject] paste re-verify: field unreadable — delivery stays unverified (app=\(safeBundleID, privacy: .public))"
                )
            }
        }
        let operationCurrent: () -> Bool = {
            self.operationStateIsCurrent(
                context.operation, revision: context.inputRevision, observationOnly: true
            )
        }
        let readDeferred: () -> DeliveryVerifier.FocusedDeliveryReading = {
            self.verifier.readFocusedTextDelivery(
                expectedText: expectedText,
                baseline: baseline,
                vouchingReplacement: true
            )
        }

        // The plain check first, then the vouched replacement: a paste that never went out (⌘V
        // refused, board lost) into a field whose node was swapped still owes the user their
        // trigger back, and the restore has to follow the swap exactly as the paste would have.
        // A paste that did land replaced the node with text the pre-erase picture does not predict,
        // so the vouching read refuses it and it falls through to the abandoned path as before.
        //
        // `followsVouchedReplacement` is the whole check, and the only one. For an unstable role
        // (a combo box) a bare `canContinue(context, phase: .afterMutation)` skips the element
        // comparison and is a pid-only check, keyed to the *captured* control's role: any control
        // in the app that took focus after the paste would pass it, and the cursor arrows and
        // trailing keys below would be typed into that control. `followsVouchedReplacement` asks
        // the same question and, when identity was skipped, requires the focused element to be
        // the captured one or a vouched replacement of it.
        let stillOurs = { self.followsVouchedReplacement(context) }
        guard stillOurs() else {
            finishAbandonedPaste(result: result, path: "clipboardAbandoned", completion: completion)
            // The usual cause in a WebKit field is the paste itself replacing the focused node:
            // the text is there and the element is not `CFEqual` to the one captured. The
            // deferred, observation-only read may still prove it on a vouched replacement; for a
            // different field, or no focus, it proves nothing and leaves the outcome unverified.
            if result != .notPosted {
                postPasteCoordinator.scheduleObservationReverify(
                    operationIsCurrent: operationCurrent,
                    readDeferredDelivery: readDeferred,
                    recordDeferredConfirmation: deferredConfirm,
                    logDeferredUnconfirmed: deferredUnconfirmed
                )
            }
            return
        }
        // Read after the guard: a vouched replacement re-points `context` at the new element.
        let focus = FocusedElementSource.resolved(context.focusedElement)
        // A readable miss cannot prove that an already-posted asynchronous paste
        // will never arrive. Preserve the unverified result and do not replay text.
        if result == .notPosted {
            DevTypeLog.inject.error(
                """
                [Inject] paste delivery \(TextInjectionPipeline.pasteResultLabel(result), privacy: .public) \
                — restoring trigger (app=\(safeBundleID, privacy: .public) path=\(path, privacy: .public))
                """
            )
            restoreTriggerAfterFailedPaste(
                erasePlan: context.erasePlan,
                swallowed: context.swallowed,
                focus: focus,
                bundleID: context.frontBundleID,
                windowTitle: context.windowTitle,
                browserURL: context.browserURL,
                countsAsDuplicateRisk: result != .notPosted,
                followVouchedReplacement: { self.vouchedPasteTarget(context) },
                shouldContinue: stillOurs
            ) {
                PermissionCoordinator.shared.recordInjectOutcome(
                    .failedSilent, refuseContext: nil, path: path
                )
                completion(.failedSilent)
            }
            return
        }

        let undoable = ExpansionUndoPolicy.undoPointAllowed(
            trailingKeys: trailingKeys,
            cursorOffset: cursorOffset,
            totalUTF16: totalUTF16Length
        )
        let actionRequest = PostPasteActionCoordinator.ActionRequest(
            bundleID: context.frontBundleID,
            cursorOffset: cursorOffset,
            totalUTF16Length: totalUTF16Length,
            trailingKeys: trailingKeys,
            sourceContext: AppSourceContext(windowTitle: context.windowTitle, browserURL: context.browserURL)
        )
        var placement = CursorPlacement.atEnd
        let hooks = PostPasteActionCoordinator.Hooks(
            // Gates the cursor arrows and trailing keys: the same control, or a vouched
            // replacement of it, never merely the same app (see `stillOurs`).
            canContinue: stillOurs,
            operationIsCurrent: operationCurrent,
            readDeferredDelivery: readDeferred,
            positionCursor: { shouldContinue, done in
                self.positionCursorIfNeeded(
                    text: undoText,
                    cursorOffset: cursorOffset,
                    totalUTF16Length: totalUTF16Length,
                    allowHID: true,
                    bundleID: context.frontBundleID,
                    focus: focus,
                    shouldContinue: shouldContinue
                ) { applied in
                    placement = applied
                    done()
                }
            },
            postTrailingKeys: { keys, shouldContinue in
                self.hid.postTrailingKeys(keys, shouldContinue: shouldContinue)
            },
            recordDeferredConfirmation: deferredConfirm,
            logDeferredUnconfirmed: deferredUnconfirmed,
            finish: { outcome in
                context.trace?.endPostPaste()
                self.finishSucceeded(
                    outcome: outcome,
                    path: path,
                    context: context,
                    injectedText: undoText,
                    undoable: undoable && placement.caretKnown,
                    cursorOffset: placement.offset,
                    completion: completion
                )
            }
        )
        context.trace?.beginPostPaste()
        postPasteCoordinator.handlePostedPaste(report: report, request: actionRequest, hooks: hooks)
    }

    /// Best-effort: put the erased trigger back so a failed paste does not leave a hole in the field.
    ///
    /// §3.1 note: this is the same operation `undoLastExpansion` performs — the difference is only
    /// who asked for it.
    private func restoreTriggerAfterFailedPaste(
        erasePlan: ErasePlan,
        swallowed: SwallowedKey,
        focus: FocusedElementSource,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        countsAsDuplicateRisk: Bool = true,
        followVouchedReplacement: (() -> PasteboardBroker.PasteTarget?)? = nil,
        shouldContinue: @escaping () -> Bool,
        completion: @escaping () -> Void
    ) {
        guard shouldContinue() else { completion(); return }
        if let text = erasePlan.expectedText, !text.isEmpty {
            // Counted, not just logged: a restore that runs after a paste which actually landed is
            // indistinguishable from a legitimate one in the outcome histogram, and both show up
            // to the user as text they did not type. `countsAsDuplicateRisk` is false only when
            // ⌘V provably never posted, where putting the trigger back cannot duplicate anything.
            if countsAsDuplicateRisk {
                InjectTelemetryLog.shared.recordTriggerRestore(bundleID: bundleID)
            }
            // Pass the real bundle so the write goes through the capability store like every
            // other AX site — in a learned false-success app this restore must not claim
            // success against a field it could not actually mutate.
            if ax.attemptAXDirectInjection(text: text, bundleID: bundleID, focus: focus) {
                if shouldContinue(), swallowed.mustReinjectOnRefuse {
                    _ = reinjectSwallowedKey(swallowed)
                }
                completion()
                return
            }
            // AX cannot restore — clipboard paste the trigger, then reinject the swallowed key.
            clipboard.pasteViaClipboard(
                text: text, expectedText: nil, baseline: nil, focus: focus, bundleID: bundleID,
                windowTitle: windowTitle, browserURL: browserURL,
                followVouchedReplacement: followVouchedReplacement,
                // The restore replaces this expansion's own payload (or follows an erase that
                // already waited out the board in `injectOnMain`): it must not sit behind it.
                publicationGate: .supersedesOwnPayload,
                shouldContinue: shouldContinue
            ) { _ in
                if shouldContinue(), swallowed.mustReinjectOnRefuse {
                    _ = self.reinjectSwallowedKey(swallowed)
                }
                completion()
            }
            return
        }
        if shouldContinue(), swallowed.mustReinjectOnRefuse {
            _ = reinjectSwallowedKey(swallowed)
        }
        completion()
    }

    /// §8.2: the single refuse path. There were nine near-identical eight-line call sites of this
    /// in `injectOnMain` differing only in a reason string.
    ///
    /// An asynchronous refuse owes the user the swallowed key while its target is unchanged.
    /// Once input/focus changes, replay could type (or press Return) into the wrong field.
    /// One owner for "the paste continuation was abandoned after ⌘V had been decided".
    ///
    /// All three post-paste continuations used to hand an outcome straight to the caller's
    /// completion and record nothing. The caller clears `isExpanding` either way, so the inject
    /// looked handled while the telemetry ring — the thing the diagnostic report reads — showed
    /// no attempt at all for it. `.notPosted` never reached the app and is a silent failure;
    /// anything else may still have landed, so it is recorded as posted-but-unverified rather
    /// than claimed as either success or failure.
    private func finishAbandonedPaste(
        result: PasteboardBroker.PasteDeliveryResult,
        path: String,
        completion: @escaping InjectionCompletion
    ) {
        let outcome: PermissionCoordinator.InjectOutcome =
            result == .notPosted ? .failedSilent : .postedUnverified
        PermissionCoordinator.shared.recordInjectOutcome(outcome, refuseContext: nil, path: path)
        completion(outcome)
    }

    /// Records and completes an entry-gate refusal. Re-reads the *live* conditions to label it;
    /// the gate above already made the decision, so a condition that flipped back in between
    /// costs an `.unreproduced` label, never a changed outcome.
    ///
    /// The target is the exception, and is handed in rather than re-read: it is the one
    /// condition whose label has to name a sub-reason, and re-reading it let the sub-reason
    /// describe a different instant — with a different range gate — from the decision it was
    /// explaining. `.targetChanged` on its own cannot be acted on, because an app switch, a
    /// caret landing in a different field, and focus that had not been published yet all print
    /// that one sentence, so the mismatch travels with the refusal into the diagnostic report.
    private func refuseEntryGate(
        operation: InjectCompletionGuard,
        revision: UInt64,
        targetMismatch: PasteboardBroker.PasteTarget.Mismatch?,
        allowSecureInput: Bool,
        swallowed: SwallowedKey,
        completion: @escaping InjectionCompletion
    ) {
        let revisionCurrent = ledger.isCurrent(operation, revision: revision)
        let refusal = EntryGateRefusal.classify(
            revisionCurrent: revisionCurrent,
            continuationBlock: operation.continuationBlock(),
            secureInputBlocked: !allowSecureInput && environment.secureInputActive(),
            axUntrusted: !allowSecureInput && !environment.isProcessTrusted(),
            targetCurrent: targetMismatch == nil
        )
        refuseInject(
            refusal.reason,
            path: refusal.path,
            swallowed: swallowed,
            allowKeyReplay: false,
            refuseContext: PermissionCoordinator.InjectRefuseProvenance.capture(
                reason: refusal.reason,
                targetMismatch: EntryGateRefusal.recordedTargetMismatch(
                    refusal: refusal, mismatch: targetMismatch
                )
            ),
            completion: completion
        )
    }

    private func refuseInject(
        _ reason: String,
        path: String,
        swallowed: SwallowedKey,
        allowKeyReplay: Bool = true,
        refuseContext: PermissionCoordinator.InjectRefuseProvenance? = nil,
        completion: @escaping InjectionCompletion
    ) {
        if allowKeyReplay, swallowed.mustReinjectOnRefuse {
            _ = reinjectSwallowedKey(swallowed)
        }
        let safeReason = PermissionCoordinator.sanitizedRefusalReason(reason, path: path)
        var safeContext = refuseContext
        safeContext?.reason = safeReason
        PermissionCoordinator.shared.recordInjectOutcome(
            .refused(safeReason),
            refuseContext: safeContext,
            path: path
        )
        completion(.refused(safeReason))
    }

    /// §3.2 + §3.1: one place where a delivered expansion is recorded. The path string is the
    /// field `InjectTelemetryLog` was built for and could not be given, because only this file
    /// knows which branch ran. `undoable` comes from `undoPointAllowed` at the call site — only
    /// the branch that ran knows which trailing keys were posted and where the cursor went.
    private func finishSucceeded(
        outcome: PermissionCoordinator.InjectOutcome,
        path: String,
        context: InjectContext,
        injectedText: String,
        undoable: Bool,
        cursorOffset: Int? = nil,
        completion: @escaping InjectionCompletion
    ) {
        guard canContinue(context, phase: .afterMutation) else {
            // The text was posted; what is no longer provable is where it landed. Recorded like
            // every other abandoned delivery, so the report shows the attempt.
            finishAbandonedPaste(
                result: .unavailable, path: context.purpose.deliveryPath(path), completion: completion
            )
            return
        }
        // The guard above is pid-only for an unstable role, which is enough to record where the
        // text went but not to type into whatever is focused now: the kept delimiter goes back
        // only into the control that received the expansion (or a vouched replacement of it).
        if context.replayKeptDelimiter, case .expansion = context.purpose, followsVouchedReplacement(context) {
            _ = reinjectSwallowedKey(context.swallowed)
        }
        PermissionCoordinator.shared.recordInjectOutcome(
            outcome,
            refuseContext: nil,
            path: context.purpose.deliveryPath(path)
        )
        if undoable, !context.replayKeptDelimiter, case .expansion = context.purpose {
            rememberExpansion(context: context, injectedText: injectedText, cursorOffset: cursorOffset)
        }
        if case .expansion = context.purpose, let durations = context.trace?.finishDelivery() {
            telemetry.recordStageLatency(durations, bundleID: context.frontBundleID)
            let safeBundle = DevTypeLog.boundedPublicIdentifier(context.frontBundleID, label: "bundleID")
            let deliveryPath = context.purpose.deliveryPath(path)
            let totalMs = Int((durations.total * 1_000).rounded())
            let axGateMs = Int((durations.axGate * 1_000).rounded())
            let clipMs = Int((durations.clipboardRead * 1_000).rounded())
            let macroMs = Int((durations.macroRender * 1_000).rounded())
            let holdOffMs = Int((durations.boardHoldOff * 1_000).rounded())
            let rtfdLoadMs = Int((durations.rtfdLoad * 1_000).rounded())
            let rtfMs = Int((durations.rtfCompile * 1_000).rounded())
            let eraseMs = Int((durations.erase * 1_000).rounded())
            let pasteHoldMs = Int((durations.pasteHold * 1_000).rounded())
            DevTypeLog.inject.info(
                "[Inject] latency app=\(safeBundle, privacy: .public) path=\(deliveryPath, privacy: .public) total=\(totalMs, privacy: .public)ms axGate=\(axGateMs, privacy: .public)ms clip=\(clipMs, privacy: .public)ms macro=\(macroMs, privacy: .public)ms holdOff=\(holdOffMs, privacy: .public)ms rtfdLoad=\(rtfdLoadMs, privacy: .public)ms rtf=\(rtfMs, privacy: .public)ms erase=\(eraseMs, privacy: .public)ms pasteHold=\(pasteHoldMs, privacy: .public)ms"
            )
        }
        completion(outcome)
    }

    /// §3.1: records the undo point. Only expansions that replaced a real trigger are recorded —
    /// an explicit hotkey / inline-search insert has nothing to revert *to*.
    private func rememberExpansion(
        context: InjectContext,
        injectedText: String,
        cursorOffset: Int? = nil,
        isImageExpansion: Bool = false
    ) {
        if !isImageExpansion {
            guard !injectedText.isEmpty else { return }
        }
        guard let trigger = context.erasePlan.expectedText, !trigger.isEmpty else { return }
        // The swallowed key never reached the field, but the user did type it, so undo restores it
        // along with the erased text — matching what every other expander puts back.
        let typed = context.swallowed.didSwallow
            ? trigger + context.swallowed.unicode
            : trigger
        let recordedCursorOffset: Int?
        if !isImageExpansion, let offset = cursorOffset, offset >= 0, offset < injectedText.utf16.count {
            recordedCursorOffset = offset
        } else {
            recordedCursorOffset = nil
        }
        let record = LastExpansion(
            erasePlan: context.erasePlan,
            injectedText: injectedText,
            triggerText: typed,
            bundleID: context.frontBundleID,
            cursorOffset: recordedCursorOffset,
            isImageExpansion: isImageExpansion
        )
        recordUndoExpansion(record, target: PasteboardBroker.PasteTarget.capture(
            focus: .resolved(context.focusedElement), frontmostPID: environment.frontmostApp().processIdentifier
        ))
    }

    func recordUndoExpansion(_ record: LastExpansion, target: PasteboardBroker.PasteTarget) {
        ledger.record(record, target: target)
    }

    // MARK: - Cursor placement

    /// The unicode events `posted` did not type, joined as the text a later insert must add.
    /// Nil when that tail contains a key event: it is not clipboard text, and pasting the whole
    /// expansion would repeat the characters that already landed.
    private static func unpostedUnicodeText(
        _ events: [HIDKeyPoster.UnicodeInsertEvent],
        posted: Int
    ) -> String? {
        guard posted > 0, posted < events.count else { return nil }
        var text = ""
        for event in events[posted...] {
            switch event {
            case .text(let value):
                text.append(contentsOf: value)
            case .key:
                return nil
            }
        }
        return text.isEmpty ? nil : text
    }

    /// What cursor placement left behind for the undo record.
    struct CursorPlacement: Equatable {
        /// The mid-text offset the caret now sits at, or `nil` when it stayed at the end.
        let offset: Int?
        /// `false` when a burst of HID arrows stopped partway: the caret is somewhere inside the
        /// injected text at a position nothing recorded. Undo assumes either the end or `offset`,
        /// so in an AX-opaque field it would erase the wrong span; no undo point may be written.
        let caretKnown: Bool

        static let atEnd = CursorPlacement(offset: nil, caretKnown: true)
        static let lost = CursorPlacement(offset: nil, caretKnown: false)
        static func placed(_ offset: Int) -> CursorPlacement {
            CursorPlacement(offset: offset, caretKnown: true)
        }

        /// The placement a finished arrow burst proves. Pure for tests.
        static func afterArrowBurst(offset: Int, requested: Int, posted: Int) -> CursorPlacement {
            if posted >= requested { return .placed(offset) }
            return posted <= 0 ? .atEnd : .lost
        }
    }

    private func positionCursorIfNeeded(
        text: String,
        cursorOffset: Int?,
        totalUTF16Length: Int,
        allowHID: Bool,
        bundleID: String? = nil,
        focus: FocusedElementSource,
        shouldContinue: @escaping () -> Bool,
        completion: @escaping (CursorPlacement) -> Void
    ) {
        guard shouldContinue(), let offset = cursorOffset, offset >= 0, offset <= totalUTF16Length else {
            completion(.atEnd)
            return
        }
        let utf16FromEnd = totalUTF16Length - offset
        guard utf16FromEnd > 0 else {
            completion(.atEnd)
            return
        }
        // Prefer AX caret (works for AX-only Finish-without-Post); HID arrows only when allowed.
        // The AX path is unit-correct: AX ranges and `utf16FromEnd` are both UTF-16 code units.
        if shouldContinue(), environment.isProcessTrusted(),
           ax.attemptAXCaretPosition(utf16OffsetFromEnd: utf16FromEnd, bundleID: bundleID, focus: focus) {
            completion(.placed(offset))
            return
        }
        guard allowHID else {
            // AX caret failed and Post unavailable — accept inject without cursor placement.
            completion(.atEnd)
            return
        }
        // §1.6: a posted arrow moves one **grapheme cluster**, not one UTF-16 code unit. Posting
        // `utf16FromEnd` arrows overshot for every snippet with an emoji, an astral character or a
        // combining mark after `{{cursor}}` — and since the AX path above is correct, only the HID
        // fallback (Chrome/Electron, the majority path) was ever affected.
        let arrowCount = HIDKeyPoster.leftArrowCount(text: text, utf16OffsetFromEnd: utf16FromEnd)
        guard arrowCount > 0 else {
            completion(.atEnd)
            return
        }
        // Bounded: an unbounded burst of synthetic arrow keys is not caret placement in a host
        // with vim mode or an open autocomplete popup — it is input the user cannot account
        // for. Leaving the caret at the end is the honest failure, and the text still landed.
        guard InjectTiming.allowsCursorArrows(count: arrowCount) else {
            DevTypeLog.inject.notice(
                "[Inject] cursor placement skipped — needs \(arrowCount, privacy: .public) arrows, over the \(InjectTiming.maxCursorArrowKeys, privacy: .public) cap; text delivered, caret left at end"
            )
            completion(.atEnd)
            return
        }
        // Fixed settle before HID arrows — best-effort; CGEvent.post success ≠ delivery proof.
        DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.preArrowSettleDelay) {
            guard shouldContinue(), self.environment.canPostEvents() else {
                completion(.atEnd)
                return
            }
            self.hid.sendLeftArrowsAsync(
                count: arrowCount,
                shouldContinue: shouldContinue,
                completion: { posted in
                    let placement = CursorPlacement.afterArrowBurst(
                        offset: offset, requested: arrowCount, posted: posted
                    )
                    if !placement.caretKnown {
                        DevTypeLog.inject.notice(
                            "[Inject] cursor placement incomplete — posted \(posted, privacy: .public)/\(arrowCount, privacy: .public) arrows; no undo point recorded"
                        )
                    }
                    completion(placement)
                }
            )
        }
    }

    // #region agent log
    /// Opt-in and off-thread. See `DebugTrace` — this used to write synchronously to a hardcoded
    /// path on every inject. `data` is an autoclosure so the dictionary literals at the call sites
    /// are never allocated while tracing is off.
    ///
    /// Module-internal (not private) so the extracted collaborators can keep their trace lines.
    static func debugLogInject(
        hypothesisId: String,
        message: String,
        location: String = "TextInjectionPipeline",
        data: @autoclosure () -> [String: Any]
    ) {
        guard DebugTrace.isEnabled else { return }
        DebugTrace.write(
            location: location,
            hypothesisId: hypothesisId,
            message: message,
            data: data()
        )
    }
    // #endregion
}
