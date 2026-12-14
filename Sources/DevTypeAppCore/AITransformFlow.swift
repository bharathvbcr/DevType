import AppKit
import ExpanderEngine

/// Shared entry points for the AI hotkey palette and the typed-path engine handoff.
///
/// Keeps model work off the expansion pipeline: panels own focus, then inject via
/// `erasePlan: .empty` + `secureClipboardPaste: true` (same shape as inline search).
enum AITransformFlow {
    /// Hands a finished result to delivery. `replacing` is the selection the result must
    /// overwrite, or `nil` for an insert at the caret (the typed path, whose selection the
    /// trigger's own keystrokes already replaced).
    typealias Inject = (_ text: String, _ sourceApp: NSRunningApplication?, _ replacing: SelectionReplacement?) -> Void

    /// Hotkey path: gate on prefs / OS / selection, then show the action picker.
    static func presentFromHotkey(
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        onInject: @escaping Inject
    ) {
        guard AIPreferences.isEnabled else {
            softAlert(
                title: loc.s("ai.alert.disabled.title"),
                message: loc.s("ai.alert.disabled.message"),
                loc: loc
            )
            return
        }

        // Resolve live availability asynchronously (so macOS 14+ local LLM endpoints are
        // probed cleanly) right alongside the selection read. Refuse only when nothing at
        // all would be offered.
        hotkeyReadGeneration &+= 1
        let generation = hotkeyReadGeneration
        if SourceAppDelivery.entryUnavailability(sourceApp: NSWorkspace.shared.frontmostApplication)
            == .ownProcess {
            softAlert(
                title: SelectionReader.Failure.noSourceSelection.title(loc: loc),
                message: SelectionReader.Failure.noSourceSelection.message(loc: loc),
                loc: loc
            )
            return
        }

        // Typed outcome, not `Result?`: the reason decides the message. "Select text first" is
        // actively misleading when the real cause is a revoked AX grant or Secure Input.
        //
        // Clipboard fallback on: this is the one explicit-gesture path where a brokered ⌘C as a
        // last resort is right — the captured text is shown in the action panel before anything
        // is written back, so a bad capture is visible and cancellable.
        //
        // The read runs off main and can take its whole budget. Blocking main used to serialize
        // presses for free; now only the latest press may act on its result, so a second press
        // during the read cannot stack a second picker (or a stale alert) behind the first.
        SelectionReader.readSelectionForExplicitAIAction { outcome in
            guard generation == hotkeyReadGeneration else { return }
            let selection: SelectionReader.Result
            switch outcome {
            case .selection(let resolved):
                selection = resolved
            case .failure(let failure):
                softAlert(
                    title: failure.title(loc: loc),
                    message: failure.message(loc: loc),
                    loc: loc
                )
                return
            }

            let presentPicker: @MainActor (AIModelAvailability) -> Void = { availability in
                guard generation == hotkeyReadGeneration else { return }
                let modelUnavailable: AIModelAvailability.Reason?
                switch availability {
                case .available:
                    modelUnavailable = nil
                case .unavailable(let reason):
                    guard !AITransformKind.palette(modelAvailable: false).isEmpty else {
                        softAlert(
                            title: loc.s("ai.alert.unavailable.title"),
                            message: localizedAvailability(reason, loc: loc),
                            loc: loc
                        )
                        return
                    }
                    modelUnavailable = reason
                }

                AIActionPanel.present(
                    input: selection.text,
                    source: selection.source,
                    loc: loc,
                    modelUnavailable: modelUnavailable
                ) { picked, sourceApp in
                    // `picked.customInstructions` is the whole contract of a `.custom` pick — the
                    // kind's own prompt is a wrapper with no direction in it. Dropping it here (this
                    // argument was hard-coded `nil`) ran the model on nothing.
                    run(
                        input: selection.text,
                        kind: picked.kind,
                        sourceApp: sourceApp,
                        customInstructions: picked.customInstructions,
                        forcePreview: picked.requiresPreview,
                        replacing: selection.replacement,
                        loc: loc,
                        checklistStore: checklistStore,
                        onInject: onInject
                    )
                }
            }

            let syncAvailability = AITextTransformSupport.availability
            if case .available = syncAvailability {
                MainActor.assumeIsolated {
                    presentPicker(.available)
                }
                return
            }
            Task { @MainActor in
                let liveAvailability = await AITransformRouter.shared.availability()
                presentPicker(liveAvailability)
            }
        }
    }

    /// The hotkey press whose selection read may still act. Main-thread only.
    private static var hotkeyReadGeneration: UInt64 = 0

    /// Typed / engine path: always preview in phase 1 (no headless direct-replace).
    /// `restoreOnCancel` is the erased trigger text — re-injected via `erasePlan: .empty` if
    /// the user dismisses the preview so they are not left with neither trigger nor result.
    static func presentFromEngine(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        customInstructions: String? = nil,
        restoreOnCancel: String? = nil,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        onInject: @escaping Inject
    ) {
        // `replacing: nil` on purpose: typing the trigger already replaced the selection, and the
        // erase removed the trigger, so the result is an insert at the caret — there is no
        // selection left for it to overwrite.
        run(
            input: input,
            kind: kind,
            sourceApp: sourceApp,
            customInstructions: customInstructions,
            forcePreview: true,
            restoreOnCancel: restoreOnCancel,
            replacing: nil,
            loc: loc,
            checklistStore: checklistStore,
            onInject: onInject
        )
    }

    /// Home AI sandbox path: opens `AIActionPanel` directly on `input` without the
    /// `SourceAppDelivery.entryUnavailability == .ownProcess` guard or external selection read,
    /// always previews the transform, and writes the confirmed result back via `onComplete`.
    static func presentFromSandbox(
        input: String,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        aboveWindow: NSWindow? = nil,
        onComplete: @escaping (String) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        guard AIPreferences.isEnabled else {
            softAlert(
                title: loc.s("ai.alert.disabled.title"),
                message: loc.s("ai.alert.disabled.message"),
                loc: loc
            )
            onCancel?()
            return
        }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onCancel?()
            return
        }

        let presentPicker: @MainActor (AIModelAvailability) -> Void = { availability in
            let modelUnavailable: AIModelAvailability.Reason?
            switch availability {
            case .available:
                modelUnavailable = nil
            case .unavailable(let reason):
                guard !AITransformKind.palette(modelAvailable: false).isEmpty else {
                    softAlert(
                        title: loc.s("ai.alert.unavailable.title"),
                        message: localizedAvailability(reason, loc: loc),
                        loc: loc
                    )
                    onCancel?()
                    return
                }
                modelUnavailable = reason
            }

            AIActionPanel.present(
                input: input,
                source: .live,
                loc: loc,
                modelUnavailable: modelUnavailable,
                aboveWindow: aboveWindow,
                onPick: { picked, _ in
                    run(
                        input: input,
                        kind: picked.kind,
                        sourceApp: nil,
                        customInstructions: picked.customInstructions,
                        forcePreview: true,
                        replacing: nil,
                        loc: loc,
                        checklistStore: checklistStore,
                        aboveWindow: aboveWindow,
                        onCancel: onCancel,
                        onInject: { text, _, _ in
                            onComplete(text)
                        }
                    )
                },
                onCancel: onCancel
            )
        }

        let syncAvailability = AITextTransformSupport.availability
        if case .available = syncAvailability {
            MainActor.assumeIsolated {
                presentPicker(.available)
            }
            return
        }
        Task { @MainActor in
            let liveAvailability = await AITransformRouter.shared.availability()
            presentPicker(liveAvailability)
        }
    }

    /// Shared transform entry: resolves output mode, then direct-inject or preview panel.
    ///
    /// `replacing` travels with the result rather than being looked up at delivery: the
    /// capture-time selection metadata belongs to this specific transform rather than to
    /// `AIUndoStore`'s single-slot undo buffer (which is scoped to the source app and TTL).
    static func run(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        customInstructions: String?,
        forcePreview: Bool,
        restoreOnCancel: String? = nil,
        replacing: SelectionReplacement?,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        aboveWindow: NSWindow? = nil,
        onCancel: (() -> Void)? = nil,
        onInject: @escaping Inject
    ) {
        let mode: AIOutputMode = forcePreview
            ? .preview
            : AIPreferences.outputMode(for: kind)

        switch mode {
        case .preview:
            AIPreviewPanel.present(
                input: input,
                kind: kind,
                sourceApp: sourceApp,
                customInstructions: customInstructions,
                restoreOnCancel: restoreOnCancel,
                loc: loc,
                aboveWindow: aboveWindow,
                onReplace: { text, app in
                    checklistStore.markAITransformCompleted()
                    onInject(text, app, replacing)
                },
                onCancel: onCancel
            )
        case .direct:
            runDirect(
                input: input,
                kind: kind,
                sourceApp: sourceApp,
                customInstructions: customInstructions,
                loc: loc,
                onInject: { text, app in
                    checklistStore.markAITransformCompleted()
                    onInject(text, app, replacing)
                }
            )
        }
    }

    private static func runDirect(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        customInstructions: String?,
        loc: LocalizationManager,
        onInject: @escaping (String, NSRunningApplication?) -> Void
    ) {
        // Held for the lifetime of the transform. The completion below is guaranteed to run
        // exactly once (`AITransformOnceCompletion`, including on discard), and even if that
        // guarantee were ever broken, dropping the last reference to this token releases it.
        let suspension = EventTapEngine.shared.suspendMatching(reason: "AITransformFlow")

        // Local kinds work on every OS DevType supports, so they are answered before the
        // availability branch below — which would otherwise refuse them on any Mac without
        // Apple Intelligence, for a transform that never wanted it.
        if let local = AILocalTransform.run(kind: kind, input: input) {
            suspension.release()
            switch local {
            case .success(let text):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    softAlert(
                        title: loc.s("ai.alert.failed.title"),
                        message: localizedError(.decodingFailure, loc: loc),
                        loc: loc
                    )
                    sourceApp?.activate()
                    return
                }
                AIUndoStore.stash(input, sourcePID: sourceApp?.processIdentifier)
                onInject(text, sourceApp)
            case .failure(let error):
                if case .discarded = error { return }
                softAlert(
                    title: loc.s("ai.alert.failed.title"),
                    message: localizedError(error, loc: loc),
                    loc: loc
                )
                sourceApp?.activate()
            }
            return
        }

        runDirectAsync(
            input: input,
            kind: kind,
            sourceApp: sourceApp,
            suspension: suspension,
            loc: loc,
            operationCenter: .shared,
            startTransform: { completion in
                AITransformRouter.shared.transform(
                    kind: kind,
                    input: input,
                    customInstructions: customInstructions,
                    completionQueue: .main,
                    completion: completion
                )
            },
            onInject: onInject
        )
    }

    /// Coordinates an asynchronous direct-mode AI transform through `AsyncOperationCenter`,
    /// binding Cancel to `AITransformDiscardHandle.discard()` and releasing `suspension`.
    static func runDirectAsync(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        suspension: EventTapEngine.MatchingSuspension,
        loc: LocalizationManager = .shared,
        operationCenter: AsyncOperationCenter = .shared,
        startTransform: (@escaping @Sendable (Result<String, AITransformError>) -> Void) -> AITransformDiscardHandle,
        onInject: @escaping (String, NSRunningApplication?) -> Void
    ) {
        final class DiscardBox: @unchecked Sendable {
            private let lock = NSLock()
            private var handle: AITransformDiscardHandle?
            private var cancelledBeforeAttach = false

            func attach(_ handle: AITransformDiscardHandle) {
                let shouldDiscard: Bool = {
                    lock.lock()
                    defer { lock.unlock() }
                    self.handle = handle
                    return cancelledBeforeAttach
                }()
                if shouldDiscard {
                    handle.discard()
                }
            }

            func discard() {
                let current: AITransformDiscardHandle? = {
                    lock.lock()
                    defer { lock.unlock() }
                    cancelledBeforeAttach = true
                    return handle
                }()
                current?.discard()
            }
        }

        let discardBox = DiscardBox()
        let title = loc.s("activity.op.ai.running", loc.s(kind.localizationKey))
        let opID: UUID? = MainActor.assumeIsolated {
            operationCenter.begin(
                kind: .aiTransform,
                title: title,
                detail: nil,
                progress: .indeterminate,
                showsInFloatingHUD: true,
                blocksPreferencesLocalization: false,
                singleFlight: false,
                onCancel: {
                    discardBox.discard()
                    suspension.release()
                }
            )
        }

        let handle = startTransform { result in
            if let opID {
                Task { @MainActor in
                    operationCenter.finish(id: opID)
                }
            }
            suspension.release()
            switch result {
            case .success(let text):
                // Never let a blank result erase the selection on the direct path.
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    softAlert(
                        title: loc.s("ai.alert.failed.title"),
                        message: localizedError(.decodingFailure, loc: loc),
                        loc: loc
                    )
                    sourceApp?.activate()
                    return
                }
                AIUndoStore.stash(input, sourcePID: sourceApp?.processIdentifier)
                onInject(text, sourceApp)
            case .failure(let error):
                if case .discarded = error { return }
                softAlert(
                    title: loc.s("ai.alert.failed.title"),
                    message: localizedError(error, loc: loc),
                    loc: loc
                )
                sourceApp?.activate()
            }
        }
        discardBox.attach(handle)
    }

    /// `AITransformError.localizationKey` owns which string each case shows; this only supplies
    /// the format arguments. It used to restate the whole mapping, so a new case had to be
    /// added in two places that nothing kept in step.
    static func localizedError(_ error: AITransformError, loc: LocalizationManager) -> String {
        switch error {
        case .inputTooLarge(let estimated, let context):
            return loc.s(error.localizationKey, estimated, context)
        case .unknown(let message):
            let detail = message.isEmpty ? "—" : message
            return loc.s(error.localizationKey, detail)
        default:
            return loc.s(error.localizationKey)
        }
    }

    static func localizedAvailability(
        _ reason: AIModelAvailability.Reason,
        loc: LocalizationManager
    ) -> String {
        loc.s(reason.localizationKey)
    }

    private static func softAlert(title: String, message: String, loc _: LocalizationManager) {
        ToastPanel.show(
            title,
            detail: message,
            symbol: "exclamationmark.triangle.fill",
            tone: .error,
            preempt: true
        )
    }
}
