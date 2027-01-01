import ApplicationServices
import Cocoa
import Foundation

/// AX read of the current selection for the AI hotkey / palette paths, off the main thread.
///
/// Reads AX attributes only — no synthetic ⌘C. Clipboard ownership belongs to
/// `PasteboardBroker`; an unmanaged copy would corrupt `changeCount` and abandon restore.
///
/// The read is deliberately a *ladder* rather than one attribute. Apple documents the whole
/// text group — `accessibilitySelectedText`, `accessibilitySelectedTextRange(s)`,
/// `accessibilityString(for:)`, `accessibilityAttributedString(for:)` — as independently
/// implementable members of `NSAccessibilityProtocol`, and apps implement wildly different
/// subsets. `kAXSelectedTextAttribute` is the only one AppKit apps reliably answer; Chromium
/// does not implement `AXStringForRange` at all and exposes the selection through text markers
/// instead. One attribute meant "no text selected" in exactly the apps people most want to
/// enhance a prompt in.
///
/// Policy lives in `SelectionGate.swift` (`evaluate`); this file is the I/O around it.
public enum SelectionReader {

    /// Internal capability for the only paths allowed to synthesize copy. Keeping this private
    /// prevents ordinary selection reads from acquiring the behavior through a Boolean toggle.
    private enum ClipboardFallbackPolicy {
        case disabled
        case explicitAIAction
        case explicitUserAction

        var isAuthorized: Bool {
            switch self {
            case .disabled: return false
            case .explicitAIAction, .explicitUserAction: return true
            }
        }
    }

    // MARK: - Budgets and limits

    /// Longer AX messaging timeout used for a single retry after `.cannotComplete`.
    ///
    /// The engine-wide 0.05 s timeout is right for the keystroke path, where a hung app must
    /// never stall typing. It is wrong here: copying a large selection over AX IPC routinely
    /// takes longer than that, and the timeout surfaced as "no text selected" for exactly the
    /// long selections a transform is most useful on. This path is an explicit user gesture, so
    /// paying up to half a second once is the right trade.
    public static let slowReadTimeoutSeconds: Float = 0.5

    /// Total wall-clock budget for one explicit selection read, across every probe and rung.
    ///
    /// The ladder is long on purpose and runs before a panel can appear (on `readQueue`).
    /// Unbounded worst case is three focused candidates × four ancestors × six attribute rungs,
    /// each able to burn the AX messaging timeout against one hung app — seconds of beachball.
    /// The budget turns that into "tried until it stopped being reasonable", and records how
    /// far it got so a report can say so.
    public static let readBudgetSeconds: TimeInterval = 1.5

    /// How far up the AX tree to look for the element that actually owns the selection.
    ///
    /// Chromium reports focus on the editable node but also exposes marker attributes on
    /// ancestors, and several native apps put the selection on the enclosing scroll/text area
    /// rather than the focused control. Four hops covers node → group → scroll area → web area
    /// without turning a failed read into a whole-tree crawl.
    public static let maxAncestorHops = 4

    /// Hard ceiling on a selection the AI path will accept.
    ///
    /// Two separate hazards, both real: `AXStringForRange` over a select-all in a large document
    /// copies the entire thing across AX IPC on the main thread, and the model then rejects it
    /// seconds later as `inputTooLarge` anyway. Refuse early, by count, with a message that
    /// names the limit — never by truncating, which would desynchronise the replacement from
    /// the range the app actually has selected.
    public static let maxSelectionCharacters = 200_000

    /// Wall-clock deadline for one on-demand caret context read so stalled Chromium/Electron
    /// renderers cannot block `readQueue`.
    public static let caretReadBudgetSeconds: TimeInterval = 0.4

    /// Default character window read before a collapsed caret.
    public static let defaultCaretPreCharacters = 500

    /// Default character window read after a collapsed caret.
    public static let defaultCaretPostCharacters = 200

    /// Maximum text-marker steps walked in each direction (backward and forward) during a
    /// Chromium/Electron caret read.
    public static let maxCaretMarkerWalkSteps = 64

    // MARK: - Attribute names

    /// WebKit / Chromium expose selection through text markers rather than character ranges.
    /// These attribute names are not in the public AX headers but are the documented behaviour
    /// of both engines' accessibility bridges, and are read-only.
    private static let selectedTextMarkerRangeAttribute = "AXSelectedTextMarkerRange"
    private static let stringForTextMarkerRangeAttribute = "AXStringForTextMarkerRange"
    private static let startTextMarkerForRangeAttribute = "AXStartTextMarkerForTextMarkerRange"
    private static let endTextMarkerForRangeAttribute = "AXEndTextMarkerForTextMarkerRange"
    private static let previousTextMarkerForMarkerAttribute = "AXPreviousTextMarkerForTextMarker"
    private static let previousTextMarkerAttribute = "AXPreviousTextMarker"
    private static let nextTextMarkerForMarkerAttribute = "AXNextTextMarkerForTextMarker"
    private static let nextTextMarkerAttribute = "AXNextTextMarker"
    private static let textMarkerRangeForUnorderedMarkersAttribute = "AXTextMarkerRangeForUnorderedTextMarkers"
    private static let boundsForTextMarkerRangeAttribute = "AXBoundsForTextMarkerRange"

    /// `accessibilitySelectedTextRanges` — the plural, discontinuous-selection form. Spelled out
    /// rather than taken from the header so the ladder reads as one list of attribute names.
    private static let selectedTextRangesAttribute = "AXSelectedTextRanges"

    /// Provenance of an on-demand bounded caret context read.
    public enum CaretReadProvenance: String, Equatable, Sendable {
        /// Bounded `kAXStringForRangeParameterizedAttribute` read.
        case stringForRange
        /// Bounded `kAXAttributedStringForRangeParameterizedAttribute` fallback read.
        case attributedStringForRange
        /// Bounded Chromium/Electron text-marker traversal (`AXPreviousTextMarker` / `AXNextTextMarker`).
        case textMarkerWalk
    }

    /// Bounded surrounding text around a collapsed typing caret, read on demand off the main thread.
    public struct CaretContext: Equatable, Sendable {
        public let preCaretText: String
        public let postCaretText: String
        public let bundleID: String?
        public let provenance: CaretReadProvenance

        public init(
            preCaretText: String,
            postCaretText: String,
            bundleID: String?,
            provenance: CaretReadProvenance
        ) {
            self.preCaretText = preCaretText
            self.postCaretText = postCaretText
            self.bundleID = bundleID
            self.provenance = provenance
        }

        public var isEmpty: Bool {
            preCaretText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && postCaretText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        public var combinedContextText: String {
            preCaretText + postCaretText
        }
    }

    /// Raw element-level caret read before attaching app metadata.
    struct ElementCaretRead: Equatable, Sendable {
        let preCaretText: String
        let postCaretText: String
        let provenance: CaretReadProvenance
    }

    public struct Result: Equatable, Sendable {
        public let text: String
        public let bundleID: String?
        /// Process identifier of the app that owns this selection, when resolvable.
        public let sourcePID: pid_t?
        /// True when `AXWriteCapabilityStore.seedVerdict` marks this app as unreliable AX.
        public let isWeakAX: Bool
        /// Live AX read vs. `SelectionMonitor` cache recovery. Diagnostics only.
        public let source: Source
        /// Which rung of the ladder produced the text. Diagnostics only.
        public let via: ReadVia
        /// The AX element the text was read from. Nil for a cache recovery or a ⌘C capture, which
        /// never touched one. Carried so the replace guard can confirm against the element that
        /// is known to have held the selection when focus later resolves to something else.
        public var element: AXUIElement? { elementHandle?.element }
        private let elementHandle: AXElementHandle?
        /// nspasteboard.org privacy markers observed during clipboard capture. Empty for AX reads.
        public let clipboardPrivacyMarkers: ClipboardPrivacyMarkers

        public init(
            text: String,
            bundleID: String?,
            isWeakAX: Bool,
            source: Source = .live,
            via: ReadVia = .unknown,
            element: AXUIElement? = nil,
            clipboardPrivacyMarkers: ClipboardPrivacyMarkers = [],
            sourcePID: pid_t? = nil
        ) {
            self.text = text
            self.bundleID = bundleID
            self.sourcePID = sourcePID
            self.isWeakAX = isWeakAX
            self.source = source
            self.via = via
            self.elementHandle = element.map(AXElementHandle.init)
            self.clipboardPrivacyMarkers = clipboardPrivacyMarkers
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.text == rhs.text
                && lhs.bundleID == rhs.bundleID
                && lhs.sourcePID == rhs.sourcePID
                && lhs.isWeakAX == rhs.isWeakAX
                && lhs.source == rhs.source
                && lhs.via == rhs.via
                && lhs.elementHandle == rhs.elementHandle
                && lhs.clipboardPrivacyMarkers == rhs.clipboardPrivacyMarkers
        }

        /// What a delivery that replaces this selection must still find selected when it pastes.
        /// A ⌘C capture came from an app AX cannot see into, and a widened read (`.ancestor` or
        /// `.applicationElement`) came from an enclosing node because the focused child reported
        /// nothing; neither can be confirmed on the focused child without refusing as `.unreadable`.
        public var replacement: SelectionReplacement? {
            let provenance: SelectionReplacement.ReadProvenance
            switch via {
            case .ancestor(let hops):
                provenance = .ancestor(hops)
            case .applicationElement:
                provenance = .applicationElement
            default:
                provenance = .focused
            }
            return SelectionReplacement(
                original: text,
                requiresEvidence: source != .clipboard && !via.isWidened,
                capturedElement: element,
                provenance: provenance,
                sourcePID: sourcePID
            )
        }
    }

    /// The one queue every selection read runs on.
    ///
    /// Every caller is a user gesture on main (hotkey, palette, voice command), and the read is up
    /// to `readBudgetSeconds` of synchronous AX IPC, plus the Chromium settle poll and the
    /// brokered copy's wait for the target app to write. On main that was a beachball for the
    /// whole of it. Serial, so two quick presses read one after the other rather than racing the
    /// same app's AX tree and the same clipboard snapshot.
    ///
    /// ### Thread contract: nothing on this queue may call a main-only API
    ///
    /// macOS 27 `dispatch_assert_queue`s the main queue inside HIToolbox, so one main-only call
    /// here is a SIGTRAP, not a glitch (DevType 1.2.1: TIS from the brokered copy). Audit of
    /// everything `readSelectionImpl` reaches, and how each is kept off the main-only list:
    ///
    /// - TIS / TSM / `UCKeyTranslate` (`HIDKeyPoster.virtualKeyCode`): **fixed** — only
    ///   `KeyboardLayoutState.refresh()` calls them, on main; this queue reads its snapshot.
    /// - `NSWorkspace.frontmostApplication`: **fixed** — `Platform.frontmostApp` is read on main
    ///   by `readOffMain` *before* dispatch and handed in as a value. The live re-check right
    ///   before the ⌘C asks `NSRunningApplication.isActive` instead (below).
    /// - `NSWorkspace.runningApplications` and other AppKit objects (`NSApp`, `NSView`,
    ///   `NSWindow`, `NSEvent`): **not reachable** from this queue (`rg` over the files it reads).
    /// - `NSRunningApplication` (`makeCandidate`, `isActive`): **justified** — Apple documents the
    ///   class as thread safe; only its KVO notifications are main-delivered, and nothing here
    ///   observes it.
    /// - `NSPasteboard` (`captureSelectionViaCopy`): **justified** — pasteboard access is not
    ///   main-bound and the broker serialises its own ticket state under `restoreLock`. Its
    ///   restore retries hop to main with `asyncAfter` and never wait on it.
    /// - `IsSecureEventInputEnabled`, `CGPreflightPostEventAccess`, `AXIsProcessTrustedWithOptions`
    ///   and every `AXUIElement*` call: **justified** — process-state reads and thread-safe AX
    ///   IPC; neither flag read asserts a queue (a background-queue probe on macOS 27 ran both
    ///   without trapping — which proves little, since the same probe could not reproduce the
    ///   TIS trap either, so this rests on their being plain reads, not on that run).
    /// - `AXContextChecker.installManualAccessibilityTerminationObserverIfNeeded`
    ///   (`NSWorkspace.shared.notificationCenter.addObserver`, reached through the Chromium
    ///   rescue): **justified** — `NSNotificationCenter` registration is thread safe and the
    ///   observer is delivered on `.main`. The pid handed to `probeFocusedElements` is always
    ///   explicit, so its own `NSWorkspace.frontmostApplication` fallback is never taken.
    /// - `AppMuteStore`, `AXWriteCapabilityStore.seedVerdict`, `AIDiagnosticsStore`, `DevTypeLog`:
    ///   **justified** — lock-guarded or pure.
    /// - `DispatchQueue.main.sync`: **never** from here. Completion hops back with `main.async`.
    ///
    /// `SelectionReaderThreadingTests` drives this path through `Platform` and asserts the
    /// main-only seam never runs off main; `SourceContractTests` keeps `NSWorkspace` out of this
    /// file apart from `Platform.live`.
    static let readQueue = DispatchQueue(label: "com.devtype.selection-read", qos: .userInitiated)

    /// The frontmost app, resolved once per read.
    struct FrontmostApp: Equatable {
        var pid: pid_t?
        var bundleID: String?
    }

    /// System facts the read consults, behind a seam so a test can see which thread asks.
    struct Platform {
        /// **Main queue only** (`NSWorkspace`). `readOffMain` calls it before it dispatches.
        var frontmostApp: () -> FrontmostApp
        var isAXTrusted: (AXContextChecker) -> Bool
        var canPostEvents: () -> Bool
        var isSecureInputActive: () -> Bool
        /// Whether `element` is a secure text field (`AXSecureTextField` role or subrole); safe off main.
        var isElementSecure: (AXContextChecker, AXUIElement) -> Bool = { $0.isFocusedElementSecure(element: $1) }
        /// Whether `pid` is the active app *now*; safe off main (`NSRunningApplication`).
        var isProcessFrontmost: (pid_t) -> Bool
        /// Whether `pid` is an ordinary app a result could be delivered into, as opposed to a helper
        /// that only serves AX elements; safe off main (`NSRunningApplication`).
        var isRegularApp: (pid_t) -> Bool = { SelectionReader.isRegularApp(pid: $0) }
        /// Reads selection text and attribute capability from a focused AX element; safe off main.
        var readElementSelection: (AXUIElement, Bool, Bool, Date?) -> ElementRead = { element, allowSlowRetry, allowFallbackAttributes, deadline in
            SelectionReader.readSelectedText(
                from: element,
                allowSlowRetry: allowSlowRetry,
                allowFallbackAttributes: allowFallbackAttributes,
                deadline: deadline
            )
        }
        /// Reads bounded surrounding text for a collapsed caret from a focused AX element; safe off main.
        var readElementCaretContext: (AXUIElement, Int, Int, Int, Date) -> ElementCaretRead? = { element, preLimit, postLimit, maxMarkerSteps, deadline in
            SelectionReader.readElementCaretContext(
                from: element,
                preLimit: preLimit,
                postLimit: postLimit,
                maxMarkerSteps: maxMarkerSteps,
                deadline: deadline
            )
        }

        static let live = Platform(
            frontmostApp: {
                let app = NSWorkspace.shared.frontmostApplication
                return FrontmostApp(pid: app?.processIdentifier, bundleID: app?.bundleIdentifier)
            },
            isAXTrusted: { $0.isProcessTrusted() },
            canPostEvents: { CGPreflightPostEventAccess() },
            isSecureInputActive: { AXContextChecker.isSecureEventInputEnabledLive() },
            isElementSecure: { $0.isFocusedElementSecure(element: $1) },
            isProcessFrontmost: { NSRunningApplication(processIdentifier: $0)?.isActive == true }
        )
    }

    /// Resolve the main-only facts on main, run one read on `readQueue`, and hand its outcome
    /// back on main. There is no synchronous form: one would let a caller put the whole ladder
    /// back on the main thread. Called off main it hops to main first (async, never `main.sync`,
    /// which could deadlock a main thread that is waiting on this queue).
    private static func readOffMain(
        platform: Platform,
        _ read: @escaping (FrontmostApp) -> Outcome,
        completion: @escaping (Outcome) -> Void
    ) {
        let dispatch = {
            let frontmost = platform.frontmostApp()
            readQueue.async {
                let outcome = read(frontmost)
                DispatchQueue.main.async { completion(outcome) }
            }
        }
        if Thread.isMainThread { dispatch() } else { DispatchQueue.main.async(execute: dispatch) }
    }

    /// Resolve main-only facts on main, run one bounded caret context read on `readQueue`, and
    /// deliver the result on main. Never uses `DispatchQueue.main.sync`.
    private static func readCaretOffMain(
        platform: Platform,
        _ read: @escaping (FrontmostApp) -> CaretContext?,
        completion: @escaping (CaretContext?) -> Void
    ) {
        let dispatch = {
            let frontmost = platform.frontmostApp()
            readQueue.async {
                let context = read(frontmost)
                DispatchQueue.main.async { completion(context) }
            }
        }
        if Thread.isMainThread { dispatch() } else { DispatchQueue.main.async(execute: dispatch) }
    }

    /// On-demand bounded read of surrounding prose around a collapsed typing caret, off the main
    /// thread on `readQueue`.
    ///
    /// Enforces fail-closed security gates (Accessibility trust, live Secure Event Input,
    /// `AppMuteStore`, own-process exclusion, and `isFocusedElementSecure`) before any text
    /// attribute read. Never calls `kAXValueAttribute` for full-document slicing, and bounds
    /// every read by `caretReadBudgetSeconds` (400 ms) and `maxMarkerSteps`.
    /// `completion` runs on main.
    public static func readCaretContext(
        preCharacters: Int = defaultCaretPreCharacters,
        postCharacters: Int = defaultCaretPostCharacters,
        maxMarkerSteps: Int = maxCaretMarkerWalkSteps,
        checker: AXContextChecker = .shared,
        muteStore: AppMuteStore = .shared,
        completion: @escaping (CaretContext?) -> Void
    ) {
        readCaretContext(
            preCharacters: preCharacters,
            postCharacters: postCharacters,
            maxMarkerSteps: maxMarkerSteps,
            checker: checker,
            muteStore: muteStore,
            platform: .live,
            now: Date.init,
            completion: completion
        )
    }

    /// `readCaretContext` with injectable platform and clock seams for deterministic tests.
    static func readCaretContext(
        preCharacters: Int = defaultCaretPreCharacters,
        postCharacters: Int = defaultCaretPostCharacters,
        maxMarkerSteps: Int = maxCaretMarkerWalkSteps,
        checker: AXContextChecker,
        muteStore: AppMuteStore,
        platform: Platform,
        now: @escaping () -> Date = Date.init,
        completion: @escaping (CaretContext?) -> Void
    ) {
        readCaretOffMain(platform: platform, { frontmost in
            readCaretContextImpl(
                preCharacters: max(0, preCharacters),
                postCharacters: max(0, postCharacters),
                maxMarkerSteps: max(0, maxMarkerSteps),
                checker: checker,
                muteStore: muteStore,
                platform: platform,
                frontmost: frontmost,
                now: now
            )
        }, completion: completion)
    }

    private static func readCaretContextImpl(
        preCharacters: Int,
        postCharacters: Int,
        maxMarkerSteps: Int,
        checker: AXContextChecker,
        muteStore: AppMuteStore,
        platform: Platform,
        frontmost: FrontmostApp,
        now: () -> Date
    ) -> CaretContext? {
        // Fail-closed security gates before touching any text attribute.
        guard platform.isAXTrusted(checker) else { return nil }
        guard !platform.isSecureInputActive() else { return nil }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard frontmost.pid != ownPID else { return nil }

        if muteStore.isMutedInCurrentContext(frontmost.bundleID, lookup: .live) {
            return nil
        }

        // Starts after the mute check, which may look up the page for a site rule.
        let deadline = now().addingTimeInterval(caretReadBudgetSeconds)
        let probe = checker.probeFocusedElements(
            activateManualAccessibilityIfEmpty: true,
            frontmostPID: frontmost.pid ?? 0,
            deadline: deadline
        )
        guard !probe.candidates.isEmpty else { return nil }

        // Fail closed across all probed candidates if any focused element is a secure field.
        for element in probe.candidates {
            guard now() < deadline else { return nil }
            if platform.isElementSecure(checker, element) {
                return nil
            }
        }

        for element in probe.candidates {
            guard now() < deadline else { return nil }
            let elementBundleID = SelectionMonitor.bundleID(owning: element) ?? frontmost.bundleID
            if elementBundleID != frontmost.bundleID,
               muteStore.isMutedInCurrentContext(elementBundleID, lookup: .live) {
                return nil
            }
            if let read = platform.readElementCaretContext(
                element,
                preCharacters,
                postCharacters,
                maxMarkerSteps,
                deadline
            ) {
                return CaretContext(
                    preCaretText: read.preCaretText,
                    postCaretText: read.postCaretText,
                    bundleID: elementBundleID,
                    provenance: read.provenance
                )
            }
        }

        return nil
    }

    /// Read the current selection through Accessibility, with a typed reason when there is none.
    /// This ordinary entry point can never synthesize keyboard input. `completion` runs on main.
    public static func readSelection(
        checker: AXContextChecker = .shared,
        muteStore: AppMuteStore = .shared,
        monitor: SelectionMonitor = .shared,
        now: Date = Date(),
        diagnostics: AIDiagnosticsStore? = .shared,
        clipboardCapture: (() -> PasteboardBroker.CopyCaptureOutcome)? = nil,
        completion: @escaping (Outcome) -> Void
    ) {
        readOffMain(platform: .live, {
            readSelectionImpl(
                checker: checker,
                muteStore: muteStore,
                monitor: monitor,
                now: now,
                diagnostics: diagnostics,
                clipboardFallbackPolicy: .disabled,
                clipboardCapture: clipboardCapture,
                platform: .live,
                frontmost: $0
            )
        }, completion: completion)
    }

    /// Combines a `SelectionReader.Outcome` with pre-activation `AXContextChecker` checks
    /// into a single fail-closed secure-focus snapshot for the source app.
    public static func isSecureSourceFocus(
        outcome: Outcome,
        isSecureEventInputActive: Bool,
        isFocusedElementSecure: Bool
    ) -> Bool {
        outcome.isSecureSourceContext || isSecureEventInputActive || isFocusedElementSecure
    }

    /// Read the current selection and capture whether the source app's focus was secure
    /// before any caller panel activates. Runs off the main thread on `readQueue`; `completion`
    /// runs on main.
    public static func readSelectionWithSecureFocusSnapshot(
        checker: AXContextChecker = .shared,
        muteStore: AppMuteStore = .shared,
        monitor: SelectionMonitor = .shared,
        now: Date = Date(),
        diagnostics: AIDiagnosticsStore? = .shared,
        clipboardCapture: (() -> PasteboardBroker.CopyCaptureOutcome)? = nil,
        completion: @escaping (Outcome, Bool) -> Void
    ) {
        let dispatch = {
            let frontmost = Platform.live.frontmostApp()
            readQueue.async {
                let outcome = readSelectionImpl(
                    checker: checker,
                    muteStore: muteStore,
                    monitor: monitor,
                    now: now,
                    diagnostics: diagnostics,
                    clipboardFallbackPolicy: .disabled,
                    clipboardCapture: clipboardCapture,
                    platform: .live,
                    frontmost: frontmost
                )
                let isSecureFocus = isSecureSourceFocus(
                    outcome: outcome,
                    isSecureEventInputActive: outcome.isSecureSourceContext
                        ? true
                        : Platform.live.isSecureInputActive(),
                    isFocusedElementSecure: outcome.isSecureSourceContext
                        ? true
                        : checker.isFocusedElementSecure()
                )
                DispatchQueue.main.async { completion(outcome, isSecureFocus) }
            }
        }
        if Thread.isMainThread { dispatch() } else { DispatchQueue.main.async(execute: dispatch) }
    }

    /// Read for a user-invoked AI action, permitting the brokered ⌘C tier only when AX exposes
    /// no focused element. This name is intentionally explicit: a caller cannot silently turn a
    /// general selection read into synthetic input by flipping a Boolean.
    ///
    /// A copy answer remains semantically ambiguous in AX-invisible editors: it may be selected
    /// text or the editor's copy-current-line behavior. The `.clipboard` result source preserves
    /// that provenance for diagnostics and UI; callers must not relabel it as AX-verified.
    /// `completion` runs on main.
    public static func readSelectionForExplicitAIAction(
        checker: AXContextChecker = .shared,
        muteStore: AppMuteStore = .shared,
        monitor: SelectionMonitor = .shared,
        now: Date = Date(),
        diagnostics: AIDiagnosticsStore? = .shared,
        clipboardCapture: (() -> PasteboardBroker.CopyCaptureOutcome)? = nil,
        completion: @escaping (Outcome) -> Void
    ) {
        readExplicitAIAction(
            checker: checker,
            muteStore: muteStore,
            monitor: monitor,
            now: now,
            diagnostics: diagnostics,
            clipboardCapture: clipboardCapture,
            platform: .live,
            completion: completion
        )
    }

    /// `readSelectionForExplicitAIAction` with the platform seam exposed to tests.
    static func readExplicitAIAction(
        checker: AXContextChecker,
        muteStore: AppMuteStore,
        monitor: SelectionMonitor,
        now: Date,
        diagnostics: AIDiagnosticsStore?,
        clipboardCapture: (() -> PasteboardBroker.CopyCaptureOutcome)?,
        platform: Platform,
        completion: @escaping (Outcome) -> Void
    ) {
        readOffMain(platform: platform, {
            readSelectionImpl(
                checker: checker,
                muteStore: muteStore,
                monitor: monitor,
                now: now,
                diagnostics: diagnostics,
                clipboardFallbackPolicy: .explicitAIAction,
                clipboardCapture: clipboardCapture,
                platform: platform,
                frontmost: $0
            )
        }, completion: completion)
    }

    /// Read for an explicit user-invoked action outside AI (such as speech synthesis), permitting
    /// the brokered ⌘C tier only when AX exposes no focused element. Ordinary `readSelection`
    /// remains strictly `.disabled`. `completion` runs on main.
    public static func readSelectionForExplicitUserAction(
        checker: AXContextChecker = .shared,
        muteStore: AppMuteStore = .shared,
        monitor: SelectionMonitor = .shared,
        now: Date = Date(),
        diagnostics: AIDiagnosticsStore? = .shared,
        clipboardCapture: (() -> PasteboardBroker.CopyCaptureOutcome)? = nil,
        completion: @escaping (Outcome) -> Void
    ) {
        readExplicitUserAction(
            checker: checker,
            muteStore: muteStore,
            monitor: monitor,
            now: now,
            diagnostics: diagnostics,
            clipboardCapture: clipboardCapture,
            platform: .live,
            completion: completion
        )
    }

    /// `readSelectionForExplicitUserAction` with the platform seam exposed to tests.
    static func readExplicitUserAction(
        checker: AXContextChecker,
        muteStore: AppMuteStore,
        monitor: SelectionMonitor,
        now: Date,
        diagnostics: AIDiagnosticsStore?,
        clipboardCapture: (() -> PasteboardBroker.CopyCaptureOutcome)?,
        platform: Platform,
        completion: @escaping (Outcome) -> Void
    ) {
        readOffMain(platform: platform, {
            readSelectionImpl(
                checker: checker,
                muteStore: muteStore,
                monitor: monitor,
                now: now,
                diagnostics: diagnostics,
                clipboardFallbackPolicy: .explicitUserAction,
                clipboardCapture: clipboardCapture,
                platform: platform,
                frontmost: $0
            )
        }, completion: completion)
    }

    /// Canonical implementation for both public capabilities. Never returns a blank-but-non-empty
    /// selection; see `isBlankSelection`.
    private static func readSelectionImpl(
        checker: AXContextChecker,
        muteStore: AppMuteStore,
        monitor: SelectionMonitor,
        now: Date,
        diagnostics: AIDiagnosticsStore?,
        clipboardFallbackPolicy: ClipboardFallbackPolicy,
        clipboardCapture: (() -> PasteboardBroker.CopyCaptureOutcome)?,
        platform: Platform,
        frontmost: FrontmostApp
    ) -> Outcome {
        let started = Date()
        let deadline = started.addingTimeInterval(readBudgetSeconds)

        let axTrusted = platform.isAXTrusted(checker)
        let secureInput = platform.isSecureInputActive()

        // The frontmost app was resolved once, on main, before this read was dispatched, and is
        // threaded through. Reading it separately in each probe let a hotkey pressed mid
        // app-switch wake one app, probe a second, and be reported against a third — which is
        // unfalsifiable from the diagnostic report. (And `NSWorkspace` is not read on this queue.)
        let frontmostBundleID = frontmost.bundleID
        let frontmostPID = frontmost.pid
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontmostIsOwnProcess = frontmostPID == ownPID

        var candidates: [Candidate] = []
        var focusAvailable = false
        var secureFieldFocused = false
        var probeSummary = "skipped"

        // Skip the AX round-trips entirely when a hard block already applies — they would only
        // burn IPC time to produce a result `evaluate` is going to discard.
        if axTrusted, !secureInput {
            // `activateManualAccessibilityIfEmpty`: a Chromium app that has never published its
            // accessibility tree answers every focus probe with nothing. Switching it on and
            // re-probing is the difference between reading the selection and reporting that the
            // user has not made one.
            let probe = checker.probeFocusedElements(
                activateManualAccessibilityIfEmpty: true,
                // Never nil: `probeFocusedElements` resolves a nil pid through `NSWorkspace`,
                // which this queue does not touch. 0 reads as "no frontmost app" in every probe.
                frontmostPID: frontmostPID ?? 0,
                deadline: deadline
            )
            let elements = probe.candidates
            probeSummary = probe.summary
            focusAvailable = !elements.isEmpty

            var budgetExhausted = false
            // Once a read has actually timed out the target app is stalled and further probes
            // only add latency to a result that will not improve — so the first timeout
            // downgrades every remaining read to a single fast attribute.
            var stalling = false
            for (index, element) in elements.enumerated() {
                guard Date() < deadline else { budgetExhausted = true; break }

                if platform.isElementSecure(checker, element) {
                    secureFieldFocused = true
                    probeSummary += " secureField"
                    break
                }

                let read = platform.readElementSelection(
                    element,
                    index == 0 && !stalling,
                    !stalling,
                    deadline
                )
                if read.timedOut { stalling = true }
                let candidate = makeCandidate(
                    text: read.text,
                    via: read.via,
                    element: element,
                    ownPID: ownPID,
                    isRegularApp: platform.isRegularApp,
                    oversizedCharacterCount: read.oversizedCharacterCount,
                    supportsSelectionAttributes: read.supportsSelectionAttributes,
                    readWasIncomplete: stalling
                )
                candidates.append(candidate)
                // Deliberately no early exit on the first non-blank read. Whether a candidate is
                // *usable* is `evaluate`'s call, not ours: mid app-switch the system-wide probe
                // resolves into the app the user just left, and stopping there would hand the
                // gate a muted app's text as the only option — walking straight around a mute,
                // or refusing while the real selection sat unread on the next probe.
                // An over-cap body is already released. Reading a later, smaller selection and
                // transforming that would hide the refusal. Only the frontmost app's own (or an
                // unattributable) body settles it: one left over from the app being switched away
                // from must not hide the frontmost app's selection on a later probe.
                if read.oversizedCharacterCount != nil,
                   candidate.bundleID == nil || frontmostBundleID == nil || candidate.bundleID == frontmostBundleID {
                    break
                }
            }

            // Nothing on any focused element. Widen before giving up: the focused node is often
            // not the element that owns the selection — Chromium keeps marker attributes on the
            // enclosing web area, and several native apps answer on the scroll/text area.
            //
            // Not when `stalling`: the target app has already blown one AX timeout, so every
            // extra hop is latency spent on an answer that is not coming. Not when we are
            // frontmost either — widening from our own panel would surface our own UI text, and
            // the cache is the correct recovery for that case.
            if !secureFieldFocused,
               !budgetExhausted,
               !stalling,
               !frontmostIsOwnProcess,
               candidates.allSatisfy({
                   isBlankSelection($0.text) && $0.oversizedCharacterCount == nil
               }),
               Date() < deadline {
                let widened = readFromRelatedElements(
                    of: elements,
                    frontmostPID: frontmostPID,
                    deadline: deadline
                )
                if let widened {
                    candidates.append(
                        makeCandidate(
                            text: widened.text,
                            via: widened.via,
                            element: widened.element,
                            ownPID: ownPID,
                            isRegularApp: platform.isRegularApp,
                            oversizedCharacterCount: widened.oversizedCharacterCount
                        )
                    )
                    focusAvailable = true
                    probeSummary += " widened:\(widened.via.rawValue)"
                }
            }
            if budgetExhausted || Date() >= deadline {
                probeSummary += " budget:exhausted"
            }
        }

        // One answer per app: a site rule may need a page lookup, and `evaluate` asks more than once.
        var muteVerdicts: [String?: Bool] = [:]
        var outcome = evaluate(
            axTrusted: axTrusted,
            secureInputActive: secureInput,
            secureFieldFocused: secureFieldFocused,
            frontmostBundleID: frontmostBundleID,
            frontmostPID: frontmostPID,
            frontmostIsOwnProcess: frontmostIsOwnProcess,
            focusAvailable: focusAvailable,
            candidates: candidates,
            cached: monitor.rawCachedSelection(),
            now: now,
            isMuted: { bundleID in
                if let known = muteVerdicts[bundleID] { return known }
                let muted = muteStore.isMutedInCurrentContext(bundleID, lookup: .live)
                muteVerdicts[bundleID] = muted
                return muted
            },
            isWeakAX: { Self.isWeakAXApp(bundleID: $0) }
        )

        // Tier of last resort: a brokered ⌘C, only when the app published no focused element at
        // all and the caller explicitly opted in. Secure Input is re-checked live — it can have
        // been engaged in the time the AX ladder spent failing.
        if clipboardFallbackPolicy.isAuthorized,
           case .failure(let failure) = outcome,
           let frontmostPID,
           shouldAttemptClipboardFallback(
               failure: failure,
               frontmostIsOwnProcess: frontmostIsOwnProcess,
               canPostEvents: platform.canPostEvents(),
               secureInputActive: platform.isSecureInputActive(),
               sourceAppStillFrontmost: PasteboardBroker.frontmostProcessMatches(
                   expectedPID: frontmostPID,
                   actualPID: platform.isProcessFrontmost(frontmostPID) ? frontmostPID : nil
               )
           ) {
            let capture = clipboardCapture?()
                ?? PasteboardBroker.shared.captureSelectionViaCopy(
                    expectedFrontmostPID: frontmostPID,
                    frontmostPIDProvider: {
                        platform.isProcessFrontmost(frontmostPID) ? frontmostPID : nil
                    },
                    secureInputProvider: platform.isSecureInputActive
                )
            probeSummary += " clipboard:\(capture.diagnosticLabel)"
            switch capture {
            case .captured(let text, let markers):
                if !markers.isEmpty {
                    probeSummary += " clipboardMarkers:\(markers.diagnosticLabel)"
                }
                if let rescued = outcomeForClipboardCapture(
                    text: text,
                    bundleID: frontmostBundleID,
                    sourcePID: frontmostPID,
                    clipboardPrivacyMarkers: markers
                ) {
                    outcome = rescued
                }
            case .concealedPayload:
                outcome = .failure(.concealedSelection)
            case .boardUnchanged, .noStringOnBoard, .postFailed,
                 .sourceAppChanged, .secureInputActive, .clipboardChanged:
                break
            }
        }

        let elapsedMilliseconds = Int(Date().timeIntervalSince(started) * 1000)
        let label = describe(outcome)
        let resolvedBundleID = outcome.result?.bundleID ?? frontmostBundleID
        let via = outcome.result?.via ?? .unknown
        let safeBundleID = DevTypeLog.boundedPublicIdentifier(
            resolvedBundleID,
            label: "bundleID"
        )
        let safeProbeSummary = DevTypeLog.boundedPublicIdentifier(
            probeSummary,
            label: "selectionProbes"
        )

        diagnostics?.recordSelectionRead(
            outcome: label,
            bundleID: resolvedBundleID,
            candidateCount: candidates.count,
            characters: outcome.result?.text.count ?? 0,
            probeSummary: probeSummary,
            via: via.rawValue,
            elapsedMilliseconds: elapsedMilliseconds,
            at: now
        )

        // Privacy: outcome, app, attribute, and length. Never the text.
        let logLine = """
            [Selection] read outcome=\(label) \
            app=\(safeBundleID) \
            via=\(via.rawValue) \
            candidates=\(candidates.count) \
            chars=\(outcome.result?.text.count ?? 0) \
            elapsedMs=\(elapsedMilliseconds) \
            probes=\(safeProbeSummary)
            """
        if outcome.result == nil {
            DevTypeLog.selection.error("\(logLine, privacy: .public)")
        } else {
            DevTypeLog.selection.info("\(logLine, privacy: .public)")
        }
        return outcome
    }

    /// Apps seeded as AX false-success (Chrome, Slack, Electron, …) — treat selection
    /// as untrustworthy for the typed-path staleness gate.
    public static func isWeakAXApp(bundleID: String) -> Bool {
        AXWriteCapabilityStore.seedVerdict(bundleID: bundleID) == .falseSuccess
    }

    /// Stable one-word outcome label for the diagnostic report.
    public static func describe(_ outcome: Outcome) -> String {
        switch outcome {
        case .selection(let result): return result.source.rawValue
        case .failure(let failure): return failure.diagnosticLabel
        }
    }

    /// The process a result for an element owned by `elementPID` may be bound to, or `nil` when
    /// the caller should bind to the frontmost app instead.
    ///
    /// An element's owner is not always an app. WebKit serves web content from its WebContent
    /// process, so in Safari `elementPID` is a helper that is never frontmost, and binding to it
    /// would refuse every replacement there. Only an ordinary app — mid app-switch, the one the
    /// user just left — or DevType itself is a better answer than the frontmost app.
    static func deliveryPID(
        elementPID: pid_t?,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        isRegularApp: (pid_t) -> Bool = { SelectionReader.isRegularApp(pid: $0) }
    ) -> pid_t? {
        guard let elementPID, elementPID == ownPID || isRegularApp(elementPID) else { return nil }
        return elementPID
    }

    static func isRegularApp(pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
    }

    private static func makeCandidate(
        text: String?,
        via: ReadVia,
        element: AXUIElement,
        ownPID: pid_t,
        isRegularApp: (pid_t) -> Bool,
        oversizedCharacterCount: Int? = nil,
        supportsSelectionAttributes: Bool = true,
        readWasIncomplete: Bool = false
    ) -> Candidate {
        var pid: pid_t = 0
        let pidStatus = AXUIElementGetPid(element, &pid)
        let resolvedPID: pid_t? = (pidStatus == .success && pid > 0) ? pid : nil
        let elementBundleID = resolvedPID.flatMap {
            NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
        }
        return Candidate(
            text: text,
            // An unreadable pid resolves to "not ours", which prefers using the text over
            // discarding it. Refusing on an unknown pid would reintroduce the false "no
            // selection" this whole path exists to remove.
            isOwnProcess: resolvedPID == ownPID,
            bundleID: elementBundleID,
            sourcePID: deliveryPID(elementPID: resolvedPID, ownPID: ownPID, isRegularApp: isRegularApp),
            via: via,
            oversizedCharacterCount: oversizedCharacterCount,
            supportsSelectionAttributes: supportsSelectionAttributes,
            readWasIncomplete: readWasIncomplete,
            element: element
        )
    }

    // MARK: - Widening past the focused element

    struct WidenedRead {
        let text: String?
        let oversizedCharacterCount: Int?
        let via: ReadVia
        let element: AXUIElement
    }

    /// Bounded search outward from the focused elements: ancestors first, then the app element.
    ///
    /// Only ever runs when every focused element reported nothing, so its cost is paid on a read
    /// that would otherwise have failed outright.
    private static func readFromRelatedElements(
        of elements: [AXUIElement],
        frontmostPID: pid_t?,
        deadline: Date
    ) -> WidenedRead? {
        for element in elements {
            for (hop, ancestor) in ancestors(of: element).enumerated() {
                guard Date() < deadline else { return nil }
                let read = readSelectedText(
                    from: ancestor,
                    allowSlowRetry: false,
                    allowFallbackAttributes: true,
                    deadline: deadline
                )
                if let widened = widenedRead(from: read, via: .ancestor(hop + 1), element: ancestor) {
                    return widened
                }
            }
        }

        // Last resort: the application element itself. Chromium answers the marker attributes
        // here even when no focused node does, which is the difference between a working Prompt
        // Enhance in an Electron app and a "no selection" alert.
        guard let frontmostPID, frontmostPID > 0, Date() < deadline else { return nil }
        let appElement = AXUIElementCreateApplication(frontmostPID)
        AXContextChecker.applyMessagingTimeout(to: appElement)
        let read = readSelectedText(
            from: appElement,
            allowSlowRetry: false,
            allowFallbackAttributes: true,
            deadline: deadline
        )
        return widenedRead(from: read, via: .applicationElement, element: appElement)
    }

    /// A non-blank selection, or an over-cap count with the body already released.
    /// Blank over-cap reads stay nil so the walk can continue; they are not too-large.
    private static func widenedRead(from read: ElementRead, via: ReadVia, element: AXUIElement) -> WidenedRead? {
        guard read.oversizedCharacterCount != nil || !isBlankSelection(read.text) else { return nil }
        return WidenedRead(
            text: read.text,
            oversizedCharacterCount: read.oversizedCharacterCount,
            via: via,
            element: element
        )
    }

    /// Up to `limit` `AXParent` hops, with a cycle guard.
    ///
    /// The guard is not theoretical: a malformed AX tree that reports itself (or a sibling
    /// already visited) as its own parent would otherwise walk the same node `limit` times and
    /// pay a full attribute ladder for each.
    static func ancestors(of element: AXUIElement, limit: Int = maxAncestorHops) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var current = element
        for _ in 0..<max(0, limit) {
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                current,
                kAXParentAttribute as CFString,
                &parentRef
            ) == .success,
                let parentRef,
                CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                break
            }
            let parent = unsafeBitCast(parentRef, to: AXUIElement.self)
            if CFEqual(parent, element) || result.contains(where: { CFEqual($0, parent) }) {
                break
            }
            AXContextChecker.applyMessagingTimeout(to: parent)
            result.append(parent)
            current = parent
        }
        return result
    }

    // MARK: - AX read ladder

    /// One element's selection read: the text, how it was obtained, and whether AX timed out.
    ///
    /// The timeout flag matters on its own: `.cannotComplete` is a stalled app, not an empty
    /// selection, and the two used to be indistinguishable at the call site.
    public struct ElementRead: Equatable {
        public let text: String?
        public let timedOut: Bool
        public let via: ReadVia
        /// Set only when a non-blank body was over `maxSelectionCharacters` and released.
        public let oversizedCharacterCount: Int?
        /// True when the element answered at least one selection attribute (`AXSelectedText`,
        /// `AXSelectedTextRange`, `AXSelectedTextRanges`, or `AXSelectedTextMarkerRange`) with
        /// `.success`, confirming that a blank/nil result represents an empty selection rather
        /// than an unsupported accessibility surface.
        public let supportsSelectionAttributes: Bool

        public init(
            text: String?,
            timedOut: Bool,
            via: ReadVia = .unknown,
            oversizedCharacterCount: Int? = nil,
            supportsSelectionAttributes: Bool = true
        ) {
            // A count means the body was released. Never keep both.
            self.text = oversizedCharacterCount == nil ? text : nil
            self.timedOut = timedOut
            self.via = via
            self.oversizedCharacterCount = oversizedCharacterCount
            self.supportsSelectionAttributes = supportsSelectionAttributes
        }
    }

    /// A string after the character ceiling. `text` is nil when the body was released.
    struct BoundedSelection: Equatable {
        var text: String?
        var oversizedCharacterCount: Int?

        static let unavailable = BoundedSelection(text: nil, oversizedCharacterCount: nil)
    }

    /// Count, then keep or release. `String.count` is Characters, the same unit `evaluate` uses.
    ///
    /// Over the cap the body is not truncated and not returned. Non-blank text becomes a count
    /// only. Blank text (the existing blank set) becomes neither, so it is not "too large".
    static func boundSelectionBody(_ text: String) -> BoundedSelection {
        let count = text.count
        guard count > maxSelectionCharacters else {
            return BoundedSelection(text: text, oversizedCharacterCount: nil)
        }
        guard !isBlankSelection(text) else {
            return .unavailable
        }
        return BoundedSelection(text: nil, oversizedCharacterCount: count)
    }

    /// `nil` means the body is under the cap but blank, so the ladder should try the next rung.
    /// Any other result stops the ladder: a usable body, a too-large count, or a blank over-cap drop.
    private static func elementRead(bounding body: String, via: ReadVia, timedOut: Bool) -> ElementRead? {
        let bound = boundSelectionBody(body)
        if let count = bound.oversizedCharacterCount {
            return ElementRead(text: nil, timedOut: false, via: via, oversizedCharacterCount: count)
        }
        if let kept = bound.text {
            guard !isBlankSelection(kept) else { return nil }
            return ElementRead(text: kept, timedOut: false, via: via)
        }
        return ElementRead(text: nil, timedOut: timedOut, via: via)
    }

    /// Shared AX attribute read used by `SelectionMonitor` and the explicit command paths.
    ///
    /// Returns `nil` rather than a blank string so callers cannot mistake "the app answered with
    /// a space" for a real selection.
    ///
    /// - Parameter allowFallbackAttributes: try the range, attributed, value-substring, plural
    ///   and text-marker forms when the primary attribute reports nothing. **Off for
    ///   high-frequency callers**, which pay for the extra IPC on every keystroke.
    /// - Parameter allowValueSlice: permit the `kAXValue`-sliced-by-range rung, which pulls the
    ///   element's *whole* value across AX IPC when `kAXNumberOfCharacters` is a whole number
    ///   from zero through `maxSliceableDocumentCharacters`. Off for `SelectionMonitor`; the
    ///   explicit reads keep it.
    public static func copySelectedText(
        from element: AXUIElement,
        allowSlowRetry: Bool = false,
        allowFallbackAttributes: Bool = true,
        allowValueSlice: Bool = true
    ) -> String? {
        readSelectedText(
            from: element,
            allowSlowRetry: allowSlowRetry,
            allowFallbackAttributes: allowFallbackAttributes,
            allowValueSlice: allowValueSlice
        ).text
    }

    static func readSelectedText(
        from element: AXUIElement,
        allowSlowRetry: Bool,
        allowFallbackAttributes: Bool,
        allowValueSlice: Bool = true,
        deadline: Date? = nil
    ) -> ElementRead {
        // Every deadline exit below reports `timedOut`: rungs were left unread, so a blank result
        // is not evidence that nothing is selected.
        AXContextChecker.applyMessagingTimeout(to: element)

        let (text, status) = copyAttributeString(element, kAXSelectedTextAttribute as String)
        var supportsSelectionAttributes = status == .success
        if let text, let read = elementRead(bounding: text, via: .selectedText, timedOut: false) {
            return read
        }

        var timedOut = status == .cannotComplete

        // A timed-out read is not an empty selection — it is the large-selection case, where the
        // 0.05 s engine-wide timeout is simply too short to copy the string across. Retry once on
        // a longer budget, then put the timeout straight back so the fallback attributes below
        // cannot each cost another half second.
        if allowSlowRetry, status == .cannotComplete {
            AXContextChecker.applyMessagingTimeout(to: element, seconds: slowReadTimeoutSeconds)
            let (retry, retryStatus) = copyAttributeString(element, kAXSelectedTextAttribute as String)
            AXContextChecker.applyMessagingTimeout(to: element)
            if retryStatus == .success { supportsSelectionAttributes = true }
            timedOut = retryStatus == .cannotComplete
            if let retry, let read = elementRead(bounding: retry, via: .selectedTextSlow, timedOut: timedOut) {
                return read
            }
        }

        guard allowFallbackAttributes else {
            return ElementRead(
                text: nil,
                timedOut: timedOut,
                via: .unknown,
                supportsSelectionAttributes: supportsSelectionAttributes
            )
        }

        // `AXSelectedTextRange` is read once and reused by the three rungs that need it: an app
        // that does not implement it drops out of all three after a single round-trip.
        let rangeProbe = copySelectedRangeValue(element)
        if rangeProbe.supported { supportsSelectionAttributes = true }
        if let rangeValue = rangeProbe.value {
            if let ranged = copyStringForRange(element, rangeValue, attributed: false),
               let read = elementRead(bounding: ranged, via: .stringForRange, timedOut: timedOut) {
                return read
            }
            guard deadline.map({ Date() < $0 }) ?? true else {
                return ElementRead(
                    text: nil,
                    timedOut: true,
                    via: .unknown,
                    supportsSelectionAttributes: supportsSelectionAttributes
                )
            }
            // Apple documents `accessibilityAttributedString(for:)` separately from
            // `accessibilityString(for:)`, and rich-text views (Mail, Notes, TextEdit RTF)
            // routinely implement only the attributed one.
            if let attributed = copyStringForRange(element, rangeValue, attributed: true),
               let read = elementRead(bounding: attributed, via: .attributedStringForRange, timedOut: timedOut) {
                return read
            }
            // Neither parameterized form implemented, but the element still exposes its whole
            // value: slice it with the selected range. UTF-16 offsets, so this goes through
            // NSString — `String.Index` arithmetic would corrupt any selection containing an
            // emoji or a combining mark.
            if allowValueSlice,
               let sliced = copyValueSubstring(element, rangeValue),
               let read = elementRead(bounding: sliced, via: .valueSubstring, timedOut: timedOut) {
                return read
            }
        }

        guard deadline.map({ Date() < $0 }) ?? true else {
            return ElementRead(
                text: nil,
                timedOut: true,
                via: .unknown,
                supportsSelectionAttributes: supportsSelectionAttributes
            )
        }

        let pluralProbe = copySelectedTextByRanges(
            element,
            deadline: deadline,
            allowValueSlice: allowValueSlice
        )
        if pluralProbe.supported { supportsSelectionAttributes = true }
        if let plural = pluralProbe.selection {
            if let count = plural.oversizedCharacterCount {
                return ElementRead(
                    text: nil,
                    timedOut: false,
                    via: .selectedTextRanges,
                    oversizedCharacterCount: count,
                    supportsSelectionAttributes: true
                )
            }
            if let text = plural.text,
               let read = elementRead(bounding: text, via: .selectedTextRanges, timedOut: timedOut) {
                return read
            }
        }

        guard deadline.map({ Date() < $0 }) ?? true else {
            return ElementRead(
                text: nil,
                timedOut: true,
                via: .unknown,
                supportsSelectionAttributes: supportsSelectionAttributes
            )
        }

        let markerProbe = copySelectedTextByTextMarker(element)
        if markerProbe.supported { supportsSelectionAttributes = true }
        if let marked = markerProbe.selection {
            if let count = marked.oversizedCharacterCount {
                return ElementRead(
                    text: nil,
                    timedOut: false,
                    via: .textMarker,
                    oversizedCharacterCount: count,
                    supportsSelectionAttributes: true
                )
            }
            if let text = marked.text,
               let read = elementRead(bounding: text, via: .textMarker, timedOut: timedOut) {
                return read
            }
            if marked.text == nil {
                // Blank and over the cap: the body is gone, and later rungs do not exist.
                return ElementRead(
                    text: nil,
                    timedOut: timedOut,
                    via: .textMarker,
                    supportsSelectionAttributes: supportsSelectionAttributes
                )
            }
        }
        return ElementRead(
            text: nil,
            timedOut: timedOut,
            via: .unknown,
            supportsSelectionAttributes: supportsSelectionAttributes
        )
    }

    private static func copyAttributeString(
        _ element: AXUIElement,
        _ attribute: String
    ) -> (String?, AXError) {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard status == .success else { return (nil, status) }
        return (ref as? String, status)
    }

    /// `kAXSelectedTextRange` as an `AXValue`, rejecting carets and absurd ranges while
    /// preserving whether the attribute itself was supported (`.success`).
    private static func copySelectedRangeValue(_ element: AXUIElement) -> (value: AXValue?, supported: Bool) {
        var rangeRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        )
        guard status == .success else { return (nil, false) }
        guard let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return (nil, true)
        }
        let axValue = unsafeBitCast(rangeRef, to: AXValue.self)
        guard isUsableSelectedRange(axValue) else { return (nil, true) }
        return (axValue, true)
    }

    /// A zero-length range is a caret, not a selection: asking for the string of an empty range
    /// returns "" in some apps and the *whole document* in others. A negative location is a
    /// malformed answer, and a length past `maxSelectionCharacters` is a select-all we refuse to
    /// drag across AX IPC on the main thread.
    static func isUsableSelectedRange(_ value: AXValue) -> Bool {
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value, .cfRange, &range) else { return false }
        return range.location >= 0 && range.length > 0 && range.length <= maxSelectionCharacters
    }

    /// `kAXSelectedTextRange` for a collapsed caret (`location >= 0 && length == 0`).
    /// Keeps `isUsableSelectedRange` strict for non-empty selection replacement.
    static func copyCaretRangeValue(_ element: AXUIElement) -> CFRange? {
        var rangeRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        )
        guard status == .success,
              let rangeRef,
              CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = unsafeBitCast(rangeRef, to: AXValue.self)
        return collapsedCaretRange(from: axValue)
    }

    /// Extracts a collapsed caret `CFRange` (`location >= 0 && length == 0`) from an `AXValue`.
    static func collapsedCaretRange(from value: AXValue) -> CFRange? {
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value, .cfRange, &range) else { return nil }
        guard range.location >= 0, range.length == 0 else { return nil }
        return range
    }

    /// Computes bounded pre-caret and post-caret `CFRange` windows around `caretLocation`,
    /// clamped by `totalCharacters` when present. Never returns a zero-length range.
    static func caretContextRanges(
        caretLocation: Int,
        totalCharacters: Int?,
        preLimit: Int = defaultCaretPreCharacters,
        postLimit: Int = defaultCaretPostCharacters
    ) -> (pre: CFRange?, post: CFRange?) {
        guard caretLocation >= 0 else { return (nil, nil) }
        let clampedPre = max(0, preLimit)
        let clampedPost = max(0, postLimit)

        let effectiveCaret: Int
        if let totalCharacters, totalCharacters >= 0 {
            effectiveCaret = min(caretLocation, totalCharacters)
        } else {
            effectiveCaret = caretLocation
        }

        let preStart = max(0, effectiveCaret - clampedPre)
        let preLength = effectiveCaret - preStart
        let preRange: CFRange? = preLength > 0
            ? CFRange(location: preStart, length: preLength)
            : nil

        let postLength: Int
        if let totalCharacters, totalCharacters >= 0 {
            postLength = min(clampedPost, max(0, totalCharacters - effectiveCaret))
        } else {
            postLength = clampedPost
        }
        let postRange: CFRange? = postLength > 0
            ? CFRange(location: effectiveCaret, length: postLength)
            : nil

        return (preRange, postRange)
    }

    /// Injectable seam for range-based caret context reads (never touches `kAXValueAttribute`).
    struct CaretRangeSeam {
        var copyCaretRange: () -> CFRange?
        var copyCharacterCount: () -> Int?
        var copyStringForRange: (CFRange, Bool) -> String?
    }

    /// Injectable seam for Chromium/Electron text-marker caret traversal.
    struct CaretMarkerSeam<Marker, MarkerRange> {
        var selectedMarkerRange: () -> MarkerRange?
        var startMarker: (MarkerRange) -> Marker?
        var endMarker: (MarkerRange) -> Marker?
        var markersEqual: (Marker, Marker) -> Bool
        var previousMarker: (Marker) -> Marker?
        var nextMarker: (Marker) -> Marker?
        var markerRange: (Marker, Marker) -> MarkerRange?
        var stringForMarkerRange: (MarkerRange) -> String?
    }

    /// Reads bounded pre-caret and post-caret text from `element` without ever touching
    /// `kAXValueAttribute`: tries range-based `kAXStringForRangeParameterizedAttribute` first
    /// (native AppKit editors), then falls back to Chromium/Electron text-marker walking.
    static func readElementCaretContext(
        from element: AXUIElement,
        preLimit: Int = defaultCaretPreCharacters,
        postLimit: Int = defaultCaretPostCharacters,
        maxMarkerSteps: Int = maxCaretMarkerWalkSteps,
        deadline: Date,
        now: () -> Date = Date.init
    ) -> ElementCaretRead? {
        AXContextChecker.applyMessagingTimeout(to: element)
        guard now() < deadline else { return nil }

        let rangeSeam = CaretRangeSeam(
            copyCaretRange: { copyCaretRangeValue(element) },
            copyCharacterCount: { copyDocumentCharacterCount(element) },
            copyStringForRange: { cfRange, attributed in
                var mutableRange = cfRange
                guard let axRange = AXValueCreate(.cfRange, &mutableRange) else { return nil }
                return copyStringForRange(element, axRange, attributed: attributed)
            }
        )
        if let ranged = readCaretContextByRange(
            seam: rangeSeam,
            preLimit: preLimit,
            postLimit: postLimit,
            deadline: deadline,
            now: now
        ) {
            return ranged
        }

        guard now() < deadline else { return nil }
        if let pid = SelectionMonitor.pid(owning: element), pid > 0 {
            _ = AXContextChecker.shared.ensureManualAccessibility(pid: pid)
        }
        guard now() < deadline else { return nil }

        let markerSeam = makeLiveCaretMarkerSeam(for: element)
        return readCaretContextByTextMarker(
            seam: markerSeam,
            preLimit: preLimit,
            postLimit: postLimit,
            maxSteps: maxMarkerSteps,
            deadline: deadline,
            now: now
        )
    }

    static func readCaretContextByRange(
        seam: CaretRangeSeam,
        preLimit: Int = defaultCaretPreCharacters,
        postLimit: Int = defaultCaretPostCharacters,
        deadline: Date,
        now: () -> Date = Date.init
    ) -> ElementCaretRead? {
        guard now() < deadline, let caretRange = seam.copyCaretRange() else { return nil }
        guard caretRange.location >= 0, caretRange.length == 0 else { return nil }
        guard now() < deadline else { return nil }

        let totalCharacters = seam.copyCharacterCount()
        let windows = caretContextRanges(
            caretLocation: caretRange.location,
            totalCharacters: totalCharacters,
            preLimit: preLimit,
            postLimit: postLimit
        )
        guard windows.pre != nil || windows.post != nil else { return nil }

        var preText = ""
        var postText = ""
        var readAny = false
        var usedAttributed = false

        if let preWindow = windows.pre, now() < deadline {
            if let plain = seam.copyStringForRange(preWindow, false) {
                preText = String(plain.suffix(max(0, preLimit)))
                readAny = true
            } else if now() < deadline, let attributed = seam.copyStringForRange(preWindow, true) {
                preText = String(attributed.suffix(max(0, preLimit)))
                readAny = true
                usedAttributed = true
            }
        }

        if let postWindow = windows.post, now() < deadline {
            if let plain = seam.copyStringForRange(postWindow, false) {
                postText = String(plain.prefix(max(0, postLimit)))
                readAny = true
            } else if now() < deadline, let attributed = seam.copyStringForRange(postWindow, true) {
                postText = String(attributed.prefix(max(0, postLimit)))
                readAny = true
                usedAttributed = true
            }
        }

        guard readAny else { return nil }
        return ElementCaretRead(
            preCaretText: preText,
            postCaretText: postText,
            provenance: usedAttributed ? .attributedStringForRange : .stringForRange
        )
    }

    static func readCaretContextByTextMarker<Marker, MarkerRange>(
        seam: CaretMarkerSeam<Marker, MarkerRange>,
        preLimit: Int = defaultCaretPreCharacters,
        postLimit: Int = defaultCaretPostCharacters,
        maxSteps: Int = maxCaretMarkerWalkSteps,
        deadline: Date,
        now: () -> Date = Date.init
    ) -> ElementCaretRead? {
        guard now() < deadline, let selectedRange = seam.selectedMarkerRange() else { return nil }
        guard now() < deadline, let startMarker = seam.startMarker(selectedRange) else { return nil }
        guard now() < deadline, let endMarker = seam.endMarker(selectedRange) else { return nil }
        // Collapsed caret only: non-empty selections belong to the selection-reading path.
        guard seam.markersEqual(startMarker, endMarker) else { return nil }

        let stepCap = max(0, maxSteps)
        let boundedPreLimit = max(0, preLimit)
        let boundedPostLimit = max(0, postLimit)

        var preStart = startMarker
        var walkedBack = 0
        if boundedPreLimit > 0 {
            while walkedBack < stepCap, now() < deadline {
                guard let previous = seam.previousMarker(preStart),
                      !seam.markersEqual(previous, preStart) else {
                    break
                }
                preStart = previous
                walkedBack += 1
            }
        }

        var preText = ""
        var readAny = false
        // The deadline bounds the walk. What it already covered is still read, with one string
        // read per side, so an exhausted budget yields partial context instead of none.
        if walkedBack > 0,
           let range = seam.markerRange(preStart, startMarker),
           let raw = seam.stringForMarkerRange(range) {
            preText = String(raw.suffix(boundedPreLimit))
            readAny = true
        }

        var postEnd = endMarker
        var walkedForward = 0
        if boundedPostLimit > 0 {
            while walkedForward < stepCap, now() < deadline {
                guard let next = seam.nextMarker(postEnd),
                      !seam.markersEqual(next, postEnd) else {
                    break
                }
                postEnd = next
                walkedForward += 1
            }
        }

        var postText = ""
        if walkedForward > 0,
           let range = seam.markerRange(endMarker, postEnd),
           let raw = seam.stringForMarkerRange(range) {
            postText = String(raw.prefix(boundedPostLimit))
            readAny = true
        }

        guard readAny else { return nil }
        return ElementCaretRead(
            preCaretText: preText,
            postCaretText: postText,
            provenance: .textMarkerWalk
        )
    }

    private static func makeLiveCaretMarkerSeam(
        for element: AXUIElement
    ) -> CaretMarkerSeam<CFTypeRef, CFTypeRef> {
        // Bounds every call on this element, including the string reads made after the walk's deadline.
        AXContextChecker.applyMessagingTimeout(to: element)
        return CaretMarkerSeam(
            selectedMarkerRange: {
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(
                    element,
                    selectedTextMarkerRangeAttribute as CFString,
                    &ref
                ) == .success else { return nil }
                return ref
            },
            startMarker: { markerRange in
                copyParameterizedRef(element, startTextMarkerForRangeAttribute, parameter: markerRange)
            },
            endMarker: { markerRange in
                copyParameterizedRef(element, endTextMarkerForRangeAttribute, parameter: markerRange)
            },
            markersEqual: { lhs, rhs in
                CFEqual(lhs, rhs)
            },
            previousMarker: { marker in
                copyParameterizedRef(element, previousTextMarkerForMarkerAttribute, parameter: marker)
                    ?? copyParameterizedRef(element, previousTextMarkerAttribute, parameter: marker)
            },
            nextMarker: { marker in
                copyParameterizedRef(element, nextTextMarkerForMarkerAttribute, parameter: marker)
                    ?? copyParameterizedRef(element, nextTextMarkerAttribute, parameter: marker)
            },
            markerRange: { first, second in
                let pair: CFArray = [first, second] as CFArray
                return copyParameterizedRef(
                    element,
                    textMarkerRangeForUnorderedMarkersAttribute,
                    parameter: pair
                )
            },
            stringForMarkerRange: { markerRange in
                guard let ref = copyParameterizedRef(
                    element,
                    stringForTextMarkerRangeAttribute,
                    parameter: markerRange
                ) else { return nil }
                if let plain = ref as? String {
                    return plain
                }
                return (ref as? NSAttributedString)?.string
            }
        )
    }

    private static func copyParameterizedRef(
        _ element: AXUIElement,
        _ attribute: String,
        parameter: CFTypeRef
    ) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            attribute as CFString,
            parameter,
            &ref
        ) == .success else {
            return nil
        }
        return ref
    }

    private static func copyDocumentCharacterCount(_ element: AXUIElement) -> Int? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXNumberOfCharactersAttribute as CFString,
            &ref
        ) == .success, let ref else {
            return nil
        }
        return nonNegativeCharacterCount(ref)
    }

    private static func nonNegativeCharacterCount(_ value: CFTypeRef) -> Int? {
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return nil
        }
        guard CFGetTypeID(value) == CFNumberGetTypeID() else {
            return nil
        }
        let number = unsafeBitCast(value, to: CFNumber.self)
        switch CFNumberGetType(number) {
        case .sInt8Type, .sInt16Type, .sInt32Type, .sInt64Type,
             .charType, .shortType, .intType, .longType, .longLongType,
             .cfIndexType, .nsIntegerType:
            var intValue: Int64 = 0
            guard CFNumberGetValue(number, .sInt64Type, &intValue),
                  intValue >= 0,
                  intValue <= Int64(Int.max) else {
                return nil
            }
            return Int(intValue)
        case .float32Type, .floatType:
            var floatValue: Float = 0
            guard CFNumberGetValue(number, .float32Type, &floatValue),
                  floatValue.isFinite,
                  floatValue >= 0,
                  let exact = Int(exactly: floatValue) else {
                return nil
            }
            return exact
        case .float64Type, .doubleType:
            var doubleValue = 0.0
            guard CFNumberGetValue(number, .doubleType, &doubleValue),
                  doubleValue.isFinite,
                  doubleValue >= 0,
                  let exact = Int(exactly: doubleValue) else {
                return nil
            }
            return exact
        case .cgFloatType:
            var cgValue: CGFloat = 0
            guard CFNumberGetValue(number, .cgFloatType, &cgValue),
                  cgValue.isFinite,
                  cgValue >= 0,
                  let exact = Int(exactly: Double(cgValue)) else {
                return nil
            }
            return exact
        default:
            return nil
        }
    }

    /// `kAXStringForRange` / `kAXAttributedStringForRange`.
    ///
    /// Standard `NSTextView`-backed elements and several IDE text areas implement one of these
    /// while leaving `kAXSelectedText` unimplemented.
    static func copyStringForRange(
        _ element: AXUIElement,
        _ range: AXValue,
        attributed: Bool
    ) -> String? {
        let attribute = attributed
            ? kAXAttributedStringForRangeParameterizedAttribute
            : kAXStringForRangeParameterizedAttribute
        var stringRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            attribute as CFString,
            range,
            &stringRef
        ) == .success, let stringRef else {
            return nil
        }
        if attributed {
            return (stringRef as? NSAttributedString)?.string
        }
        return stringRef as? String
    }

    /// Documents past this length are not sliced client-side.
    ///
    /// `copyValueSubstring` has to pull the element's *whole* value across AX IPC to cut a
    /// selection out of it. The range guard bounds the selection; the character count is what
    /// bounds the document. Selecting one line in a 50 MB log would otherwise drag all 50 MB
    /// onto the main thread — the pathological case for a rung that only exists as a third
    /// fallback anyway. A missing count, a boolean, a fraction, or a negative does not authorize
    /// that copy. A whole number from zero through this ceiling does, including a whole-valued
    /// double.
    static let maxSliceableDocumentCharacters = 2_000_000

    /// `kAXValue` sliced by the selected range, for elements implementing neither parameterized
    /// string attribute.
    private static func copyValueSubstring(_ element: AXUIElement, _ range: AXValue) -> String? {
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(range, .cfRange, &cfRange) else { return nil }
        return copyValueSubstring(utf16Range: cfRange) { attribute in
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                element,
                attribute as CFString,
                &ref
            ) == .success else {
                return nil
            }
            return ref
        }
    }

    /// Attribute-read seam for the value-slice rung. Production passes
    /// `AXUIElementCopyAttributeValue`; tests pass a stand-in and must not call Accessibility.
    ///
    /// `kAXNumberOfCharacters` is read first. Only a non-boolean whole number in
    /// `0...maxSliceableDocumentCharacters` — an integer, or a finite double that is exactly
    /// that integer — may then read `kAXValue`.
    static func copyValueSubstring(
        utf16Range: CFRange,
        copyAttribute: (String) -> CFTypeRef?
    ) -> String? {
        // The count is the only bound on the document. Missing, boolean, fractional, or
        // negative, refuse before kAXValue is read.
        guard let countRef = copyAttribute(kAXNumberOfCharactersAttribute as String),
              sliceableDocumentCharacterCount(countRef) != nil else {
            return nil
        }

        guard let valueRef = copyAttribute(kAXValueAttribute as String) else {
            return nil
        }
        let string: String?
        if let plain = valueRef as? String {
            string = plain
        } else if let attributed = valueRef as? NSAttributedString {
            string = attributed.string
        } else {
            string = nil
        }
        guard let string else { return nil }
        return substring(of: string, utf16Range: utf16Range)
    }

    /// A document length that may authorize copying `kAXValue`.
    ///
    /// `as? Int` is not enough: `CFBoolean` and `NSNumber(value: true/false)` bridge to 1 and 0,
    /// and a negative `Int` is still `<= maxSliceableDocumentCharacters`. A whole-valued double
    /// is a real Accessibility answer and is allowed. A truncating bridge must not turn 1.5
    /// into an authorized length.
    private static func sliceableDocumentCharacterCount(_ value: CFTypeRef) -> Int? {
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return nil
        }
        guard CFGetTypeID(value) == CFNumberGetTypeID() else {
            return nil
        }
        let number = unsafeBitCast(value, to: CFNumber.self)
        switch CFNumberGetType(number) {
        case .sInt8Type, .sInt16Type, .sInt32Type, .sInt64Type,
             .charType, .shortType, .intType, .longType, .longLongType,
             .cfIndexType, .nsIntegerType:
            var intValue: Int64 = 0
            guard CFNumberGetValue(number, .sInt64Type, &intValue) else { return nil }
            guard intValue >= 0, intValue <= Int64(maxSliceableDocumentCharacters) else { return nil }
            return Int(intValue)
        case .float32Type, .floatType:
            var floatValue: Float = 0
            guard CFNumberGetValue(number, .float32Type, &floatValue), floatValue.isFinite else {
                return nil
            }
            return integralCharacterCount(Double(floatValue))
        case .float64Type, .doubleType:
            var doubleValue = 0.0
            guard CFNumberGetValue(number, .doubleType, &doubleValue) else { return nil }
            return integralCharacterCount(doubleValue)
        case .cgFloatType:
            var cgValue: CGFloat = 0
            guard CFNumberGetValue(number, .cgFloatType, &cgValue) else { return nil }
            return integralCharacterCount(Double(cgValue))
        default:
            return nil
        }
    }

    /// Finite, exactly integral, and inside the document ceiling. `value == trunc(value)`
    /// rejects a fraction even when converting to `Int` would truncate it.
    private static func integralCharacterCount(_ value: Double) -> Int? {
        guard value.isFinite,
              value >= 0,
              value <= Double(maxSliceableDocumentCharacters) else {
            return nil
        }
        let integral = value.rounded(.towardZero)
        guard value == integral else { return nil }
        let count = Int(integral)
        guard Double(count) == value else { return nil }
        return count
    }

    /// UTF-16-safe slice, bounds-checked against the value the app just handed us.
    ///
    /// AX ranges are UTF-16 offsets and apps do return stale ones — a range captured before the
    /// document shrank would trap `NSString.substring(with:)` outright.
    static func substring(of string: String, utf16Range range: CFRange) -> String? {
        let ns = string as NSString
        guard range.location >= 0,
              range.length > 0,
              range.location <= ns.length,
              range.length <= ns.length - range.location else {
            return nil
        }
        return ns.substring(with: NSRange(location: range.location, length: range.length))
    }

    /// `accessibilitySelectedTextRanges` — the discontinuous-selection form.
    ///
    /// Apple documents it alongside the singular attribute, and multi-cursor editors answer it
    /// when the singular range reports only the last caret. Pieces are joined with newlines,
    /// which is what a multi-cursor copy produces in every editor that supports one.
    private static func copySelectedTextByRanges(
        _ element: AXUIElement,
        deadline: Date?,
        allowValueSlice: Bool
    ) -> (selection: BoundedSelection?, supported: Bool) {
        var rangesRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            selectedTextRangesAttribute as CFString,
            &rangesRef
        )
        guard status == .success else { return (nil, false) }
        guard let values = rangesRef as? [AnyObject], !values.isEmpty else {
            return (nil, true)
        }

        let gathered = gatherSelectionPieces(values, deadline: deadline) { value in
            guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            let axValue = unsafeBitCast(value, to: AXValue.self)
            guard isUsableSelectedRange(axValue) else { return nil }
            return copyStringForRange(element, axValue, attributed: false)
                ?? copyStringForRange(element, axValue, attributed: true)
                ?? (allowValueSlice ? copyValueSubstring(element, axValue) : nil)
        }
        guard gathered.text != nil || gathered.oversizedCharacterCount != nil else { return (nil, true) }
        return (gathered, true)
    }

    /// Owns aggregation separately from AX I/O so partial reads and stalled hosts can be tested.
    static let maxDiscontinuousSelectionRanges = 64

    static func gatherSelectionPieces<Element>(
        _ values: [Element], deadline: Date?, now: () -> Date = { Date() },
        readPiece: (Element) -> String?
    ) -> BoundedSelection {
        guard !values.isEmpty, values.count <= maxDiscontinuousSelectionRanges else { return .unavailable }
        // Notification-driven cache refreshes have no enclosing explicit-action deadline.
        // They still need a time bound, independent of the range-count ceiling.
        let effectiveDeadline = deadline ?? now().addingTimeInterval(readBudgetSeconds)
        func withinBudget() -> Bool {
            let remaining = effectiveDeadline.timeIntervalSince(now())
            return remaining.isFinite && remaining > 0
        }
        var pieces: [String] = []
        var total = 0
        for value in values {
            guard withinBudget(), let piece = readPiece(value), !piece.isEmpty, withinBudget() else {
                return .unavailable
            }
            let bound = boundSelectionBody(piece)
            if let count = bound.oversizedCharacterCount {
                // One non-blank piece over the cap. Do not read or join anything after it.
                return BoundedSelection(text: nil, oversizedCharacterCount: count)
            }
            // Blank and over the cap: drop the spaces. Same unavailable result as a failed piece,
            // not a too-large signal, and not a partial join.
            guard let kept = bound.text else { return .unavailable }
            let separator = pieces.isEmpty ? 0 : 1
            let count = kept.count
            guard separator <= maxSelectionCharacters - total,
                  count <= maxSelectionCharacters - total - separator else { return .unavailable }
            total += count + separator
            pieces.append(kept)
        }
        return BoundedSelection(
            text: pieces.isEmpty ? nil : pieces.joined(separator: "\n"),
            oversizedCharacterCount: nil
        )
    }

    /// WebKit / Chromium text-marker selection (Safari, Chrome, Electron web content).
    ///
    /// Chromium does not implement `AXStringForRange` at all, so for the entire Electron
    /// ecosystem this rung is not a fallback — it is the only one that ever answers.
    private static func copySelectedTextByTextMarker(
        _ element: AXUIElement
    ) -> (selection: BoundedSelection?, supported: Bool) {
        var markerRange: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            selectedTextMarkerRangeAttribute as CFString,
            &markerRange
        )
        guard status == .success else { return (nil, false) }
        guard let markerRange else { return (nil, true) }
        var stringRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            stringForTextMarkerRangeAttribute as CFString,
            markerRange,
            &stringRef
        ) == .success else {
            return (nil, true)
        }
        let raw: String?
        if let plain = stringRef as? String {
            raw = plain
        } else {
            raw = (stringRef as? NSAttributedString)?.string
        }
        guard let raw else { return (nil, true) }
        // The marker API has already copied the whole string. Count it and drop it if over cap.
        return (boundSelectionBody(raw), true)
    }

    // MARK: - Caret bounds

    /// Queries the on-screen AX bounding rectangle (top-left display origin, in points/pixels)
    /// for the current caret or selection in the frontmost application.
    ///
    /// Runs off the main thread on `SelectionReader.readQueue` with
    /// `AXContextChecker.messagingTimeoutSeconds` so a stalled host app never blocks AppKit.
    /// Delivers `nil` on `DispatchQueue.main` when Accessibility is unavailable, Secure Input is
    /// active, or the focused editor does not expose range/marker bounds.
    public static func readCaretBounds(completion: @escaping (CGRect?) -> Void) {
        readCaretBounds(platform: .live, completion: completion)
    }

    static func readCaretBounds(
        platform: Platform,
        checker: AXContextChecker = .shared,
        elementBoundsReader: ((AXUIElement) -> CGRect?)? = nil,
        completion: @escaping (CGRect?) -> Void
    ) {
        let dispatch = {
            let frontmost = platform.frontmostApp()
            readQueue.async {
                let bounds = readCaretBoundsOffMain(
                    frontmost: frontmost,
                    platform: platform,
                    checker: checker,
                    elementBoundsReader: elementBoundsReader ?? { copyCaretBounds(from: $0) }
                )
                DispatchQueue.main.async { completion(bounds) }
            }
        }
        if Thread.isMainThread {
            dispatch()
        } else {
            DispatchQueue.main.async(execute: dispatch)
        }
    }

    private static func readCaretBoundsOffMain(
        frontmost: FrontmostApp,
        platform: Platform,
        checker: AXContextChecker,
        elementBoundsReader: (AXUIElement) -> CGRect?
    ) -> CGRect? {
        guard platform.isAXTrusted(checker), !platform.isSecureInputActive() else { return nil }
        let deadline = Date().addingTimeInterval(TimeInterval(AXContextChecker.messagingTimeoutSeconds) * 4)
        let probe = checker.probeFocusedElements(
            activateManualAccessibilityIfEmpty: false,
            frontmostPID: frontmost.pid ?? 0,
            deadline: deadline
        )
        for element in probe.candidates {
            guard Date() < deadline else { break }
            if platform.isElementSecure(checker, element) { return nil }
            if let bounds = readCaretBoundsClimbingAncestors(
                from: element,
                deadline: deadline,
                reader: elementBoundsReader
            ) {
                return bounds
            }
        }
        return nil
    }

    private static func readCaretBoundsClimbingAncestors(
        from element: AXUIElement,
        deadline: Date,
        reader: (AXUIElement) -> CGRect?
    ) -> CGRect? {
        var current: AXUIElement? = element
        for _ in 0...maxAncestorHops {
            guard let node = current, Date() < deadline else { break }
            if let bounds = reader(node) {
                return bounds
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef,
                  CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                break
            }
            current = unsafeBitCast(parentRef, to: AXUIElement.self)
        }
        return nil
    }

    /// Reads the AX bounding rectangle for the current caret or selection on `element` using
    /// `kAXBoundsForRangeParameterizedAttribute` first and falling back to
    /// `AXBoundsForTextMarkerRange` for Chromium/WebKit editors.
    public static func copyCaretBounds(from element: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(element, AXContextChecker.messagingTimeoutSeconds)

        if let rangeBounds = copyBoundsForSelectedRange(element) {
            return rangeBounds
        }
        return copyBoundsForSelectedTextMarkerRange(element)
    }

    private static func copyBoundsForSelectedRange(_ element: AXUIElement) -> CGRect? {
        var rangeRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        )
        guard status == .success,
              let rangeRef,
              CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        let rangeValue = unsafeBitCast(rangeRef, to: AXValue.self)
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeValue, .cfRange, &range),
              range.location >= 0,
              range.length >= 0 else {
            return nil
        }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeValue,
            &boundsRef
        ) == .success else {
            return nil
        }
        return unpackValidAXRect(boundsRef)
    }

    private static func copyBoundsForSelectedTextMarkerRange(_ element: AXUIElement) -> CGRect? {
        var markerRange: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            element,
            selectedTextMarkerRangeAttribute as CFString,
            &markerRange
        )
        guard status == .success, let markerRange else {
            return nil
        }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            boundsForTextMarkerRangeAttribute as CFString,
            markerRange,
            &boundsRef
        ) == .success else {
            return nil
        }
        return unpackValidAXRect(boundsRef)
    }

    static func unpackValidAXRect(_ ref: CFTypeRef?) -> CGRect? {
        guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        let value = unsafeBitCast(ref, to: AXValue.self)
        var rect = CGRect.zero
        guard AXValueGetValue(value, .cgRect, &rect) else { return nil }
        guard isUsableCaretBounds(rect) else { return nil }
        return rect
    }

    /// Rejects non-finite, null, or degenerate zero-height rects returned by virtualized editors.
    public static func isUsableCaretBounds(_ rect: CGRect) -> Bool {
        guard !rect.isNull, !rect.isInfinite else { return false }
        guard rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite else {
            return false
        }
        return rect.size.width >= 0 && rect.size.height > 0
    }
}
