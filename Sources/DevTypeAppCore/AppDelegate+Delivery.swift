import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

extension AppDelegate {
    /// Inject AI result after reactivating the source app. Uses `erasePlan: .empty`
    /// so clipboard paste replaces the live selection (hotkey) or inserts at the
    /// caret (typed path, where the trigger was already erased).
    ///
    /// This is the single delivery seam for every AI-generated result (hotkey direct,
    /// palette, preview Replace, typed-path preview Replace), so it carries the last
    /// line of prompt-leak defense: even if generation-side echo checks ever regress,
    /// a payload quoting unrecognized prompt text is refused here instead of being
    /// typed or pasted into a document. The stashed source selection exempts clauses
    /// the author's own text contains; refusal costs one alert and leaves the field
    /// untouched — never data loss.
    func injectAIReplacement(
        text: String,
        sourceApp: NSRunningApplication?,
        replacing: SelectionReplacement?
    ) {
        let verdict = AIPromptLeakGuard.injectionVerdict(
            payload: text,
            exempting: AIUndoStore.stashedOriginal()
        )
        guard verdict.isClean else {
            DevTypeLog.store.error(
                "[AI] injection refused at boundary — prompt leak guard matched"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: "injection-boundary",
                error: "promptEcho",
                detail: "result still contained prompt text after generation checks"
            )
            DevTypeAlert.present(
                title: loc.s("ai.alert.failed.title"),
                message: AITransformFlow.localizedError(.promptEcho, loc: loc),
                style: .informational,
                buttons: [loc.s("common.ok")],
                handler: nil
            )
            sourceApp?.activate()
            return
        }
        SourceAppDelivery.perform(
            sourceApp: sourceApp,
            onUnavailable: { [self] cause in
                reportDeliveryTargetUnavailable(cause, path: "aiResultDelivery")
            },
            operation: { [self] shouldContinue in
                let snapshot = PermissionCoordinator.shared.cachedSnapshot
                let snippet = SnippetModel(
                    title: "AI Transform",
                    triggerKeyword: "",
                    replacementText: text
                )
                let needsCursor = InjectionPlanner.needsCursorHID(
                    cursorOffset: nil,
                    totalUTF16Length: text.utf16.count
                )
                let isTerminal = AXContextChecker.shared.isFrontmostAppTerminal()
                let plan = InjectionPlanner().plan(
                    snapshot: snapshot,
                    isTerminal: isTerminal,
                    needsCursorHID: needsCursor,
                    isMultiLine: text.contains(where: \.isNewline)
                )
                if case .refuse(let reason) = plan {
                    reportDeliveryPlanRefusal(reason: reason, path: "aiResultPlanRefused")
                    return
                }

                // Named for this delivery, not copied from the secret path it was cloned from.
                // This string is printed verbatim in the diagnostic report as "held by <reason>",
                // so a suspension stuck during an AI delivery used to send whoever read the report
                // into the secrets subsystem. Matches the `path:` this same function already
                // reports its refusals under.
                let suspension = EventTapEngine.shared.suspendMatching(reason: "aiResultDelivery")
                TextInjectionPipeline.shared.inject(
                    snippet: snippet,
                    triggerLength: 0,
                    swallowed: .notSwallowed,
                    plan: plan,
                    erasePlan: .empty,
                    preResolvedText: text,
                    secureClipboardPaste: true,
                    shouldContinue: shouldContinue,
                    replacingSelection: replacing,
                    completion: { [weak self] outcome in
                        suspension.release()
                        self?.handleAIReplacementInjectOutcome(outcome, snippet: snippet)
                        self?.refreshStatusItemUI()
                    }
                )
            }
        )
    }

    func handleAIReplacementInjectOutcome(
        _ outcome: PermissionCoordinator.InjectOutcome,
        snippet: SnippetModel,
        announcer: ExpansionAccessibilityAnnouncer? = nil
    ) {
        feedbackCoordinator.handleDeliveryOutcome(
            outcome,
            snippet: snippet,
            recordUsage: nil,
            announcer: announcer ?? expansionAnnouncer
        )
    }

    func expandFromSearch(
        _ snippet: SnippetModel,
        sourceApp: NSRunningApplication?,
        selection: SelectionReader.Outcome? = nil
    ) {
        let sourceApp = sourceApp ?? NSWorkspace.shared.frontmostApplication
        if !authorizeSearchExpansionDelivery(for: snippet, sourceApp: sourceApp) {
            return
        }
        // Inline search: erase 0, no quiescence (palette typing would always abort).
        let clipboard = GuardedClipboardReader.readString()
        let lookup = nestedSnippetLookup()
        // A secret is fetched at the moment of use and injected verbatim. Never through
        // `MacroRenderer`: a password containing `{{` or `%` is not a template, and expanding
        // one would corrupt it silently — or resolve a nested `{{snippet:…}}` inside it.
        if snippet.isSecret {
            // Same gate and recovery coordinator as the copy path: a second surface reading
            // secrets cannot drift on Touch ID, unlock, or migration recovery.
            resolveWithSecretCoordinator(snippet) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(.secret(let value)):
                    self.injectSearchExpansion(
                        snippet: snippet,
                        resolved: MacroExpansionResult(
                            text: value,
                            cursorOffset: nil,
                            trailingKeys: [],
                            fillFields: [],
                            needsFillIn: false
                        ),
                        sourceApp: sourceApp,
                        allowInitialAuthAgent: true
                    )
                case .success(.plainText):
                    // Only reachable under `snippet.isSecret`: a resolver that hands back plain
                    // text for a secret broke its contract. Fail closed and say so, never type
                    // it and never drop the request silently.
                    DevTypeLog.inject.error("[Secret] search expansion refused — resolver returned plain text for a secret")
                    self.applyCopyResult(.failure(.secretUnavailable), for: snippet)
                case .failure(.migrationRequired), .failure(.keychainLocked):
                    // The coordinator already tried its one recovery; tell the user it did not take.
                    self.applyCopyResult(result, for: snippet)
                case .failure(.authenticationCancelled):
                    break
                case .failure(.selectionChanged):
                    self.applyCopyResult(.failure(.selectionChanged), for: snippet)
                case .failure(.authenticationFailed(let reason)):
                    self.feedbackCoordinator.presentErrorToast(
                        self.loc.s("secret.auth.failed"),
                        detail: reason,
                        symbol: "exclamationmark.lock.fill"
                    )
                case .failure:
                    self.presentMissingSecret(snippet) { [weak self] in
                        self?.expandFromSearch(snippet, sourceApp: sourceApp, selection: selection)
                    }
                }
            }
            return
        }

        // AI-transform snippets execute through the shared AI coordinator instead of pasting
        // raw replacement text or custom prompt instructions.
        if !snippet.aiTransform.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let selectionSource: AITransformFlow.SnippetSelectionSource = selection.map {
                .captured($0)
            } ?? .readLive
            AITransformFlow.presentFromSnippet(
                snippet,
                sourceApp: sourceApp,
                selectionSource: selectionSource,
                loc: loc,
                nestedSnippetLookup: { lookup },
                onInject: { [weak self] text, app, replacing in
                    guard let self else { return }
                    SnippetStore.shared.incrementUsage(for: snippet.id)
                    self.recordRecent(snippet)
                    self.injectAIReplacement(text: text, sourceApp: app, replacing: replacing)
                }
            )
            return
        }

        searchSelectionGeneration &+= 1
        let referencesSelection = MacroRenderer.referencesSelection(
            snippet.replacementText,
            lookup: lookup
        )
        if referencesSelection,
           case .failure(let failure) = selection,
           failure == .noFocusedElement || failure == .selectionAttributeUnsupported,
           let sourceApp {
            // Weak-AX / AX-invisible app: Inline Search's initial AX-only read could not see
            // a focused element. Return focus to the source app and run the brokered copy
            // fallback before rendering and replacing.
            sourceApp.activate()
            retrySearchSelectionAfterFocus(
                snippet: snippet,
                sourceApp: sourceApp,
                lookup: lookup
            )
            return
        }

        finishSearchExpansion(
            snippet: snippet,
            sourceApp: sourceApp,
            lookup: lookup,
            clipboard: clipboard,
            referencesSelection: referencesSelection,
            selection: selection
        )
    }

    private func retrySearchSelectionAfterFocus(
        snippet: SnippetModel,
        sourceApp: NSRunningApplication,
        lookup: @escaping (String) -> String?,
        remainingPolls: Int = SelectionReader.sourceFocusMaxPolls
    ) {
        let generation = searchSelectionGeneration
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
                guard let self, self.searchSelectionGeneration == generation else { return }
                self.retrySearchSelectionAfterFocus(
                    snippet: snippet,
                    sourceApp: sourceApp,
                    lookup: lookup,
                    remainingPolls: nextRemainingPolls
                )
            }

        case .read:
            searchSelectionReader { [weak self] outcome in
                guard let self, self.searchSelectionGeneration == generation else { return }
                let clipboard = GuardedClipboardReader.readString()
                self.finishSearchExpansion(
                    snippet: snippet,
                    sourceApp: sourceApp,
                    lookup: lookup,
                    clipboard: clipboard,
                    referencesSelection: true,
                    selection: outcome
                )
            }

        case .fail:
            let clipboard = GuardedClipboardReader.readString()
            finishSearchExpansion(
                snippet: snippet,
                sourceApp: sourceApp,
                lookup: lookup,
                clipboard: clipboard,
                referencesSelection: true,
                selection: .failure(.noFocusedElement)
            )
        }
    }

    /// A concealed selection (a password field, a password manager's copy picked up by the
    /// brokered-copy fallback) is never substituted into a selection variable: the expansion is
    /// refused with the message the New Snippet from Selection hotkey shows. `nil` lets the
    /// expansion proceed. Pure for tests.
    static func searchSelectionRefusal(
        referencesSelection: Bool,
        selection: SelectionReader.Outcome?
    ) -> SelectionReader.Failure? {
        guard referencesSelection, let selection else { return nil }
        switch selection {
        case .selection(let result):
            return result.clipboardPrivacyMarkers.isConcealed ? .concealedSelection : nil
        case .failure(.concealedSelection):
            return .concealedSelection
        case .failure:
            return nil
        }
    }

    private func finishSearchExpansion(
        snippet: SnippetModel,
        sourceApp: NSRunningApplication?,
        lookup: @escaping (String) -> String?,
        clipboard: String?,
        referencesSelection: Bool,
        selection: SelectionReader.Outcome?
    ) {
        if let refusal = Self.searchSelectionRefusal(referencesSelection: referencesSelection, selection: selection) {
            feedbackCoordinator.presentErrorToast(refusal.message(loc: loc))
            return
        }
        let generation = searchSelectionGeneration
        let capturedSelection: SelectionReader.Result?
        if case .selection(let result) = selection {
            capturedSelection = result
        } else {
            capturedSelection = nil
        }
        let selectedText = capturedSelection?.text ?? ""
        let replacingSelection = referencesSelection ? capturedSelection?.replacement : nil

        let scriptPlan: ScriptMacroExecutionCoordinator.PreparedPlan
        switch scriptExecutionCoordinator.prepare(
            snippet: snippet,
            lookup: lookup,
            checkSecureInput: true
        ) {
        case .success(let plan):
            scriptPlan = plan
        case .failure(let failure):
            scriptMacroToastPresenter(
                failure.localizedToastMessage(loc: loc),
                "exclamationmark.triangle.fill"
            )
            return
        }

        let renderContext = MacroRenderContext(
            clipboardText: clipboard ?? "",
            selectedText: selectedText
        )
        let resolved = MacroRenderer.expand(
            content: snippet.replacementText,
            lookup: lookup,
            clipboardText: clipboard,
            selectedText: selectedText,
            context: renderContext
        )
        if resolved.needsFillIn {
            let preview: ([Int: String]) -> FillInPreview = { values in
                MacroRenderer.preview(
                    content: snippet.replacementText,
                    fillValues: values,
                    lookup: lookup,
                    clipboardText: clipboard,
                    selectedText: selectedText,
                    context: renderContext
                )
            }
            searchFillInPresenter(
                snippet.displayTitle,
                resolved.fillFields,
                sourceApp,
                preview
            ) { [weak self] values in
                guard let self, self.searchSelectionGeneration == generation else { return }
                guard let values else {
                    InteractiveOverlayCoordinator.shared.restoreFocus(
                        to: sourceApp,
                        mode: .cancel,
                        allowInitialThirdApp: true
                    )
                    return
                }
                if scriptPlan.hasExecutableCommands {
                    let activeExecution = self.scriptExecutionCoordinator.activeExecution(
                        for: scriptPlan,
                        fillValues: values
                    )
                    if !activeExecution.isEmpty {
                        self.executeSearchScriptMacrosAndInject(
                            snippet: snippet,
                            plan: scriptPlan,
                            fillValues: values,
                            lookup: lookup,
                            clipboard: clipboard,
                            selectedText: selectedText,
                            renderContext: renderContext,
                            sourceApp: sourceApp,
                            allowInitialThirdApp: true,
                            replacingSelection: replacingSelection,
                            generation: generation
                        )
                        return
                    }
                }
                let filled = MacroRenderer.expand(
                    content: snippet.replacementText,
                    fillValues: values,
                    lookup: lookup,
                    clipboardText: clipboard,
                    selectedText: selectedText,
                    context: renderContext
                )
                self.injectSearchExpansion(
                    snippet: snippet,
                    resolved: filled,
                    sourceApp: sourceApp,
                    allowInitialThirdApp: true,
                    replacingSelection: replacingSelection
                )
            }
            return
        }
        if scriptPlan.hasExecutableCommands {
            executeSearchScriptMacrosAndInject(
                snippet: snippet,
                plan: scriptPlan,
                fillValues: [:],
                lookup: lookup,
                clipboard: clipboard,
                selectedText: selectedText,
                renderContext: renderContext,
                sourceApp: sourceApp,
                allowInitialThirdApp: false,
                replacingSelection: replacingSelection,
                generation: generation
            )
            return
        }
        injectSearchExpansion(
            snippet: snippet,
            resolved: resolved,
            sourceApp: sourceApp,
            replacingSelection: replacingSelection
        )
    }

    private func executeSearchScriptMacrosAndInject(
        snippet: SnippetModel,
        plan: ScriptMacroExecutionCoordinator.PreparedPlan,
        fillValues: [Int: String],
        lookup: @escaping (String) -> String?,
        clipboard: String?,
        selectedText: String,
        renderContext: MacroRenderContext,
        sourceApp: NSRunningApplication?,
        allowInitialThirdApp: Bool,
        replacingSelection: SelectionReplacement?,
        generation: UInt64
    ) {
        scriptExecutionCoordinator.execute(
            plan: plan,
            fillValues: fillValues,
            baseEnvironment: renderContext.environment,
            checkSecureInput: true
        ) { [weak self] result in
            let finish = {
                guard let self, self.searchSelectionGeneration == generation else { return }
                switch result {
                case .failure(let failure):
                    self.scriptMacroToastPresenter(
                        failure.localizedToastMessage(loc: self.loc),
                        "exclamationmark.triangle.fill"
                    )
                case .success(let scriptEnv):
                    if self.scriptExecutionCoordinator.isSecureInputActive() {
                        self.scriptMacroToastPresenter(
                            ScriptMacroExecutionCoordinator.Failure.blockedBySecureInput.localizedToastMessage(loc: self.loc),
                            "exclamationmark.triangle.fill"
                        )
                        return
                    }
                    let scriptContext = renderContext.withEnvironment(scriptEnv)
                    let expanded = MacroRenderer.expand(
                        content: snippet.replacementText,
                        fillValues: fillValues,
                        lookup: lookup,
                        clipboardText: clipboard,
                        selectedText: selectedText,
                        now: renderContext.now,
                        environment: scriptEnv,
                        context: scriptContext
                    )
                    self.injectSearchExpansion(
                        snippet: snippet,
                        resolved: expanded,
                        sourceApp: sourceApp,
                        allowInitialThirdApp: allowInitialThirdApp,
                        replacingSelection: replacingSelection
                    )
                }
            }
            if Thread.isMainThread {
                finish()
            } else {
                DispatchQueue.main.async(execute: finish)
            }
        }
    }

    private func injectSearchExpansion(
        snippet: SnippetModel,
        resolved: MacroExpansionResult,
        sourceApp: NSRunningApplication?,
        allowInitialThirdApp: Bool = false,
        allowInitialAuthAgent: Bool = false,
        replacingSelection: SelectionReplacement? = nil
    ) {
        if let failure = resolved.failure {
            ToastPanel.show(failure.message, symbol: "exclamationmark.triangle.fill", preempt: true)
            return
        }
        // Inline Search delivers through the secure clipboard paste, which never runs inline keys
        // (the pipeline refuses them there too): say so before the source app is reactivated.
        if resolved.hasInlineKey {
            ToastPanel.show(
                TextInjectionPipeline.inlineKeyRefusalMessage,
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
            return
        }
        if !authorizeSearchExpansionDelivery(for: snippet, sourceApp: sourceApp) {
            return
        }
        onSearchExpansionPreparedForDelivery?(snippet, resolved)
        searchExpansionDeliveryPerformer(
            sourceApp,
            allowInitialThirdApp,
            allowInitialAuthAgent,
            { [self] cause in
                reportDeliveryTargetUnavailable(cause, path: "searchExpansionDelivery")
            },
            { [self] shouldContinue in
                let snapshot = PermissionCoordinator.shared.cachedSnapshot
                let needsCursor = InjectionPlanner.needsCursorHID(
                    cursorOffset: resolved.cursorOffset,
                    totalUTF16Length: resolved.text.utf16.count
                )
                let isTerminal = AXContextChecker.shared.isFrontmostAppTerminal()
                let plan = InjectionPlanner().plan(
                    snapshot: snapshot,
                    isTerminal: isTerminal,
                    needsCursorHID: needsCursor,
                    isMultiLine: resolved.text.contains(where: \.isNewline),
                    hasKeySegments: resolved.hasKeySegments
                )
                if case .refuse(let reason) = plan {
                    reportDeliveryPlanRefusal(reason: reason, path: "searchExpansionPlanRefused")
                    return
                }

                let suspension = EventTapEngine.shared.suspendMatching(reason: "expandFromSearch")
                TextInjectionPipeline.shared.inject(
                    snippet: snippet,
                    triggerLength: 0,
                    swallowed: .notSwallowed,
                    plan: plan,
                    eraseCountOverride: 0,
                    preResolvedText: resolved.text,
                    preResolvedCursorOffset: resolved.cursorOffset,
                    preResolvedLiteralRanges: resolved.literalRanges,
                    preResolvedSegments: resolved.segments,
                    trailingKeys: resolved.trailingKeys,
                    secureClipboardPaste: true,
                    shouldContinue: shouldContinue,
                    replacingSelection: replacingSelection,
                    completion: { [weak self] outcome in
                        suspension.release()
                        self?.handleSearchExpansionInjectOutcome(outcome, snippet: snippet)
                        self?.refreshStatusItemUI()
                    }
                )
            }
        )
    }

    func handleSearchExpansionInjectOutcome(
        _ outcome: PermissionCoordinator.InjectOutcome,
        snippet: SnippetModel,
        announcer: ExpansionAccessibilityAnnouncer? = nil
    ) {
        feedbackCoordinator.handleDeliveryOutcome(
            outcome,
            snippet: snippet,
            recordUsage: {
                SnippetStore.shared.incrementUsage(for: snippet.id)
                self.recordRecent(snippet)
            },
            announcer: announcer ?? expansionAnnouncer
        )
    }

    private func authorizeSearchExpansionDelivery(
        for snippet: SnippetModel,
        sourceApp: NSRunningApplication?
    ) -> Bool {
        let scopeContext = InlineSearchPanel.capturedScopeContext(sourceApp: sourceApp)
        let groups = SnippetStore.shared.loadGroups()
        let parentGroup = groups.first { group in
            group.snippets.contains(where: { $0.id == snippet.id })
        }
        switch SearchExpansionDeliveryGuard.evaluate(
            snippet: snippet,
            group: parentGroup,
            groups: groups,
            scopeContext: scopeContext,
            muteStore: .shared
        ) {
        case .allow:
            return true
        case .refuseMutedApp(let bundleID):
            DevTypeLog.inject.notice(
                "[SearchDelivery] refused — target app is muted (\(DevTypeLog.boundedPublicIdentifier(bundleID, label: "bundleID"), privacy: .public))"
            )
            ToastPanel.show(
                loc.s("palette.delivery.mutedRefused"),
                symbol: "speaker.slash.fill",
                tone: .warning,
                preempt: true
            )
            return false
        case .refuseOutOfScope(let bundleID):
            DevTypeLog.inject.notice(
                "[SearchDelivery] refused — snippet is out of scope for target app (\(DevTypeLog.boundedPublicIdentifier(bundleID, label: "bundleID"), privacy: .public))"
            )
            ToastPanel.show(
                loc.s("palette.delivery.outOfScopeRefused"),
                symbol: "nosign",
                tone: .warning,
                preempt: true
            )
            return false
        }
    }
}

/// Pure authorization verdict for injecting a snippet picked from Inline Search.
enum SearchExpansionDeliveryDecision: Equatable {
    case allow
    case refuseMutedApp(bundleID: String?)
    case refuseOutOfScope(bundleID: String?)
}

/// Enforces `AppMuteStore` and `AppScoped` rules before Inline Search injects text into a target app.
enum SearchExpansionDeliveryGuard {
    static func evaluate(
        snippet: SnippetModel,
        group: SnippetGroup?,
        groups: [SnippetGroup]? = nil,
        scopeContext: ScopeMatchContext?,
        muteStore: AppMuteStore = .shared
    ) -> SearchExpansionDeliveryDecision {
        if muteStore.isMuted(
            scopeContext?.bundleID,
            in: AppSourceContext(windowTitle: scopeContext?.windowTitle, browserURL: scopeContext?.browserURL)
        ) {
            return .refuseMutedApp(bundleID: scopeContext?.bundleID)
        }
        let resolvedRules: ResolvedGroupRules?
        if let groups {
            let tree = SnippetGroupTree(groups: groups)
            let targetGroupID = group?.id ?? tree.groupID(forSnippetID: snippet.id)
            resolvedRules = targetGroupID.flatMap { tree.resolvedRules(for: $0) }
        } else if let group {
            resolvedRules = SnippetGroupTree(groups: [group]).resolvedRules(for: group.id)
        } else {
            resolvedRules = nil
        }
        if let resolvedRules, !resolvedRules.effectiveEnabled {
            return .refuseOutOfScope(bundleID: scopeContext?.bundleID)
        }
        if let scopeContext {
            let groupApplies = resolvedRules?.appliesTo(context: scopeContext) ?? true
            let snippetApplies = snippet.appliesTo(context: scopeContext)
            if !groupApplies || !snippetApplies {
                return .refuseOutOfScope(bundleID: scopeContext.bundleID)
            }
        }
        return .allow
    }
}
