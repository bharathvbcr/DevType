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

    /// Builds bounded writing context metadata from an optional on-demand caret context and the
    /// frontmost browser URL, failing closed on browser URL when the frontmost app is muted or
    /// macOS Secure Input is active.
    static func currentWritingContext(
        caretContext: SelectionReader.CaretContext? = nil,
        frontmostContext: EventTapEngine.FrontmostContext = EventTapEngine.shared.frontmostContext,
        isSecureInputActive: Bool = AXContextChecker.isSecureEventInputEnabledLive()
    ) -> AIWritingContext? {
        let allowedBrowserURL: String? = (frontmostContext.isMuted || isSecureInputActive)
            ? nil
            : frontmostContext.browserURL
        let context = AIWritingContext(
            caretContext: caretContext,
            browserURL: allowedBrowserURL
        )
        return context.isEmpty ? nil : context
    }

    /// Resolves `AppIntentContext` synchronously when no browser URL IPC lookup is needed
    /// (nil app, explicit `AppRuleStore` or legacy voice override, non-browser app, or warm
    /// `BrowserURLBridge` cache hit). Returns `nil` only when a supported browser has a cold
    /// URL cache and needs a bounded off-main lookup.
    static func resolveIntentContextSyncIfPossible(
        for sourceApp: NSRunningApplication?,
        browserURLBridge: BrowserURLBridge = .shared,
        appRuleStore: AppRuleStore = .shared,
        legacyToneOverrides: [String: String] = VoicePreferences.perAppToneOverrides
    ) -> AppIntentContext? {
        guard let sourceApp else { return .neutral }
        let normalizedBundleID = sourceApp.bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !normalizedBundleID.isEmpty else { return .neutral }

        if appRuleStore.aiIntentProfile(for: normalizedBundleID) != nil
            || legacyToneOverrides[normalizedBundleID] != nil
            || !browserURLBridge.canResolveURL(for: normalizedBundleID) {
            return AppIntentClassifier.classify(
                bundleID: normalizedBundleID,
                browserURL: nil,
                appRuleStore: appRuleStore,
                legacyToneOverrides: legacyToneOverrides
            )
        }

        if let cachedURL = browserURLBridge.cachedURL(forProcessID: sourceApp.processIdentifier) {
            return AppIntentClassifier.classify(
                bundleID: normalizedBundleID,
                browserURL: cachedURL,
                appRuleStore: appRuleStore,
                legacyToneOverrides: legacyToneOverrides
            )
        }
        return nil
    }

    /// Resolves `AppIntentContext` for `sourceApp`, running a bounded off-main
    /// `BrowserURLBridge` lookup only when a supported browser has a cold URL cache.
    static func resolveIntentContext(
        for sourceApp: NSRunningApplication?,
        browserURLBridge: BrowserURLBridge = .shared,
        appRuleStore: AppRuleStore = .shared,
        legacyToneOverrides: [String: String] = VoicePreferences.perAppToneOverrides
    ) async -> AppIntentContext {
        if let sync = resolveIntentContextSyncIfPossible(
            for: sourceApp,
            browserURLBridge: browserURLBridge,
            appRuleStore: appRuleStore,
            legacyToneOverrides: legacyToneOverrides
        ) {
            return sync
        }
        guard let sourceApp, let bundleID = sourceApp.bundleIdentifier else {
            return .neutral
        }
        let cacheKey = BrowserURLCacheKey(
            processID: sourceApp.processIdentifier,
            windowTitle: ""
        )
        let resolvedURL: String? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let url = browserURLBridge.resolveBlocking(
                    key: cacheKey,
                    bundleID: bundleID,
                    timeout: BrowserURLBridge.defaultQueryTimeout
                )
                continuation.resume(returning: url.resolvedURL)
            }
        }
        return AppIntentClassifier.classify(
            bundleID: bundleID,
            browserURL: resolvedURL,
            appRuleStore: appRuleStore,
            legacyToneOverrides: legacyToneOverrides
        )
    }

    private static func withIntentContext(
        for sourceApp: NSRunningApplication?,
        provided: AppIntentContext?,
        then body: @escaping (AppIntentContext) -> Void
    ) {
        if let provided {
            body(provided)
            return
        }
        if let sync = resolveIntentContextSyncIfPossible(for: sourceApp) {
            body(sync)
            return
        }
        Task { @MainActor in
            let resolved = await resolveIntentContext(for: sourceApp)
            body(resolved)
        }
    }

    /// Outcome of binding a selection's owning PID to a live `NSRunningApplication`.
    enum ResolvedTargetApp {
        case app(NSRunningApplication?)
        case missingProcess
    }

    /// Resolves the delivery target app from an explicit `selectionPID` when present.
    ///
    /// When `selectionPID` is non-nil, this never falls back to `fallbackApp` if the owning
    /// process is gone or terminated — doing so would redirect delivery to whatever app took
    /// focus during async selection or availability waits.
    static func resolveDeliveryTarget(
        selectionPID: pid_t?,
        fallbackApp: NSRunningApplication?,
        resolveRunningApp: (pid_t) -> NSRunningApplication? = { NSRunningApplication(processIdentifier: $0) }
    ) -> ResolvedTargetApp {
        guard let selectionPID else {
            return .app(fallbackApp)
        }
        guard selectionPID > 0, let app = resolveRunningApp(selectionPID), !app.isTerminated else {
            return .missingProcess
        }
        return .app(app)
    }

    /// Hotkey path: gate on prefs / OS / selection, then show the action picker.
    static func presentFromHotkey(
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        isOwnProcess: @escaping (NSRunningApplication?) -> Bool = {
            SourceAppDelivery.entryUnavailability(sourceApp: $0) == .ownProcess
        },
        readLiveSelection: ((@escaping (SelectionReader.Outcome) -> Void) -> Void)? = nil,
        nestedSnippetLookup: @escaping () -> (String) -> String? = { defaultNestedSnippetLookup() },
        modelAvailability: @escaping () -> AIModelAvailability = { AITextTransformSupport.availability },
        probeModelAvailability: @escaping @Sendable () async -> AIModelAvailability = {
            await AITransformRouter.shared.refreshedAvailability(
                interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
            )
        },
        resolveRunningApp: @escaping (pid_t) -> NSRunningApplication? = {
            NSRunningApplication(processIdentifier: $0)
        },
        onSnippetUsed: ((UUID) -> Void)? = nil,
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
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        if isOwnProcess(frontmostApp) {
            softAlert(
                title: SelectionReader.Failure.noSourceSelection.title(loc: loc),
                message: SelectionReader.Failure.noSourceSelection.message(loc: loc),
                loc: loc
            )
            return
        }

        let presentWithContext: (
            _ inputText: String,
            _ source: SelectionReader.Source,
            _ replacing: SelectionReplacement?,
            _ writingContext: AIWritingContext?,
            _ targetApp: NSRunningApplication?,
            _ sourceBundleID: String?
        ) -> Void = { inputText, source, replacing, writingContext, targetApp, sourceBundleID in
            let presentPicker: @MainActor (AIModelAvailability, AppIntentContext) -> Void = { availability, intentContext in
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
                    input: inputText,
                    source: source,
                    sourceApp: targetApp,
                    sourceAppBundleID: sourceBundleID,
                    loc: loc,
                    modelUnavailable: modelUnavailable,
                    intentContext: intentContext
                ) { picked, sourceApp in
                    let deliveryApp = targetApp ?? sourceApp
                    // `picked.customInstructions` is the whole contract of a `.custom` pick — the
                    // kind's own prompt is a wrapper with no direction in it. Dropping it here (this
                    // argument was hard-coded `nil`) ran the model on nothing.
                    resolvePromptAndRun(
                        input: inputText,
                        picked: picked,
                        sourceApp: deliveryApp,
                        sourceAppBundleID: sourceBundleID ?? deliveryApp?.bundleIdentifier,
                        forcePreview: picked.requiresPreview,
                        replacing: replacing,
                        writingContext: writingContext,
                        modelAvailable: modelUnavailable == nil,
                        intentContext: intentContext,
                        nestedSnippetLookup: nestedSnippetLookup(),
                        loc: loc,
                        checklistStore: checklistStore,
                        onSnippetUsed: onSnippetUsed,
                        onInject: onInject
                    )
                }
            }

            let syncAvailability = modelAvailability()
            let syncIntent = resolveIntentContextSyncIfPossible(for: targetApp)
            if case .available = syncAvailability, let syncIntent {
                MainActor.assumeIsolated {
                    presentPicker(.available, syncIntent)
                }
                return
            }
            Task { @MainActor in
                let liveAvailability: AIModelAvailability
                if case .available = syncAvailability {
                    liveAvailability = .available
                } else {
                    liveAvailability = await probeModelAvailability()
                }
                let intentContext: AppIntentContext
                if let syncIntent {
                    intentContext = syncIntent
                } else {
                    intentContext = await resolveIntentContext(for: targetApp)
                }
                presentPicker(liveAvailability, intentContext)
            }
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
        let handleOutcome: (SelectionReader.Outcome) -> Void = { outcome in
            guard generation == hotkeyReadGeneration else { return }
            switch outcome {
            case .selection(let resolved):
                let targetApp: NSRunningApplication?
                switch resolveDeliveryTarget(
                    selectionPID: resolved.sourcePID,
                    fallbackApp: frontmostApp,
                    resolveRunningApp: resolveRunningApp
                ) {
                case .app(let app):
                    if isOwnProcess(app) {
                        softAlert(
                            title: SelectionReader.Failure.noSourceSelection.title(loc: loc),
                            message: SelectionReader.Failure.noSourceSelection.message(loc: loc),
                            loc: loc
                        )
                        return
                    }
                    targetApp = app
                case .missingProcess:
                    softAlert(
                        title: loc.s("ai.alert.failed.title"),
                        message: SelectionReader.SourceUnavailability.sourceTerminated.reason,
                        loc: loc
                    )
                    return
                }
                presentWithContext(
                    resolved.text,
                    resolved.source,
                    resolved.replacement,
                    currentWritingContext(caretContext: nil),
                    targetApp,
                    resolved.bundleID ?? targetApp?.bundleIdentifier
                )
            case .failure(.emptySelection):
                // Collapsed caret with no highlighted selection: attempt an on-demand bounded
                // caret-context read off the main thread. Never overwrites a selection
                // (`replacing: nil`).
                SelectionReader.readCaretContext { caretContext in
                    guard generation == hotkeyReadGeneration else { return }
                    guard let caretContext, !caretContext.isEmpty else {
                        softAlert(
                            title: SelectionReader.Failure.emptySelection.title(loc: loc),
                            message: SelectionReader.Failure.emptySelection.message(loc: loc),
                            loc: loc
                        )
                        return
                    }
                    presentWithContext(
                        caretContext.combinedContextText,
                        .live,
                        nil,
                        currentWritingContext(caretContext: caretContext),
                        frontmostApp,
                        caretContext.bundleID ?? frontmostApp?.bundleIdentifier
                    )
                }
            case .failure(let failure):
                softAlert(
                    title: failure.title(loc: loc),
                    message: failure.message(loc: loc),
                    loc: loc
                )
            }
        }
        if let readLiveSelection {
            readLiveSelection(handleOutcome)
        } else {
            SelectionReader.readSelectionForExplicitAIAction { outcome in
                handleOutcome(outcome)
            }
        }
    }

    /// Direct global AI hotkey path: bypasses `AIActionPanel` to run a specific built-in
    /// transform or saved AI command snippet directly over the active selection.
    ///
    /// Enforces `AIPreferences.isEnabled`, model availability (for model-requiring kinds, with
    /// an async fallback probe when the local availability cache is cold),
    /// `SourceAppDelivery.entryUnavailability`, generation-serialized selection reading,
    /// safe prompt macro expansion, and `AIPromptLeakGuard` via `onInject`.
    static func presentFromDirectHotkey(
        selection picked: AIActionSelection,
        modelAvailable: Bool? = nil,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        isOwnProcess: @escaping (NSRunningApplication?) -> Bool = {
            SourceAppDelivery.entryUnavailability(sourceApp: $0) == .ownProcess
        },
        readLiveSelection: @escaping (@escaping (SelectionReader.Outcome) -> Void) -> Void = {
            SelectionReader.readSelectionForExplicitAIAction(completion: $0)
        },
        nestedSnippetLookup: @escaping () -> (String) -> String? = { defaultNestedSnippetLookup() },
        modelAvailability: () -> AIModelAvailability = { AITextTransformSupport.availability },
        probeModelAvailability: @escaping @Sendable () async -> AIModelAvailability = {
            await AITransformRouter.shared.refreshedAvailability(
                interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
            )
        },
        resolveRunningApp: @escaping (pid_t) -> NSRunningApplication? = {
            NSRunningApplication(processIdentifier: $0)
        },
        onSnippetUsed: ((UUID) -> Void)? = nil,
        runStep: PromptRunStep? = nil,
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

        let frontmostApp = NSWorkspace.shared.frontmostApplication
        if isOwnProcess(frontmostApp) {
            softAlert(
                title: SelectionReader.Failure.noSourceSelection.title(loc: loc),
                message: SelectionReader.Failure.noSourceSelection.message(loc: loc),
                loc: loc
            )
            return
        }

        hotkeyReadGeneration &+= 1
        let generation = hotkeyReadGeneration

        let continueWithAvailability: (AIModelAvailability) -> Void = { availability in
            guard generation == hotkeyReadGeneration else { return }
            if picked.kind.requiresModel {
                switch availability {
                case .available:
                    break
                case .unavailable(let reason):
                    softAlert(
                        title: loc.s("ai.alert.unavailable.title"),
                        message: localizedAvailability(reason, loc: loc),
                        loc: loc
                    )
                    return
                }
            }

            readLiveSelection { outcome in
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

                let targetApp: NSRunningApplication?
                switch resolveDeliveryTarget(
                    selectionPID: selection.sourcePID,
                    fallbackApp: frontmostApp,
                    resolveRunningApp: resolveRunningApp
                ) {
                case .app(let app):
                    if isOwnProcess(app) {
                        softAlert(
                            title: SelectionReader.Failure.noSourceSelection.title(loc: loc),
                            message: SelectionReader.Failure.noSourceSelection.message(loc: loc),
                            loc: loc
                        )
                        return
                    }
                    targetApp = app
                case .missingProcess:
                    softAlert(
                        title: loc.s("ai.alert.failed.title"),
                        message: SelectionReader.SourceUnavailability.sourceTerminated.reason,
                        loc: loc
                    )
                    return
                }

                withIntentContext(for: targetApp, provided: nil) { intentContext in
                    guard generation == hotkeyReadGeneration else { return }
                    resolvePromptAndRun(
                        input: selection.text,
                        picked: picked,
                        sourceApp: targetApp,
                        sourceAppBundleID: selection.bundleID ?? targetApp?.bundleIdentifier,
                        forcePreview: picked.requiresPreview,
                        replacing: selection.replacement,
                        writingContext: currentWritingContext(caretContext: nil),
                        modelAvailable: modelAvailable ?? (availability == .available),
                        intentContext: intentContext,
                        nestedSnippetLookup: nestedSnippetLookup(),
                        loc: loc,
                        checklistStore: checklistStore,
                        onSnippetUsed: onSnippetUsed,
                        runStep: runStep,
                        onInject: onInject
                    )
                }
            }
        }

        let syncAvailability = modelAvailability()
        if !picked.kind.requiresModel || syncAvailability == .available {
            continueWithAvailability(syncAvailability)
            return
        }

        Task { @MainActor in
            let liveAvailability = await probeModelAvailability()
            continueWithAvailability(liveAvailability)
        }
    }

    /// Test seam for `resolvePromptAndRun`: receives the instructions that would reach the
    /// model (after template expansion) and the delivery closure that would receive its result.
    typealias PromptRunStep = (_ customInstructions: String?, _ onInject: @escaping Inject) -> Void

    /// Shared execution coordinator for palette picks, saved AI commands, and direct global
    /// AI hotkeys: expands safe DevType macros and fill-in fields in saved custom prompt
    /// templates before invoking `AITransformFlow.run`.
    ///
    /// Only a saved snippet (`picked.snippetID != nil`) is a DevType template. Free-form text
    /// typed into `AIActionPanel`'s custom field or the Home sandbox is the user's literal
    /// instruction: expanding `%clipboard` there would silently send clipboard contents to
    /// the model, and `{{snippet:…}}` / date tokens would rewrite what the user typed.
    ///
    /// `onSnippetUsed` fires only when a result is handed to delivery, so a cancelled fill-in,
    /// a cancelled preview or a failed model run does not count as a use.
    static func resolvePromptAndRun(
        input: String,
        picked: AIActionSelection,
        sourceApp: NSRunningApplication?,
        sourceAppBundleID: String? = nil,
        forcePreview: Bool,
        restoreOnCancel: String? = nil,
        replacing: SelectionReplacement?,
        writingContext: AIWritingContext? = nil,
        modelAvailable: Bool? = nil,
        intentContext: AppIntentContext? = nil,
        nestedSnippetLookup: @escaping (String) -> String?,
        clipboardText: @autoclosure () -> String? = GuardedClipboardReader.readString(),
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        onSnippetUsed: ((UUID) -> Void)? = nil,
        runStep: PromptRunStep? = nil,
        aboveWindow: NSWindow? = nil,
        deliveryContext: AIDeliveryContext? = nil,
        onCancel: (() -> Void)? = nil,
        onInject: @escaping Inject
    ) {
        let resolvedBundleID = sourceAppBundleID ?? sourceApp?.bundleIdentifier
        let shouldForcePreview = forcePreview || picked.requiresPreview
        let deliver: Inject = { text, app, replacement in
            if let snippetID = picked.snippetID {
                onSnippetUsed?(snippetID)
            }
            onInject(text, app, replacement)
        }
        func execute(customInstructions instructions: String?) {
            if let runStep {
                runStep(instructions, deliver)
                return
            }
            run(
                input: input,
                kind: picked.kind,
                sourceApp: sourceApp,
                sourceAppBundleID: resolvedBundleID,
                customInstructions: instructions,
                intentContext: intentContext,
                forcePreview: shouldForcePreview,
                restoreOnCancel: restoreOnCancel,
                replacing: replacing,
                writingContext: writingContext,
                modelAvailable: modelAvailable,
                loc: loc,
                checklistStore: checklistStore,
                aboveWindow: aboveWindow,
                deliveryContext: deliveryContext,
                onCancel: onCancel,
                onInject: deliver
            )
        }
        let refuse: (String) -> Void = { message in
            softAlert(title: loc.s("ai.alert.failed.title"), message: message, loc: loc)
            sourceApp?.activate()
            onCancel?()
        }

        guard let rawInstructions = picked.customInstructions else {
            if picked.kind == .custom {
                refuse(loc.s("ai.error.missingInstructions"))
                return
            }
            execute(customInstructions: picked.customInstructions)
            return
        }

        // Not a saved template: forward exactly what the user typed.
        guard picked.snippetID != nil else {
            execute(customInstructions: picked.customInstructions)
            return
        }

        // Read once: the fill-in preview and the final render must see the same clipboard.
        let clipboard = clipboardText()
        switch AIPromptTemplateRenderer.prepare(
            template: rawInstructions,
            lookup: nestedSnippetLookup,
            clipboardText: clipboard
        ) {
        case .ready(let expandedInstructions):
            execute(customInstructions: expandedInstructions)
        case .empty:
            refuse(loc.s("ai.error.missingInstructions"))
        case .failed(let failure):
            refuse(failure.message)
        case .needsFillIn(let fields, let renderContext):
            let fillTitle = picked.snippetTitle ?? loc.s(picked.kind.localizationKey)
            let preview: ([Int: String]) -> FillInPreview = { values in
                AIPromptTemplateRenderer.preview(
                    template: rawInstructions,
                    fillValues: values,
                    lookup: nestedSnippetLookup,
                    clipboardText: clipboard,
                    context: renderContext
                )
            }
            FillInPanel.present(
                title: fillTitle,
                fields: fields,
                loc: loc,
                aboveWindow: aboveWindow,
                preview: preview
            ) { values in
                guard let values else {
                    sourceApp?.activate()
                    onCancel?()
                    return
                }
                switch AIPromptTemplateRenderer.resolve(
                    template: rawInstructions,
                    fillValues: values,
                    lookup: nestedSnippetLookup,
                    clipboardText: clipboard,
                    context: renderContext
                ) {
                case .ready(let expandedInstructions):
                    execute(customInstructions: expandedInstructions)
                case .empty:
                    refuse(loc.s("ai.error.missingInstructions"))
                case .failed(let failure):
                    refuse(failure.message)
                }
            }
        }
    }

    private static func defaultNestedSnippetLookup() -> (String) -> String? {
        let snippets = SnippetStore.shared.loadGroups().flatMap(\.snippets)
        return NestedSnippetResolver(
            snippets: snippets,
            frontmostBundleID: { AppDelegate.nestedSnippetFrontmostBundleID() }
        ).lookup
    }

    /// The hotkey press whose selection read may still act. Main-thread only.
    private static var hotkeyReadGeneration: UInt64 = 0

    /// The snippet AI launch whose focus wait / selection read may still act. Main-thread only.
    private static var snippetReadGeneration: UInt64 = 0

    /// Structured resolution of a snippet's `aiTransform` configuration.
    enum SnippetTransformResolution: Equatable {
        case notAITransform
        case ready(AIActionSelection)
        case unknownKind(String)
        case missingCustomInstructions
    }

    /// How a snippet-triggered AI transform obtains the text to operate on.
    enum SnippetSelectionSource {
        /// Captured at Command Palette open time before the panel took focus.
        case captured(SelectionReader.Outcome)
        /// Read live off the main thread (e.g. menu-bar Recent Snippets).
        case readLive
    }

    /// Resolves whether a snippet should execute through the AI transform pipeline.
    ///
    /// Matches `EventTapEngine+Expansion`: reads `snippet.replacementText` as
    /// `customInstructions` only when `kind == .custom`, so legacy built-in AI snippets
    /// carrying instructional `replacementText` never pass it to the model or paste it.
    static func resolveSnippet(_ snippet: SnippetModel) -> SnippetTransformResolution {
        let raw = snippet.aiTransform.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return .notAITransform }
        guard let kind = AITransformKind.named(raw) else {
            return .unknownKind(raw)
        }
        if kind == .custom {
            guard let instructions = AIActionSelection.normalized(snippet.replacementText) else {
                return .missingCustomInstructions
            }
            return .ready(AIActionSelection(kind: .custom, customInstructions: instructions))
        }
        return .ready(AIActionSelection(kind: kind))
    }

    /// Shared snippet execution coordinator for Command Palette and Recent Snippets.
    ///
    /// Enforces `AIPreferences.isEnabled`, `kind.requiresModel` availability, selection
    /// capture/read off the main thread, and delivers through `onInject` (which enforces
    /// `AIPromptLeakGuard` in `AppDelegate.injectAIReplacement`). Never holds
    /// `EventTapEngine` expansion state during model inference.
    static func presentFromSnippet(
        _ snippet: SnippetModel,
        sourceApp: NSRunningApplication?,
        selectionSource: SnippetSelectionSource,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        isOwnProcess: @escaping (NSRunningApplication?) -> Bool = {
            SourceAppDelivery.entryUnavailability(sourceApp: $0) == .ownProcess
        },
        readLiveSelection: @escaping (@escaping (SelectionReader.Outcome) -> Void) -> Void = {
            SelectionReader.readSelectionForExplicitAIAction(completion: $0)
        },
        nestedSnippetLookup: @escaping () -> (String) -> String? = { defaultNestedSnippetLookup() },
        modelAvailability: () -> AIModelAvailability = { AITextTransformSupport.availability },
        probeModelAvailability: @escaping @Sendable () async -> AIModelAvailability = {
            await AITransformRouter.shared.refreshedAvailability(
                interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
            )
        },
        resolveRunningApp: @escaping (pid_t) -> NSRunningApplication? = {
            NSRunningApplication(processIdentifier: $0)
        },
        frontmostPID: @escaping () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        runStep: PromptRunStep? = nil,
        onInject: @escaping Inject
    ) {
        let picked: AIActionSelection
        switch resolveSnippet(snippet) {
        case .notAITransform:
            return
        case .unknownKind(let raw):
            softAlert(
                title: loc.s("ai.alert.failed.title"),
                message: localizedError(.unknown(raw), loc: loc),
                loc: loc
            )
            return
        case .missingCustomInstructions:
            softAlert(
                title: loc.s("ai.alert.failed.title"),
                message: loc.s(EventTapEngine.aiCustomInstructionsMissingHintKey),
                loc: loc
            )
            return
        case .ready(let selection):
            // Carry the snippet's identity so `resolvePromptAndRun` treats a saved custom
            // prompt as a template (macros, fill-ins, nested snippets) and titles its fill-in.
            picked = AIActionSelection.forSnippet(snippet) ?? selection
        }

        guard AIPreferences.isEnabled else {
            softAlert(
                title: loc.s("ai.alert.disabled.title"),
                message: loc.s("ai.alert.disabled.message"),
                loc: loc
            )
            return
        }

        let liveTargetApp: NSRunningApplication?
        if case .readLive = selectionSource {
            let targetApp = sourceApp ?? NSWorkspace.shared.frontmostApplication
            if isOwnProcess(targetApp) {
                softAlert(
                    title: SelectionReader.Failure.noSourceSelection.title(loc: loc),
                    message: SelectionReader.Failure.noSourceSelection.message(loc: loc),
                    loc: loc
                )
                return
            }
            liveTargetApp = targetApp
        } else {
            liveTargetApp = nil
        }

        snippetReadGeneration &+= 1
        let generation = snippetReadGeneration

        let continueWithAvailability: (AIModelAvailability) -> Void = { availability in
            guard snippetReadGeneration == generation else { return }
            if picked.kind.requiresModel {
                switch availability {
                case .available:
                    break
                case .unavailable(let reason):
                    softAlert(
                        title: loc.s("ai.alert.unavailable.title"),
                        message: localizedAvailability(reason, loc: loc),
                        loc: loc
                    )
                    return
                }
            }

            let execute: (SelectionReader.Result, NSRunningApplication?) -> Void = { resolved, targetApp in
                withIntentContext(for: targetApp, provided: nil) { intentContext in
                    guard snippetReadGeneration == generation else { return }
                    resolvePromptAndRun(
                        input: resolved.text,
                        picked: picked,
                        sourceApp: targetApp,
                        sourceAppBundleID: resolved.bundleID ?? targetApp?.bundleIdentifier,
                        forcePreview: picked.requiresPreview,
                        replacing: resolved.replacement,
                        writingContext: currentWritingContext(caretContext: nil),
                        modelAvailable: availability == .available,
                        intentContext: intentContext,
                        nestedSnippetLookup: nestedSnippetLookup(),
                        loc: loc,
                        checklistStore: checklistStore,
                        runStep: runStep,
                        onInject: onInject
                    )
                }
            }

            let executeResolvingTarget: (SelectionReader.Result, NSRunningApplication?) -> Void = { resolved, fallbackApp in
                let targetApp: NSRunningApplication?
                switch resolveDeliveryTarget(
                    selectionPID: resolved.sourcePID,
                    fallbackApp: fallbackApp,
                    resolveRunningApp: resolveRunningApp
                ) {
                case .app(let app):
                    if isOwnProcess(app) {
                        softAlert(
                            title: SelectionReader.Failure.noSourceSelection.title(loc: loc),
                            message: SelectionReader.Failure.noSourceSelection.message(loc: loc),
                            loc: loc
                        )
                        return
                    }
                    targetApp = app
                case .missingProcess:
                    softAlert(
                        title: loc.s("ai.alert.failed.title"),
                        message: SelectionReader.SourceUnavailability.sourceTerminated.reason,
                        loc: loc
                    )
                    return
                }
                execute(resolved, targetApp)
            }

            switch selectionSource {
            case .captured(let outcome):
                switch outcome {
                case .selection(let resolved):
                    executeResolvingTarget(resolved, sourceApp)
                case .failure(.noFocusedElement), .failure(.selectionAttributeUnsupported):
                    guard let sourceApp else {
                        let failure = outcome.failure ?? .noFocusedElement
                        softAlert(
                            title: failure.title(loc: loc),
                            message: failure.message(loc: loc),
                            loc: loc
                        )
                        return
                    }
                    sourceApp.activate()
                    retrySnippetSelectionAfterFocus(
                        sourceApp: sourceApp,
                        generation: generation,
                        loc: loc,
                        frontmostPID: frontmostPID,
                        readLiveSelection: readLiveSelection,
                        onResolved: execute
                    )
                case .failure(let failure):
                    softAlert(
                        title: failure.title(loc: loc),
                        message: failure.message(loc: loc),
                        loc: loc
                    )
                    sourceApp?.activate()
                }

            case .readLive:
                readLiveSelection { outcome in
                    guard snippetReadGeneration == generation else { return }
                    switch outcome {
                    case .selection(let resolved):
                        executeResolvingTarget(resolved, liveTargetApp)
                    case .failure(let failure):
                        softAlert(
                            title: failure.title(loc: loc),
                            message: failure.message(loc: loc),
                            loc: loc
                        )
                    }
                }
            }
        }

        let syncAvailability = modelAvailability()
        if !picked.kind.requiresModel || syncAvailability == .available {
            continueWithAvailability(syncAvailability)
            return
        }

        Task { @MainActor in
            let liveAvailability = await probeModelAvailability()
            continueWithAvailability(liveAvailability)
        }
    }

    private static func retrySnippetSelectionAfterFocus(
        sourceApp: NSRunningApplication,
        generation: UInt64,
        remainingPolls: Int = SelectionReader.sourceFocusMaxPolls,
        loc: LocalizationManager,
        frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        readLiveSelection: @escaping (@escaping (SelectionReader.Outcome) -> Void) -> Void,
        onResolved: @escaping (SelectionReader.Result, NSRunningApplication?) -> Void
    ) {
        switch SelectionReader.sourceFocusRetryDecision(
            sourcePID: sourceApp.processIdentifier,
            frontmostPID: frontmostPID(),
            sourceTerminated: sourceApp.isTerminated,
            remainingPolls: remainingPolls
        ) {
        case .wait(let nextRemainingPolls):
            DispatchQueue.main.asyncAfter(
                deadline: .now() + SelectionReader.sourceFocusPollInterval
            ) {
                guard snippetReadGeneration == generation else { return }
                retrySnippetSelectionAfterFocus(
                    sourceApp: sourceApp,
                    generation: generation,
                    remainingPolls: nextRemainingPolls,
                    loc: loc,
                    frontmostPID: frontmostPID,
                    readLiveSelection: readLiveSelection,
                    onResolved: onResolved
                )
            }

        case .read:
            readLiveSelection { outcome in
                guard snippetReadGeneration == generation else { return }
                switch outcome {
                case .selection(let resolved):
                    if let resolvedPID = resolved.sourcePID,
                       resolvedPID != sourceApp.processIdentifier {
                        softAlert(
                            title: loc.s("ai.alert.failed.title"),
                            message: SelectionReader.SourceUnavailability.replacedByAnotherApp.reason,
                            loc: loc
                        )
                        return
                    }
                    onResolved(resolved, sourceApp)
                case .failure(let failure):
                    softAlert(
                        title: failure.title(loc: loc),
                        message: failure.message(loc: loc),
                        loc: loc
                    )
                    sourceApp.activate()
                }
            }

        case .fail:
            softAlert(
                title: SelectionReader.Failure.noFocusedElement.title(loc: loc),
                message: SelectionReader.Failure.noFocusedElement.message(loc: loc),
                loc: loc
            )
            sourceApp.activate()
        }
    }

    /// Typed / engine path: always preview in phase 1 (no headless direct-replace).
    /// `restoreOnCancel` is the erased trigger text — re-injected via `erasePlan: .empty` if
    /// the user dismisses the preview so they are not left with neither trigger nor result.
    static func presentFromEngine(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        customInstructions: String? = nil,
        intentContext: AppIntentContext? = nil,
        restoreOnCancel: String? = nil,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        onInject: @escaping Inject
    ) {
        // `replacing: nil` on purpose: typing the trigger already replaced the selection, and the
        // erase removed the trigger, so the result is an insert at the caret — there is no
        // selection left for it to overwrite.
        withIntentContext(for: sourceApp, provided: intentContext) { resolvedContext in
            run(
                input: input,
                kind: kind,
                sourceApp: sourceApp,
                customInstructions: customInstructions,
                intentContext: resolvedContext,
                forcePreview: true,
                restoreOnCancel: restoreOnCancel,
                replacing: nil,
                writingContext: currentWritingContext(caretContext: nil),
                loc: loc,
                checklistStore: checklistStore,
                onInject: onInject
            )
        }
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
        onCancel: (() -> Void)? = nil,
        onUndo: (() -> Void)? = nil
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
                intentContext: .neutral,
                aboveWindow: aboveWindow,
                onPick: { picked, _ in
                    resolvePromptAndRun(
                        input: input,
                        picked: picked,
                        sourceApp: nil,
                        forcePreview: true,
                        replacing: nil,
                        modelAvailable: modelUnavailable == nil,
                        intentContext: .neutral,
                        nestedSnippetLookup: defaultNestedSnippetLookup(),
                        loc: loc,
                        checklistStore: checklistStore,
                        aboveWindow: aboveWindow,
                        deliveryContext: .inAppEditor(undoAction: onUndo ?? {}),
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
            let liveAvailability = await AITransformRouter.shared.refreshedAvailability(
                interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
            )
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
        sourceAppBundleID: String? = nil,
        customInstructions: String?,
        intentContext: AppIntentContext? = nil,
        forcePreview: Bool,
        restoreOnCancel: String? = nil,
        replacing: SelectionReplacement?,
        writingContext: AIWritingContext? = nil,
        modelAvailable: Bool? = nil,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        aboveWindow: NSWindow? = nil,
        deliveryContext: AIDeliveryContext? = nil,
        onCancel: (() -> Void)? = nil,
        onInject: @escaping Inject
    ) {
        let resolvedBundleID = sourceAppBundleID ?? sourceApp?.bundleIdentifier
        let mode: AIOutputMode = forcePreview
            ? .preview
            : AIPreferences.outputMode(for: kind)

        withIntentContext(for: sourceApp, provided: intentContext) { resolvedContext in
            switch mode {
            case .preview:
                if InlineRewriteBarPanel.shouldUseCompactBar(
                    input: input,
                    kind: kind,
                    aboveWindow: aboveWindow
                ) {
                    InlineRewriteBarPanel.present(
                        input: input,
                        kind: kind,
                        sourceApp: sourceApp,
                        sourceAppBundleID: resolvedBundleID,
                        customInstructions: customInstructions,
                        restoreOnCancel: restoreOnCancel,
                        modelAvailable: modelAvailable,
                        preferredElement: replacing?.capturedElement,
                        loc: loc,
                        deliveryContext: deliveryContext ?? .externalApp(sourceApp),
                        onReplace: { text, app in
                            checklistStore.markAITransformCompleted()
                            onInject(text, app, replacing)
                        },
                        onCancel: onCancel
                    )
                } else {
                    AIPreviewPanel.present(
                        input: input,
                        kind: kind,
                        sourceApp: sourceApp,
                        sourceAppBundleID: resolvedBundleID,
                        customInstructions: customInstructions,
                        writingContext: writingContext,
                        intentContext: resolvedContext,
                        restoreOnCancel: restoreOnCancel,
                        modelAvailable: modelAvailable,
                        loc: loc,
                        aboveWindow: aboveWindow,
                        deliveryContext: deliveryContext ?? .externalApp(sourceApp),
                        onReplace: { text, app in
                            checklistStore.markAITransformCompleted()
                            onInject(text, app, replacing)
                        },
                        onCancel: onCancel
                    )
                }
            case .direct:
                runDirect(
                    input: input,
                    kind: kind,
                    sourceApp: sourceApp,
                    sourceAppBundleID: resolvedBundleID,
                    customInstructions: customInstructions,
                    writingContext: writingContext,
                    intentContext: resolvedContext,
                    loc: loc,
                    onInject: { text, app in
                        checklistStore.markAITransformCompleted()
                        onInject(text, app, replacing)
                    }
                )
            }
        }
    }

    private static func runDirect(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        sourceAppBundleID: String?,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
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
                AIUndoStore.stash(input, transformedText: text, sourcePID: sourceApp?.processIdentifier)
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
                AITransformRouter.shared.transformStreaming(
                    kind: kind,
                    input: input,
                    customInstructions: customInstructions,
                    writingContext: writingContext,
                    intentContext: intentContext,
                    bundleID: sourceAppBundleID ?? sourceApp?.bundleIdentifier,
                    sourceAppBundleID: sourceAppBundleID ?? sourceApp?.bundleIdentifier,
                    after: nil,
                    onPartial: nil,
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
            let terminalOutcome: AsyncOperationTerminalOutcome
            switch result {
            case .success(let text):
                terminalOutcome = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? .failed
                    : .completed
            case .failure(let error):
                if case .discarded = error {
                    terminalOutcome = .cancelled
                } else {
                    terminalOutcome = .failed
                }
            }
            if let opID {
                Task { @MainActor in
                    operationCenter.finish(id: opID, outcome: terminalOutcome)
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
                AIUndoStore.stash(input, transformedText: text, sourcePID: sourceApp?.processIdentifier)
                WritingStyleMemoryStore.shared.recordAcceptedTransform(
                    output: text,
                    bundleID: sourceApp?.bundleIdentifier
                )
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
