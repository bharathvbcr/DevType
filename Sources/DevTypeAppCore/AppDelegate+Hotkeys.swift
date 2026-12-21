import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

extension AppDelegate {
    func bindSnippetStore() {
        SnippetStore.shared.addGroupListener { [weak self] groups in
            let snippets = SnippetStore.expandableSnippets(in: groups)
            EventTapEngine.shared.applySnippetSnapshot(snippets)
            DispatchQueue.main.async {
                guard let self else { return }
                self.recentSnippetIDs = RecentSnippetResolver.reconcile(
                    self.recentSnippetIDs,
                    with: snippets
                )
                self.rebuildSecretsMenu()
                self.rebuildRecentMenu()
            }
        }
    }

    /// Offers to turn a phrase you keep typing into a snippet.
    ///
    /// Presented once, when the phrase crosses the threshold — declining forgets that phrase so
    /// the same offer cannot come back on the next repeat and become nagging.
    func wireRepetitionSuggestions() {
        EventTapEngine.shared.onRepetitionNoticed = { [weak self] candidate in
            guard let self else { return }
            let preview = candidate.text.count > 60
                ? String(candidate.text.prefix(60)) + "…"
                : candidate.text
            // You typed it three times by hand. If a snippet already covers it, what you needed
            // was the trigger — not a second copy of the same body in the library.
            if let existing = RepeatedPhraseLookup.existingSnippet(
                for: candidate.text, in: SnippetStore.shared.loadGroups()
            ) {
                DevTypeAlert.info(
                    title: self.loc.s("repetition.reminder.title"),
                    message: self.loc.s(
                        "repetition.reminder.body", existing.triggerKeyword, preview
                    )
                )
            } else {
                DevTypeAlert.confirm(
                    title: self.loc.s("repetition.offer.title"),
                    message: self.loc.s("repetition.offer.body", candidate.occurrences, preview),
                    confirmTitle: self.loc.s("repetition.offer.confirm"),
                    cancelTitle: self.loc.s("repetition.offer.dismiss"),
                    style: .informational
                ) {
                    self.presentSnippetEditorForRepetition(candidate)
                }
            }
            // Whether or not they take it, this phrase has had its one offer.
            TypedRepetitionDetector.shared.forget(phrase: candidate.text)
        }
    }

    private func presentSnippetEditorForRepetition(_ candidate: TypedRepetitionDetector.Candidate) {
        let draft = SnippetModel(
            title: SnippetEditorSheet.derivedTitle(from: candidate.text),
            triggerKeyword: "",
            replacementText: candidate.text
        )
        let store = SnippetStore.shared
        let groups = store.loadGroups()
        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            draft: draft,
            groups: groups,
            currentGroupID: groups.first?.id,
            completion: { snippet, chosenGroupID in
                .mutating(
                    store: store,
                    mutation: { latest in
                        guard let after = SnippetLibraryEdit.applying(
                            snippet: snippet,
                            existingID: nil,
                            chosenGroupID: chosenGroupID,
                            fallbackGroupID: latest.first?.id,
                            to: latest
                        ) else { return false }
                        latest = after
                        return true
                    },
                    finalize: { _, _ in
                        OnboardingChecklistStore.shared.markCustomSnippetCreated()
                    }
                )
            }
        )
    }

    func wireExpansionUsage() {
        EventTapEngine.shared.onExpansionSucceeded = { [weak self] snippet in
            SnippetStore.shared.incrementUsage(for: snippet.id)
            self?.recordRecent(snippet)
            OnboardingChecklistStore.shared.markLiveExpansionCompleted(
                inSetup: self?.isOnboardingVisible == true
            )
            self?.expansionAnnouncer.announceExpansionSucceeded(snippet)
        }
        EventTapEngine.shared.onExpansionRefused = { [weak self] reason in
            self?.expansionAnnouncer.announceExpansionRefused(reason)
        }
        EventTapEngine.shared.onMutedContextChanged = { [weak self] isMuted in
            self?.expansionAnnouncer.announceMutedContextChanged(isMuted: isMuted)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isFrontmostAppMuted = isMuted
                self.refreshMuteFrontmostMenuItem()
                self.refreshStatusItemUI()
            }
        }
        TextInjectionPipeline.shared.onUndoCompleted = { [weak self] succeeded in
            self?.expansionAnnouncer.announceUndoCompleted(succeeded: succeeded)
        }
        EventTapEngine.shared.presentFillIn = { title, fields, preview, completion in
            _ = FillInPanel.present(
                title: title,
                fields: fields,
                preview: preview,
                completion: completion
            )
        }
        // Typed AI path handoff — always preview in phase 1.
        EventTapEngine.shared.presentAITransform = { [weak self] input, kind, sourceApp, customInstructions, restoreOnCancel in
            AITransformFlow.presentFromEngine(
                input: input,
                kind: kind,
                sourceApp: sourceApp,
                customInstructions: customInstructions,
                restoreOnCancel: restoreOnCancel
            ) { text, app, replacing in
                self?.injectAIReplacement(text: text, sourceApp: app, replacing: replacing)
            }
        }
        EventTapEngine.shared.presentAITransformHint = { [weak self] titleKey, messageKey in
            guard let self else { return }
            DevTypeAlert.info(
                title: self.loc.s(titleKey),
                message: self.loc.s(messageKey)
            )
        }
        EventTapEngine.shared.presentScriptMacroHint = { [weak self] titleKey, messageKey in
            guard let self else { return }
            let message = "\(self.loc.s(titleKey)): \(self.loc.s(messageKey))"
            ToastPanel.show(message, symbol: "exclamationmark.triangle.fill", preempt: true)
        }
        EventTapEngine.shared.onEscapeKey = {
            ExpansionFeedbackCoordinator.shared.handleEscapeKey()
        }
        syncInlineCompletionPauseController()
    }

    /// Attaches or detaches the Phase 2 typing-pause observer on `EventTapEngine.shared`.
    /// When `AIPreferences.isInlineCompletionPauseEnabled` is `false` (Phase 1 default),
    /// `EventTapEngine.shared.onTypingActivity` stays `nil` for zero hot-path overhead.
    func syncInlineCompletionPauseController() {
        guard AIPreferences.isEnabled, AIPreferences.isInlineCompletionPauseEnabled else {
            inlineCompletionPauseController?.cancel()
            inlineCompletionPauseController = nil
            EventTapEngine.shared.onTypingActivity = nil
            return
        }
        let controller = inlineCompletionPauseController ?? InlineCompletionPauseController { [weak self] _ in
            self?.presentInlineCompletion(silentOnFailure: true)
        }
        inlineCompletionPauseController = controller
        EventTapEngine.shared.onTypingActivity = { [weak controller] bundleID, isTypingCharacter in
            controller?.handleTypingActivity(bundleID: bundleID, isTypingCharacter: isTypingCharacter)
        }
    }

    func registerHotkeys() {
        hotkeyManager.onInlineSearch = { [weak self] in
            self?.toggleInlineSearch(nil)
        }
        hotkeyManager.onAIPalette = { [weak self] in
            self?.presentAIPalette()
        }
        hotkeyManager.onInlineCompletion = { [weak self] in
            self?.presentInlineCompletion()
        }
        hotkeyManager.onVoiceDictation = {
            VoiceDictationController.shared.handleCarbonVoiceHotkeyPressed()
        }
        hotkeyManager.onSpeakSelection = { [weak self] in
            self?.toggleSpeakSelection(nil)
        }
        hotkeyManager.onPauseResumeSpeech = { [weak self] in
            self?.togglePauseSpeaking(nil)
        }
        hotkeyManager.onToggleExpansion = { [weak self] in
            self?.toggleEngine(nil)
        }
        hotkeyManager.onToggleMuteFrontmostApp = { [weak self] in
            self?.muteFrontmostApp(nil)
        }
        hotkeyManager.onNewSnippetFromSelection = { [weak self] in
            self?.captureSnippetFromSelection(nil)
        }
        hotkeyManager.onNewSnippetFromClipboard = { [weak self] in
            self?.captureSnippetFromClipboard(nil)
        }
        hotkeyManager.onEditLastExpandedSnippet = { [weak self] in
            self?.editLastExpandedSnippet(nil)
        }
        hotkeyManager.onCancelActiveTask = { [weak self] in
            MainActor.assumeIsolated {
                let coordinator = self?.feedbackCoordinator ?? .shared
                _ = coordinator.handleCancelActiveTaskHotkey()
            }
        }
        hotkeyManager.onFocusActivityHUD = { [weak self] in
            self?.focusActivityHUD(nil)
        }
        hotkeyManager.onVoiceDictationReleased = {
            VoiceDictationController.shared.handleCarbonVoiceHotkeyReleased()
        }
        EventTapEngine.shared.onVoiceHoldStart = {
            VoiceDictationController.shared.startHoldDictation()
        }
        EventTapEngine.shared.onVoiceHoldRelease = {
            VoiceDictationController.shared.releaseHoldDictation()
        }
        EventTapEngine.shared.onVoiceHandsFreeStart = {
            VoiceDictationController.shared.startHandsFreeDictation()
        }
        EventTapEngine.shared.onVoiceHandsFreeStop = {
            VoiceDictationController.shared.stopHandsFreeDictation()
        }
        syncVoiceEventTapConfiguration()
        hotkeyManager.onInsertText = { text in
            TextInjectionPipeline.shared.inject(
                snippet: SnippetModel(title: "Hotkey", triggerKeyword: "", replacementText: text),
                triggerLength: 0,
                swallowed: .notSwallowed,
                eraseCountOverride: 0,
                preResolvedText: text,
                secureClipboardPaste: true,
                completion: nil
            )
        }
        hotkeyManager.onOpenURL = { urlString in
            if let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            }
        }
        hotkeyManager.onRunAITransform = { [weak self] argument in
            self?.runAITransformHotkey(argument: argument)
        }
        // §4.2: `RegisterEventHotKey` failure used to be a log line and nothing
        // else, so a shortcut another app had claimed just never worked.
        hotkeyManager.onRegistrationFailed = { [weak self] label, status in
            guard let self else { return }
            DispatchQueue.main.async {
                ActivityHistoryStore.publish(
                    .hotkeyRegistrationFailed(status: Int32(status))
                )
                // Preferences reports its own failure inline; don't double-alert.
                if PreferencesWindowController.shared.window?.isVisible == true { return }
                DevTypeAlert.present(
                    title: self.loc.s("prefs.hotkeys.failed.title"),
                    message: self.loc.s("prefs.hotkeys.failed.message", label, Int(status)),
                    style: .warning,
                    buttons: [self.loc.s("menu.preferences"), self.loc.s("common.ok")]
                ) { index in
                    if index == 0 { self.openPreferences(nil, tab: .hotkeys) }
                }
            }
        }
        hotkeyManager.registerAll()
        VoiceDictationController.shared.performLaunchRecovery()
    }

    func syncVoiceEventTapConfiguration() {
        EventTapEngine.shared.configureVoiceTrigger(
            modifier: HotkeyPreferences.voiceShortcut?.modifierOnly,
            activationMode: VoicePreferences.activationMode,
            shortcutsDisabled: HotkeyPreferences.shortcutsDisabled
        )
    }

    @objc func startSmartDictation(_ sender: Any?) {
        VoiceDictationController.shared.toggleDictation()
    }

    /// Status-menu action: moves keyboard focus into the visible Voice HUD so its controls are
    /// reachable without the mouse. A no-op when the HUD is not on screen.
    @objc func focusVoiceHUD(_ sender: Any?) {
        _ = voiceHUDKeyboardFocuser()
    }

    /// Status-menu and global hotkey action: moves keyboard focus into the visible Activity HUD
    /// so its Cancel buttons are reachable without activating DevType. A no-op when no cancellable
    /// HUD operation is visible.
    @objc func focusActivityHUD(_ sender: Any?) {
        if let customFocuser = activityHUDKeyboardFocuser {
            _ = customFocuser()
            return
        }
        MainActor.assumeIsolated {
            _ = feedbackCoordinator.focusActivityHUDForKeyboardInteraction()
        }
    }

    /// Global hotkey: captures the active selection off the main thread and opens the
    /// snippet editor prefilled with that text, or shows a non-blocking failure toast when
    /// the selection is empty, blank, concealed, or unreadable.
    @objc func captureSnippetFromSelection(_ sender: Any?) {
        snippetCaptureSelectionGeneration &+= 1
        let generation = snippetCaptureSelectionGeneration
        snippetCaptureSelectionReader { [weak self] outcome in
            guard let self, self.snippetCaptureSelectionGeneration == generation else { return }
            self.handleSnippetSelectionCaptureOutcome(outcome)
        }
    }

    func handleSnippetSelectionCaptureOutcome(_ outcome: SelectionReader.Outcome) {
        switch outcome {
        case .selection(let resolved):
            guard !resolved.clipboardPrivacyMarkers.isConcealed else {
                snippetCaptureToastPresenter(
                    SelectionReader.Failure.concealedSelection.message(loc: loc),
                    "exclamationmark.triangle.fill"
                )
                return
            }
            guard let draft = SnippetManagerViewController.SelectionSnippetDraft
                .make(fromCapturedText: resolved.text) else {
                snippetCaptureToastPresenter(
                    loc.s("ai.refuse.noSelection"),
                    "exclamationmark.triangle.fill"
                )
                return
            }
            presentCapturedSnippetDraft(draft)
        case .failure(let failure):
            snippetCaptureToastPresenter(
                failure.message(loc: loc),
                "exclamationmark.triangle.fill"
            )
        }
    }

    /// Global hotkey: reads plain text from the clipboard and opens the snippet editor
    /// prefilled with that text, or shows a non-blocking toast when the clipboard is empty.
    @objc func captureSnippetFromClipboard(_ sender: Any?) {
        guard case .text(let clipboardText) = readClipboardForSnippetDraft() else {
            snippetCaptureToastPresenter(
                loc.s("toast.clipboard.private"),
                "exclamationmark.triangle.fill"
            )
            return
        }
        guard let draft = SnippetManagerViewController.SelectionSnippetDraft
            .make(fromCapturedText: clipboardText) else {
            snippetCaptureToastPresenter(
                loc.s("palette.tool.clipboard.empty"),
                "exclamationmark.triangle.fill"
            )
            return
        }
        presentCapturedSnippetDraft(draft)
    }

    /// What the clipboard offers a new snippet draft.
    enum SnippetClipboardRead: Equatable {
        case text(String?)
        /// The payload is marked concealed (a password manager's copy) or transient. A snippet
        /// library is durable, searchable storage, and both markers ask clipboard consumers not
        /// to keep the payload, so it is refused before its text is read.
        case refusedPrivate
    }

    /// The one clipboard read behind both "new snippet from clipboard" entry points (the global
    /// hotkey and the Command Palette action), so neither can skip the privacy-marker check.
    func readClipboardForSnippetDraft() -> SnippetClipboardRead {
        let markers = snippetCaptureClipboardMarkersProvider()
        guard !markers.isConcealed, !markers.isTransient else { return .refusedPrivate }
        return .text(snippetCaptureClipboardProvider())
    }

    /// Global hotkey and Command Palette action: opens the editor for the most recently
    /// expanded snippet (or Secret Manager if it became a secret), or shows a non-blocking
    /// toast when no recent snippet exists or it has been deleted.
    @objc func editLastExpandedSnippet(_ sender: Any?) {
        guard let lastID = recentSnippetIDs.first else {
            snippetCaptureToastPresenter(
                loc.s("toast.recentSnippet.none"),
                "exclamationmark.triangle.fill"
            )
            return
        }
        let groups = snippetCaptureGroupsProvider()
        guard let snippet = groups.flatMap(\.snippets).first(where: { $0.id == lastID }) else {
            recentSnippetIDs = RecentSnippetResolver.reconcile(
                recentSnippetIDs,
                with: SnippetStore.expandableSnippets(in: groups)
            )
            rebuildRecentMenu()
            snippetCaptureToastPresenter(
                loc.s("menu.recent.unavailable"),
                "exclamationmark.triangle.fill"
            )
            return
        }
        if let presenter = snippetEditPresenter {
            presenter(snippet)
        } else {
            editSnippetFromPalette(snippet)
        }
    }

    private func presentCapturedSnippetDraft(_ draft: SnippetModel) {
        if let presenter = snippetCaptureDraftPresenter {
            presenter(draft)
        } else {
            presentNewSnippet(draft: draft)
        }
    }

    /// Focus-preserving global speech toggle: stops immediately when speaking, otherwise reads
    /// the current selection off the main thread without activating DevType and starts playback.
    @objc func toggleSpeakSelection(_ sender: Any?) {
        speechSelectionGeneration &+= 1
        if speechController.isSpeaking {
            speechController.stop()
            return
        }
        guard speechController.isSpeechSynthesisEnabled else {
            presentSpeechDisabledToast()
            return
        }
        let generation = speechSelectionGeneration
        speakSelectionReader { [weak self] outcome in
            guard let self, self.speechSelectionGeneration == generation else { return }
            guard self.speechController.isSpeechSynthesisEnabled else {
                self.presentSpeechDisabledToast()
                return
            }
            self.handleSpeakSelectionOutcome(outcome)
        }
    }

    func presentSpeechDisabledToast() {
        speakSelectionToastPresenter(
            loc.s(SpeechSynthesisFailure.disabled.localizationKey),
            "exclamationmark.triangle.fill"
        )
    }

    func handleSpeakSelectionOutcome(_ outcome: SelectionReader.Outcome) {
        switch outcome {
        case .selection(let resolved):
            speakAdmittedSelection(resolved)
        case .failure(let failure):
            speakSelectionToastPresenter(
                failure.message(loc: loc),
                "exclamationmark.triangle.fill"
            )
        }
    }

    func speakAdmittedSelection(_ resolved: SelectionReader.Result) {
        let generation = speechSelectionGeneration
        let gate = speechAdmissionGate
        let context = SpeechSynthesisAdmissionGate.AdmissionContext.externalSelection(resolved.source)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let validation = gate.validateExternal(selection: resolved)
            let diagnosticNote = SpeechSynthesisAdmissionGate.diagnosticNote(
                context: context,
                outcome: validation
            )
            DevTypeLog.voice.info("[SpeakSelection] admission \(diagnosticNote, privacy: .public)")
            DispatchQueue.main.async {
                guard let self, self.speechSelectionGeneration == generation else { return }
                switch validation {
                case .success(let validatedText):
                    guard !SelectionReader.isBlankSelection(validatedText) else { return }
                    // This check only decides the toast. The coordinator's speak(selection:) re-validates
                    // the same result through the external admission boundary before any audio plays.
                    self.speechController.speak(selection: resolved)
                case .failure(.emptyText):
                    return
                case .failure(let failure):
                    self.speakSelectionToastPresenter(
                        self.loc.s(failure.localizationKey),
                        "exclamationmark.triangle.fill"
                    )
                }
            }
        }
    }

    /// Records the reason for an otherwise-silent `SIGABRT`.
    ///
    /// The two palette crashes that motivated §8.7 shipped `.ips` reports whose only
    /// application-specific information was `abort() called` — no exception name, no
    /// reason, because the raiser (`-[NSRemoteView containingWindowWillOrderOnScreen:]`)
    /// catches and rethrows, which loses AppKit's default logging. Diagnosing them cost a
    /// debugger session. This puts the name, a content-free reason fingerprint, and a bounded
    /// frame count into the unified log first, so the next one is correlatable without exporting
    /// filesystem paths embedded in symbolicated frames.
    ///
    /// This does not prevent the abort — nothing can, once an exception is uncaught. It
    /// only makes the crash diagnosable. Preventing a specific crash is the job of an
    /// ObjC `@catch` at the boundary that raises, as in
    /// `DTMakeKeyAndOrderFrontCatchingException`.
    func installLastResortExceptionLogger() {
        NSSetUncaughtExceptionHandler { exception in
            DevTypeLog.app.fault(
                """
                [Crash] uncaught \(DevTypeLog.boundedPublicIdentifier(exception.name.rawValue, label: "exceptionName"), privacy: .public): \
                \(DevTypeLog.publicTextMetadata(exception.reason), privacy: .public)
                stackFrames=\(exception.callStackReturnAddresses.count, privacy: .public)
                """
            )
        }
    }

    @objc func toggleInlineSearch(_ sender: Any?) {
        InlineSearchPanel.toggle { [weak self] pick, sourceApp, selection in
            guard let self else { return }
            let effectiveMode = InlineSearchPanel.resolvedMode(
                requested: .insert,
                sourceApp: sourceApp
            )
            switch pick {
            case .snippet(let snippet, let action):
                let effectiveAction: InlineSearchPanel.SnippetAction =
                    (effectiveMode.copiesSelection && action == .expand) ? .copy : action
                self.handlePaletteSnippetAction(
                    snippet,
                    action: effectiveAction,
                    sourceApp: sourceApp,
                    selection: selection
                )
            case .command(let command, let insertText):
                if effectiveMode.copiesSelection {
                    self.handleCopyPaletteCommand(
                        command,
                        insertText: insertText,
                        sourceApp: sourceApp,
                        selection: selection
                    )
                } else {
                    self.handlePaletteCommand(
                        command,
                        insertText: insertText,
                        sourceApp: sourceApp,
                        selection: selection
                    )
                }
            }
        }
    }

    func handlePaletteSnippetAction(
        _ snippet: SnippetModel,
        action: InlineSearchPanel.SnippetAction,
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome? = nil
    ) {
        switch action {
        case .expand:
            expandFromSearch(snippet, sourceApp: sourceApp, selection: selection)
        case .copy:
            copyToClipboard(snippet)
        case .readAloud:
            guard !snippet.isSecret, !snippet.isImageSnippet, !snippet.isAITransformSnippet else { return }
            _ = speechController.speakHandle(snippet: snippet, suppressHUD: false)
        case .togglePin:
            togglePinSnippetFromPalette(snippet)
        case .edit:
            editSnippetFromPalette(snippet)
        case .duplicate:
            duplicateSnippetFromPalette(snippet)
        case .delete:
            confirmDeleteSnippetFromPalette(snippet)
        }
    }

    private func togglePinSnippetFromPalette(_ snippet: SnippetModel) {
        guard !snippet.isSecret else { return }
        let store = SnippetStore.shared
        var nextPinned = !snippet.isPinned
        let result = store.mutateGroups { latest in
            for gi in latest.indices {
                if let si = latest[gi].snippets.firstIndex(where: { $0.id == snippet.id }) {
                    nextPinned = !latest[gi].snippets[si].isPinned
                    latest[gi].snippets[si].isPinned = nextPinned
                    return true
                }
            }
            return false
        }
        if case .saved = result {
            CommandPaletteCatalog.invalidateCache()
            let key = nextPinned ? "palette.snippet.pinned.toast" : "palette.snippet.unpinned.toast"
            ToastPanel.show(
                loc.s(key, snippet.displayTitle),
                symbol: nextPinned ? "pin.fill" : "pin.slash"
            )
        }
    }

    func runAITransformHotkey(argument: String) {
        guard !HotkeyPreferences.shortcutsDisabled else { return }
        let groups = SnippetStore.shared.loadGroups()
        switch AICommandRegistry.resolveHotkeyArgument(argument, in: groups) {
        case .builtIn(let kind):
            AITransformFlow.presentFromDirectHotkey(
                selection: AIActionSelection(kind: kind),
                loc: loc,
                nestedSnippetLookup: { [weak self] in
                    self?.nestedSnippetLookup() ?? { _ in nil }
                },
                onInject: { [weak self] text, app, replacing in
                    self?.injectAIReplacement(text: text, sourceApp: app, replacing: replacing)
                }
            )
        case .snippet(let snippet, _):
            guard let picked = AIActionSelection.forSnippet(snippet) else {
                showMissingAIHotkeyToast()
                return
            }
            AITransformFlow.presentFromDirectHotkey(
                selection: picked,
                loc: loc,
                nestedSnippetLookup: { [weak self] in
                    self?.nestedSnippetLookup() ?? { _ in nil }
                },
                onSnippetUsed: { [weak self] snippetID in
                    self?.recordAISnippetUsed(snippetID: snippetID, fallback: snippet)
                },
                onInject: { [weak self] text, app, replacing in
                    self?.injectAIReplacement(text: text, sourceApp: app, replacing: replacing)
                }
            )
        case .missingOrDisabledSnippet, .invalidReference:
            showMissingAIHotkeyToast()
        }
    }

    func recordAISnippetUsed(snippetID: UUID, fallback: SnippetModel?) {
        SnippetStore.shared.incrementUsage(for: snippetID)
        if let snippet = fallback
            ?? SnippetStore.shared.loadGroups().flatMap(\.snippets).first(where: { $0.id == snippetID }) {
            recordRecent(snippet)
        }
    }

    private func showMissingAIHotkeyToast() {
        ToastPanel.show(
            loc.s("ai.hotkey.missing.title"),
            detail: loc.s("ai.hotkey.missing.message"),
            symbol: "exclamationmark.triangle.fill",
            preempt: true
        )
    }

    private func editSnippetFromPalette(_ snippet: SnippetModel) {
        guard !snippet.isSecret else {
            openSecretManager(nil)
            return
        }
        let store = SnippetStore.shared
        let groups = store.loadGroups()
        let currentGroupID = groups.first(where: { $0.snippets.contains(where: { $0.id == snippet.id }) })?.id
            ?? groups.first?.id
        SnippetEditorSheet.present(
            from: nil,
            existing: snippet,
            draft: nil,
            groups: groups,
            currentGroupID: currentGroupID,
            completion: { updated, chosenGroupID in
                .mutating(
                    store: store,
                    mutation: { latest in
                        guard latest.flatMap(\.snippets).first(where: { $0.id == snippet.id }) == snippet else {
                            return false
                        }
                        guard let after = SnippetLibraryEdit.applying(
                            snippet: updated,
                            existingID: snippet.id,
                            chosenGroupID: chosenGroupID,
                            fallbackGroupID: currentGroupID,
                            to: latest
                        ) else { return false }
                        latest = after
                        return true
                    },
                    finalize: { _, _ in }
                )
            }
        )
    }

    private func duplicateSnippetFromPalette(_ snippet: SnippetModel) {
        guard !snippet.isSecret else { return }
        let store = SnippetStore.shared
        var stagedImagePaths: [String] = []
        var duplicationError: Error?
        var duplicatedTitle = snippet.displayTitle

        let result = store.mutateGroups { latest in
            guard let target = SnippetDuplicationPlanner.validatedTargets(
                for: [snippet],
                in: latest
            )?.first else { return false }
            var planner = SnippetDuplicationPlanner(existing: latest.flatMap(\.snippets))
            do {
                let copy = try planner.duplicate(target.snippet) { path in
                    guard let sourceURL = ImageAttachmentStore.shared.resolvedURL(forImagePath: path) else {
                        throw ImageAttachmentStore.StoreError.unreadableImage(path)
                    }
                    let copied = try ImageAttachmentStore.shared.importImage(from: sourceURL)
                    stagedImagePaths.append(copied)
                    return copied
                }
                duplicatedTitle = copy.displayTitle
                latest[target.groupIndex].snippets.append(copy)
                return true
            } catch {
                duplicationError = error
                return false
            }
        }

        let deleteManagedImage: (String) -> Bool = { path in
            let outcome = store.deleteImageIfUnreferenced(path) { candidate in
                if case .success = SnippetEditResourceAccess.live.deleteImage(candidate) { return true }
                return false
            }
            if outcome == .removed {
                SnippetThumbnailCache.shared.invalidate(path: path)
            }
            return outcome == .removed || outcome == .retainedReferenced
        }

        if let duplicationError {
            for path in stagedImagePaths { _ = deleteManagedImage(path) }
            DevTypeAlert.warn(
                title: loc.s("manager.duplicate"),
                message: duplicationError.localizedDescription
            )
            return
        }

        let completion = SnippetManagerMutationCommitter.finish(
            result,
            stagedImagePaths: stagedImagePaths,
            deleteImage: deleteManagedImage
        )
        switch (result, completion) {
        case (.saved, .committed):
            ToastPanel.show(loc.s("palette.snippet.duplicated.toast", duplicatedTitle))
        case (.rejected, .stale):
            ToastPanel.show(loc.s("manager.action.stale.message"), symbol: "exclamationmark.triangle.fill", preempt: true)
        case (.refused, .refused):
            LibraryHealthMonitor.shared.refresh()
        case (.unchanged, .unchanged) where !stagedImagePaths.isEmpty:
            ToastPanel.show(loc.s("manager.action.stale.message"), symbol: "exclamationmark.triangle.fill", preempt: true)
        default:
            break
        }
    }

    private func confirmDeleteSnippetFromPalette(_ snippet: SnippetModel) {
        // Secret snippets must never bypass SecretManagerViewController delete safeguards.
        guard !snippet.isSecret else { return }
        NSApp.activate(ignoringOtherApps: true)
        DevTypeAlert.confirm(
            title: loc.s("manager.delete.confirm.title"),
            message: loc.s("manager.delete.confirm.message", snippet.displayTitle),
            confirmTitle: loc.s("manager.delete"),
            destructive: true
        ) { [weak self] in
            self?.deleteSnippetFromPalette(snippet)
        }
    }

    private func deleteSnippetFromPalette(_ snippet: SnippetModel) {
        guard !snippet.isSecret else { return }
        let store = SnippetStore.shared
        let result = store.mutateGroups { groups in
            for gi in groups.indices {
                if let si = groups[gi].snippets.firstIndex(where: { $0.id == snippet.id }) {
                    guard groups[gi].snippets[si] == snippet else { return false }
                    groups[gi].snippets.remove(at: si)
                    return true
                }
            }
            return false
        }

        let completion = SnippetManagerMutationCommitter.finish(
            result,
            stagedImagePaths: [],
            deleteImage: { path in
                let outcome = store.deleteImageIfUnreferenced(path) { candidate in
                    if case .success = SnippetEditResourceAccess.live.deleteImage(candidate) { return true }
                    return false
                }
                if outcome == .removed {
                    SnippetThumbnailCache.shared.invalidate(path: path)
                }
                return outcome == .removed || outcome == .retainedReferenced
            }
        )
        switch (result, completion) {
        case (.saved, .committed):
            ToastPanel.show(loc.s("palette.snippet.deleted.toast", snippet.displayTitle))
        case (.rejected, .stale):
            ToastPanel.show(loc.s("manager.action.stale.message"), symbol: "exclamationmark.triangle.fill", preempt: true)
        case (.refused, .refused):
            LibraryHealthMonitor.shared.refresh()
        default:
            break
        }
    }
}
