import AppKit
import ExpanderEngine

/// Describes where an accepted AI transform delivers its result and how undo should route.
enum AIDeliveryContext {
    /// Replaces text in an external macOS application via `SourceAppDelivery`.
    case externalApp(NSRunningApplication?)
    /// Replaces text inside an in-app DevType editor (such as `AISandboxSheet`),
    /// supplying a weak-capturing undo closure for DevType's global Undo Last AI action.
    case inAppEditor(undoAction: () -> Void)

    var externalSourceApp: NSRunningApplication? {
        switch self {
        case .externalApp(let app): return app
        case .inAppEditor: return nil
        }
    }
}

/// Single source of truth for `AIPreviewController` visibility, button enablement,
/// shortcut gating, and preferred focus target.
enum AIPreviewPresentationState: Equatable {
    case loading
    case streaming
    case ready
    case partialFailure(String)
    case emptyFailure(String)
}

/// Streaming preview for an AI transform result.
///
/// Spinner until the first non-nil snapshot (measured via `AIDiagnosticsStore.TransformRun.timeToFirstTokenMilliseconds`), then streamed text.
/// Buttons: Replace / Copy / Retry / Diff / Cancel. Diff is one word-level control
/// for every kind.
///
/// Anything that replaces the request in flight — Cancel, Retry, the tone menu, the kind
/// menu, or another preview opening — discards it, which now both drops its result and
/// cancels the generation, and then queues the replacement behind that unwind. Every
/// callback carries the generation it belongs to, so a superseded request cannot write
/// into the panel or tear down the presentation of the request that replaced it.
enum AIPreviewPanel {
    /// Two-state layout mode for `AIPreviewPanel`: a compact caret-anchored inline diff bar
    /// for short single-line rewrites and the full `660x460` panel for longer/multi-line
    /// rewrites or on-demand expansion.
    enum LayoutMode: String, Equatable, Sendable {
        case compact
        case expanded
    }

    /// Expanded panel dimensions (`660x460`). Kept as the canonical ceiling so tests and
    /// labels agree with `expandedFittingPolicy`.
    static let panelSize = NSSize(width: 660, height: 460)

    /// Maximum single-line input character count that opens in compact caret-anchored mode.
    static let compactMaxInputCharacters = 160

    static let compactFittingPolicy = WindowContentSizeLock.FittingPolicy(
        baseWidth: 420,
        minHeight: 220,
        maxHeight: 390,
        screenInset: 32,
        minimumClampedHeight: 168
    )

    static let expandedFittingPolicy = WindowContentSizeLock.FittingPolicy(
        baseWidth: panelSize.width,
        minHeight: panelSize.height,
        maxHeight: panelSize.height,
        screenInset: 32,
        minimumClampedHeight: 240
    )

    /// Chooses `.compact` for short single-line rewrites and `.expanded` for multi-line,
    /// empty, or longer passages.
    static func defaultLayoutMode(for input: String) -> LayoutMode {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .expanded }
        return !trimmed.contains("\n") && trimmed.count <= compactMaxInputCharacters
            ? .compact
            : .expanded
    }

    static func fittingPolicy(for mode: LayoutMode) -> WindowContentSizeLock.FittingPolicy {
        switch mode {
        case .compact: return compactFittingPolicy
        case .expanded: return expandedFittingPolicy
        }
    }

    private static var panel: FormKeyablePanel?
    private static var controller: AIPreviewController?
    private static var activeSessionID: UUID?
    /// Bumped on close so late partials / completions ignore a dismissed panel.
    private static var generationToken = UUID()
    /// The generation the previous preview abandoned when it closed. The next preview waits
    /// for it to unwind before asking for the model: without the handover, triggering a
    /// second transform while the first panel was still generating had the closed panel's
    /// own request refuse the new one as `.busy`.
    private static var supersededHandle: AITransformDiscardHandle?
    /// Erased typed trigger to reinject when the panel is cancelled / dismissed.
    private static var pendingRestoreOnCancel: String?
    private static var pendingRestoreSourceApp: NSRunningApplication?
    private static var pendingOnCancel: (() -> Void)?

    static var isOpen: Bool { panel?.isVisible == true }

    /// Shared entry used by the hotkey path (after action pick) and the typed engine path.
    /// `restoreOnCancel` re-injects the erased typed trigger when the user dismisses without Replace.
    ///
    /// `generationRunner` replaces `AITextTransformer.transformStreaming` when set, and is
    /// invoked with the same partial and completion callbacks. Nil keeps today's call.
    static func present(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        sourceAppBundleID: String? = nil,
        routeLocality: AIDataLocality? = nil,
        customInstructions: String? = nil,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        restoreOnCancel: String? = nil,
        modelAvailable: Bool? = nil,
        loc: LocalizationManager = .shared,
        aboveWindow: NSWindow? = nil,
        caretBounds: CGRect? = nil,
        layoutMode: LayoutMode? = nil,
        deliveryContext: AIDeliveryContext? = nil,
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        onReplace: @escaping (String, NSRunningApplication?) -> Void,
        onCancel: (() -> Void)? = nil,
        generationRunner: AIPreviewGenerationRunner? = nil,
        availabilityProbe: (@Sendable () async -> AIModelAvailability)? = nil,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)? = nil,
        speechController: VoiceSpeechController = .shared,
        initialResult: String? = nil,
        superseding: AITransformDiscardHandle? = nil
    ) {
        if isOpen { close() }
        // The compact bar's Expand hands over the request it abandoned, so a rerun here
        // queues behind that unwind the same way a reopened preview does.
        if let superseding { supersededHandle = superseding }
        let resolvedBundleID = sourceAppBundleID ?? sourceApp?.bundleIdentifier
        open(
            input: input,
            kind: kind,
            deliveryContext: deliveryContext ?? .externalApp(sourceApp),
            sourceAppBundleID: resolvedBundleID,
            routeLocality: routeLocality,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            restoreOnCancel: restoreOnCancel,
            modelAvailable: modelAvailable,
            loc: loc,
            aboveWindow: aboveWindow,
            caretBounds: caretBounds,
            layoutMode: layoutMode,
            clipboardWriter: clipboardWriter,
            onReplace: onReplace,
            onCancel: onCancel,
            generationRunner: generationRunner,
            availabilityProbe: availabilityProbe,
            onAnnouncement: onAnnouncement,
            speechController: speechController,
            initialResult: initialResult
        )
    }

    static var activeSpeechControlBar: InlineSpeechControlBar? { controller?.speechControlBar }
    static var activeSpeechSession: InlineSpeechSessionController? { controller?.speechSession }
    static var activeFocusManagerForTesting: WindowFocusManager? { controller?.focusManagerForTesting }
    static var activeLayoutModeForTesting: LayoutMode? { controller?.layoutMode }
    static var isCompactHeaderTrailingConstraintActiveForTesting: Bool? {
        controller?.isCompactHeaderTrailingConstraintActiveForTesting
    }

    static func setLayoutModeForTesting(_ mode: LayoutMode) {
        controller?.setLayoutMode(mode, userInitiated: true)
    }
    static var activeResultTextForTesting: String? { controller?.currentResultText }
    static var activePanelSizeForTesting: NSSize? { panel?.frame.size }

    /// Closing always stops generation. There used to be a `discard: false` path for the
    /// Replace button, on the theory that an accepted result had nothing left to cancel —
    /// but the generation behind it kept running and kept the single-flight latch, so the
    /// next transform the user asked for was refused `.busy`. Once the user has taken an
    /// answer, the rest of that generation is dead work in every case.
    static func close(resumeMatching: Bool = true) {
        let sessionID = activeSessionID
        teardownLocalState()
        InteractiveOverlayCoordinator.shared.dismiss(
            sessionID: sessionID,
            kind: .aiPreview,
            resumeMatching: resumeMatching
        )
    }

    private static func teardownLocalState() {
        pendingOnCancel = nil
        let token = UUID()
        generationToken = token
        if let abandoned = controller?.teardown() {
            supersededHandle = abandoned
        }
        activeSessionID = nil
        panel = nil
        controller = nil
    }

    private static func open(
        input: String,
        kind: AITransformKind,
        deliveryContext: AIDeliveryContext,
        sourceAppBundleID: String?,
        routeLocality: AIDataLocality?,
        customInstructions: String?,
        writingContext: AIWritingContext?,
        intentContext: AppIntentContext?,
        restoreOnCancel: String?,
        modelAvailable: Bool?,
        loc: LocalizationManager,
        aboveWindow: NSWindow?,
        caretBounds: CGRect?,
        layoutMode: LayoutMode?,
        clipboardWriter: @escaping (String) -> Bool,
        onReplace: @escaping (String, NSRunningApplication?) -> Void,
        onCancel: (() -> Void)?,
        generationRunner: AIPreviewGenerationRunner?,
        availabilityProbe: (@Sendable () async -> AIModelAvailability)?,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)?,
        speechController: VoiceSpeechController,
        initialResult: String?
    ) {
        let sourceApp = deliveryContext.externalSourceApp
        let token = UUID()
        generationToken = token
        pendingRestoreOnCancel = restoreOnCancel
        pendingRestoreSourceApp = sourceApp
        pendingOnCancel = onCancel

        let initialLayoutMode = layoutMode ?? defaultLayoutMode(for: input)
        let initialPolicy = fittingPolicy(for: initialLayoutMode)
        let initialSize = NSSize(width: initialPolicy.baseWidth, height: initialPolicy.maxHeight)

        let panelTitle = loc.s(kind.localizationKey)
        let panel = InteractiveOverlayCoordinator.shared.makePanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            keyboardPolicy: .aiPreview,
            title: panelTitle,
            accessibilityLabel: panelTitle,
            aboveWindow: aboveWindow
        )

        // Consumed once: the request the previous panel abandoned, so this one queues
        // behind its unwind instead of colliding with it.
        let inherited = supersededHandle
        supersededHandle = nil

        let controller = AIPreviewController(
            input: input,
            kind: kind,
            sourceApp: sourceApp,
            sourceAppBundleID: sourceAppBundleID,
            routeLocality: routeLocality,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            superseding: inherited,
            modelAvailable: modelAvailable,
            initialLayoutMode: initialLayoutMode,
            userPinnedLayoutMode: layoutMode != nil,
            loc: loc,
            isCurrent: { token == Self.generationToken && Self.panel != nil },
            clipboardWriter: clipboardWriter,
            onReplace: { text, app in
                // Successful replace — do not reinject the typed trigger.
                pendingRestoreOnCancel = nil
                pendingRestoreSourceApp = nil
                pendingOnCancel = nil
                switch deliveryContext {
                case .externalApp(let contextApp):
                    let targetApp = app ?? contextApp
                    AIUndoStore.stash(input, transformedText: text, sourcePID: targetApp?.processIdentifier)
                    WritingStyleMemoryStore.shared.recordAcceptedTransform(
                        output: text,
                        bundleID: targetApp?.bundleIdentifier
                    )
                    ToastPanel.show(loc.s("ai.preview.undoToast"), symbol: "arrow.uturn.backward.circle")
                case .inAppEditor(let undoAction):
                    AIUndoStore.stashInAppEditor(input, undoAction: undoAction)
                    WritingStyleMemoryStore.shared.recordAcceptedTransform(
                        output: text,
                        bundleID: nil
                    )
                    ToastPanel.show(loc.s("ai.preview.undoToast.inApp"), symbol: "arrow.uturn.backward.circle")
                }
                close(resumeMatching: true)
                onReplace(text, app)
            },
            onCancel: {
                restoreErasedTriggerAndClose()
            },
            generationRunner: generationRunner,
            availabilityProbe: availabilityProbe,
            onAnnouncement: onAnnouncement,
            speechController: speechController,
            initialResult: initialResult
        )
        panel.contentView = controller.view
        controller.sizeLock = panel.dtLockContentSize(
            fitting: initialPolicy,
            preferredBodyHeightProvider: { [weak controller] in
                controller?.preferredFittingHeight() ?? initialPolicy.minHeight
            }
        )
        panel.submitWithEventHandler = { [weak controller] event in
            controller?.handleKeyboardSubmit(event: event) ?? false
        }
        panel.cancelHandler = { [weak controller] in
            controller?.handleKeyboardCancel()
        }
        panel.willActivateControlHandler = { [weak controller] control, event in
            controller?.handleWillActivateControl(control, event: event)
        }
        panel.shortcutHandler = { [weak controller] shortcut, event in
            controller?.handleKeyboardShortcut(shortcut, event: event) ?? false
        }
        controller.rebuildKeyViewLoop(in: panel)
        FloatingPanelChrome.positionNearCaret(panel, axCaretBounds: caretBounds)
        if caretBounds == nil, aboveWindow == nil, sourceApp != nil {
            SelectionReader.readCaretBounds { [weak panel] bounds in
                guard token == Self.generationToken,
                      let panel,
                      Self.panel === panel,
                      let bounds else {
                    return
                }
                FloatingPanelChrome.positionNearCaret(panel, axCaretBounds: bounds)
            }
        }

        // Publish the session before starting work. Local transforms complete synchronously;
        // `isCurrent` must already recognize this panel when their completion is delivered.
        let session = InteractiveOverlayCoordinator.shared.present(
            kind: .aiPreview,
            panel: panel,
            aboveWindow: aboveWindow,
            sourceApp: sourceApp,
            beforeOrder: {
                self.panel = panel
                self.controller = controller
            },
            afterOrder: {
                FloatingPanelChrome.animateIn(panel)
                controller.startGeneration()
                controller.applyInitialFocus(in: panel)
            },
            onOutsideDismiss: {
                dismissFromOutsideInteraction()
            },
            onSuperseded: {
                teardownLocalState()
            },
            onWindowClosed: {
                teardownLocalState()
            }
        )
        if self.panel === panel {
            activeSessionID = session.id
        }
    }

    /// Cancel / outside-dismiss: restore focus via `InteractiveOverlayCoordinator` and, when
    /// focus returns, reinject any erased typed trigger via `erasePlan: .empty`.
    private static func restoreErasedTriggerAndClose() {
        let trigger = pendingRestoreOnCancel
        let app = pendingRestoreSourceApp
        let cancelCallback = pendingOnCancel
        let sessionID = activeSessionID
        pendingRestoreOnCancel = nil
        pendingRestoreSourceApp = nil
        pendingOnCancel = nil
        teardownLocalState()
        InteractiveOverlayCoordinator.shared.dismissAndRestoreFocus(
            sessionID: sessionID,
            kind: .aiPreview,
            mode: .cancel,
            sourceApp: app
        ) { result in
            if result == .restored, let trigger, !trigger.isEmpty {
                EventTapEngine.shared.injectAITransformResult(
                    text: trigger,
                    sourceApp: app,
                    origin: .authoredText,
                    completion: nil
                )
            }
        }
        cancelCallback?()
    }

    private static func dismissFromOutsideInteraction() {
        guard panel != nil else { return }
        restoreErasedTriggerAndClose()
    }
}

// MARK: - Delta pills

/// The two pills in the preview header, which report how the result differs from the
/// selection. A free function rather than a method on the controller so the rule can be
/// checked without a model in the loop — only a lengthening transform exercises the sign,
/// and every transform that lengthens text needs the model.
enum AIPreviewDelta {
    static func words(in text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// `%d` signs a loss and not a gain, so a result that grew read "8 chars" — which is
    /// how a *total* reads, not a change. The sign is arithmetic rather than a word, so it
    /// is prefixed outside the localized string; every shipped table puts the number first
    /// ("%d words", "%d 단어", "%d 単語").
    static func label(_ delta: Int, key: String, loc: LocalizationManager) -> String {
        let localized = loc.s(key, delta)
        return delta > 0 ? "+" + localized : localized
    }
}

/// Keeps only the newest streamed partial and applies it once per scheduled turn.
///
/// The model emits a snapshot per token, and each used to be its own main-actor task that
/// replaced the whole text view — a full relayout per token, quadratic over the stream. A
/// turn that finds several snapshots queued now applies only the last, and `cancel()` drops
/// whatever is still queued so a completion's exact text is never overwritten by a stale one.
final class AIPreviewPartialCoalescer {
    private var pending: String?
    private var flushScheduled = false
    private let schedule: (@escaping () -> Void) -> Void
    private let apply: (String) -> Void

    init(schedule: @escaping (@escaping () -> Void) -> Void, apply: @escaping (String) -> Void) {
        self.schedule = schedule
        self.apply = apply
    }

    func offer(_ partial: String) {
        pending = partial
        guard !flushScheduled else { return }
        flushScheduled = true
        schedule { [self] in flush() }
    }

    func cancel() { pending = nil }

    /// Removes and returns the partial still waiting for its turn, without applying it.
    /// A request that fails keeps what it streamed, so the failure path shows this one.
    func takePending() -> String? {
        defer { pending = nil }
        return pending
    }

    private func flush() {
        flushScheduled = false
        guard let latest = pending else { return }
        pending = nil
        apply(latest)
    }

    /// The text to append to `shown` to reach `next`, or `nil` when `next` revises what is
    /// already on screen and the view must be replaced. Compared on UTF-8 bytes so that
    /// appending the returned tail reproduces `next` exactly, grapheme boundaries included.
    static func appendedTail(from shown: String, to next: String) -> String? {
        guard next.utf8.count >= shown.utf8.count, next.utf8.starts(with: shown.utf8) else { return nil }
        return String(decoding: Array(next.utf8.dropFirst(shown.utf8.count)), as: UTF8.self)
    }
}

// MARK: - Word diff

/// One inline diff for the preview, shared by every transform kind.
///
/// Tokens are maximal runs of whitespace or non-whitespace, walked by extended
/// grapheme cluster, so a family emoji, a flag, or a supplementary-plane scalar
/// is never split across an edit. Adjacent removal and insertion of a token is
/// one replacement. Unchanged tokens stay in the string, marked only by colour
/// where the text actually moved.
enum AIPreviewWordDiff {
    enum Change: Equatable {
        case equal(String)
        case insert(String)
        case delete(String)
        case replace(old: String, new: String)

        var isEqual: Bool {
            if case .equal = self { return true }
            return false
        }
    }

    /// A structured review hunk aggregating adjacent edit tokens with surrounding context
    /// so VoiceOver and keyboard users can step directly between edits.
    struct Hunk: Equatable {
        enum Kind: Equatable {
            case insertion
            case deletion
            case replacement
        }

        let index: Int
        let totalCount: Int
        let kind: Kind
        let leadingContext: String
        let removedText: String
        let addedText: String
        let trailingContext: String
        let changeCount: Int
        let changes: [Change]

        func accessibilityDescription(loc: LocalizationManager = .shared) -> String {
            AIPreviewWordDiff.accessibilityDescription(for: self, loc: loc)
        }
    }

    /// The preview offers this diff for every kind once the result is non-empty
    /// and differs from the selection. The kind is part of the call so a test can
    /// require the same answer for each rewrite-style kind and for the rest.
    static func offersDiff(kind: AITransformKind, input: String, result: String) -> Bool {
        AITransformKind.allCases.contains(kind) && !result.isEmpty && result != input
    }

    static func tokens(in text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var currentIsWhitespace: Bool?
        for character in text {
            let isWhitespace = character.isWhitespace
            if let currentIsWhitespace, currentIsWhitespace != isWhitespace {
                tokens.append(current)
                current = ""
            }
            current.append(character)
            currentIsWhitespace = isWhitespace
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    static func changes(from original: String, to updated: String) -> [Change] {
        let oldTokens = tokens(in: original)
        let newTokens = tokens(in: updated)
        var removed: Set<Int> = []
        var inserted: Set<Int> = []
        for change in newTokens.difference(from: oldTokens) {
            switch change {
            case .remove(let offset, _, _):
                removed.insert(offset)
            case .insert(let offset, _, _):
                inserted.insert(offset)
            }
        }

        var changes: [Change] = []
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < oldTokens.count || newIndex < newTokens.count {
            let oldRemoved = oldIndex < oldTokens.count && removed.contains(oldIndex)
            let newInserted = newIndex < newTokens.count && inserted.contains(newIndex)
            if oldIndex < oldTokens.count, newIndex < newTokens.count, !oldRemoved, !newInserted {
                if oldTokens[oldIndex] == newTokens[newIndex] {
                    changes.append(.equal(oldTokens[oldIndex]))
                } else {
                    changes.append(.replace(old: oldTokens[oldIndex], new: newTokens[newIndex]))
                }
                oldIndex += 1
                newIndex += 1
            } else if oldIndex < oldTokens.count, newIndex < newTokens.count, oldRemoved, newInserted {
                changes.append(.replace(old: oldTokens[oldIndex], new: newTokens[newIndex]))
                oldIndex += 1
                newIndex += 1
            } else if oldRemoved {
                changes.append(.delete(oldTokens[oldIndex]))
                oldIndex += 1
            } else if newInserted {
                changes.append(.insert(newTokens[newIndex]))
                newIndex += 1
            } else if oldIndex < oldTokens.count {
                changes.append(.delete(oldTokens[oldIndex]))
                oldIndex += 1
            } else if newIndex < newTokens.count {
                changes.append(.insert(newTokens[newIndex]))
                newIndex += 1
            }
        }
        return changes
    }

    static func originalText(of changes: [Change]) -> String {
        changes.map { change in
            switch change {
            case .equal(let text), .delete(let text): return text
            case .insert: return ""
            case .replace(let old, _): return old
            }
        }.joined()
    }

    static func updatedText(of changes: [Change]) -> String {
        changes.map { change in
            switch change {
            case .equal(let text), .insert(let text): return text
            case .delete: return ""
            case .replace(_, let new): return new
            }
        }.joined()
    }

    /// Groups adjacent non-equal `Change` tokens (merging across inline whitespace separators)
    /// into deterministic review hunks with change counts and surrounding word context.
    static func hunks(
        from original: String,
        to updated: String,
        contextWordCount: Int = 3
    ) -> [Hunk] {
        let allChanges = changes(from: original, to: updated)
        guard !allChanges.isEmpty else { return [] }

        var spans: [(start: Int, end: Int)] = []
        var cursor = 0
        while cursor < allChanges.count {
            guard !allChanges[cursor].isEqual else {
                cursor += 1
                continue
            }
            let start = cursor
            var lastEdit = cursor
            var probe = cursor + 1
            while probe < allChanges.count {
                switch allChanges[probe] {
                case .equal(let text):
                    if text.allSatisfy(\.isWhitespace), !text.contains("\n\n") {
                        probe += 1
                    } else {
                        probe = allChanges.count
                    }
                case .insert, .delete, .replace:
                    lastEdit = probe
                    probe += 1
                }
            }
            spans.append((start: start, end: lastEdit))
            cursor = lastEdit + 1
        }

        guard !spans.isEmpty else { return [] }
        let total = spans.count
        var result: [Hunk] = []
        result.reserveCapacity(total)

        for (offset, span) in spans.enumerated() {
            let slice = Array(allChanges[span.start...span.end])
            let rawRemoved = originalText(of: slice)
            let rawAdded = updatedText(of: slice)
            let trimmedRemoved = rawRemoved.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedAdded = rawAdded.trimmingCharacters(in: .whitespacesAndNewlines)
            let removed = trimmedRemoved.isEmpty ? rawRemoved : trimmedRemoved
            let added = trimmedAdded.isEmpty ? rawAdded : trimmedAdded

            let kind: Hunk.Kind
            if !removed.isEmpty && !added.isEmpty {
                kind = .replacement
            } else if !added.isEmpty {
                kind = .insertion
            } else {
                kind = .deletion
            }

            let changeCount = max(1, slice.filter { !$0.isEqual }.count)
            let leading = extractContext(
                from: allChanges,
                startingAt: span.start - 1,
                direction: -1,
                wordLimit: contextWordCount
            )
            let trailing = extractContext(
                from: allChanges,
                startingAt: span.end + 1,
                direction: 1,
                wordLimit: contextWordCount
            )

            result.append(Hunk(
                index: offset + 1,
                totalCount: total,
                kind: kind,
                leadingContext: leading,
                removedText: removed,
                addedText: added,
                trailingContext: trailing,
                changeCount: changeCount,
                changes: slice
            ))
        }
        return result
    }

    static func accessibilityDescription(
        for hunk: Hunk,
        loc: LocalizationManager = .shared
    ) -> String {
        switch hunk.kind {
        case .insertion:
            return loc.s("ai.preview.diff.hunk.axInsertion", hunk.index, hunk.totalCount, hunk.addedText)
        case .deletion:
            return loc.s("ai.preview.diff.hunk.axDeletion", hunk.index, hunk.totalCount, hunk.removedText)
        case .replacement:
            return loc.s(
                "ai.preview.diff.hunk.axReplacement",
                hunk.index,
                hunk.totalCount,
                hunk.removedText,
                hunk.addedText
            )
        }
    }

    static func attributedSummary(for hunk: Hunk) -> NSAttributedString {
        let contextAttributes: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(.body),
            .foregroundColor: DevTypeTheme.textTertiary
        ]
        let base = baseAttributes()
        let deleted = deletedAttributes()
        let inserted = insertedAttributes()
        let out = NSMutableAttributedString()

        if !hunk.leadingContext.isEmpty {
            out.append(NSAttributedString(string: hunk.leadingContext + " ", attributes: contextAttributes))
        }
        if !hunk.removedText.isEmpty {
            out.append(NSAttributedString(string: hunk.removedText, attributes: deleted))
        }
        if !hunk.removedText.isEmpty && !hunk.addedText.isEmpty {
            out.append(NSAttributedString(string: " ", attributes: base))
        }
        if !hunk.addedText.isEmpty {
            out.append(NSAttributedString(string: hunk.addedText, attributes: inserted))
        }
        if !hunk.trailingContext.isEmpty {
            out.append(NSAttributedString(string: " " + hunk.trailingContext, attributes: contextAttributes))
        }
        return out
    }

    static func attributedOriginalSegment(for hunk: Hunk) -> NSAttributedString {
        let contextAttributes: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(.body),
            .foregroundColor: DevTypeTheme.textTertiary
        ]
        let out = NSMutableAttributedString()
        if !hunk.leadingContext.isEmpty {
            out.append(NSAttributedString(string: hunk.leadingContext, attributes: contextAttributes))
        }
        if !hunk.removedText.isEmpty {
            if out.length > 0 {
                out.append(NSAttributedString(string: " ", attributes: contextAttributes))
            }
            out.append(NSAttributedString(string: hunk.removedText, attributes: deletedAttributes()))
        }
        if !hunk.trailingContext.isEmpty {
            if out.length > 0 {
                out.append(NSAttributedString(string: " ", attributes: contextAttributes))
            }
            out.append(NSAttributedString(string: hunk.trailingContext, attributes: contextAttributes))
        }
        if out.length == 0 {
            out.append(NSAttributedString(string: "—", attributes: contextAttributes))
        }
        return out
    }

    static func attributedTransformedSegment(for hunk: Hunk) -> NSAttributedString {
        let contextAttributes: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(.body),
            .foregroundColor: DevTypeTheme.textTertiary
        ]
        let out = NSMutableAttributedString()
        if !hunk.leadingContext.isEmpty {
            out.append(NSAttributedString(string: hunk.leadingContext, attributes: contextAttributes))
        }
        if !hunk.addedText.isEmpty {
            if out.length > 0 {
                out.append(NSAttributedString(string: " ", attributes: contextAttributes))
            }
            out.append(NSAttributedString(string: hunk.addedText, attributes: insertedAttributes()))
        }
        if !hunk.trailingContext.isEmpty {
            if out.length > 0 {
                out.append(NSAttributedString(string: " ", attributes: contextAttributes))
            }
            out.append(NSAttributedString(string: hunk.trailingContext, attributes: contextAttributes))
        }
        if out.length == 0 {
            out.append(NSAttributedString(string: "—", attributes: contextAttributes))
        }
        return out
    }

    private static func extractContext(
        from allChanges: [Change],
        startingAt startIndex: Int,
        direction: Int,
        wordLimit: Int
    ) -> String {
        guard wordLimit > 0 else { return "" }
        var pieces: [String] = []
        var wordsCollected = 0
        var index = startIndex
        while allChanges.indices.contains(index) {
            guard case .equal(let text) = allChanges[index] else { break }
            let isWhitespace = text.allSatisfy(\.isWhitespace)
            if isWhitespace {
                if text.contains("\n\n"), wordsCollected > 0 { break }
                if wordsCollected > 0 {
                    pieces.append(" ")
                }
            } else {
                if wordsCollected >= wordLimit { break }
                pieces.append(text)
                wordsCollected += 1
            }
            index += direction
        }
        if direction < 0 {
            pieces.reverse()
        }
        return pieces
            .joined()
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func baseAttributes(style: DevTypeTextStyle = .body) -> [NSAttributedString.Key: Any] {
        [
            .font: DevTypeTheme.font(style),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
    }

    static func deletedAttributes(style: DevTypeTextStyle = .body) -> [NSAttributedString.Key: Any] {
        let differentiate = DevTypeAccessibility.differentiateWithoutColor
        let foreground = DevTypeTheme.diffDeleteForeground
        let strikeStyle: NSUnderlineStyle = differentiate ? .thick : .single
        return [
            .font: DevTypeTheme.font(style),
            .foregroundColor: foreground,
            .backgroundColor: DevTypeTheme.diffDeleteBackground,
            .strikethroughStyle: strikeStyle.rawValue,
            .strikethroughColor: foreground
        ]
    }

    static func insertedAttributes(style: DevTypeTextStyle = .body) -> [NSAttributedString.Key: Any] {
        let differentiate = DevTypeAccessibility.differentiateWithoutColor
        let foreground = DevTypeTheme.diffInsertForeground
        let underlineStyle: NSUnderlineStyle = differentiate ? .thick : .single
        let font = differentiate ? DevTypeTheme.font(style, .semibold) : DevTypeTheme.font(style)
        return [
            .font: font,
            .foregroundColor: foreground,
            .backgroundColor: DevTypeTheme.diffInsertBackground,
            .underlineStyle: underlineStyle.rawValue,
            .underlineColor: foreground
        ]
    }

    static func legendAttributed(_ text: String, isInsertion: Bool) -> NSAttributedString {
        let attributes = isInsertion ? insertedAttributes(style: .caption2) : deletedAttributes(style: .caption2)
        return NSAttributedString(string: text, attributes: attributes)
    }

    static func attributed(from original: String, to updated: String) -> NSAttributedString {
        let base = baseAttributes()
        let deleted = deletedAttributes()
        let inserted = insertedAttributes()
        let out = NSMutableAttributedString()
        for change in changes(from: original, to: updated) {
            switch change {
            case .equal(let text):
                out.append(NSAttributedString(string: text, attributes: base))
            case .delete(let text):
                out.append(NSAttributedString(string: text, attributes: deleted))
            case .insert(let text):
                out.append(NSAttributedString(string: text, attributes: inserted))
            case .replace(let old, let new):
                out.append(NSAttributedString(string: old, attributes: deleted))
                let needsSeparator = !(old.last?.isWhitespace ?? false) && !(new.first?.isWhitespace ?? false)
                if needsSeparator {
                    out.append(NSAttributedString(string: " ", attributes: base))
                }
                out.append(NSAttributedString(string: new, attributes: inserted))
            }
        }
        if out.length == 0 {
            out.append(NSAttributedString(string: updated, attributes: base))
        }
        return out
    }
}

/// Stand-in for `AITextTransformer.transformStreaming`. Production passes nil and the
/// panel calls the real method with these same arguments.
typealias AIPreviewGenerationRunner = (
    _ kind: AITransformKind,
    _ input: String,
    _ customInstructions: String?,
    _ after: AITransformDiscardHandle?,
    _ onPartial: @escaping @Sendable (String?) -> Void,
    _ completionQueue: DispatchQueue,
    _ completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
) -> AITransformDiscardHandle

extension AIPreviewPanel {
    static var activeResultBottomsPinnedToSpeechBarForTesting: Bool? {
        controller?.areResultBottomsPinnedToSpeechBarForTesting
    }

    static var activeResultBottomsPinnedToErrorForTesting: Bool? {
        controller?.areResultBottomsPinnedToErrorForTesting
    }
}

// MARK: - Controller

private final class AIPreviewController: NSViewController {
    private let input: String
    /// `input` never changes, so its measures are taken once rather than per streamed partial.
    private lazy var inputWordCount = AIPreviewDelta.words(in: input)
    private lazy var inputCharCount = input.count
    private lazy var partialCoalescer = AIPreviewPartialCoalescer(
        schedule: { work in DispatchQueue.main.async(execute: work) },
        apply: { [weak self] partial in self?.showPartial(partial) }
    )
    /// The request whose partials the coalescer is currently carrying.
    private var partialGeneration: UInt64 = 0
    /// The generation that has completed. A partial that arrives after it cannot put rejected
    /// text back, cut a finished result short, or return the panel to `.streaming` for good.
    private var completedGeneration: UInt64?
    private var kind: AITransformKind
    private let sourceApp: NSRunningApplication?
    private let intentContext: AppIntentContext?
    /// The user's own instruction, fixed for the life of the panel.
    private let authoredInstructions: String?
    private let writingContext: AIWritingContext?
    private var modelAvailable: Bool
    private let shouldProbeModelAvailability: Bool
    private let availabilityProbe: (@Sendable () async -> AIModelAvailability)?
    private var availabilityProbeTask: Task<Void, Never>?
    /// The tone menu's preset, if any. Kept apart from `authoredInstructions` so choosing a
    /// tone refines the request instead of replacing it — this used to be one stored property,
    /// and picking a tone silently discarded whatever the user had typed.
    private var toneInstruction: String?
    private var customInstructions: String? {
        guard kind == .custom else {
            return AIActionSelection.merged([toneInstruction])
        }
        return AIActionSelection.merged([authoredInstructions, toneInstruction])
    }
    private let loc: LocalizationManager
    private let isCurrent: () -> Bool
    private let clipboardWriter: (String) -> Bool
    private let onReplace: (String, NSRunningApplication?) -> Void
    private let onCancel: () -> Void
    /// Nil in production. A test supplies one so the panel can be driven without a model.
    private let generationRunner: AIPreviewGenerationRunner?
    /// Optional test observer for VoiceOver announcements posted by this controller.
    private let onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)?

    private var discardHandle: AITransformDiscardHandle?
    /// Identifies which request a partial or completion belongs to.
    ///
    /// `isCurrent()` only answers "is this panel still the open one" — it cannot tell one
    /// of this panel's own requests from another. So when the user changed the kind, the
    /// tone, or pressed Retry, the *replaced* stream kept writing its partials into the
    /// text view under the new title, and its `.discarded` notice tore down the
    /// replacement's spinner and dropped the replacement's handle on its way to an early
    /// return. Every callback now names its generation and stale ones stop at the door.
    private var generation: UInt64 = 0
    /// The request a still-unwinding predecessor left behind, consumed by the next start.
    private var supersededHandle: AITransformDiscardHandle?
    private enum DiffMode: Int {
        case unified = 0
        case split = 1
    }

    private var resultText = ""
    private var initialResult: String?
    private var presentationState: AIPreviewPresentationState = .loading
    var currentResultText: String { resultText }
    private var showingDiff = false
    private var diffMode: DiffMode = .unified
    private(set) var layoutMode: AIPreviewPanel.LayoutMode
    private var userPinnedLayoutMode: Bool
    weak var sizeLock: WindowContentSizeLock?

    private var canShowDiff: Bool {
        switch presentationState {
        case .ready, .partialFailure:
            return AIPreviewWordDiff.offersDiff(kind: kind, input: input, result: resultText)
        case .loading, .streaming, .emptyFailure:
            return false
        }
    }
    /// The panel's single `WindowFocusManager`, owned by `accessibilityCoordinator`.
    var focusManager: WindowFocusManager { accessibilityCoordinator.focusManager }

    private lazy var accessibilityCoordinator = FloatingPanelAccessibilityCoordinator(
        keyViewLoopCoordinator: KeyViewLoopCoordinator(),
        announcementCoordinator: VoiceOverAnnouncementCoordinator(
            post: { [weak self] message, priority, allowDuringVoiceCapture in
                self?.onAnnouncement?(message, priority)
                DevTypeAccessibility.announce(
                    message,
                    priority: priority,
                    allowDuringVoiceCapture: allowDuringVoiceCapture
                )
            }
        )
    )

    var focusManagerForTesting: WindowFocusManager {
        accessibilityCoordinator.focusManager
    }

    private let spinner = NSProgressIndicator()
    private let streamingSpinner = NSProgressIndicator()
    private let streamingLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textTertiary)
    private var streamingStack: NSStackView!
    private let waitingLabel = DevTypeTheme.makeLabel("", style: .footnote, color: DevTypeTheme.textTertiary)
    private let diffToolbar = NSView()
    private var diffModeControl: NSSegmentedControl!
    private let removedLegendLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textPrimary)
    private let addedLegendLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textPrimary)
    private let textView = NSTextView()
    private lazy var diffListView = AIPreviewDiffListView(loc: loc)
    private lazy var splitDiffView = AIPreviewSplitDiffTableView(loc: loc)
    var initialFirstResponder: NSResponder {
        let preferred = preferredResultFocusView
        if KeyViewLoopCoordinator.isEligible(preferred) {
            return preferred
        }
        return accessibilityCoordinator.activeViews.first ?? tonePopup
    }

    private var preferredResultFocusView: NSView {
        switch presentationState {
        case .emptyFailure:
            return retryButton
        case .loading, .streaming, .ready, .partialFailure:
            guard showingDiff else { return textView }
            return diffMode == .split ? splitDiffView.tableView : diffListView.tableView
        }
    }

    private var scrollView = NSScrollView()
    private let failureView = AIPreviewFailureView()
    private let routeBadgePill = PillBadgeView(text: "", tint: DevTypeTheme.accent, showsDot: true)
    private let redactedCountPill = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange)
    private let wordsDeltaPill = PillBadgeView(text: "", tint: DevTypeTheme.statusBlue)
    private let charsDeltaPill = PillBadgeView(text: "", tint: DevTypeTheme.textTertiary)
    private let sourceAppBundleID: String?
    private let initialRouteLocality: AIDataLocality?
    private var lastRouteMetadata: AITransformRouteMetadata?

    private var cancelButton: CapsuleButton!
    private var replaceButton: CapsuleButton!
    private var replaceAndCopyButton: CapsuleButton!
    private var copyButton: CapsuleButton!
    private var retryButton: CapsuleButton!
    private var diffButton: CapsuleButton!
    private var expandButton: CapsuleButton!
    private var kindPopup: NSPopUpButton!
    private var tonePopup: NSPopUpButton!
    private var popupsStack: NSStackView!
    private var titleLabel: NSTextField!
    private var subtitleLabel: NSTextField!
    private var errorLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.statusOrange)
    let speechControlBar: InlineSpeechControlBar
    let speechSession: InlineSpeechSessionController
    private var resultBottomToErrorConstraints: [NSLayoutConstraint] = []
    private var resultBottomToSpeechBarConstraints: [NSLayoutConstraint] = []
    private var headerTextTrailingToPopupsConstraint: NSLayoutConstraint?
    private var headerTextTrailingToRootConstraint: NSLayoutConstraint?

    var isCompactHeaderTrailingConstraintActiveForTesting: Bool {
        headerTextTrailingToRootConstraint?.isActive == true
            && headerTextTrailingToPopupsConstraint?.isActive == false
    }

    var areResultBottomsPinnedToSpeechBarForTesting: Bool {
        !resultBottomToSpeechBarConstraints.isEmpty
            && resultBottomToSpeechBarConstraints.allSatisfy(\.isActive)
    }

    var areResultBottomsPinnedToErrorForTesting: Bool {
        !resultBottomToErrorConstraints.isEmpty
            && resultBottomToErrorConstraints.allSatisfy(\.isActive)
    }

    init(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        sourceAppBundleID: String? = nil,
        routeLocality: AIDataLocality? = nil,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        superseding: AITransformDiscardHandle?,
        modelAvailable: Bool? = nil,
        initialLayoutMode: AIPreviewPanel.LayoutMode = .expanded,
        userPinnedLayoutMode: Bool = false,
        loc: LocalizationManager,
        isCurrent: @escaping () -> Bool,
        clipboardWriter: @escaping (String) -> Bool,
        onReplace: @escaping (String, NSRunningApplication?) -> Void,
        onCancel: @escaping () -> Void,
        generationRunner: AIPreviewGenerationRunner?,
        availabilityProbe: (@Sendable () async -> AIModelAvailability)?,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)?,
        speechController: VoiceSpeechController = .shared,
        initialResult: String? = nil
    ) {
        self.input = input
        self.kind = kind
        self.sourceApp = sourceApp
        self.sourceAppBundleID = sourceAppBundleID ?? sourceApp?.bundleIdentifier
        self.initialRouteLocality = routeLocality
        self.authoredInstructions = customInstructions
        self.writingContext = writingContext
        self.initialResult = initialResult
        self.intentContext = intentContext
        let resolvedModelAvailable = modelAvailable
            ?? (generationRunner != nil || AITextTransformSupport.availability == .available)
        self.modelAvailable = resolvedModelAvailable
        self.availabilityProbe = availabilityProbe
        self.shouldProbeModelAvailability = availabilityProbe != nil
            || (modelAvailable == nil && !resolvedModelAvailable)
        self.supersededHandle = superseding
        self.layoutMode = initialLayoutMode
        self.userPinnedLayoutMode = userPinnedLayoutMode
        self.loc = loc
        self.isCurrent = isCurrent
        self.clipboardWriter = clipboardWriter
        self.onReplace = onReplace
        self.onCancel = onCancel
        self.generationRunner = generationRunner
        self.onAnnouncement = onAnnouncement
        self.speechControlBar = InlineSpeechControlBar(
            compact: false,
            loc: loc,
            speechController: speechController
        )
        self.speechSession = InlineSpeechSessionController(
            controlBar: self.speechControlBar,
            speechController: speechController
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Stops generation and returns the request that was abandoned, so the next preview can
    /// wait for it to unwind rather than be refused `.busy` by a panel that no longer exists.
    func teardown() -> AITransformDiscardHandle? {
        speechSession.onVisibilityChanged = nil
        speechSession.onPresentationChanged = nil
        speechSession.onPlayRequested = nil
        speechSession.stop()
        generation &+= 1
        availabilityProbeTask?.cancel()
        availabilityProbeTask = nil
        let abandoned = discardHandle ?? supersededHandle
        discardHandle = nil
        supersededHandle = nil
        abandoned?.discard()
        accessibilityCoordinator.resetAnnouncements(clearHistory: true)
        accessibilityCoordinator.detach()
        ThemeEngine.shared.unregister(self)
        return abandoned
    }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.10),
            material: .popover
        )
        let initialPolicy = AIPreviewPanel.fittingPolicy(for: layoutMode)
        glass.frame = NSRect(origin: .zero, size: NSSize(width: initialPolicy.baseWidth, height: initialPolicy.maxHeight))
        let root = glass.contentView

        let badge = IconBadgeView(symbol: "sparkles", tint: DevTypeTheme.accent, size: 32, pointSize: 14)
        titleLabel = DevTypeTheme.makeLabel(
            loc.s(kind.localizationKey),
            style: .subheadline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        // The header is the widest row, and every label in it resists compression at 750,
        // which beats the window's own `windowSizeStayPut` (500) — so a longer transform
        // title or a longer translation moves the panel instead of truncating. Both
        // free-form labels yield first; the delta pills and the two menus are short.
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        routeBadgePill.translatesAutoresizingMaskIntoConstraints = false
        redactedCountPill.translatesAutoresizingMaskIntoConstraints = false
        redactedCountPill.isHidden = true
        wordsDeltaPill.translatesAutoresizingMaskIntoConstraints = false
        wordsDeltaPill.isHidden = true
        charsDeltaPill.translatesAutoresizingMaskIntoConstraints = false
        charsDeltaPill.isHidden = true
        updateRouteBadges(
            locality: resolvedInitialLocality(),
            redactedCount: 0
        )

        let titleRow = NSStackView(views: [titleLabel, routeBadgePill, redactedCountPill, wordsDeltaPill, charsDeltaPill])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("ai.preview.subtitle"),
            style: .micro,
            color: DevTypeTheme.textTertiary
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerText = NSStackView(views: [titleRow, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 1
        headerText.translatesAutoresizingMaskIntoConstraints = false

        // Tone popup
        tonePopup = DevTypeTheme.makePopUpButton(style: .caption2, weight: .medium)
        tonePopup.translatesAutoresizingMaskIntoConstraints = false
        tonePopup.addItem(withTitle: loc.s("ai.preview.tone.default"))
        tonePopup.addItem(withTitle: loc.s("ai.preview.tone.professional"))
        tonePopup.addItem(withTitle: loc.s("ai.preview.tone.casual"))
        tonePopup.addItem(withTitle: loc.s("ai.preview.tone.concise"))
        tonePopup.target = self
        tonePopup.action = #selector(toneChanged)
        tonePopup.setAccessibilityLabel(loc.s("ai.preview.tone.label"))
        syncTonePopupAvailability()

        kindPopup = DevTypeTheme.makePopUpButton(style: .caption2, weight: .medium)
        kindPopup.translatesAutoresizingMaskIntoConstraints = false
        kindPopup.setAccessibilityLabel(loc.s("ai.preview.kind"))
        rebuildKindPopup()
        kindPopup.target = self
        kindPopup.action = #selector(kindChanged)

        popupsStack = NSStackView(views: [tonePopup, kindPopup])
        popupsStack.orientation = .horizontal
        popupsStack.spacing = 6
        popupsStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(badge)
        root.addSubview(headerText)
        root.addSubview(popupsStack)

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel(loc.s("ai.preview.waiting"))
        waitingLabel.translatesAutoresizingMaskIntoConstraints = false
        waitingLabel.stringValue = loc.s("ai.preview.waiting")
        root.addSubview(spinner)
        root.addSubview(waitingLabel)

        diffToolbar.translatesAutoresizingMaskIntoConstraints = false
        diffToolbar.isHidden = true

        diffModeControl = DevTypeTheme.makeSegmentedControl(
            labels: [loc.s("ai.preview.mode.unified"), loc.s("ai.preview.mode.split")],
            trackingMode: .selectOne,
            target: self,
            action: #selector(diffModeChanged(_:)),
            style: .caption2
        )
        diffModeControl.translatesAutoresizingMaskIntoConstraints = false
        diffModeControl.controlSize = .small
        diffModeControl.dtBindFont(style: .caption2, weight: .medium)
        diffModeControl.selectedSegment = diffMode.rawValue
        diffModeControl.setAccessibilityLabel(loc.s("ai.preview.diff.mode"))
        diffModeControl.toolTip = "\(loc.s("ai.preview.diff.mode")) (⇧⌘D)"
        diffModeControl.setAccessibilityHelp("⇧⌘D")

        let removedDot = ThemedSurfaceView(
            background: { DevTypeTheme.diffDeleteForeground },
            cornerRadius: 3,
            masksToBounds: true
        )
        removedDot.translatesAutoresizingMaskIntoConstraints = false
        removedDot.dtSetAccessibilityElement(false)
        NSLayoutConstraint.activate([
            removedDot.widthAnchor.constraint(equalToConstant: 6),
            removedDot.heightAnchor.constraint(equalToConstant: 6)
        ])

        let addedDot = ThemedSurfaceView(
            background: { DevTypeTheme.diffInsertForeground },
            cornerRadius: 3,
            masksToBounds: true
        )
        addedDot.translatesAutoresizingMaskIntoConstraints = false
        addedDot.dtSetAccessibilityElement(false)
        NSLayoutConstraint.activate([
            addedDot.widthAnchor.constraint(equalToConstant: 6),
            addedDot.heightAnchor.constraint(equalToConstant: 6)
        ])

        removedLegendLabel.translatesAutoresizingMaskIntoConstraints = false
        removedLegendLabel.lineBreakMode = .byTruncatingTail
        removedLegendLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addedLegendLabel.translatesAutoresizingMaskIntoConstraints = false
        addedLegendLabel.lineBreakMode = .byTruncatingTail
        addedLegendLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshDiffLegend()

        let removedLegendItem = NSStackView(views: [removedDot, removedLegendLabel])
        removedLegendItem.orientation = .horizontal
        removedLegendItem.alignment = .centerY
        removedLegendItem.spacing = 4

        let addedLegendItem = NSStackView(views: [addedDot, addedLegendLabel])
        addedLegendItem.orientation = .horizontal
        addedLegendItem.alignment = .centerY
        addedLegendItem.spacing = 4

        let legendStack = NSStackView(views: [removedLegendItem, addedLegendItem])
        legendStack.orientation = .horizontal
        legendStack.alignment = .centerY
        legendStack.spacing = 10
        legendStack.translatesAutoresizingMaskIntoConstraints = false

        let toolbarHairline = DevTypeTheme.makeHairline()
        diffToolbar.addSubview(diffModeControl)
        diffToolbar.addSubview(legendStack)
        diffToolbar.addSubview(toolbarHairline)
        NSLayoutConstraint.activate([
            diffModeControl.leadingAnchor.constraint(equalTo: diffToolbar.leadingAnchor),
            diffModeControl.topAnchor.constraint(equalTo: diffToolbar.topAnchor, constant: 2),
            diffModeControl.bottomAnchor.constraint(equalTo: toolbarHairline.topAnchor, constant: -6),
            legendStack.trailingAnchor.constraint(equalTo: diffToolbar.trailingAnchor),
            legendStack.centerYAnchor.constraint(equalTo: diffModeControl.centerYAnchor),
            legendStack.leadingAnchor.constraint(greaterThanOrEqualTo: diffModeControl.trailingAnchor, constant: 8),
            toolbarHairline.leadingAnchor.constraint(equalTo: diffToolbar.leadingAnchor),
            toolbarHairline.trailingAnchor.constraint(equalTo: diffToolbar.trailingAnchor),
            toolbarHairline.bottomAnchor.constraint(equalTo: diffToolbar.bottomAnchor)
        ])
        root.addSubview(diffToolbar)

        scrollView = NSScrollView()
        configureScrollView(scrollView, documentView: textView)
        scrollView.isHidden = true
        // A scroll view does not size its document view — the document view has to be told
        // to follow the viewport. `NSTextView()` starts at a zero frame, and without this
        // the width AppKit happens to give it when the scroll view is first tiled is the
        // width it keeps forever. On the shipped 1.2.0 build that width is zero: the
        // panel's accessibility tree reads `AXScrollArea [632x277]` wrapping
        // `AXTextArea [0x277]` holding the whole result, so the answer was present,
        // announced to VoiceOver and insertable by Replace — with nowhere to draw.
        // This is the same setup every other text view in the app already uses.
        configureReadOnlyTextView(
            textView,
            initialWidth: AIPreviewPanel.panelSize.width - 28,
            accessibilityLabel: loc.s("ai.preview.result")
        )
        root.addSubview(scrollView)

        diffListView.translatesAutoresizingMaskIntoConstraints = false
        diffListView.isHidden = true
        diffListView.onHunkSelected = { [weak self] hunk in
            guard let self else { return }
            let description = AIPreviewWordDiff.accessibilityDescription(for: hunk, loc: self.loc)
            self.accessibilityCoordinator.announceImmediate(description, deduplicate: true)
        }
        root.addSubview(diffListView)

        splitDiffView.translatesAutoresizingMaskIntoConstraints = false
        splitDiffView.isHidden = true
        splitDiffView.onHunkSelected = { [weak self] hunk in
            guard let self else { return }
            let description = AIPreviewWordDiff.accessibilityDescription(for: hunk, loc: self.loc)
            self.accessibilityCoordinator.announceImmediate(description, deduplicate: true)
        }
        root.addSubview(splitDiffView)

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.isHidden = true
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.maximumNumberOfLines = 3
        updateErrorLabelPreferredMaxLayoutWidth(for: ThemeEngine.currentSnapshot)
        errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        root.addSubview(errorLabel)

        failureView.translatesAutoresizingMaskIntoConstraints = false
        failureView.isHidden = true
        root.addSubview(failureView)

        let hairline = DevTypeTheme.makeHairline()
        root.addSubview(hairline)

        let cancel = CapsuleButton(
            title: loc.s("common.cancel"),
            shortcutHint: "⎋",
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancel.keyEquivalent = "\u{1b}"
        cancelButton = cancel

        retryButton = CapsuleButton(
            title: loc.s("common.retry"),
            shortcutHint: "⌘R",
            style: .secondary,
            target: self,
            action: #selector(retryTapped)
        )
        retryButton.isEnabled = false

        diffButton = CapsuleButton(
            title: loc.s("ai.preview.diff"),
            shortcutHint: "⌘D",
            style: .secondary,
            target: self,
            action: #selector(diffTapped)
        )
        diffButton.isEnabled = false
        diffButton.isHidden = false

        expandButton = CapsuleButton(
            title: loc.s(layoutMode == .compact ? "ai.preview.expand" : "ai.preview.compact"),
            style: .secondary,
            target: self,
            action: #selector(toggleLayoutModeTapped)
        )
        expandButton.setAccessibilityLabel(
            loc.s(layoutMode == .compact ? "ai.preview.expand" : "ai.preview.compact")
        )

        copyButton = CapsuleButton(
            title: loc.s("ai.preview.copy"),
            shortcutHint: "⌘C",
            style: .secondary,
            target: self,
            action: #selector(copyTapped)
        )
        copyButton.isEnabled = false

        replaceAndCopyButton = CapsuleButton(
            title: loc.s("ai.preview.replaceAndCopy"),
            shortcutHint: "⌥↩",
            style: .secondary,
            target: self,
            action: #selector(replaceAndCopyTapped)
        )
        replaceAndCopyButton.isEnabled = false

        replaceButton = CapsuleButton(
            title: loc.s("ai.preview.replace"),
            shortcutHint: "↩",
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(replaceTapped)
        )
        replaceButton.keyEquivalent = "\r"
        replaceButton.isEnabled = false

        // Keep every action visible at full intrinsic width by placing secondary review
        // commands on a row above the commit/cancel row.
        let secondaryActions = NSStackView(views: [expandButton, diffButton, retryButton, copyButton])
        secondaryActions.orientation = .horizontal
        secondaryActions.alignment = .centerY
        secondaryActions.spacing = 8
        secondaryActions.translatesAutoresizingMaskIntoConstraints = false

        let primaryActions = NSStackView(views: [replaceAndCopyButton, replaceButton])
        primaryActions.orientation = .horizontal
        primaryActions.alignment = .centerY
        primaryActions.spacing = 8
        primaryActions.translatesAutoresizingMaskIntoConstraints = false

        streamingSpinner.style = .spinning
        streamingSpinner.controlSize = .small
        streamingSpinner.translatesAutoresizingMaskIntoConstraints = false
        streamingSpinner.isDisplayedWhenStopped = false
        streamingSpinner.isHidden = true
        streamingSpinner.identifier = NSUserInterfaceItemIdentifier("ai.preview.streamingIndicator")
        streamingSpinner.setAccessibilityLabel(loc.s("ai.preview.waiting"))

        streamingLabel.translatesAutoresizingMaskIntoConstraints = false
        streamingLabel.stringValue = loc.s("ai.preview.waiting")
        streamingLabel.lineBreakMode = .byTruncatingTail
        streamingLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        streamingStack = NSStackView(views: [streamingSpinner, streamingLabel])
        streamingStack.orientation = .horizontal
        streamingStack.alignment = .centerY
        streamingStack.spacing = 6
        streamingStack.translatesAutoresizingMaskIntoConstraints = false
        streamingStack.isHidden = true

        root.addSubview(speechControlBar)
        root.addSubview(cancel)
        root.addSubview(streamingStack)
        root.addSubview(secondaryActions)
        root.addSubview(primaryActions)

        speechControlBar.isHidden = true
        speechSession.attachTextView(textView)
        speechSession.onPlayRequested = { [weak self] in
            _ = self?.startSpeechPlaybackIfEligible()
        }
        speechSession.onVisibilityChanged = { [weak self] barVisible in
            self?.applySpeechBarVisibilityLayout(barVisible: barVisible)
            self?.rebuildKeyViewLoop()
        }
        speechSession.onPresentationChanged = { [weak self] in
            self?.rebuildKeyViewLoop()
            self?.recalculateCompactSizeIfNeeded()
        }

        let scrollBottomToError = scrollView.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -8)
        let diffBottomToError = diffListView.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -8)
        let splitBottomToError = splitDiffView.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -8)
        resultBottomToErrorConstraints = [scrollBottomToError, diffBottomToError, splitBottomToError]

        let scrollBottomToBar = scrollView.bottomAnchor.constraint(equalTo: speechControlBar.topAnchor, constant: -8)
        let diffBottomToBar = diffListView.bottomAnchor.constraint(equalTo: speechControlBar.topAnchor, constant: -8)
        let splitBottomToBar = splitDiffView.bottomAnchor.constraint(equalTo: speechControlBar.topAnchor, constant: -8)
        resultBottomToSpeechBarConstraints = [scrollBottomToBar, diffBottomToBar, splitBottomToBar]

        headerTextTrailingToPopupsConstraint = headerText.trailingAnchor.constraint(
            lessThanOrEqualTo: popupsStack.leadingAnchor,
            constant: -8
        )
        headerTextTrailingToRootConstraint = headerText.trailingAnchor.constraint(
            lessThanOrEqualTo: root.trailingAnchor,
            constant: -18
        )

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            headerText.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerText.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            popupsStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            popupsStack.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            spinner.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 28),
            spinner.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            waitingLabel.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 10),
            waitingLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),

            diffToolbar.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 10),
            diffToolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            diffToolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scrollBottomToError,

            diffListView.topAnchor.constraint(equalTo: diffToolbar.bottomAnchor, constant: 8),
            diffListView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            diffListView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            diffBottomToError,

            splitDiffView.topAnchor.constraint(equalTo: diffToolbar.bottomAnchor, constant: 8),
            splitDiffView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            splitDiffView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            splitBottomToError,

            speechControlBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            speechControlBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            speechControlBar.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -8),

            errorLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            errorLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            errorLabel.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -10),

            failureView.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            failureView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            failureView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            failureView.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -10),

            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            hairline.bottomAnchor.constraint(equalTo: secondaryActions.topAnchor, constant: -12),

            cancel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            cancel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            cancel.trailingAnchor.constraint(lessThanOrEqualTo: primaryActions.leadingAnchor, constant: -12),

            primaryActions.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            primaryActions.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            cancel.centerYAnchor.constraint(equalTo: primaryActions.centerYAnchor),

            secondaryActions.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            secondaryActions.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 18),
            secondaryActions.bottomAnchor.constraint(equalTo: primaryActions.topAnchor, constant: -8),

            streamingStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            streamingStack.centerYAnchor.constraint(equalTo: secondaryActions.centerYAnchor),
            streamingStack.trailingAnchor.constraint(lessThanOrEqualTo: secondaryActions.leadingAnchor, constant: -8)
        ])

        // Differentiate Without Color / Increase Contrast change how the diff is drawn.
        ThemeEngine.shared.register(self, applyImmediately: false)

        view = glass
        applyLayoutModeChrome()
        rebuildKeyViewLoop()
    }

    private func keyViewLoopSections() -> [[NSView]] {
        guard tonePopup != nil, kindPopup != nil, diffModeControl != nil,
              expandButton != nil, diffButton != nil, retryButton != nil, copyButton != nil,
              cancelButton != nil, replaceAndCopyButton != nil, replaceButton != nil else {
            return []
        }
        return [
            [tonePopup, kindPopup],
            [diffModeControl],
            [textView, diffListView.tableView, splitDiffView.tableView],
            speechControlBar.keyLoopControls,
            [expandButton, diffButton, retryButton, copyButton],
            [cancelButton, replaceAndCopyButton, replaceButton]
        ]
    }

    @discardableResult
    func rebuildKeyViewLoop(in panel: FormKeyablePanel? = nil) -> [NSView] {
        let sections = keyViewLoopSections()
        guard !sections.isEmpty else {
            return []
        }
        let targetPanel = panel ?? (isViewLoaded ? view.window as? FormKeyablePanel : nil)
        accessibilityCoordinator.updateTitle(loc.s(kind.localizationKey), on: targetPanel)
        return accessibilityCoordinator.updateKeyViewLoop(
            in: targetPanel,
            rootView: targetPanel?.contentView ?? (isViewLoaded ? view : nil),
            preferredInitialFirstResponder: { [weak self] in
                self?.preferredResultFocusView
            },
            allowAsyncFocusHandoff: { [weak self] in
                guard let self else { return false }
                return !self.showingDiff
            },
            sectionsProvider: { [weak self] in
                self?.keyViewLoopSections() ?? []
            }
        )
    }

    @discardableResult
    private func startSpeechPlaybackIfEligible() -> Bool {
        let trimmed = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !speechControlBar.isHidden else { return false }
        return speechSession.play(text: resultText) != nil
    }

    private func updateSpeechBarVisibility() {
        let allowsPlayback: Bool
        switch presentationState {
        case .ready, .partialFailure:
            allowsPlayback = !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .loading, .streaming, .emptyFailure:
            allowsPlayback = false
        }
        speechSession.setContentEligibility(isVisible: allowsPlayback, isPlayable: allowsPlayback)
        applySpeechBarVisibilityLayout(barVisible: !speechControlBar.isHidden)
    }

    private func applySpeechBarVisibilityLayout(barVisible: Bool) {
        for constraint in resultBottomToErrorConstraints {
            constraint.isActive = !barVisible
        }
        for constraint in resultBottomToSpeechBarConstraints {
            constraint.isActive = barVisible
        }
        recalculateCompactSizeIfNeeded()
    }

    func applyInitialFocus(in panel: FormKeyablePanel) {
        accessibilityCoordinator.applyInitialFocus(in: panel)
    }

    func startGeneration() {
        refreshModelAvailabilityIfNeeded()
        if let seeded = initialResult, !seeded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            initialResult = nil
            generation &+= 1
            let generation = self.generation
            applyCompletion(.success(seeded), generation: generation)
            return
        }
        beginTransform()
    }

    private func rebuildKindPopup() {
        guard kindPopup != nil else { return }
        kindPopup.removeAllItems()
        var availableKinds = AITransformKind.palette(
            modelAvailable: modelAvailable,
            intentProfile: intentContext?.profile ?? .neutral
        )
        if authoredInstructions != nil, !availableKinds.contains(.custom) {
            availableKinds.insert(.custom, at: 0)
        }
        if !availableKinds.contains(kind) {
            availableKinds.insert(kind, at: 0)
        }
        for k in availableKinds {
            let item = NSMenuItem(title: loc.s(k.localizationKey), action: nil, keyEquivalent: "")
            item.representedObject = k.rawValue
            kindPopup.menu?.addItem(item)
        }
        if let idx = availableKinds.firstIndex(of: kind) {
            kindPopup.selectItem(at: idx)
        }
        kindPopup.isEnabled = availableKinds.count > 1
    }

    private func promoteModelAvailabilityIfNeeded() {
        guard !modelAvailable else { return }
        modelAvailable = true
        rebuildKindPopup()
        rebuildKeyViewLoop()
    }

    private func refreshModelAvailabilityIfNeeded() {
        guard shouldProbeModelAvailability, !modelAvailable else { return }
        availabilityProbeTask?.cancel()
        let probe = availabilityProbe ?? { await AITransformRouter.shared.refreshedAvailability() }
        availabilityProbeTask = Task { [weak self] in
            let availability = await probe()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isCurrent() else { return }
                if case .available = availability {
                    self.promoteModelAvailabilityIfNeeded()
                }
            }
        }
    }

    private func beginTransform() {
        generation &+= 1
        let generation = self.generation

        // Stop the request being replaced *before* asking for another. `discard()` now
        // cancels it as well as dropping its result, and handing it to `after:` queues this
        // request behind its unwind — the two halves of what "replace this request" means.
        // Skipping either is what made Retry, the kind menu and the tone menu answer
        // "Another AI transform is already running" and leave the panel blank.
        let superseded = discardHandle ?? supersededHandle
        discardHandle = nil
        supersededHandle = nil
        superseded?.discard()

        partialCoalescer.cancel()
        speechSession.stop()
        resultText = ""
        lastRouteMetadata = nil
        updateRouteBadges(locality: resolvedInitialLocality(), redactedCount: 0)
        showingDiff = false
        diffListView.update(hunks: [], loc: loc, resetScroll: true)
        splitDiffView.update(hunks: [], loc: loc, resetScroll: true)
        setPlainResultText("")
        let panelTitle = loc.s(kind.localizationKey)
        titleLabel.stringValue = panelTitle
        if let window = view.window {
            window.title = panelTitle
            window.setAccessibilityTitle(panelTitle)
            window.setAccessibilityLabel(panelTitle)
        }
        applyPresentationState(.loading)
        postAnnouncement(loc.s("ai.preview.announce.started", panelTitle))

        if let local = AILocalTransform.run(kind: kind, input: input) {
            applyCompletion(local, generation: generation)
            return
        }

        // `RunLoop` drains `DispatchQueue.main`. A `Task { @MainActor }` does not run
        // during that spin, so a partial published just before completion never reached
        // the text view under a busy suite. Stay on the main queue, in call order.
        let publishPartial: @Sendable (String?) -> Void = { [weak self] partial in
            DispatchQueue.main.async {
                self?.applyPartial(partial, generation: generation)
            }
        }
        let publishCompletion: @Sendable (Result<String, AITransformError>) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                self?.applyCompletion(result, generation: generation)
            }
        }
        if let generationRunner {
            discardHandle = generationRunner(
                kind,
                input,
                customInstructions,
                superseded,
                publishPartial,
                .main,
                publishCompletion
            )
            return
        }
        let publishMetadata: @Sendable (AITransformRouteMetadata) -> Void = { [weak self] metadata in
            DispatchQueue.main.async {
                self?.applyRouteMetadata(metadata, generation: generation)
            }
        }
        discardHandle = AITransformRouter.shared.transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            bundleID: sourceAppBundleID ?? sourceApp?.bundleIdentifier,
            sourceAppBundleID: sourceAppBundleID ?? sourceApp?.bundleIdentifier,
            after: superseded,
            onMetadata: publishMetadata,
            onPartial: publishPartial,
            completionQueue: .main,
            completion: publishCompletion
        )
    }

    private func resolvedInitialLocality() -> AIDataLocality {
        if !kind.requiresModel {
            return .onDevice
        }
        return initialRouteLocality
            ?? AITransformRouter.shared.resolvedDataLocality(appBundleID: sourceAppBundleID)
    }

    private func updateRouteBadges(locality: AIDataLocality, redactedCount: Int) {
        let routeText = locality == .cloud
            ? loc.s("ai.route.cloud")
            : loc.s("ai.route.local")
        let routeTint = locality == .cloud
            ? DevTypeTheme.statusOrange
            : DevTypeTheme.accent
        routeBadgePill.update(text: routeText, tint: routeTint)
        routeBadgePill.setAccessibilityLabel(routeText)

        if redactedCount > 0 {
            let redactedText = loc.s("ai.preview.redactedCount", redactedCount)
            redactedCountPill.update(text: redactedText, tint: DevTypeTheme.statusOrange)
            redactedCountPill.setAccessibilityLabel(redactedText)
            redactedCountPill.isHidden = false
        } else {
            redactedCountPill.isHidden = true
        }
    }

    private func applyRouteMetadata(_ metadata: AITransformRouteMetadata, generation: UInt64) {
        guard isLive(generation) else { return }
        lastRouteMetadata = metadata
        updateRouteBadges(locality: metadata.locality, redactedCount: metadata.redactedItemCount)
    }

    /// Whether a callback still speaks for what the panel is showing. Both halves matter:
    /// the panel must still be the open one, *and* the callback must belong to the request
    /// the panel is currently running.
    private func isLive(_ generation: UInt64) -> Bool {
        generation == self.generation && isCurrent()
    }

    private func applyPartial(_ partial: String?, generation: UInt64) {
        guard isLive(generation), let partial else { return }
        guard completedGeneration != generation else { return }
        partialGeneration = generation
        partialCoalescer.offer(partial)
    }

    /// Applies the newest queued partial. Growth is appended to the text storage, which lays
    /// out only the new tail; a revision of earlier text replaces the view.
    private func showPartial(_ partial: String, isStreaming: Bool = true) {
        guard isLive(partialGeneration) else { return }
        if !showingDiff, let storage = textView.textStorage,
           let tail = AIPreviewPartialCoalescer.appendedTail(from: resultText, to: partial) {
            if !tail.isEmpty {
                storage.append(NSAttributedString(string: tail, attributes: textView.typingAttributes))
            }
        } else {
            textView.string = partial
        }
        resultText = partial
        showingDiff = false
        if isStreaming, presentationState != .streaming {
            applyPresentationState(.streaming)
        } else {
            updateResultAccessibilityLabel()
        }
        textView.scrollToEndOfDocument(nil)
        updateDeltas(for: partial)
        autoExpandIfNeeded(for: partial)
    }

    private func applyCompletion(_ result: Result<String, AITransformError>, generation: UInt64) {
        // Before a single pixel changes. This guard used to sit below `discardHandle = nil`
        // and the spinner teardown, so a superseded request's `.discarded` notice reached in
        // and silenced the spinner of the request that had replaced it — leaving a panel
        // with no text, no spinner and nothing on the way.
        guard isLive(generation) else { return }
        // A success replaces the text with its exact result, so a queued partial is dropped.
        // A transport or availability failure keeps the streamed text for Replace/Copy — and
        // the newest partial may still be queued when the completion task overtakes the
        // coalescer's turn. Output a guard rejected (refusal, prompt echo, language drift,
        // unexpected rewrite) is not insertable: that partial is not shown, and anything
        // already on screen is cleared. The error label stays.
        let unshownPartial = partialCoalescer.takePending()
        completedGeneration = generation
        discardHandle = nil

        // `.discarded` for the *live* request is unreachable from this panel — every discard
        // bumps the generation first, so such a notice is stale by construction and was
        // refused above. If one ever does arrive, the spinner is already down and Retry is
        // live; there is no result and no failure to report.
        if case .failure(.discarded) = result {
            stopPresentingWork()
            return
        }

        switch Self.normalized(result) {
        case .success(let text):
            resultText = text
            showingDiff = false
            setPlainResultText(text)
            updateDeltas(for: text)
            if kind.requiresModel {
                promoteModelAvailabilityIfNeeded()
            }
            if lastRouteMetadata?.placeholderIntegrityWarning == true {
                let warning = loc.s("ai.preview.placeholderWarning")
                applyPresentationState(.partialFailure(warning))
                autoExpandIfNeeded(for: text)
                postAnnouncement(warning, priority: .high)
            } else {
                applyPresentationState(.ready)
                autoExpandIfNeeded(for: text)
                postAnnouncement(loc.s("ai.preview.announce.completed", loc.s(kind.localizationKey)))
            }
        case .failure(let error):
            if error.invalidatesPartial {
                speechSession.stop()
                resultText = ""
                setPlainResultText("")
                showingDiff = false
                diffListView.update(hunks: [], loc: loc, resetScroll: true)
                splitDiffView.update(hunks: [], loc: loc, resetScroll: true)
            } else if let unshownPartial, partialGeneration == generation {
                showPartial(unshownPartial, isStreaming: false)
            }
            let message = AITransformFlow.localizedError(error, loc: loc)
            if resultText.isEmpty {
                applyPresentationState(.emptyFailure(message))
            } else {
                applyPresentationState(.partialFailure(message))
            }
            postAnnouncement(message, priority: .high)
        }
    }

    /// Single source of truth driving all content view visibility, button enablement,
    /// diff chrome, and key-view-loop focus handoff from `AIPreviewPresentationState`.
    private func applyPresentationState(
        _ state: AIPreviewPresentationState,
        resetDiffScroll: Bool = false
    ) {
        presentationState = state

        switch state {
        case .loading:
            showingDiff = false
            spinner.isHidden = false
            waitingLabel.isHidden = false
            if DevTypeAccessibility.reduceMotion {
                spinner.stopAnimation(nil)
            } else {
                spinner.startAnimation(nil)
            }
            streamingSpinner.stopAnimation(nil)
            streamingSpinner.isHidden = true
            streamingStack.isHidden = true
            scrollView.isHidden = true
            diffToolbar.isHidden = true
            diffListView.isHidden = true
            splitDiffView.isHidden = true
            errorLabel.isHidden = true
            errorLabel.stringValue = ""
            failureView.isHidden = true
            failureView.clear()
            wordsDeltaPill.isHidden = true
            charsDeltaPill.isHidden = true
            replaceButton.isEnabled = false
            replaceAndCopyButton.isEnabled = false
            copyButton.isEnabled = false
            retryButton.isEnabled = false
            diffButton.isEnabled = false
            diffButton.isHidden = false
            diffButton.title = loc.s("ai.preview.diff")

        case .streaming:
            showingDiff = false
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            waitingLabel.isHidden = true
            streamingStack.isHidden = false
            streamingSpinner.isHidden = false
            if DevTypeAccessibility.reduceMotion {
                streamingSpinner.stopAnimation(nil)
            } else {
                streamingSpinner.startAnimation(nil)
            }
            scrollView.isHidden = false
            diffToolbar.isHidden = true
            diffListView.isHidden = true
            splitDiffView.isHidden = true
            errorLabel.isHidden = true
            errorLabel.stringValue = ""
            failureView.isHidden = true
            failureView.clear()
            replaceButton.isEnabled = false
            replaceAndCopyButton.isEnabled = false
            copyButton.isEnabled = false
            retryButton.isEnabled = false
            diffButton.isEnabled = false
            diffButton.title = loc.s("ai.preview.diff")

        case .ready:
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            waitingLabel.isHidden = true
            streamingSpinner.stopAnimation(nil)
            streamingSpinner.isHidden = true
            streamingStack.isHidden = true
            errorLabel.isHidden = true
            errorLabel.stringValue = ""
            failureView.isHidden = true
            failureView.clear()
            applyResultContentLayout(resetDiffScroll: resetDiffScroll)
            let hasResult = !resultText.isEmpty
            replaceButton.isEnabled = hasResult
            replaceAndCopyButton.isEnabled = hasResult
            copyButton.isEnabled = hasResult
            retryButton.isEnabled = true
            diffButton.isEnabled = canShowDiff

        case .partialFailure(let message):
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            waitingLabel.isHidden = true
            streamingSpinner.stopAnimation(nil)
            streamingSpinner.isHidden = true
            streamingStack.isHidden = true
            failureView.isHidden = true
            failureView.clear()
            errorLabel.stringValue = message
            errorLabel.isHidden = false
            applyResultContentLayout(resetDiffScroll: resetDiffScroll)
            let hasResult = !resultText.isEmpty
            replaceButton.isEnabled = hasResult
            replaceAndCopyButton.isEnabled = hasResult
            copyButton.isEnabled = hasResult
            retryButton.isEnabled = true
            diffButton.isEnabled = canShowDiff

        case .emptyFailure(let message):
            showingDiff = false
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            waitingLabel.isHidden = true
            streamingSpinner.stopAnimation(nil)
            streamingSpinner.isHidden = true
            streamingStack.isHidden = true
            scrollView.isHidden = true
            diffToolbar.isHidden = true
            diffListView.isHidden = true
            splitDiffView.isHidden = true
            errorLabel.isHidden = true
            errorLabel.stringValue = ""
            failureView.update(message: message)
            failureView.isHidden = false
            wordsDeltaPill.isHidden = true
            charsDeltaPill.isHidden = true
            replaceButton.isEnabled = false
            replaceAndCopyButton.isEnabled = false
            copyButton.isEnabled = false
            diffButton.isEnabled = false
            retryButton.isEnabled = true
            diffButton.title = loc.s("ai.preview.diff")
        }

        applyLayoutModeChrome()
        updateSpeechBarVisibility()
        updateResultAccessibilityLabel()
        rebuildKeyViewLoop()
        recalculateCompactSizeIfNeeded()
    }

    private func applyResultContentLayout(resetDiffScroll: Bool) {
        if !canShowDiff {
            showingDiff = false
        }
        if showingDiff {
            speechSession.clearHighlight()
            diffButton.title = loc.s("ai.preview.result")
            diffModeControl.selectedSegment = diffMode.rawValue
            refreshDiffLegend()
            diffToolbar.isHidden = false
            scrollView.isHidden = true
            switch diffMode {
            case .unified:
                diffListView.isHidden = false
                splitDiffView.isHidden = true
            case .split:
                diffListView.isHidden = true
                splitDiffView.isHidden = false
            }
            renderActiveDiffContent(resetScroll: resetDiffScroll)
        } else {
            diffButton.title = loc.s("ai.preview.diff")
            diffToolbar.isHidden = true
            diffListView.isHidden = true
            splitDiffView.isHidden = true
            scrollView.isHidden = resultText.isEmpty
            setPlainResultText(resultText)
        }
    }

    /// The presentation of "a request is running", taken down. Retry becomes available in
    /// success and in failure alike — it is the one control that is always correct once a
    /// generation has ended, which is why the tests read it as the finished signal.
    private func stopPresentingWork() {
        discardHandle = nil
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        streamingSpinner.stopAnimation(nil)
        streamingSpinner.isHidden = true
        streamingStack.isHidden = true
        waitingLabel.isHidden = true
        retryButton.isEnabled = true
    }

    /// A blank answer is a failed generation, not a result.
    ///
    /// `AITransformFlow.runDirect` already refuses to inject one, and `generateRaw` rejects
    /// it for every model transform — but the preview calls `AILocalTransform` itself, ahead
    /// of that check, so a whitespace-only selection reached the panel as a `.success` with
    /// Replace enabled and offered to overwrite the selection with nothing.
    private static func normalized(
        _ result: Result<String, AITransformError>
    ) -> Result<String, AITransformError> {
        guard case .success(let text) = result else { return result }
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return result }
        return .failure(.decodingFailure)
    }

    private func updateDeltas(for text: String) {
        let wordDelta = AIPreviewDelta.words(in: text) - inputWordCount
        let charDelta = text.count - inputCharCount

        wordsDeltaPill.isHidden = false
        wordsDeltaPill.update(
            text: AIPreviewDelta.label(wordDelta, key: "ai.preview.delta.words", loc: loc),
            tint: wordDelta >= 0 ? DevTypeTheme.statusBlue : DevTypeTheme.statusOrange
        )

        charsDeltaPill.isHidden = false
        charsDeltaPill.update(
            text: AIPreviewDelta.label(charDelta, key: "ai.preview.delta.chars", loc: loc),
            tint: DevTypeTheme.textTertiary
        )
    }

    func handleKeyboardSubmit(event: NSEvent) -> Bool {
        guard replaceButton.isEnabled else { return false }
        let flags = ModalSheetKeyboardPolicy.normalizedModifiers(event.modifierFlags)
        TextInjectionPipeline.shared.noteAcceptChord(
            DeliveryChord(keyCode: event.keyCode, modifierFlags: flags)
        )
        self.replaceTapped()
        return true
    }

    func handleKeyboardCancel() {
        cancelTapped()
    }

    func handleWillActivateControl(_ control: NSControl, event: NSEvent) {
        if control === replaceButton || control === replaceAndCopyButton {
            TextInjectionPipeline.shared.noteAcceptChord(
                DeliveryChord(
                    keyCode: event.keyCode,
                    modifierFlags: ModalSheetKeyboardPolicy.normalizedModifiers(event.modifierFlags)
                )
            )
        }
    }

    func handleKeyboardShortcut(_ shortcut: ModalSheetShortcut, event: NSEvent) -> Bool {
        switch shortcut {
        case .retry:
            guard retryButton.isEnabled else { return false }
            retryTapped()
            return true
        case .copyAll:
            guard !hasActiveTextSelection, copyButton.isEnabled else { return false }
            copyTapped()
            return true
        case .replaceAndCopy:
            guard replaceAndCopyButton.isEnabled else { return false }
            let flags = ModalSheetKeyboardPolicy.normalizedModifiers(event.modifierFlags)
            TextInjectionPipeline.shared.noteAcceptChord(
                DeliveryChord(keyCode: event.keyCode, modifierFlags: flags)
            )
            self.replaceAndCopyTapped()
            return true
        case .toggleDiff:
            guard canShowDiff else { return false }
            diffTapped()
            return true
        case .toggleDiffMode:
            guard canShowDiff else { return false }
            toggleDiffModeFromShortcut()
            return true
        default:
            return false
        }
    }

    private func syncTonePopupAvailability() {
        tonePopup.isEnabled = kind.requiresModel
    }

    @objc private func kindChanged() {
        guard let raw = kindPopup.selectedItem?.representedObject as? String,
              let next = AITransformKind.named(raw),
              next != kind else { return }
        kind = next
        syncTonePopupAvailability()
        beginTransform()
    }

    @objc private func toneChanged() {
        guard kind.requiresModel else { return }
        switch tonePopup.indexOfSelectedItem {
        case 1: toneInstruction = "Maintain a formal, authoritative, and professional tone."
        case 2: toneInstruction = "Maintain a friendly, conversational, and casual tone."
        case 3: toneInstruction = "Be highly concise, punchy, and to the point."
        default: toneInstruction = nil
        }
        beginTransform()
    }

    @objc private func replaceTapped() {
        guard !resultText.isEmpty else { return }
        speechSession.stop()
        onReplace(resultText, sourceApp)
    }

    @objc private func replaceAndCopyTapped() {
        guard !resultText.isEmpty else { return }
        speechSession.stop()
        let didWrite = clipboardWriter(resultText)
        onReplace(resultText, sourceApp)
        if !didWrite {
            ToastPanel.show(
                loc.s("clipboard.write.failed"),
                symbol: "xmark.circle.fill",
                tone: .error,
                preempt: true
            )
        }
    }

    @objc private func copyTapped() {
        guard !resultText.isEmpty else { return }
        if clipboardWriter(resultText) {
            let message = loc.s("ai.preview.copied")
            ToastPanel.show(message, symbol: "doc.on.doc.fill")
            onAnnouncement?(message, .medium)
        } else {
            ToastPanel.show(
                loc.s("clipboard.write.failed"),
                symbol: "xmark.circle.fill",
                tone: .error,
                preempt: true
            )
        }
    }

    @objc private func retryTapped() {
        beginTransform()
    }

    @objc private func toggleLayoutModeTapped() {
        setLayoutMode(layoutMode == .compact ? .expanded : .compact, userInitiated: true)
    }

    func preferredFittingHeight() -> CGFloat {
        switch layoutMode {
        case .expanded:
            return AIPreviewPanel.panelSize.height
        case .compact:
            let snapshot = ThemeEngine.currentSnapshot
            let scale = max(0.85, snapshot.textScale)
            let lineEstimate = max(1, Int(ceil(Double(max(resultText.count, input.count)) / 48.0)))
            let textViewportHeight = max(
                snapshot.scaled(64),
                CGFloat(min(lineEstimate, 4)) * snapshot.scaled(22)
            )
            // Fixed chrome: top badge (16 + 32) + content gaps (14 + 8)
            // + footer (10 + hairline + 12 + secondaryActions + 8 + primaryActions + 16).
            let fixedChromeHeight = 48 + 14 + 8 + 10 + snapshot.borderWidth + 12
                + snapshot.controlHeight + 8 + snapshot.controlHeight + 16
            let optionalChromeHeight = compactOptionalChromeHeight(for: snapshot)
            let estimatedHeight = ceil(fixedChromeHeight + textViewportHeight + optionalChromeHeight)
            let scaledMinHeight = ceil(AIPreviewPanel.compactFittingPolicy.minHeight * scale)
            let scaledMaxHeight = ceil(AIPreviewPanel.compactFittingPolicy.maxHeight * scale)
            return min(max(estimatedHeight, scaledMinHeight), scaledMaxHeight)
        }
    }

    private func compactOptionalChromeHeight(for snapshot: ThemeSnapshot) -> CGFloat {
        guard isViewLoaded else { return 0 }
        var extra: CGFloat = 0
        if !diffToolbar.isHidden {
            extra += Self.measuredFittingHeight(of: diffToolbar, fallback: snapshot.scaled(28)) + 4
        }
        if !speechControlBar.isHidden {
            extra += Self.measuredFittingHeight(of: speechControlBar, fallback: snapshot.scaled(32)) + 8
        }
        if !errorLabel.isHidden, !errorLabel.stringValue.isEmpty {
            extra += Self.measuredFittingHeight(of: errorLabel, fallback: snapshot.scaled(18))
        }
        return extra
    }

    private static func measuredFittingHeight(of view: NSView, fallback: CGFloat) -> CGFloat {
        let height = view.fittingSize.height
        if height.isFinite, height > 0 {
            return ceil(height)
        }
        return fallback
    }

    private func recalculateCompactSizeIfNeeded() {
        guard layoutMode == .compact, isViewLoaded else { return }
        MainActor.assumeIsolated {
            sizeLock?.recalculateSize()
        }
    }

    /// Switches between compact caret-anchored mode and full `660x460` mode in place without
    /// restarting generation, interrupting streaming, or clearing `AIUndoStore` state.
    func setLayoutMode(_ nextMode: AIPreviewPanel.LayoutMode, userInitiated: Bool) {
        if userInitiated {
            userPinnedLayoutMode = true
        }
        guard nextMode != layoutMode else { return }
        layoutMode = nextMode
        applyLayoutModeChrome()
        MainActor.assumeIsolated {
            sizeLock?.updateFittingPolicy(AIPreviewPanel.fittingPolicy(for: nextMode))
        }
        updateErrorLabelPreferredMaxLayoutWidth(for: ThemeEngine.currentSnapshot)
        rebuildKeyViewLoop()
        postAnnouncement(loc.s(
            nextMode == .expanded ? "ai.preview.announce.expanded" : "ai.preview.announce.compact"
        ))
    }

    private func autoExpandIfNeeded(for text: String) {
        guard layoutMode == .compact, !userPinnedLayoutMode else { return }
        if AIPreviewPanel.defaultLayoutMode(for: text) == .expanded {
            setLayoutMode(.expanded, userInitiated: false)
        } else {
            recalculateCompactSizeIfNeeded()
        }
    }

    private func applyLayoutModeChrome() {
        guard isViewLoaded else { return }
        let isCompact = layoutMode == .compact
        subtitleLabel.isHidden = isCompact
        popupsStack.isHidden = isCompact
        if isCompact {
            headerTextTrailingToPopupsConstraint?.isActive = false
            headerTextTrailingToRootConstraint?.isActive = true
        } else {
            headerTextTrailingToRootConstraint?.isActive = false
            headerTextTrailingToPopupsConstraint?.isActive = true
        }
        replaceAndCopyButton.isHidden = isCompact
        copyButton.isHidden = isCompact
        // Retry is the way out of a failed generation, so compact mode never hides it then.
        switch presentationState {
        case .partialFailure, .emptyFailure: retryButton.isHidden = false
        case .loading, .streaming, .ready: retryButton.isHidden = isCompact
        }
        let toggleTitle = loc.s(isCompact ? "ai.preview.expand" : "ai.preview.compact")
        expandButton.title = toggleTitle
        expandButton.setAccessibilityLabel(toggleTitle)
    }

    @objc private func diffTapped() {
        guard canShowDiff else { return }
        let resultPaneHadFocus = isResultPane(view.window?.firstResponder)
        showingDiff.toggle()
        applyPresentationState(presentationState, resetDiffScroll: true)
        recalculateCompactSizeIfNeeded()
        restoreResultPaneFocus(hadFocus: resultPaneHadFocus)
        if showingDiff {
            postAnnouncement(loc.s("ai.preview.announce.showingDiff"))
        } else {
            postAnnouncement(loc.s("ai.preview.announce.showingResult"))
        }
    }

    private func toggleDiffModeFromShortcut() {
        guard canShowDiff else { return }
        let resultPaneHadFocus = isResultPane(view.window?.firstResponder)
        diffMode = diffMode == .unified ? .split : .unified
        showingDiff = true
        applyPresentationState(presentationState, resetDiffScroll: true)
        recalculateCompactSizeIfNeeded()
        restoreResultPaneFocus(hadFocus: resultPaneHadFocus)
        announceDiffMode()
    }

    @objc private func diffModeChanged(_ sender: NSSegmentedControl) {
        let nextMode: DiffMode = sender.selectedSegment == DiffMode.split.rawValue ? .split : .unified
        guard nextMode != diffMode else { return }
        diffMode = nextMode
        if showingDiff {
            let resultPaneHadFocus = isResultPane(view.window?.firstResponder)
            applyPresentationState(presentationState, resetDiffScroll: true)
            restoreResultPaneFocus(hadFocus: resultPaneHadFocus)
            announceDiffMode()
        }
    }

    private func postAnnouncement(_ message: String, priority: NSAccessibilityPriorityLevel = .medium) {
        accessibilityCoordinator.announceImmediate(
            message,
            priority: priority,
            deduplicate: false
        )
    }

    @objc private func cancelTapped() {
        speechSession.stop()
        onCancel()
    }

    private func configureScrollView(_ sv: NSScrollView, documentView: NSTextView) {
        sv.translatesAutoresizingMaskIntoConstraints = false
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.borderType = .noBorder
        sv.drawsBackground = false
        sv.documentView = documentView
    }

    private func configureReadOnlyTextView(
        _ tv: NSTextView,
        initialWidth: CGFloat,
        accessibilityLabel: String
    ) {
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.dtBindFont(style: .body)
        tv.textColor = DevTypeTheme.textPrimary
        tv.typingAttributes = AIPreviewWordDiff.baseAttributes()
        tv.textContainerInset = NSSize(width: 4, height: 4)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.containerSize = NSSize(
            width: initialWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        tv.textContainer?.widthTracksTextView = true
        tv.setAccessibilityLabel(accessibilityLabel)
    }

    private func setPlainResultText(_ text: String) {
        let attributes = AIPreviewWordDiff.baseAttributes()
        textView.typingAttributes = attributes
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    private func refreshDiffLegend() {
        removedLegendLabel.attributedStringValue = AIPreviewWordDiff.legendAttributed(
            loc.s("ai.preview.diff.removed"),
            isInsertion: false
        )
        addedLegendLabel.attributedStringValue = AIPreviewWordDiff.legendAttributed(
            loc.s("ai.preview.diff.added"),
            isInsertion: true
        )
    }

    private func refreshDiffPresentationIfNeeded() {
        refreshDiffLegend()
        guard showingDiff, !resultText.isEmpty else { return }
        renderActiveDiffContent(resetScroll: false)
    }

    private func renderActiveDiffContent(resetScroll: Bool) {
        let hunks = AIPreviewWordDiff.hunks(from: input, to: resultText)
        switch diffMode {
        case .unified:
            diffListView.update(
                hunks: hunks,
                loc: loc,
                resetScroll: resetScroll
            )
        case .split:
            splitDiffView.update(
                hunks: hunks,
                loc: loc,
                resetScroll: resetScroll
            )
        }
    }

    /// Whether ⌘C should copy a selection rather than the whole result. Only the plain result
    /// text view supports partial substring selection; in both Unified and Split hunk-table modes
    /// ⌘C copies the full transformed result.
    private var hasActiveTextSelection: Bool {
        guard !showingDiff else { return false }
        let responder = view.window?.firstResponder
        return responder === textView && textView.selectedRange().length > 0
    }

    private func isResultPane(_ responder: NSResponder?) -> Bool {
        responder === textView
            || responder === diffListView.tableView
            || responder === splitDiffView.tableView
    }

    /// When a mode switch hides the pane that held focus, AppKit hands focus to the next
    /// key view (often a toolbar button). Return it to the pane now on screen so a keyboard
    /// user reading the result stays in the result.
    private func restoreResultPaneFocus(hadFocus: Bool) {
        guard hadFocus, let window = view.window else { return }
        if let current = window.firstResponder as? NSView,
           isResultPane(current), !current.isHiddenOrHasHiddenAncestor {
            return
        }
        let visiblePane = preferredResultFocusView
        guard !visiblePane.isHiddenOrHasHiddenAncestor else { return }
        window.makeFirstResponder(visiblePane)
    }

    /// Keeps accessibility labels aligned across the plain result text view, unified hunk list,
    /// and split hunk table.
    private func updateResultAccessibilityLabel() {
        textView.setAccessibilityLabel(loc.s("ai.preview.result"))
        diffListView.tableView.setAccessibilityLabel(loc.s("ai.preview.diff.accessibilityLabel"))
        splitDiffView.tableView.setAccessibilityLabel(loc.s("ai.preview.diff.splitAccessibilityLabel"))
    }

    private func updateErrorLabelPreferredMaxLayoutWidth(for snapshot: ThemeSnapshot) {
        let baseWidth = AIPreviewPanel.fittingPolicy(for: layoutMode).baseWidth
        let scaledWidth = snapshot.scaled(baseWidth)
        let targetWidth: CGFloat
        if let visible = WindowContentSizeLock.visibleFrameOverride
            ?? (isViewLoaded ? (view.window?.screen ?? NSScreen.main)?.visibleFrame : NSScreen.main?.visibleFrame) {
            let maxWidth = max(baseWidth, visible.width - 32)
            targetWidth = min(scaledWidth, maxWidth)
        } else {
            targetWidth = scaledWidth
        }
        errorLabel.preferredMaxLayoutWidth = max(200, targetWidth - 36)
    }

    private func announceDiffMode() {
        switch diffMode {
        case .unified:
            postAnnouncement(loc.s("ai.preview.diff.announced.unified"))
        case .split:
            postAnnouncement(loc.s("ai.preview.diff.announced.split"))
        }
    }
}

// MARK: - Centered empty-failure view

/// Dedicated centered recovery view shown in `AIPreviewPanel` when a transform fails
/// with no partial output (`.emptyFailure`).
final class AIPreviewFailureView: NSView {
    private let card = ThemedSurfaceView(
        background: { DevTypeTheme.cardBackground },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 12,
        observesDisplayOptions: true
    )
    private let iconBadge = IconBadgeView(
        symbol: "exclamationmark.triangle.fill",
        tint: DevTypeTheme.statusOrange,
        size: 36,
        pointSize: 16
    )
    private let messageLabel = DevTypeTheme.makeLabel(
        "",
        style: .callout,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setup() {
        identifier = NSUserInterfaceItemIdentifier("ai.preview.failureView")
        card.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.alignment = .center
        messageLabel.maximumNumberOfLines = 4
        messageLabel.preferredMaxLayoutWidth = AIPreviewPanel.panelSize.width - 120
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.isHidden = true

        let stack = NSStackView(views: [iconBadge, messageLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(stack)
        addSubview(card)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            card.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 12),
            card.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -12),

            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24)
        ])
    }

    func update(message: String) {
        messageLabel.stringValue = message
        messageLabel.isHidden = false
    }

    func clear() {
        messageLabel.stringValue = ""
        messageLabel.isHidden = true
    }
}

// MARK: - Structured change-hunk diff list

/// Keyboard- and VoiceOver-navigable change-hunk list backing Unified Diff mode in `AIPreviewPanel`.
final class AIPreviewDiffListView: NSView, NSTableViewDataSource, NSTableViewDelegate, ThemeReactive {
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("aiPreviewDiffHunkCell")

    let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private(set) var hunks: [AIPreviewWordDiff.Hunk] = []
    private var loc: LocalizationManager
    private var isReloading = false

    var onHunkSelected: ((AIPreviewWordDiff.Hunk) -> Void)?

    var selectedHunkIndex: Int {
        tableView.selectedRow
    }

    init(loc: LocalizationManager = .shared) {
        self.loc = loc
        super.init(frame: .zero)
        setup()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setup() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.headerView = nil
        tableView.usesAutomaticRowHeights = true
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diffHunk"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.setAccessibilityLabel(loc.s("ai.preview.diff.accessibilityLabel"))

        scrollView.documentView = tableView
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func update(
        hunks: [AIPreviewWordDiff.Hunk],
        loc: LocalizationManager,
        resetScroll: Bool
    ) {
        self.hunks = hunks
        self.loc = loc
        tableView.setAccessibilityLabel(loc.s("ai.preview.diff.accessibilityLabel"))

        let previousRow = tableView.selectedRow
        isReloading = true
        defer { isReloading = false }

        tableView.reloadData()
        if hunks.isEmpty {
            tableView.deselectAll(nil)
            return
        }

        let targetRow: Int
        if resetScroll || !hunks.indices.contains(previousRow) {
            targetRow = 0
        } else {
            targetRow = previousRow
        }
        tableView.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
        if resetScroll {
            tableView.scrollRowToVisible(targetRow)
        }
    }

    @discardableResult
    func moveSelection(delta: Int) -> Bool {
        guard !hunks.isEmpty else { return false }
        let current = tableView.selectedRow >= 0 ? tableView.selectedRow : 0
        let next = min(max(0, current + delta), hunks.count - 1)
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
        return true
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard !hunks.isEmpty else { return }
        let selected = tableView.selectedRow
        isReloading = true
        defer { isReloading = false }
        tableView.reloadData()
        if hunks.indices.contains(selected) {
            tableView.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        hunks.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard hunks.indices.contains(row) else { return nil }
        let cell: AIPreviewDiffHunkCellView
        if let reused = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? AIPreviewDiffHunkCellView {
            cell = reused
        } else {
            cell = AIPreviewDiffHunkCellView()
            cell.identifier = Self.cellIdentifier
        }
        cell.configure(hunk: hunks[row], loc: loc)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        RoundedSelectionRowView.dequeue(from: tableView, owner: self)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        let row = tableView.selectedRow
        guard hunks.indices.contains(row) else { return }
        onHunkSelected?(hunks[row])
    }
}

private final class AIPreviewDiffHunkCellView: NSTableCellView {
    private let card = ThemedSurfaceView(
        background: { DevTypeTheme.cardBackground },
        border: { NSColor.separatorColor },
        borderWidth: 1,
        cornerRadius: 8
    )
    private let badgeLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .semibold,
        color: DevTypeTheme.textTertiary
    )
    private let summaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        color: DevTypeTheme.textPrimary
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        card.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.lineBreakMode = .byTruncatingTail
        badgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.lineBreakMode = .byWordWrapping
        summaryLabel.maximumNumberOfLines = 0
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        card.addSubview(badgeLabel)
        card.addSubview(summaryLabel)
        addSubview(card)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),

            badgeLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 7),
            badgeLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            badgeLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10),

            summaryLabel.topAnchor.constraint(equalTo: badgeLabel.bottomAnchor, constant: 4),
            summaryLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            summaryLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            summaryLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)
        ])
    }

    func configure(hunk: AIPreviewWordDiff.Hunk, loc: LocalizationManager) {
        badgeLabel.stringValue = loc.s("ai.preview.diff.hunk.badge", hunk.index, hunk.totalCount)
        summaryLabel.attributedStringValue = AIPreviewWordDiff.attributedSummary(for: hunk)

        dtHideSubviewsFromAccessibility()
        dtApplyAccessibility(
            role: .row,
            label: AIPreviewWordDiff.accessibilityDescription(for: hunk, loc: loc)
        )
    }
}

/// Two-column keyboard- and VoiceOver-navigable change-hunk table backing Side by Side Diff mode
/// in `AIPreviewPanel`. Each row pairs original and transformed hunk segments without scroll drift.
final class AIPreviewSplitDiffTableView: NSView, NSTableViewDataSource, NSTableViewDelegate, ThemeReactive {
    static let originalColumnIdentifier = NSUserInterfaceItemIdentifier("splitOriginal")
    static let transformedColumnIdentifier = NSUserInterfaceItemIdentifier("splitTransformed")
    private static let originalCellIdentifier = NSUserInterfaceItemIdentifier("aiPreviewSplitOriginalCell")
    private static let transformedCellIdentifier = NSUserInterfaceItemIdentifier("aiPreviewSplitTransformedCell")

    let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let originalHeader: NSTextField
    private let transformedHeader: NSTextField
    private let originalColumn = NSTableColumn(identifier: AIPreviewSplitDiffTableView.originalColumnIdentifier)
    private let transformedColumn = NSTableColumn(identifier: AIPreviewSplitDiffTableView.transformedColumnIdentifier)
    private(set) var hunks: [AIPreviewWordDiff.Hunk] = []
    private var loc: LocalizationManager
    private var isReloading = false

    var onHunkSelected: ((AIPreviewWordDiff.Hunk) -> Void)?

    var selectedHunkIndex: Int {
        tableView.selectedRow
    }

    init(loc: LocalizationManager = .shared) {
        self.loc = loc
        self.originalHeader = DevTypeTheme.makeLabel(
            loc.s("ai.preview.diff.original"),
            style: .caption2,
            weight: .semibold,
            color: DevTypeTheme.textTertiary
        )
        self.transformedHeader = DevTypeTheme.makeLabel(
            loc.s("ai.preview.diff.transformed"),
            style: .caption2,
            weight: .semibold,
            color: DevTypeTheme.textTertiary
        )
        super.init(frame: .zero)
        setup()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setup() {
        originalHeader.translatesAutoresizingMaskIntoConstraints = false
        originalHeader.lineBreakMode = .byTruncatingTail
        originalHeader.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        transformedHeader.translatesAutoresizingMaskIntoConstraints = false
        transformedHeader.lineBreakMode = .byTruncatingTail
        transformedHeader.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerDivider = DevTypeTheme.makeHairline(axis: .vertical)
        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(originalHeader)
        headerRow.addSubview(headerDivider)
        headerRow.addSubview(transformedHeader)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.headerView = nil
        tableView.usesAutomaticRowHeights = true
        tableView.intercellSpacing = NSSize(width: 8, height: 4)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self

        originalColumn.title = loc.s("ai.preview.diff.original")
        originalColumn.resizingMask = .autoresizingMask
        transformedColumn.title = loc.s("ai.preview.diff.transformed")
        transformedColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(originalColumn)
        tableView.addTableColumn(transformedColumn)
        tableView.setAccessibilityLabel(loc.s("ai.preview.diff.splitAccessibilityLabel"))

        scrollView.documentView = tableView
        addSubview(headerRow)
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: topAnchor),
            headerRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRow.trailingAnchor.constraint(equalTo: trailingAnchor),

            originalHeader.topAnchor.constraint(equalTo: headerRow.topAnchor),
            originalHeader.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor),
            originalHeader.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor, constant: 4),
            originalHeader.trailingAnchor.constraint(lessThanOrEqualTo: headerDivider.leadingAnchor, constant: -8),

            headerDivider.centerXAnchor.constraint(equalTo: headerRow.centerXAnchor),
            headerDivider.topAnchor.constraint(equalTo: headerRow.topAnchor),
            headerDivider.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor),

            transformedHeader.topAnchor.constraint(equalTo: headerRow.topAnchor),
            transformedHeader.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor),
            transformedHeader.leadingAnchor.constraint(equalTo: headerDivider.trailingAnchor, constant: 8),
            transformedHeader.trailingAnchor.constraint(lessThanOrEqualTo: headerRow.trailingAnchor, constant: -4),

            scrollView.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func update(
        hunks: [AIPreviewWordDiff.Hunk],
        loc: LocalizationManager,
        resetScroll: Bool
    ) {
        self.hunks = hunks
        self.loc = loc
        originalHeader.stringValue = loc.s("ai.preview.diff.original")
        transformedHeader.stringValue = loc.s("ai.preview.diff.transformed")
        originalColumn.title = loc.s("ai.preview.diff.original")
        transformedColumn.title = loc.s("ai.preview.diff.transformed")
        tableView.setAccessibilityLabel(loc.s("ai.preview.diff.splitAccessibilityLabel"))

        let previousRow = tableView.selectedRow
        isReloading = true
        defer { isReloading = false }

        tableView.reloadData()
        if hunks.isEmpty {
            tableView.deselectAll(nil)
            return
        }

        let targetRow: Int
        if resetScroll || !hunks.indices.contains(previousRow) {
            targetRow = 0
        } else {
            targetRow = previousRow
        }
        tableView.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
        if resetScroll {
            tableView.scrollRowToVisible(targetRow)
        }
    }

    @discardableResult
    func moveSelection(delta: Int) -> Bool {
        guard !hunks.isEmpty else { return false }
        let current = tableView.selectedRow >= 0 ? tableView.selectedRow : 0
        let next = min(max(0, current + delta), hunks.count - 1)
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
        return true
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard !hunks.isEmpty else { return }
        let selected = tableView.selectedRow
        isReloading = true
        defer { isReloading = false }
        tableView.reloadData()
        if hunks.indices.contains(selected) {
            tableView.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        hunks.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard hunks.indices.contains(row) else { return nil }
        let isOriginal = tableColumn?.identifier == Self.originalColumnIdentifier
        let identifier = isOriginal ? Self.originalCellIdentifier : Self.transformedCellIdentifier
        let cell: AIPreviewSplitDiffCellView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? AIPreviewSplitDiffCellView {
            cell = reused
        } else {
            cell = AIPreviewSplitDiffCellView()
            cell.identifier = identifier
        }
        cell.configure(hunk: hunks[row], isOriginal: isOriginal, loc: loc)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = RoundedSelectionRowView.dequeue(from: tableView, owner: self)
        if hunks.indices.contains(row) {
            rowView.dtApplyAccessibility(
                role: .row,
                label: AIPreviewWordDiff.accessibilityDescription(for: hunks[row], loc: loc)
            )
        }
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        let row = tableView.selectedRow
        guard hunks.indices.contains(row) else { return }
        onHunkSelected?(hunks[row])
    }
}

private final class AIPreviewSplitDiffCellView: NSTableCellView {
    private let card = ThemedSurfaceView(
        background: { DevTypeTheme.cardBackground },
        border: { NSColor.separatorColor },
        borderWidth: 1,
        cornerRadius: 8
    )
    private let badgeLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .semibold,
        color: DevTypeTheme.textTertiary
    )
    private let segmentLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        color: DevTypeTheme.textPrimary
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        card.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.lineBreakMode = .byTruncatingTail
        badgeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        segmentLabel.translatesAutoresizingMaskIntoConstraints = false
        segmentLabel.lineBreakMode = .byWordWrapping
        segmentLabel.maximumNumberOfLines = 0
        segmentLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        card.addSubview(badgeLabel)
        card.addSubview(segmentLabel)
        addSubview(card)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),

            badgeLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 7),
            badgeLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            badgeLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10),

            segmentLabel.topAnchor.constraint(equalTo: badgeLabel.bottomAnchor, constant: 4),
            segmentLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            segmentLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            segmentLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)
        ])
    }

    func configure(hunk: AIPreviewWordDiff.Hunk, isOriginal: Bool, loc: LocalizationManager) {
        let columnTitle = loc.s(isOriginal ? "ai.preview.diff.original" : "ai.preview.diff.transformed")
        badgeLabel.stringValue = isOriginal
            ? loc.s("ai.preview.diff.hunk.badge", hunk.index, hunk.totalCount)
            : columnTitle
        let attributed = isOriginal
            ? AIPreviewWordDiff.attributedOriginalSegment(for: hunk)
            : AIPreviewWordDiff.attributedTransformedSegment(for: hunk)
        segmentLabel.attributedStringValue = attributed

        dtHideSubviewsFromAccessibility()
        dtApplyAccessibility(
            role: .cell,
            label: "\(columnTitle): \(attributed.string)"
        )
    }
}

extension AIPreviewController: ThemeReactive {
    func applyTheme(_ snapshot: ThemeSnapshot) {
        updateErrorLabelPreferredMaxLayoutWidth(for: snapshot)
        refreshDiffPresentationIfNeeded()
        if !showingDiff {
            setPlainResultText(resultText)
        }
        if !spinner.isHidden {
            if snapshot.reduceMotion {
                spinner.stopAnimation(nil)
            } else {
                spinner.startAnimation(nil)
            }
        }
        if !streamingSpinner.isHidden {
            if snapshot.reduceMotion {
                streamingSpinner.stopAnimation(nil)
            } else {
                streamingSpinner.startAnimation(nil)
            }
        }
    }
}
