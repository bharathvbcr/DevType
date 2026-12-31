import ApplicationServices
import Foundation

/// Pure policy for "which selection, if any, may an explicit AI / text command act on?".
///
/// Split out of `SelectionReader` so every branch is reachable without a window server, an AX
/// connection, or a focused app. `SelectionReader` does the AX I/O and hands the *values* here.
///
/// Why this exists: the whole gate used to be a chain of `guard … else { return nil }` inside
/// `SelectionReader.readSelectedText()`. Every distinct cause — Accessibility revoked, Secure
/// Input locked, the app muted, no focused element, an unreadable selection, a selection that is
/// really just a stray drag — collapsed into one `nil`, and every caller printed the same
/// "No selected text. Select text first." That message is wrong four times out of five, and it
/// sends the user back to re-select text that was already selected.
public extension SelectionReader {

    /// Why no usable selection was produced. Each case maps to its own user-facing message.
    enum Failure: Equatable, Sendable {
        /// `AXIsProcessTrusted` is false — the AX grant was revoked or the binary changed.
        case accessibilityUntrusted
        /// `IsSecureEventInputEnabled()` — macOS refuses AX text reads while a password field
        /// holds the keyboard, even in a *different* app.
        case secureInputActive
        /// The synthetic copy fallback observed `org.nspasteboard.ConcealedType` (password or
        /// secret) on the pasteboard and refused to read it.
        case concealedSelection
        /// The frontmost app is on the user's mute list.
        case appMuted(String)
        /// No AX probe resolved a focused element (common in Electron / some web views).
        case noFocusedElement
        /// A focused AX element was resolved, but it does not expose any supported selection
        /// attribute (common in terminals, JetBrains IDEs, and custom canvas views).
        case selectionAttributeUnsupported
        /// DevType itself was frontmost and nothing had been captured from the app behind it.
        ///
        /// Distinct from `.noFocusedElement` because the advice is opposite. That one says "click
        /// into the text and select it" — advice that, given here, sends the user to click inside
        /// *our own panel*. The real situation is that the command was invoked with DevType in
        /// front and no live selection anywhere to read.
        case noSourceSelection
        /// Focus was readable and there genuinely is nothing selected (or only whitespace).
        case emptySelection
        /// The selection is past `SelectionReader.maxSelectionCharacters`. Carries its length.
        case selectionTooLarge(Int)

        /// Stable, non-localized label for logs and the diagnostic report.
        public var diagnosticLabel: String {
            switch self {
            case .accessibilityUntrusted: return "axUntrusted"
            case .secureInputActive: return "secureInput"
            case .concealedSelection: return "concealedSelection"
            case .appMuted: return "appMuted"
            case .noFocusedElement: return "noFocus"
            case .selectionAttributeUnsupported: return "selectionUnsupported"
            case .noSourceSelection: return "noSource"
            case .emptySelection: return "emptySelection"
            case .selectionTooLarge: return "tooLarge"
            }
        }

        /// True when the failure indicates active Secure Event Input, a secure text field,
        /// or a concealed secret on the pasteboard.
        public var isSecureSourceContext: Bool {
            switch self {
            case .secureInputActive, .concealedSelection:
                return true
            case .accessibilityUntrusted, .appMuted, .noFocusedElement,
                 .selectionAttributeUnsupported, .noSourceSelection,
                 .emptySelection, .selectionTooLarge:
                return false
            }
        }

        public var titleKey: String {
            switch self {
            case .emptySelection: return "ai.alert.noSelection.title"
            case .accessibilityUntrusted, .secureInputActive, .concealedSelection, .appMuted,
                 .noFocusedElement, .selectionAttributeUnsupported, .noSourceSelection, .selectionTooLarge:
                return "ai.selection.unavailable.title"
            }
        }

        public var messageKey: String {
            switch self {
            case .accessibilityUntrusted: return "ai.selection.fail.axUntrusted"
            case .secureInputActive: return "ai.selection.fail.secureInput"
            case .concealedSelection: return "ai.selection.fail.concealed"
            case .appMuted: return "ai.selection.fail.muted"
            case .noFocusedElement: return "ai.selection.fail.noFocus"
            case .selectionAttributeUnsupported: return "ai.selection.fail.selectionUnsupported"
            case .noSourceSelection: return "ai.selection.fail.noSource"
            case .emptySelection: return "ai.alert.noSelection.message"
            case .selectionTooLarge: return "ai.selection.fail.tooLarge"
            }
        }

        public func title(loc: LocalizationManager = .shared) -> String {
            loc.s(titleKey)
        }

        public func message(loc: LocalizationManager = .shared) -> String {
            switch self {
            case .appMuted(let bundleID):
                let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = trimmed.isEmpty ? "this app" : trimmed
                return loc.s(messageKey, label)
            case .selectionTooLarge(let characters):
                return loc.s(
                    messageKey,
                    "\(characters)",
                    "\(SelectionReader.maxSelectionCharacters)"
                )
            case .accessibilityUntrusted, .secureInputActive, .concealedSelection,
                 .noFocusedElement, .selectionAttributeUnsupported, .noSourceSelection, .emptySelection:
                return loc.s(messageKey)
            }
        }
    }

    /// Which rung of the AX ladder produced the text. Diagnostics only — never changes what is
    /// injected, but it is the single most useful field in a "no selection" bug report: it says
    /// whether an app answers the plain attribute, needs the range pair, or is marker-only.
    enum ReadVia: Equatable, Sendable {
        /// `kAXSelectedText`.
        case selectedText
        /// `kAXSelectedText` after the long-timeout retry (large selection).
        case selectedTextSlow
        /// `kAXSelectedTextRange` + `kAXStringForRange`.
        case stringForRange
        /// `kAXSelectedTextRange` + `kAXAttributedStringForRange`.
        case attributedStringForRange
        /// `kAXSelectedTextRange` sliced out of `kAXValue`.
        case valueSubstring
        /// `AXSelectedTextRanges` (discontinuous / multi-cursor).
        case selectedTextRanges
        /// `AXSelectedTextMarkerRange` + `AXStringForTextMarkerRange` (WebKit / Chromium).
        case textMarker
        /// Read off an ancestor `n` hops above the focused element.
        case ancestor(Int)
        /// Read off the application element itself.
        case applicationElement
        /// Recovered from `SelectionMonitor`'s cache.
        case cache
        /// Captured by the brokered ⌘C fallback (`PasteboardBroker.captureSelectionViaCopy`).
        case clipboardCopy
        /// No rung answered, or the caller did not track one.
        case unknown

        /// True when the selection was read by widening outward past the focused element
        /// (an `AXParent` ancestor or the application element itself). `SelectionReplacementGuard`
        /// only observes the focused child, so widened reads cannot be confirmed there.
        public var isWidened: Bool {
            switch self {
            case .ancestor, .applicationElement:
                return true
            case .selectedText, .selectedTextSlow, .stringForRange, .attributedStringForRange,
                 .valueSubstring, .selectedTextRanges, .textMarker, .cache, .clipboardCopy, .unknown:
                return false
            }
        }

        public var rawValue: String {
            switch self {
            case .selectedText: return "selectedText"
            case .selectedTextSlow: return "selectedTextSlow"
            case .stringForRange: return "stringForRange"
            case .attributedStringForRange: return "attributedStringForRange"
            case .valueSubstring: return "valueSubstring"
            case .selectedTextRanges: return "selectedTextRanges"
            case .textMarker: return "textMarker"
            case .ancestor(let hops): return "ancestor+\(hops)"
            case .applicationElement: return "applicationElement"
            case .cache: return "cache"
            case .clipboardCopy: return "clipboardCopy"
            case .unknown: return "unknown"
            }
        }
    }

    /// Where the text came from. Never changes what is injected; it does decide whether a replace
    /// can be confirmed through AX before the paste (`Result.replacement`) — a `.clipboard`
    /// capture means AX could not see this app's selection, so there is nothing to confirm.
    enum Source: String, Equatable, Sendable {
        /// Read live from a focused AX element at command time.
        case live
        /// Recovered from `SelectionMonitor`'s last-known-good cache because the live read
        /// resolved to DevType's own panel (or to nothing at all).
        case cached
        /// Captured by the ⌘C clipboard fallback after every AX tier failed.
        case clipboard
    }

    enum Outcome: Equatable, Sendable {
        case selection(Result)
        case failure(Failure)

        /// Back-compat accessor for callers that only care whether there is text.
        public var result: Result? {
            if case .selection(let result) = self { return result }
            return nil
        }

        public var failure: Failure? {
            if case .failure(let failure) = self { return failure }
            return nil
        }

        /// True when the selection read observed Secure Event Input, a secure field, or concealed data.
        public var isSecureSourceContext: Bool {
            failure?.isSecureSourceContext == true
        }
    }

    /// One focused-element probe result: the text it reported (if any) and whether the element
    /// belongs to DevType itself.
    struct Candidate: Equatable, Sendable {
        public let text: String?
        public let isOwnProcess: Bool
        /// Bundle ID of the app that owns the element, when resolvable. Not always the frontmost
        /// app: the system-wide probe can still resolve into the *previous* app mid-switch, and
        /// reading a muted app's text through that window would sidestep the mute list.
        public let bundleID: String?
        /// Process identifier of the app that owns the element. `nil` when unreadable, or when the
        /// owner is a helper process (`SelectionReader.deliveryPID`); the frontmost app stands in.
        public let sourcePID: pid_t?
        /// Which AX rung answered for this element.
        public let via: ReadVia
        /// Set only when a non-blank body was over the character cap and was not retained.
        public let oversizedCharacterCount: Int?
        /// True when the focused element answered at least one selection attribute with `.success`.
        /// When false on every external focused candidate, the app exposes a focused element
        /// without selection accessibility rather than confirming an empty selection.
        public let supportsSelectionAttributes: Bool
        /// True when a round-trip of the read timed out or its fallback rungs were skipped because
        /// the app is stalled. A blank text is then not evidence that nothing is selected.
        public let readWasIncomplete: Bool
        /// The element that answered, kept for `Result.element`.
        public var element: AXUIElement? { elementHandle?.element }
        private let elementHandle: AXElementHandle?

        public init(
            text: String?,
            isOwnProcess: Bool,
            bundleID: String? = nil,
            sourcePID: pid_t? = nil,
            via: ReadVia = .unknown,
            oversizedCharacterCount: Int? = nil,
            supportsSelectionAttributes: Bool = true,
            readWasIncomplete: Bool = false,
            element: AXUIElement? = nil
        ) {
            self.text = oversizedCharacterCount == nil ? text : nil
            self.isOwnProcess = isOwnProcess
            self.bundleID = bundleID
            self.sourcePID = sourcePID
            self.via = via
            self.oversizedCharacterCount = oversizedCharacterCount
            self.supportsSelectionAttributes = supportsSelectionAttributes
            self.readWasIncomplete = readWasIncomplete
            self.elementHandle = element.map(AXElementHandle.init)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.text == rhs.text, lhs.isOwnProcess == rhs.isOwnProcess, lhs.bundleID == rhs.bundleID,
                  lhs.sourcePID == rhs.sourcePID,
                  lhs.via == rhs.via, lhs.oversizedCharacterCount == rhs.oversizedCharacterCount,
                  lhs.supportsSelectionAttributes == rhs.supportsSelectionAttributes,
                  lhs.readWasIncomplete == rhs.readWasIncomplete else { return false }
            switch (lhs.element, rhs.element) {
            case (nil, nil): return true
            case let (left?, right?): return CFEqual(left, right)
            default: return false
            }
        }
    }

    /// Characters that make a "selection" carry no transformable content.
    ///
    /// Plain `isEmpty` is not enough. A stray drag in a text view selects a single space; a
    /// selected image attachment in Mail reports `U+FFFC` and nothing else; Electron editors hand
    /// back zero-width joiners. All three used to sail through the gate and reach the model,
    /// which then failed with `emptyInput` or a guardrail refusal several seconds later.
    static var blankSelectionCharacters: CharacterSet {
        var set = CharacterSet.whitespacesAndNewlines
        set.formUnion(.controlCharacters)
        set.insert(charactersIn: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}\u{FFFC}\u{FFFD}")
        return set
    }

    /// True when `text` is nil, empty, or contains nothing but blank/placeholder scalars.
    static func isBlankSelection(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return true }
        return text.unicodeScalars.allSatisfy { blankSelectionCharacters.contains($0) }
    }

    /// Resolve the selection an explicit command should act on.
    ///
    /// Precedence, and why:
    /// 1. Hard blocks first (AX untrusted → Secure Input → muted), so the user is told the real
    ///    reason instead of being asked to re-select text that is already selected.
    /// 2. A live selection from another app's focused element. This is the normal path.
    ///    The frontmost app's element is preferred over any other owner's.
    /// 3. `SelectionMonitor`'s cache, unless the app it came from just answered that nothing is
    ///    selected. This is what saves the ⌘⌥A press made while a DevType panel
    ///    or alert is already frontmost: the live probe then resolves to *our* search field, and
    ///    without this step the command reports "no selection" while the user's text sits
    ///    selected behind the panel.
    /// 4. A live selection from DevType's own UI, last — so editing a snippet in our own window
    ///    still works, but never at the cost of silently transforming the palette query itself
    ///    when the user meant the text behind it.
    static func evaluate(
        axTrusted: Bool,
        secureInputActive: Bool,
        secureFieldFocused: Bool = false,
        frontmostBundleID: String?,
        frontmostPID: pid_t? = nil,
        frontmostIsOwnProcess: Bool,
        focusAvailable: Bool,
        candidates: [Candidate],
        cached: SelectionMonitor.CachedSelection?,
        cacheMaxAge: TimeInterval? = nil,
        now: Date = Date(),
        isMuted: (String?) -> Bool = { AppMuteStore.shared.isMutedInCurrentContext($0) },
        isWeakAX: (String) -> Bool = { SelectionReader.isWeakAXApp(bundleID: $0) }
    ) -> Outcome {
        guard axTrusted else { return .failure(.accessibilityUntrusted) }
        guard !secureInputActive, !secureFieldFocused else { return .failure(.secureInputActive) }

        if !frontmostIsOwnProcess, isMuted(frontmostBundleID) {
            return .failure(.appMuted(frontmostBundleID ?? ""))
        }

        func isUsable(_ candidate: Candidate) -> Bool {
            guard !candidate.isOwnProcess else { return false }
            guard candidate.oversizedCharacterCount != nil || !isBlankSelection(candidate.text) else {
                return false
            }
            // The mute list is per app, not per frontmost app.
            if isMuted(candidate.bundleID) {
                return false
            }
            return true
        }
        // Mid app-switch the system-wide probe can still resolve into the app being left, and it
        // is probed first. The frontmost app's own selection outranks it; any other owner is only
        // a fallback, kept because web content can report a helper process's bundle ID.
        var usableLive: Candidate?
        if let frontmostBundleID, !frontmostBundleID.isEmpty, !frontmostIsOwnProcess {
            usableLive = candidates.first { $0.bundleID == frontmostBundleID && isUsable($0) }
        }
        if let usableLive = usableLive ?? candidates.first(where: isUsable) {
            if let count = usableLive.oversizedCharacterCount {
                return .failure(.selectionTooLarge(count))
            }
            if let text = usableLive.text {
                let bundleID = usableLive.bundleID ?? frontmostBundleID
                return accept(
                    Result(
                        text: text,
                        bundleID: bundleID,
                        isWeakAX: bundleID.map(isWeakAX) ?? false,
                        source: .live,
                        via: usableLive.via,
                        element: usableLive.element,
                        sourcePID: usableLive.sourcePID ?? (frontmostIsOwnProcess ? nil : frontmostPID)
                    )
                )
            }
        }

        if let cached,
           !isBlankSelection(cached.text),
           frontmostIsOwnProcess || !liveReadConfirmsNoSelection(candidates, inApp: cached.bundleID),
           cached.isFresh(
               asOf: now,
               maxAge: cacheMaxAge ?? Self.cacheMaxAge(frontmostIsOwnProcess: frontmostIsOwnProcess)
           ),
           !isMuted(cached.bundleID),
           cacheMatchesFrontmost(
               cachedBundleID: cached.bundleID,
               frontmostBundleID: frontmostBundleID,
               frontmostIsOwnProcess: frontmostIsOwnProcess
           ) {
            return accept(
                Result(
                    text: cached.text,
                    bundleID: cached.bundleID,
                    isWeakAX: isWeakAX(cached.bundleID),
                    source: .cached,
                    via: .cache,
                    sourcePID: cached.sourcePID
                )
            )
        }

        if let own = candidates.first(where: {
            $0.isOwnProcess && ($0.oversizedCharacterCount != nil || !isBlankSelection($0.text))
        }) {
            if let count = own.oversizedCharacterCount {
                return .failure(.selectionTooLarge(count))
            }
            if let text = own.text {
                return accept(
                    Result(
                        text: text,
                        bundleID: own.bundleID ?? frontmostBundleID,
                        isWeakAX: false,
                        source: .live,
                        via: own.via,
                        element: own.element,
                        sourcePID: own.sourcePID ?? (frontmostIsOwnProcess ? frontmostPID : nil)
                    )
                )
            }
        }

        // Name the situation the user is actually in. With DevType frontmost and nothing captured,
        // "no text field has keyboard focus — click into the text and select it" points at our own
        // panel; the honest answer is that the command was invoked with nothing behind it to read.
        if frontmostIsOwnProcess, candidates.allSatisfy({ isBlankSelection($0.text) }) {
            return .failure(.noSourceSelection)
        }
        if !focusAvailable, candidates.isEmpty {
            return .failure(.noFocusedElement)
        }
        let externalCandidates = candidates.filter { !$0.isOwnProcess }
        if !externalCandidates.isEmpty,
           externalCandidates.allSatisfy({ !$0.supportsSelectionAttributes }) {
            return .failure(.selectionAttributeUnsupported)
        }
        return .failure(.emptySelection)
    }

    /// True when `bundleID`'s focused element answered a selection attribute and the answer was
    /// "nothing selected". The cache deliberately survives an empty refresh, so its entry may be
    /// text the user has since deselected; a live answer from the same app settles that. An
    /// element that answered no selection attribute, or whose read was cut short, proves nothing.
    private static func liveReadConfirmsNoSelection(_ candidates: [Candidate], inApp bundleID: String) -> Bool {
        candidates.contains {
            !$0.isOwnProcess
                && $0.supportsSelectionAttributes
                && !$0.readWasIncomplete
                && $0.oversizedCharacterCount == nil
                && isBlankSelection($0.text)
                && ($0.bundleID == nil || $0.bundleID == bundleID)
        }
    }

    /// Pure policy: how old a cached selection may be before this command refuses it.
    ///
    /// Two tiers, because the clock means two different things. With the user's app frontmost the
    /// selection can change at any keystroke, so the cache is a bridge across a few hundred
    /// milliseconds and `defaultTTL` is generous already. With *DevType* frontmost the user is in
    /// our panel and cannot be changing that selection — and the moment they activate any other
    /// app, `SelectionMonitor` clears the entry outright rather than ageing it. Holding both cases
    /// to six seconds is what turned "select text, open the palette, read the options, choose one"
    /// into `outcome=noFocus`.
    static func cacheMaxAge(frontmostIsOwnProcess: Bool) -> TimeInterval {
        frontmostIsOwnProcess ? SelectionMonitor.ownFocusTTL : SelectionMonitor.defaultTTL
    }

    /// Bounded focus-restoration policy for selection-dependent commands launched from a
    /// DevType panel. The UI layer owns scheduling; the engine owns every transition so nil
    /// frontmost state, termination, invalid budgets, and focus theft are directly testable.
    enum SourceFocusRetryDecision: Equatable, Sendable {
        /// The original source process is frontmost; it is safe to start a pinned selection read.
        case read
        /// Try again after `sourceFocusPollInterval`, carrying this decremented budget.
        case wait(remainingPolls: Int)
        /// Do not read or post input. The source is gone or the bounded budget is exhausted.
        case fail
    }

    /// Why a panel-driven delivery has no source application to deliver into.
    ///
    /// One case per cause, for the same reason the entry-gate refusals in `PermissionCoordinator`
    /// stay distinct from each other: these are five different situations with five different
    /// answers, and they all used to reach the diagnostic report as the single sentence "Source
    /// application did not return to the front". That sentence is simply false for `.ownProcess`
    /// — DevType is frontmost, and it *is* the source — and for `.sourceTerminated`, where the
    /// app is gone rather than slow. A report that describes the one refusal it contains
    /// incorrectly is worse than one that says nothing.
    enum SourceUnavailability: Equatable, Sendable, CaseIterable {
        /// The panel opened with no source application captured at all.
        case noSourceApp
        /// The source is DevType itself: the command ran with our own window in front, so there
        /// is nothing behind the panel to insert into.
        case ownProcess
        /// The source application quit while the panel was open.
        case sourceTerminated
        /// A third application took the front. The user changed focus, and that is theirs to make.
        case replacedByAnotherApp
        /// The source application never returned to the front within the focus-wait budget.
        case focusNeverReturned

        /// Report-ready sentence. Owned here rather than at the delivery call sites so the
        /// vocabulary has exactly one definition — `PermissionCoordinator.sanitizedRefusalReason`
        /// recognises these and passes them through rather than flattening them again.
        public var reason: String {
            switch self {
            case .noSourceApp:
                return "No source application was captured when the panel opened"
            case .ownProcess:
                return "DevType was frontmost — there was no other application to insert into"
            case .sourceTerminated:
                return "Source application quit before insertion"
            case .replacedByAnotherApp:
                return "Another application took the front before insertion"
            case .focusNeverReturned:
                return "Source application did not return to the front"
            }
        }
    }

    /// Pure entry guard for a panel-driven delivery: is there a source application worth
    /// activating at all?
    ///
    /// Shared by `SourceAppDelivery.perform` and by the panels' own pre-check, so a caller that
    /// spends real work before delivering — a model call, a dictation session, a fill-in prompt —
    /// can ask *before* the cost instead of discovering the same answer after it. `.ownProcess`
    /// in particular is knowable the instant the hotkey fires.
    ///
    /// `sourceTerminated` stays a closure so the short-circuit — and its process round-trip — is
    /// unchanged from the `guard` this replaced.
    static func sourceEntryUnavailability(
        sourcePID: pid_t,
        ownPID: pid_t,
        sourceTerminated: () -> Bool
    ) -> SourceUnavailability? {
        guard sourcePID > 0 else { return .noSourceApp }
        guard sourcePID != ownPID else { return .ownProcess }
        guard !sourceTerminated() else { return .sourceTerminated }
        return nil
    }

    static let sourceFocusMaxPolls = 50
    static let sourceFocusPollInterval: TimeInterval = 0.02

    /// Classify an AX focus reading for the focus wait. `elementRole` is the focused element's
    /// `kAXRoleAttribute`; nil when the host did not answer it. Pure so every branch is reachable
    /// in tests without a window server.
    static func classifyAXFocus(
        elementOwner: pid_t?,
        elementIdentity: UInt64?,
        ownPID: pid_t,
        elementRole: String? = nil
    ) -> AXFocusObservation {
        guard let elementIdentity else { return .unfocused }
        guard elementOwner != ownPID else { return .ownProcess }
        if AXContextChecker.isWindowLevelContainer(role: elementRole) { return .unfocused }
        return .external(element: elementIdentity)
    }

    /// Probes the live system-wide AX focused element and classifies it for focus settlement.
    static func observeLiveAXFocus(
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> AXFocusObservation {
        guard let element = AXContextChecker.shared.focusedElement() else {
            return classifyAXFocus(elementOwner: nil, elementIdentity: nil, ownPID: ownPID)
        }
        return classifyAXFocus(
            elementOwner: SelectionMonitor.pid(owning: element),
            elementIdentity: UInt64(CFHash(element)),
            ownPID: ownPID,
            elementRole: AXContextChecker.shared.focusedElementRole(element: element)
        )
    }

    /// What a caller observed about system-wide AX focus while waiting for activation.
    ///
    /// `.notObserved` is "this caller does not probe AX focus" and must never be spelled the
    /// same way as any *observed* state. Collapsing them would make every existing caller start
    /// paying a focus wait it never asked for.
    ///
    /// The three observed states are the three the wait actually turns on. Nothing here records
    /// *which* process holds focus, because the answer would be misleading — see `.external`.
    enum AXFocusObservation: Equatable, Sendable {
        case notObserved
        /// AX answered, and nothing that can take a selection or a paste holds focus: no element
        /// at all, or only a window-level container (`AXContextChecker.windowLevelContainerRoles`),
        /// which is what WebKit publishes while it restores a page. Focus has not arrived yet.
        case unfocused
        /// Focus is still inside DevType — our own panel has not given it up.
        case ownProcess
        /// Focus has left DevType and sits on the element with this identity.
        ///
        /// Deliberately *not* "owned by the source app". An app's focused element is not always
        /// served by the app's own process: WebKit publishes web-content elements from its
        /// WebContent process, so `AXUIElementGetPid` there answers a helper's pid and never
        /// Safari's. A wait keyed on the source pid can therefore never be satisfied in those
        /// apps — every delivery burns the whole budget, and the settle this wait exists for
        /// never engages at all, which is to say the bug it fixes stays unfixed for them.
        ///
        /// Which process outside ours holds focus does not need to be known here: the caller
        /// has already established that the source app is frontmost and aborts if a third app
        /// takes over, and the inject's own entry gate re-verifies the target before writing.
        ///
        /// `element` identifies *which* element, so consecutive observations can be compared.
        /// Supply `CFHash` of the `AXUIElement`: `AXUIElement` implements the CFRuntime
        /// equal/hash pair, so two separately-copied references to one element hash alike and
        /// references to different elements do not. A hash collision would cost one skipped
        /// poll, never a wrong target — the entry gate still compares the elements themselves.
        case external(element: UInt64)
    }

    /// - Parameter axFocus: who owns the AX focused element right now, when the caller probes it.
    ///
    ///   Activation and AX focus are two separate asynchronous events, and `NSWorkspace` reports
    ///   the first: an app is frontmost for tens of milliseconds before its focused element
    ///   exists. A caller that captures a paste target inside that window captures nothing — or
    ///   our own panel — and the inject then refuses at its target check, because focus
    ///   *arriving* is indistinguishable from the target *changing*.
    ///
    ///   So AX focus is preferred, never required: while the source app is frontmost but its
    ///   focus has not landed this waits, and when the budget runs out it reads anyway, exactly
    ///   as it did before. An app that publishes no focused element at all — common in Electron
    ///   — is therefore never refused by this, it only pays the bounded wait.
    ///
    /// - Parameter previousAXFocus: what the *previous* poll observed, so this one can tell
    ///   focus that has settled from focus that is still moving.
    ///
    ///   Focus having left us is not enough, and reading it as though it were is what this wait
    ///   got wrong. `.external` means some element outside DevType is focused *at this instant*;
    ///   an app coming back to the front republishes its focused element while the window server
    ///   finishes the switch, so the first instant that is true is precisely the instant the
    ///   element is most likely to be replaced. The delivery then captures that element, the
    ///   inject re-reads focus a run loop later, sees a different one, and refuses with "target
    ///   element or selection changed" — reporting the user's own target as having moved when it
    ///   was only still arriving.
    ///
    ///   So the element must answer twice running before the target is captured. Costs one poll
    ///   interval in the settled case; the budget is unchanged, and an app that never settles
    ///   still reads at the end of it rather than losing the payload.
    static func sourceFocusRetryDecision(
        sourcePID: pid_t,
        frontmostPID: pid_t?,
        sourceTerminated: Bool,
        remainingPolls: Int,
        axFocus: AXFocusObservation = .notObserved,
        previousAXFocus: AXFocusObservation = .notObserved
    ) -> SourceFocusRetryDecision {
        guard sourcePID > 0,
              !sourceTerminated,
              remainingPolls >= 0,
              remainingPolls <= sourceFocusMaxPolls else {
            return .fail
        }
        if frontmostPID == sourcePID {
            switch axFocus {
            case .notObserved:
                // This caller does not probe focus. Hold it to the original contract rather
                // than making it wait out a budget it can never satisfy.
                return .read
            case .external(let element):
                // Focus has left us. Read only once the same element has answered twice
                // running — one observation says focus arrived, not that it stopped moving.
                if case .external(let previous) = previousAXFocus, previous == element {
                    return .read
                }
            case .unfocused, .ownProcess:
                // Focus has not arrived, or has not left our panel yet.
                break
            }
            guard remainingPolls > 0 else { return .read }
            return .wait(remainingPolls: remainingPolls - 1)
        }
        guard remainingPolls > 0 else { return .fail }
        return .wait(remainingPolls: remainingPolls - 1)
    }

    /// Final size check on a selection that has otherwise won the gate.
    ///
    /// Deliberately at the end rather than as a candidate filter: an oversized selection is the
    /// user's actual selection, so falling through to a *different* one and silently
    /// transforming that would be worse than refusing. They get told the length and the limit.
    private static func accept(_ result: Result) -> Outcome {
        let characters = result.text.count
        guard characters <= SelectionReader.maxSelectionCharacters else {
            return .failure(.selectionTooLarge(characters))
        }
        return .selection(result)
    }

    /// Pure policy: may the brokered ⌘C fallback run after this failure?
    ///
    /// `.noFocusedElement` and `.selectionAttributeUnsupported` **only** — either the app
    /// published no usable accessibility tree at all (Java without the a11y bridge, custom OpenGL
    /// views, a Chromium tree that never settled), or its focused element exposes no supported
    /// selection attribute (terminals, JetBrains IDEs, custom canvas views), so a synthetic copy
    /// is the only read left. Never on `.emptySelection`: there AX resolved a focused element that
    /// supports selection attributes and answered "nothing selected", and that answer must be
    /// believed — VS Code-family editors treat ⌘C with no selection as "copy the whole current
    /// line", which would surface a line the user never selected as their "selection".
    ///
    /// Every hard block stays hard: an untrusted / secure-input / muted failure never reaches
    /// here (precedence in `evaluate`), and the live re-checks guard the time that has passed
    /// since. `frontmostIsOwnProcess` because a ⌘C while DevType is frontmost lands on our own
    /// panel.
    static func shouldAttemptClipboardFallback(
        failure: Failure,
        frontmostIsOwnProcess: Bool,
        canPostEvents: Bool,
        secureInputActive: Bool,
        sourceAppStillFrontmost: Bool
    ) -> Bool {
        switch failure {
        case .noFocusedElement, .selectionAttributeUnsupported:
            break
        default:
            return false
        }
        return !frontmostIsOwnProcess
            && canPostEvents
            && !secureInputActive
            && sourceAppStillFrontmost
    }

    /// Pure: turn a copy-capture outcome into a selection outcome, or `nil` to keep the
    /// original failure.
    ///
    /// A blank capture keeps the original failure rather than becoming `.emptySelection` —
    /// "the app answered ⌘C with whitespace" is not evidence the user's real problem changed.
    /// The size ceiling applies exactly as it does to AX reads: an oversized capture is the
    /// user's actual selection, so it is refused by name, never silently dropped.
    static func outcomeForClipboardCapture(
        text: String?,
        bundleID: String?,
        sourcePID: pid_t? = nil,
        clipboardPrivacyMarkers: ClipboardPrivacyMarkers = [],
        isWeakAX: (String) -> Bool = { SelectionReader.isWeakAXApp(bundleID: $0) }
    ) -> Outcome? {
        if clipboardPrivacyMarkers.isConcealed {
            return .failure(.concealedSelection)
        }
        guard let text, !isBlankSelection(text) else { return nil }
        guard text.count <= SelectionReader.maxSelectionCharacters else {
            return .failure(.selectionTooLarge(text.count))
        }
        return .selection(
            Result(
                text: text,
                bundleID: bundleID,
                isWeakAX: bundleID.map(isWeakAX) ?? false,
                source: .clipboard,
                via: .clipboardCopy,
                clipboardPrivacyMarkers: clipboardPrivacyMarkers,
                sourcePID: sourcePID
            )
        )
    }

    /// A cached selection may only be used for the app it came from.
    ///
    /// The one exception is DevType being frontmost: that is exactly the case the cache exists
    /// for (our panel stole focus), and the cache then legitimately holds the *previous* app's
    /// text. Without this exception the fallback would never fire where it is needed most.
    private static func cacheMatchesFrontmost(
        cachedBundleID: String,
        frontmostBundleID: String?,
        frontmostIsOwnProcess: Bool
    ) -> Bool {
        if frontmostIsOwnProcess { return true }
        guard let frontmostBundleID, !frontmostBundleID.isEmpty else { return true }
        return cachedBundleID == frontmostBundleID
    }
}
