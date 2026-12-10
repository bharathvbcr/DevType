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

        // The model being unavailable does not make every action unavailable. Open the
        // panel with the ones that run locally and let it say why the list is short —
        // Apple Intelligence needs macOS 26 and DevType supports macOS 14, so refusing
        // outright turns most users away from transforms that would have worked.
        //
        // Refuse only when nothing at all would be offered; an empty picker is worse than
        // the alert it replaced.
        let modelUnavailable: AIModelAvailability.Reason?
        switch AITextTransformSupport.availability {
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

        // Before the selection read, and long before the model: `AIActionPanel` captures whatever
        // is frontmost now as the source app, and `SourceAppDelivery` refuses to deliver into our
        // own process. Invoked with a DevType window in front, every one of those steps runs — the
        // read, the picker, the generation — and the finished result is then thrown away at the
        // delivery guard. Asking the delivery's own entry gate up front turns a transform the user
        // watched happen and lost into an instant, accurate refusal.
        //
        // `.noSourceSelection` already says the right thing ("DevType is in front, so there is no
        // selected text behind it to read — switch to your text") in every shipped language.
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
        hotkeyReadGeneration &+= 1
        let generation = hotkeyReadGeneration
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
                    onInject: onInject
                )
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
            onInject: onInject
        )
    }

    /// Stand-in for `AITextTransformer.transform` on the direct path. Production passes `nil`.
    typealias AIDirectTransformRunner = (
        _ kind: AITransformKind,
        _ input: String,
        _ customInstructions: String?,
        _ after: AITransformDiscardHandle?,
        _ completionQueue: DispatchQueue,
        _ completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle

    private final class ActiveDirectSession {
        let generation: UInt64
        let suspension: EventTapEngine.MatchingSuspension
        let sourceApp: NSRunningApplication?
        let loc: LocalizationManager
        var discardHandle: AITransformDiscardHandle?

        init(
            generation: UInt64,
            suspension: EventTapEngine.MatchingSuspension,
            sourceApp: NSRunningApplication?,
            loc: LocalizationManager
        ) {
            self.generation = generation
            self.suspension = suspension
            self.sourceApp = sourceApp
            self.loc = loc
        }
    }

    /// Main-thread state for an in-flight direct-mode model transform.
    private static var directGeneration: UInt64 = 0
    private static var activeDirectSession: ActiveDirectSession?
    /// Handle discarded by a previous direct run so the next run waits for its unwind.
    private static var supersededDirectHandle: AITransformDiscardHandle?

    /// Shared transform entry: resolves output mode, then direct-inject or preview panel.
    ///
    /// `replacing` travels with the result rather than being looked up at delivery: delivery
    /// reactivates the source app, which resigns DevType, which clears `AIUndoStore`.
    static func run(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        customInstructions: String?,
        forcePreview: Bool,
        restoreOnCancel: String? = nil,
        replacing: SelectionReplacement?,
        loc: LocalizationManager = .shared,
        onInject: @escaping Inject,
        directRunner: AIDirectTransformRunner? = nil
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
                onReplace: { text, app in onInject(text, app, replacing) }
            )
        case .direct:
            runDirect(
                input: input,
                kind: kind,
                sourceApp: sourceApp,
                customInstructions: customInstructions,
                loc: loc,
                onInject: { text, app in onInject(text, app, replacing) },
                directRunner: directRunner
            )
        }
    }

    /// Cancels an active direct-mode model transform, releases matching suspension,
    /// dismisses the floating progress pill, and reactivates the source app.
    static func cancelActiveDirectTransform(announce: Bool = true) {
        guard let session = activeDirectSession else { return }
        activeDirectSession = nil
        directGeneration &+= 1
        AITransformHUDPanel.dismiss()
        if let handle = session.discardHandle {
            supersededDirectHandle = handle
            handle.discard()
        }
        session.suspension.release()
        if announce {
            DevTypeAccessibility.announce(session.loc.s("ai.hud.cancelled"))
        }
        session.sourceApp?.activate()
    }

    private static func runDirect(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        customInstructions: String?,
        loc: LocalizationManager,
        onInject: @escaping (String, NSRunningApplication?) -> Void,
        directRunner: AIDirectTransformRunner?
    ) {
        // Local kinds work on every OS DevType supports, so they are answered before the
        // availability branch below — which would otherwise refuse them on any Mac without
        // Apple Intelligence, for a transform that never wanted it.
        if let local = AILocalTransform.run(kind: kind, input: input) {
            let suspension = EventTapEngine.shared.suspendMatching(reason: "AITransformFlow")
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
                AIUndoStore.stash(input)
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

        let resolvedRunner: AIDirectTransformRunner?
        if let directRunner {
            resolvedRunner = directRunner
        } else {
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                resolvedRunner = { kind, input, customInstructions, after, queue, completion in
                    AITextTransformer.shared.transform(
                        kind: kind,
                        input: input,
                        customInstructions: customInstructions,
                        after: after,
                        completionQueue: queue,
                        completion: completion
                    )
                }
            } else {
                resolvedRunner = nil
            }
            #else
            resolvedRunner = nil
            #endif
        }

        guard let runner = resolvedRunner else {
            softAlert(
                title: loc.s("ai.alert.unavailable.title"),
                message: localizedAvailability(.unsupportedOS, loc: loc),
                loc: loc
            )
            return
        }

        if activeDirectSession != nil {
            cancelActiveDirectTransform(announce: false)
        }

        // Held for the lifetime of the transform. Cancelled runs release it immediately;
        // completed runs release it once via the generation gate below.
        let suspension = EventTapEngine.shared.suspendMatching(reason: "AITransformFlow")
        directGeneration &+= 1
        let generation = directGeneration
        let session = ActiveDirectSession(
            generation: generation,
            suspension: suspension,
            sourceApp: sourceApp,
            loc: loc
        )
        activeDirectSession = session

        let previousHandle = supersededDirectHandle
        supersededDirectHandle = nil

        AITransformHUDPanel.show(
            actionName: loc.s(kind.localizationKey),
            loc: loc
        ) {
            cancelActiveDirectTransform()
        }

        let handle = runner(kind, input, customInstructions, previousHandle, .main) { result in
            guard activeDirectSession?.generation == generation else { return }
            activeDirectSession = nil
            AITransformHUDPanel.dismiss()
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
                AIUndoStore.stash(input)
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
        if activeDirectSession?.generation == generation {
            session.discardHandle = handle
        }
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

    private static func softAlert(title: String, message: String, loc: LocalizationManager) {
        DevTypeAlert.present(
            title: title,
            message: message,
            style: .informational,
            buttons: [loc.s("common.ok")],
            handler: nil
        )
    }
}
