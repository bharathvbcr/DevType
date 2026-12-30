import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

extension AppDelegate {
    /// Hybrid palette commit: AI → `AITransformFlow`, date/clipboard → inject, navigate → windows.
    ///
    /// `selection` is captured at panel-open time by `InlineSearchPanel`. It must not be
    /// re-read here: the panel is key by now, so a live `SelectionReader` read resolves to
    /// our own search field and yields nil.
    func handlePaletteCommand(
        _ command: PaletteCommand,
        insertText: String,
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome
    ) {
        // Ephemeral rows are built from the query text, so their ids are unique per keystroke
        // and resolve to nothing in the catalogue. Recording them grew the stats file forever.
        // Speech playback controls record usage only when active playback was actually controlled.
        if !command.isEphemeral {
            switch command.action {
            case .togglePauseSpeaking, .stopSpeaking:
                break
            default:
                CommandUsageStatsStore.shared.recordUsage(for: command.id)
            }
        }

        switch command.action {
        case .ai(let kind):
            runPaletteAI(
                kind: kind,
                customInstructions: nil,
                sourceApp: sourceApp,
                selection: selection
            )

        case .aiCustom(let instructions):
            runPaletteAI(
                kind: .custom,
                customInstructions: instructions,
                sourceApp: sourceApp,
                selection: selection
            )

        case .date, .clipboard, .generate, .insert:
            guard !insertText.isEmpty else {
                if case .clipboard = command.action {
                    DevTypeAlert.info(
                        title: loc.s("palette.tool.clipboard"),
                        message: loc.s("palette.tool.clipboard.empty")
                    )
                }
                sourceApp?.activate()
                return
            }
            injectPaletteText(insertText, sourceApp: sourceApp)

        case .textOp(let op):
            // Captured at panel-open; a live read here would always miss and silently
            // fall through to the clipboard, transforming the wrong text with no warning.
            let source = selection.result?.text
                ?? GuardedClipboardReader.readString()
                ?? ""
            guard !SelectionReader.isBlankSelection(source) else {
                DevTypeAlert.info(
                    title: loc.s(command.titleKey),
                    message: selection.failure?.message(loc: loc)
                        ?? loc.s("ai.alert.noSelection.message")
                )
                sourceApp?.activate()
                return
            }
            injectPaletteText(
                PaletteTextOps.apply(op, to: source),
                sourceApp: sourceApp,
                replacing: selection.result?.replacement
            )

        case .count:
            sourceApp?.activate()

        case .undoAI:
            performUndoLastAI(sourceApp: sourceApp)

        case .voiceDictation:
            VoiceDictationController.shared.toggleDictation(sourceApp: sourceApp)

        case .openTranscriptionStudio:
            openTranscriptionStudio(nil)

        case .speakSelection:
            runPaletteSpeakSelection(sourceApp: sourceApp, selection: selection)

        case .togglePauseSpeaking, .stopSpeaking:
            if handleModeIndependentPaletteCommand(command.action, sourceApp: sourceApp),
               !command.isEphemeral {
                CommandUsageStatsStore.shared.recordUsage(for: command.id)
            }

        case .navigate(let target):
            handlePaletteNavigation(target, sourceApp: sourceApp, selection: selection)
        }
    }

    /// Copy-mode palette command dispatch: text-producing commands copy to the clipboard without
    /// touching `SourceAppDelivery`, navigation and speech playback commands still execute,
    /// and selection-only commands are ignored cleanly.
    func handleCopyPaletteCommand(
        _ command: PaletteCommand,
        insertText: String,
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome
    ) {
        switch InlineSearchPanel.copyCommandDispatch(for: command, insertText: insertText) {
        case .copyText(let text):
            guard clipboardCopyRouter.copy(.userText(text)).didCopy else {
                ToastPanel.show(
                    loc.s("clipboard.write.failed"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
                return
            }
            // Counted only once the value is on the clipboard: a failed write is not a use.
            if !command.isEphemeral {
                CommandUsageStatsStore.shared.recordUsage(for: command.id)
            }
            ToastPanel.show(loc.s("snippet.copied.toast", loc.s(command.titleKey)))

        case .navigate(let target):
            if !command.isEphemeral {
                CommandUsageStatsStore.shared.recordUsage(for: command.id)
            }
            handlePaletteNavigation(target, sourceApp: sourceApp, selection: selection)

        case .openTranscriptionStudio:
            if !command.isEphemeral {
                CommandUsageStatsStore.shared.recordUsage(for: command.id)
            }
            openTranscriptionStudio(nil)

        case .togglePauseSpeaking, .stopSpeaking:
            if handleModeIndependentPaletteCommand(command.action, sourceApp: sourceApp),
               !command.isEphemeral {
                CommandUsageStatsStore.shared.recordUsage(for: command.id)
            }

        case .ignore:
            let message: String
            switch command.action {
            case .clipboard:
                message = loc.s("palette.tool.clipboard.empty")
            case .date, .generate, .insert:
                message = loc.s("palette.copy.empty")
            default:
                message = loc.s("palette.copy.unavailable")
            }
            ToastPanel.show(
                message,
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
        }
    }

    private var hasActiveSpeechPlayback: Bool {
        speechController.playbackState.isActive || speechPlaybackState.isActive
    }

    /// Executes mode-independent playback control commands identically from insert and copy palette modes.
    @discardableResult
    private func handleModeIndependentPaletteCommand(
        _ action: PaletteCommandAction,
        sourceApp: NSRunningApplication?
    ) -> Bool {
        switch action {
        case .togglePauseSpeaking:
            guard hasActiveSpeechPlayback else {
                sourceApp?.activate()
                return false
            }
            togglePauseSpeaking(nil)
            sourceApp?.activate()
            return true

        case .stopSpeaking:
            guard hasActiveSpeechPlayback else {
                sourceApp?.activate()
                return false
            }
            speechSelectionGeneration &+= 1
            speechController.stop()
            sourceApp?.activate()
            return true

        default:
            return false
        }
    }

    private func handlePaletteNavigation(
        _ target: PaletteNavigateAction,
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome
    ) {
        switch target {
        case .preferences:
            openPreferences(nil)
        case .manageSnippets:
            openSnippetManager(nil)
        case .manageSecrets:
            openSecretManager(nil)
        case .createSecret:
            openSecretManager(beginAdding: true)
        case .permissionRecovery:
            openPermissionRecovery(nil)
        case .voicePreferences:
            openPreferences(nil, tab: .voice)
        case .createSnippet:
            // `selection` was captured when the palette opened. Reading it again now
            // would see this panel's own field and drop the user's text.
            let draft = SnippetManagerViewController.SelectionSnippetDraft
                .make(fromCapturedText: selection.result?.text)
            presentNewSnippet(draft: draft)
        case .createSnippetFromClipboard:
            guard case .text(let clipboardText) = readClipboardForSnippetDraft() else {
                DevTypeAlert.info(
                    title: loc.s("palette.command.createSnippetFromClipboard"),
                    message: loc.s("toast.clipboard.private")
                ) {
                    sourceApp?.activate()
                }
                return
            }
            guard let draft = SnippetManagerViewController.SelectionSnippetDraft
                .make(fromCapturedText: clipboardText) else {
                DevTypeAlert.info(
                    title: loc.s("palette.command.createSnippetFromClipboard"),
                    message: loc.s("palette.tool.clipboard.empty")
                ) {
                    sourceApp?.activate()
                }
                return
            }
            presentNewSnippet(draft: draft)
        case .editLastExpandedSnippet:
            editLastExpandedSnippet(nil)
        case .toggleExpansion:
            toggleEngine(NSMenuItem())
        case .importLibrary:
            openSnippetManager(nil)
            SnippetImportFlow.present(from: snippetWindowController?.window)
        case .exportLibrary:
            openSnippetManager(nil)
            LibraryExporter.present(from: snippetWindowController?.window)
        case .testExpansionLab:
            TestExpansionLab.run(from: snippetWindowController?.window)
        case .keyboardShortcuts:
            ShortcutReferenceWindowController.show()
        case .recentActivity:
            ActivityCenterViewController.show()
        }
    }

    private func runPaletteAI(
        kind: AITransformKind,
        customInstructions: String?,
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome
    ) {
        // Supersedes any earlier palette AI action still waiting on focus or on its selection read.
        paletteAIGeneration &+= 1
        guard AIPreferences.isEnabled else {
            DevTypeAlert.info(
                title: loc.s("ai.alert.disabled.title"),
                message: loc.s("ai.alert.disabled.message")
            )
            return
        }
        // A local kind needs no model, so the availability gate does not apply to it.
        // The master AI switch above still does: this action lives on the AI surface, and
        // a user who turned that surface off should not find one of its rows still firing.
        if kind.requiresModel {
            let syncAvailability = AITextTransformSupport.availability
            if case .available = syncAvailability {
                continuePaletteAI(
                    kind: kind,
                    customInstructions: customInstructions,
                    sourceApp: sourceApp,
                    selection: selection
                )
                return
            }
            let generation = paletteAIGeneration
            Task { @MainActor [weak self] in
                let availability = await AITransformRouter.shared.refreshedAvailability()
                guard let self, generation == self.paletteAIGeneration else { return }
                switch availability {
                case .available:
                    self.continuePaletteAI(
                        kind: kind,
                        customInstructions: customInstructions,
                        sourceApp: sourceApp,
                        selection: selection
                    )
                case .unavailable(let reason):
                    DevTypeAlert.info(
                        title: self.loc.s("ai.alert.unavailable.title"),
                        message: AITransformFlow.localizedAvailability(reason, loc: self.loc)
                    )
                }
            }
            return
        }

        continuePaletteAI(
            kind: kind,
            customInstructions: customInstructions,
            sourceApp: sourceApp,
            selection: selection
        )
    }

    private func continuePaletteAI(
        kind: AITransformKind,
        customInstructions: String?,
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome
    ) {

        switch selection {
        case .selection(let resolved):
            startPaletteAITransform(
                resolved,
                kind: kind,
                customInstructions: customInstructions,
                sourceApp: sourceApp
            )

        case .failure(.noFocusedElement), .failure(.selectionAttributeUnsupported):
            // The command palette captured before stealing focus, but some custom editors
            // (including Codex, terminals, and JetBrains IDEs) publish no focused AX element or
            // omit selection attributes. Do not synthesize ⌘C merely because the general palette
            // opened: wait until the user explicitly chooses an AI action, return focus to the
            // source, then use the same brokered fallback as the dedicated AI hotkey. Polling the
            // actual frontmost pid is load-bearing — posting before activation completes would
            // copy from DevType's own search field.
            guard let sourceApp else {
                presentPaletteSelectionFailure(
                    selection.failure ?? .noFocusedElement,
                    sourceApp: nil
                )
                return
            }
            sourceApp.activate()
            retryPaletteAISelectionAfterFocus(
                kind: kind,
                customInstructions: customInstructions,
                sourceApp: sourceApp
            )

        case .failure(let failure):
            presentPaletteSelectionFailure(failure, sourceApp: sourceApp)
        }
    }

    /// Wait for AppKit to finish activating the source before a fallback that may post ⌘C.
    /// Transition policy and bounds live in `SelectionReader`; this method only schedules.
    private func retryPaletteAISelectionAfterFocus(
        kind: AITransformKind,
        customInstructions: String?,
        sourceApp: NSRunningApplication,
        remainingPolls: Int = SelectionReader.sourceFocusMaxPolls
    ) {
        // Neither the focus wait nor the off-main read blocks main, so the user can start another
        // palette AI action in the meantime. Only the latest may read — the read can post ⌘C — and
        // only the latest may act on what it read.
        let generation = paletteAIGeneration
        switch SelectionReader.sourceFocusRetryDecision(
            sourcePID: sourceApp.processIdentifier,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            sourceTerminated: sourceApp.isTerminated,
            remainingPolls: remainingPolls
        ) {
        case .wait(let nextRemainingPolls):
            DispatchQueue.main.asyncAfter(
                deadline: .now() + SelectionReader.sourceFocusPollInterval
            ) { [weak self] in
                guard let self, self.paletteAIGeneration == generation else { return }
                self.retryPaletteAISelectionAfterFocus(
                    kind: kind,
                    customInstructions: customInstructions,
                    sourceApp: sourceApp,
                    remainingPolls: nextRemainingPolls
                )
            }

        case .read:
            SelectionReader.readSelectionForExplicitAIAction { [weak self] outcome in
                guard let self, self.paletteAIGeneration == generation else { return }
                switch outcome {
                case .selection(let resolved):
                    self.startPaletteAITransform(
                        resolved,
                        kind: kind,
                        customInstructions: customInstructions,
                        sourceApp: sourceApp
                    )
                case .failure(let failure):
                    self.presentPaletteSelectionFailure(failure, sourceApp: sourceApp)
                }
            }

        case .fail:
            presentPaletteSelectionFailure(.noFocusedElement, sourceApp: sourceApp)
        }
    }

    private func startPaletteAITransform(
        _ resolved: SelectionReader.Result,
        kind: AITransformKind,
        customInstructions: String?,
        sourceApp: NSRunningApplication?
    ) {
        let picked = AIActionSelection(kind: kind, customInstructions: customInstructions)
        AITransformFlow.resolvePromptAndRun(
            input: resolved.text,
            picked: picked,
            sourceApp: sourceApp,
            forcePreview: AITransformFlow.forcesPreview(picked: picked, source: resolved.source),
            replacing: resolved.replacement,
            nestedSnippetLookup: nestedSnippetLookup(),
            loc: loc,
            onInject: { [weak self] text, app, replacing in
                self?.injectAIReplacement(text: text, sourceApp: app, replacing: replacing)
            }
        )
    }

    private func presentPaletteSelectionFailure(
        _ failure: SelectionReader.Failure,
        sourceApp: NSRunningApplication?
    ) {
        DevTypeAlert.info(
            title: failure.title(loc: loc),
            message: failure.message(loc: loc)
        )
        sourceApp?.activate()
    }

    func runPaletteSpeakSelection(
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome
    ) {
        speechSelectionGeneration &+= 1
        guard speechController.isSpeechSynthesisEnabled else {
            sourceApp?.activate()
            if speechController.isSpeaking {
                speechController.stop()
            } else {
                presentSpeechDisabledToast()
            }
            return
        }
        switch selection {
        case .selection(let resolved):
            sourceApp?.activate()
            speakAdmittedSelection(resolved)

        case .failure(.noFocusedElement), .failure(.selectionAttributeUnsupported):
            guard let sourceApp else {
                let failure = selection.failure ?? .noFocusedElement
                speakSelectionToastPresenter(
                    failure.message(loc: loc),
                    "exclamationmark.triangle.fill"
                )
                return
            }
            sourceApp.activate()
            retryPaletteSpeechSelectionAfterFocus(sourceApp: sourceApp)

        case .failure(let failure):
            sourceApp?.activate()
            speakSelectionToastPresenter(
                failure.message(loc: loc),
                "exclamationmark.triangle.fill"
            )
        }
    }

    func retryPaletteSpeechSelectionAfterFocus(
        sourceApp: NSRunningApplication,
        remainingPolls: Int = SelectionReader.sourceFocusMaxPolls
    ) {
        guard speechController.isSpeechSynthesisEnabled else {
            if speechController.isSpeaking {
                speechController.stop()
            } else {
                presentSpeechDisabledToast()
            }
            return
        }
        let generation = speechSelectionGeneration
        switch SelectionReader.sourceFocusRetryDecision(
            sourcePID: sourceApp.processIdentifier,
            frontmostPID: frontmostPIDProvider(),
            sourceTerminated: sourceApp.isTerminated,
            remainingPolls: remainingPolls
        ) {
        case .wait(let nextRemainingPolls):
            DispatchQueue.main.asyncAfter(
                deadline: .now() + SelectionReader.sourceFocusPollInterval
            ) { [weak self] in
                guard let self, self.speechSelectionGeneration == generation else { return }
                self.retryPaletteSpeechSelectionAfterFocus(
                    sourceApp: sourceApp,
                    remainingPolls: nextRemainingPolls
                )
            }

        case .read:
            speakSelectionReader { [weak self] outcome in
                guard let self, self.speechSelectionGeneration == generation else { return }
                guard self.speechController.isSpeechSynthesisEnabled else {
                    if self.speechController.isSpeaking {
                        self.speechController.stop()
                    } else {
                        self.presentSpeechDisabledToast()
                    }
                    return
                }
                self.handleSpeakSelectionOutcome(outcome)
            }

        case .fail:
            speakSelectionToastPresenter(
                SelectionReader.Failure.noFocusedElement.message(loc: loc),
                "exclamationmark.triangle.fill"
            )
        }
    }

    /// Shared `onUnavailable` for every panel-driven delivery.
    ///
    /// By this point the payload is already resolved — a finished AI transform, a rendered
    /// macro, a palette value — so giving up here destroys work the user watched happen. All
    /// three call sites used to show a toast and record nothing, which is why a diagnostic
    /// report could show a transform that succeeded with no inject attempt anywhere beside it.
    func reportDeliveryTargetUnavailable(
        _ cause: SelectionReader.SourceUnavailability,
        path: String
    ) {
        PermissionCoordinator.shared.recordInjectOutcome(
            .refused(cause.reason),
            refuseContext: nil,
            path: path
        )
        // `.ownProcess` is the one cause with advice attached: the command ran with our own
        // window in front, so there is no other app to insert into. "Target changed" is wrong
        // there — nothing changed, and the app the toast implies the user should return to is
        // the one they are already looking at.
        let message = cause == .ownProcess
            ? loc.s("delivery.fail.ownProcess")
            : loc.s("voice.error.targetChanged")
        ToastPanel.show(message, symbol: "exclamationmark.triangle.fill")
    }

    /// Shared refusal for a delivery whose `InjectionPlanner` plan is `.refuse`.
    ///
    /// The planner only refuses on a missing capability (Accessibility revoked, or Post Events
    /// missing in a terminal), so the reason is actionable and belongs in front of the user —
    /// these call sites used to drop it with a bare `return`.
    ///
    /// Shown through `sanitizedRefusalReason` rather than raw: the planner's own strings are
    /// internal prose ("refusing expand (fail-closed)"), and that sanitizer is already the
    /// vocabulary the status UI and the diagnostic report speak.
    func reportDeliveryPlanRefusal(reason: String, path: String) {
        PermissionCoordinator.shared.recordInjectOutcome(
            .refused(reason),
            refuseContext: nil,
            path: path
        )
        ToastPanel.show(
            PermissionCoordinator.sanitizedRefusalReason(reason, path: path),
            symbol: "exclamationmark.triangle.fill",
            preempt: true
        )
    }

    /// Insert resolved palette text (date tools / clipboard) with eraseCount 0, like hotkey insertText.
    /// `replacing` is the selection a text op was applied to; without it the result lands beside the
    /// original in a host that lost the selection while the palette had focus.
    private func injectPaletteText(
        _ text: String,
        sourceApp: NSRunningApplication?,
        replacing: SelectionReplacement? = nil
    ) {
        SourceAppDelivery.perform(sourceApp: sourceApp, onUnavailable: { [self] cause in
            reportDeliveryTargetUnavailable(cause, path: "paletteTextDelivery")
        }) { [self] shouldContinue in
            TextInjectionPipeline.shared.inject(
                snippet: SnippetModel(title: "Palette", triggerKeyword: "", replacementText: text),
                triggerLength: 0,
                swallowed: .notSwallowed,
                eraseCountOverride: 0,
                preResolvedText: text,
                secureClipboardPaste: true,
                shouldContinue: shouldContinue,
                replacingSelection: replacing,
                completion: { [weak self] _ in
                    self?.refreshStatusItemUI()
                }
            )
        }
    }

    struct ResolvedExternalUndoTarget: Equatable {
        let pid: pid_t
        let isTerminated: Bool
    }

    struct ExternalAIUndoEnvironment {
        var ownPID: () -> pid_t
        var resolveTarget: (
            _ sourceApp: NSRunningApplication?,
            _ expectedPID: pid_t,
            _ ownPID: pid_t
        ) -> (app: NSRunningApplication?, target: ResolvedExternalUndoTarget?)
        var performSourceDelivery: (
            _ sourceApp: NSRunningApplication?,
            _ expectedPID: pid_t,
            _ onUnavailable: @escaping (SelectionReader.SourceUnavailability) -> Void,
            _ operation: @escaping (@escaping @Sendable () -> Bool) -> Void
        ) -> Void
        var canPostEvents: () -> Bool
        var isSecureInputActive: () -> Bool
        var postCmdZ: (
            _ shouldContinue: @escaping () -> Bool,
            _ completion: @escaping (Bool) -> Void
        ) -> Void

        static var live: Self {
            Self(
                ownPID: { ProcessInfo.processInfo.processIdentifier },
                resolveTarget: { sourceApp, expectedPID, ownPID in
                    if let sourceApp, sourceApp.processIdentifier != ownPID {
                        return (
                            sourceApp,
                            ResolvedExternalUndoTarget(
                                pid: sourceApp.processIdentifier,
                                isTerminated: sourceApp.isTerminated
                            )
                        )
                    }
                    guard let running = NSRunningApplication(processIdentifier: expectedPID) else {
                        return (nil, nil)
                    }
                    return (
                        running,
                        ResolvedExternalUndoTarget(
                            pid: running.processIdentifier,
                            isTerminated: running.isTerminated
                        )
                    )
                },
                performSourceDelivery: { sourceApp, _, onUnavailable, operation in
                    SourceAppDelivery.perform(
                        sourceApp: sourceApp,
                        onUnavailable: onUnavailable,
                        operation: operation
                    )
                },
                canPostEvents: { CGPreflightPostEventAccess() },
                isSecureInputActive: { AXContextChecker.isSecureEventInputEnabledLive() },
                postCmdZ: { shouldContinue, completion in
                    HIDKeyPoster.shared.postCmdZKeyEventsAsync(
                        shouldContinue: shouldContinue,
                        completion: completion
                    )
                }
            )
        }
    }

    /// Pure target validation for external-app AI undo: refuses missing, own-process, terminated,
    /// or mismatched-PID targets so original text is never injected into the wrong process.
    static func undoTargetUnavailability(
        expectedSourcePID: pid_t?,
        targetAppPID: pid_t?,
        targetTerminated: Bool,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> SelectionReader.SourceUnavailability? {
        guard let targetAppPID, targetAppPID > 0 else {
            return .noSourceApp
        }
        if targetAppPID == ownPID {
            return .ownProcess
        }
        if targetTerminated {
            return .sourceTerminated
        }
        if let expectedSourcePID, expectedSourcePID > 0, targetAppPID != expectedSourcePID {
            return .replacedByAnotherApp
        }
        return nil
    }

    func performUndoLastAI(sourceApp: NSRunningApplication?) {
        performUndoLastAI(
            sourceApp: sourceApp,
            targetAppPID: sourceApp?.processIdentifier,
            targetTerminated: sourceApp?.isTerminated ?? true
        )
    }

    func performUndoLastAI(
        sourceApp: NSRunningApplication?,
        targetAppPID: pid_t?,
        targetTerminated: Bool
    ) {
        guard let snapshot = AIUndoStore.peekEntry() else {
            refreshStatusItemUI()
            ToastPanel.show(
                LocalizationManager.shared.s("ai.undo.empty"),
                symbol: "arrow.uturn.backward.circle",
                preempt: true
            )
            sourceApp?.activate()
            return
        }
        switch snapshot.entry {
        case .inAppEditor(_, let undoAction):
            AIUndoStore.consumeIfMatching(generation: snapshot.generation)
            refreshStatusItemUI()
            ToastPanel.show(
                LocalizationManager.shared.s("ai.undo.restored"),
                symbol: "arrow.uturn.backward.circle"
            )
            undoAction()
        case .externalApp(let original, let transformedText, let expectedSourcePID):
            // An entry that carries the AI output is undone transactionally: the original is
            // delivered over an erase plan for that output, and the entry is consumed only after a
            // confirmed delivery. An entry without it (nothing here can erase what it never
            // recorded) falls to the host app's own ⌘Z, which runs its own target checks.
            guard let transformedText, !transformedText.isEmpty else {
                performExternalAppAIUndo(
                    stashedSourcePID: expectedSourcePID,
                    sourceApp: sourceApp,
                    generation: snapshot.generation
                )
                return
            }
            if let unavailability = Self.undoTargetUnavailability(
                expectedSourcePID: expectedSourcePID,
                targetAppPID: targetAppPID,
                targetTerminated: targetTerminated
            ) {
                reportDeliveryTargetUnavailable(unavailability, path: "aiUndoDelivery")
                refreshStatusItemUI()
                return
            }
            let erasePlan = ErasePlan(text: transformedText)
            let generation = snapshot.generation
            aiUndoDeliverer(
                original,
                erasePlan,
                sourceApp,
                { [weak self] cause in
                    self?.reportDeliveryTargetUnavailable(cause, path: "aiUndoDelivery")
                    self?.refreshStatusItemUI()
                },
                { [weak self] outcome in
                    let finish = {
                        guard let self else { return }
                        if outcome.isConfirmedSuccess {
                            AIUndoStore.consumeIfMatching(generation: generation)
                            ToastPanel.show(
                                LocalizationManager.shared.s("ai.undo.restored"),
                                symbol: "arrow.uturn.backward.circle"
                            )
                        } else if case .refused(let reason) = outcome {
                            ToastPanel.show(
                                PermissionCoordinator.sanitizedRefusalReason(reason, path: "aiUndoDelivery"),
                                symbol: "exclamationmark.triangle.fill",
                                preempt: true
                            )
                        }
                        self.refreshStatusItemUI()
                    }
                    if Thread.isMainThread {
                        finish()
                    } else {
                        DispatchQueue.main.async(execute: finish)
                    }
                }
            )
        }
    }

    private func performExternalAppAIUndo(
        stashedSourcePID: pid_t?,
        sourceApp: NSRunningApplication?,
        generation: UInt64
    ) {
        guard !isPerformingExternalAIUndo else { return }
        let env = externalAIUndoEnvironment
        let ownPID = env.ownPID()

        guard let expectedPID = stashedSourcePID, expectedPID > 0 else {
            reportDeliveryTargetUnavailable(.noSourceApp, path: "aiUndoDelivery")
            refreshStatusItemUI()
            return
        }
        guard expectedPID != ownPID else {
            reportDeliveryTargetUnavailable(.ownProcess, path: "aiUndoDelivery")
            refreshStatusItemUI()
            return
        }

        let resolved = env.resolveTarget(sourceApp, expectedPID, ownPID)
        guard let target = resolved.target, !target.isTerminated else {
            reportDeliveryTargetUnavailable(.sourceTerminated, path: "aiUndoDelivery")
            refreshStatusItemUI()
            return
        }
        guard target.pid != ownPID else {
            reportDeliveryTargetUnavailable(.ownProcess, path: "aiUndoDelivery")
            refreshStatusItemUI()
            return
        }
        guard target.pid == expectedPID else {
            reportDeliveryTargetUnavailable(.replacedByAnotherApp, path: "aiUndoDelivery")
            refreshStatusItemUI()
            return
        }

        isPerformingExternalAIUndo = true
        env.performSourceDelivery(
            resolved.app,
            expectedPID,
            { [weak self] cause in
                guard let self else { return }
                self.isPerformingExternalAIUndo = false
                self.reportDeliveryTargetUnavailable(cause, path: "aiUndoDelivery")
                self.refreshStatusItemUI()
            },
            { [weak self] shouldContinue in
                guard let self else { return }
                guard !env.isSecureInputActive() else {
                    self.isPerformingExternalAIUndo = false
                    self.reportDeliveryPlanRefusal(
                        reason: "Secure Input is active — undo blocked",
                        path: "entryGate_secureInput"
                    )
                    self.refreshStatusItemUI()
                    return
                }
                guard env.canPostEvents() else {
                    self.isPerformingExternalAIUndo = false
                    self.reportDeliveryPlanRefusal(
                        reason: "Post Events permission is required to undo",
                        path: "aiUndoPlanRefused"
                    )
                    self.refreshStatusItemUI()
                    return
                }
                guard shouldContinue() else {
                    self.isPerformingExternalAIUndo = false
                    self.reportDeliveryTargetUnavailable(.replacedByAnotherApp, path: "aiUndoDelivery")
                    self.refreshStatusItemUI()
                    return
                }

                let canContinueUndo: () -> Bool = {
                    shouldContinue() && !env.isSecureInputActive() && env.canPostEvents()
                }
                env.postCmdZ(canContinueUndo) { [weak self] posted in
                    guard let self else { return }
                    self.isPerformingExternalAIUndo = false
                    guard posted else {
                        if env.isSecureInputActive() {
                            self.reportDeliveryPlanRefusal(
                                reason: "Secure Input is active — undo blocked",
                                path: "entryGate_secureInput"
                            )
                        } else if !env.canPostEvents() {
                            self.reportDeliveryPlanRefusal(
                                reason: "Post Events permission is required to undo",
                                path: "aiUndoPlanRefused"
                            )
                        } else {
                            self.reportDeliveryTargetUnavailable(.replacedByAnotherApp, path: "aiUndoDelivery")
                        }
                        self.refreshStatusItemUI()
                        return
                    }
                    AIUndoStore.consumeIfMatching(generation: generation)
                    self.refreshStatusItemUI()
                    ToastPanel.show(
                        LocalizationManager.shared.s("ai.undo.restored"),
                        symbol: "arrow.uturn.backward.circle"
                    )
                }
            }
        )
    }

    func presentAIPalette() {
        AITransformFlow.presentFromHotkey(
            nestedSnippetLookup: { [weak self] in
                self?.nestedSnippetLookup() ?? { _ in nil }
            },
            onSnippetUsed: { [weak self] snippetID in
                self?.recordAISnippetUsed(snippetID: snippetID, fallback: nil)
            },
            onInject: { [weak self] text, sourceApp, replacing in
                self?.injectAIReplacement(text: text, sourceApp: sourceApp, replacing: replacing)
            }
        )
    }
}
