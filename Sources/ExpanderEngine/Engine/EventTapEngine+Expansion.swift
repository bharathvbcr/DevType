import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Deferred expand, AI transform and inject.
extension EventTapEngine {
    /// Off-callback expand: AX gates, macro resolve / fill-in, inject plan, then inject-owned lifetime.
    /// On refuse after swallow, reinjects the trigger key (InjectionPlanner contract).
    func performDeferredExpand(
        snippet: SnippetModel,
        additionalCandidates: [SnippetModel] = [],
        typedTrigger: String? = nil,
        triggerUTF16Length: Int,
        lastEventUTF16Count: Int,
        swallowed: SwallowedKey,
        terminator: String,
        eraseCountOverride: Int?,
        erasePlan: ErasePlan,
        armedFocusPID: pid_t?,
        /// Characters typed after the trigger while the match was held. They are inside
        /// `erasePlan`, so they must be re-appended to the injected text or they vanish.
        textSuffix: String = "",
        /// Enhancement plan 1.4: the case of the trigger as typed, for both render passes.
        caseShape: TriggerCaseShape = .asWritten,
        /// Named and positional captures extracted from a regex trigger match.
        captures: [String: String] = [:],
        /// Non-nil when a URL-scoped candidate matched on a cold browser URL cache miss and must be
        /// verified on `processingQueue` before erasing any text.
        pendingURLContext: FrontmostContext? = nil,
        /// Optional per-app `ExpansionPolicy` override cached in `FrontmostContext`.
        expansionPolicyOverride: ExpansionPolicy? = nil,
        /// Monotonic timestamp stamped when the tap callback matched the trigger.
        tapMatchedAt: TimeInterval? = nil
    ) {
        let env = expansionEnvironment
        let trace = ExpansionTraceRecorder(
            tapMatchedAt: tapMatchedAt ?? env.monotonicNow(),
            clock: env.monotonicNow
        )
        let quiescence = inputClock.arm()

        var survivingCandidates: [SnippetModel] = additionalCandidates.isEmpty
            ? [snippet]
            : [snippet] + additionalCandidates

        if let pendingURLContext {
            trace.beginURLVerify()
            let result = browserURLBridge.resolveBlocking(
                key: pendingURLContext.urlCacheKey,
                bundleID: pendingURLContext.bundleID
            )
            trace.endURLVerify()
            let resolvedURL = result.resolvedURL
            if let resolvedURL, let cacheKey = pendingURLContext.urlCacheKey {
                contextLock.lock()
                if _frontmostContext.urlCacheKey == cacheKey {
                    _frontmostContext.browserURL = resolvedURL
                }
                contextLock.unlock()
            }
            survivingCandidates = survivingCandidates.filter { candidate in
                candidate.appliesTo(
                    bundleID: pendingURLContext.bundleID,
                    windowTitle: pendingURLContext.windowTitle,
                    browserURL: resolvedURL,
                    allowPendingURL: false
                )
            }
            if survivingCandidates.isEmpty {
                refuseAfterSwallow(
                    reason: "URL scope mismatch — expand aborted",
                    drop: .urlScopeMismatch,
                    erasePlan: erasePlan,
                    swallowed: swallowed,
                    trace: trace
                )
                return
            }
        }

        // AX / AppKit / Secure Input must run on main (avoid off-main IPC flake + nested main.sync).
        // §8.3: this caller is off main, so it owns the focus-query retry — each attempt hops to
        // main, and the settle between them sleeps here on `processingQueue`, never on main.
        let mainProbe = env.focusRetry.run({ attempt in Self.runOnMainSync { () -> (
            decision: AXContextChecker.ExpandGateDecision,
            secureInput: Bool,
            currentPID: pid_t?,
            refuseContext: PermissionCoordinator.InjectRefuseProvenance?
        ) in
            let snapshot = env.permissionSnapshot()
            let decision = env.evaluateExpandGate(
                snapshot.canUseAX,
                snapshot.canPostEvents,
                env.queryFocusedElement(attempt)
            )
            let secureInput = env.secureInputActive()
            trace.markAXGateCompleted()
            let currentPID = env.frontmostPID()
            let refuseContext: PermissionCoordinator.InjectRefuseProvenance?
            if secureInput {
                refuseContext = .capture(
                    reason: AXContextChecker.secureInputActiveReason,
                    decision: decision
                )
            } else if decision.shouldBlock {
                refuseContext = .capture(reason: decision.reason, decision: decision)
            } else {
                refuseContext = nil
            }
            return (decision, secureInput, currentPID, refuseContext)
        } }, retryIf: { AXContextChecker.shouldRetryFocusQuery($0.decision.focus) })

        if mainProbe.secureInput {
            refuseAfterSwallow(
                reason: AXContextChecker.secureInputActiveReason,
                drop: .secureInputLive,
                erasePlan: erasePlan,
                swallowed: swallowed,
                refuseContext: mainProbe.refuseContext,
                trace: trace
            )
            return
        }

        if mainProbe.decision.shouldBlock {
            refuseAfterSwallow(
                reason: mainProbe.decision.reason,
                drop: .gateRefused,
                erasePlan: erasePlan,
                swallowed: swallowed,
                refuseContext: mainProbe.refuseContext,
                trace: trace
            )
            return
        }

        if let armedFocusPID, mainProbe.currentPID != armedFocusPID {
            refuseAfterSwallow(
                reason: "Focus moved — expand aborted",
                drop: .focusMoved,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }

        if case .abort = inputClock.decide(quiescence) {
            refuseAfterSwallow(
                reason: "User input after arm — expand aborted",
                drop: .userInputAfterArm,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }

        let effectiveTypedTrigger = typedTrigger ?? erasePlan.expectedText
        if survivingCandidates.count >= 2,
           triggerConflictPickerEnabledProvider(),
           let presenter = presentTriggerConflictPicker {
            trace.cancel()
            let candidatesToPresent = survivingCandidates
            let triggerLabel = effectiveTypedTrigger ?? survivingCandidates[0].triggerKeyword
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                presenter(triggerLabel, candidatesToPresent, armedFocusPID) { chosen, focusRestored in
                    self.processingQueue.async {
                        guard let chosen else {
                            let reinjectKey: SwallowedKey = focusRestored ? swallowed : .notSwallowed
                            let reason = focusRestored
                                ? "Trigger conflict picker cancelled"
                                : "Trigger conflict picker cancelled (target focus unavailable)"
                            self.refuseAfterSwallow(
                                reason: reason,
                                drop: .conflictPickerCancelled,
                                erasePlan: erasePlan,
                                swallowed: reinjectKey
                            )
                            return
                        }
                        guard focusRestored else {
                            self.refuseAfterSwallow(
                                reason: "Trigger conflict picker target focus did not return",
                                drop: .conflictPickerCancelled,
                                erasePlan: erasePlan,
                                swallowed: .notSwallowed
                            )
                            return
                        }
                        // Re-arm quiescence after panel close so the picker's selection key does
                        // not abort the chosen expansion.
                        let postPickerQuiescence = self.inputClock.arm()
                        let chosenCaseShape = TriggerCaseShape.forExpansion(
                            of: chosen,
                            typedTrigger: effectiveTypedTrigger
                        )
                        self.continueDeferredExpandAfterSelection(
                            snippet: chosen,
                            triggerUTF16Length: triggerUTF16Length,
                            lastEventUTF16Count: lastEventUTF16Count,
                            swallowed: swallowed,
                            terminator: terminator,
                            eraseCountOverride: eraseCountOverride,
                            erasePlan: erasePlan,
                            quiescence: postPickerQuiescence,
                            armedFocusPID: armedFocusPID,
                            textSuffix: textSuffix,
                            caseShape: chosenCaseShape,
                            captures: captures,
                            gateFocus: nil,
                            expansionPolicyOverride: expansionPolicyOverride,
                            trace: nil,
                            env: env
                        )
                    }
                }
            }
            return
        }

        let selectedSnippet = survivingCandidates[0]
        let resolvedCaseShape = selectedSnippet.id == snippet.id
            ? caseShape
            : TriggerCaseShape.forExpansion(of: selectedSnippet, typedTrigger: effectiveTypedTrigger)
        continueDeferredExpandAfterSelection(
            snippet: selectedSnippet,
            triggerUTF16Length: triggerUTF16Length,
            lastEventUTF16Count: lastEventUTF16Count,
            swallowed: swallowed,
            terminator: terminator,
            eraseCountOverride: eraseCountOverride,
            erasePlan: erasePlan,
            quiescence: quiescence,
            armedFocusPID: armedFocusPID,
            textSuffix: textSuffix,
            caseShape: resolvedCaseShape,
            captures: captures,
            gateFocus: mainProbe.decision.focus.element,
            expansionPolicyOverride: expansionPolicyOverride,
            trace: trace,
            env: env
        )
    }

    private func continueDeferredExpandAfterSelection(
        snippet: SnippetModel,
        triggerUTF16Length: Int,
        lastEventUTF16Count: Int,
        swallowed: SwallowedKey,
        terminator: String,
        eraseCountOverride: Int?,
        erasePlan: ErasePlan,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?,
        textSuffix: String,
        caseShape: TriggerCaseShape,
        captures: [String: String],
        gateFocus: AXUIElement?,
        expansionPolicyOverride: ExpansionPolicy?,
        trace: ExpansionTraceRecorder?,
        env: ExpansionEnvironment
    ) {
        // Typed AI transform: erase the trigger under fresh gates, end expansion immediately,
        // then hand off to the panel off-pipeline. Never hold `_isExpanding` across the model call.
        if !snippet.aiTransform.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            trace?.cancel()
            let clipboardSnapshot = readClipboardIfBoardFree(env: env)
            handleTypedAITransformExpand(
                snippet: snippet,
                erasePlan: erasePlan,
                swallowed: swallowed,
                quiescence: quiescence,
                armedFocusPID: armedFocusPID,
                clipboardSnapshot: clipboardSnapshot
            )
            return
        }

        let lookup = matchSnapshot.nestedResolver.lookup

        let nestedBudget = MacroParser.NestedSnippetBudget()
        let nestedResolved = MacroRenderer.resolveMustacheNested(
            MacroParser.resolveNested(snippet.replacementText, lookup: lookup, budget: nestedBudget),
            lookup: lookup,
            budget: nestedBudget
        )
        let selectedText: String
        if MacroRenderer.referencesSelection(inResolvedContent: nestedResolved, captures: captures),
           env.isSelectionCachingEnabled(),
           let cached = env.consumeCachedSelection(gateFocus),
           cached.count <= SelectionReader.maxSelectionCharacters {
            selectedText = cached
        } else {
            selectedText = ""
        }
        let scriptCommands: [ScriptCommandDescriptor]
        switch ScriptMacroExtractor.executionPlan(ownContent: snippet.replacementText, nestedResolved: nestedResolved) {
        case .none:
            scriptCommands = []
        case .run(let commands):
            scriptCommands = commands
        case .refusedNestedExecutable:
            refuseAfterSwallow(
                reason: "Shell/script macro comes from a nested snippet",
                drop: .renderFailed,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            notifyScriptMacroHint(titleKey: "script.toast.blocked.title", messageKey: "script.error.nested")
            return
        }
        if !scriptCommands.isEmpty {
            guard validateScriptExecutionAllowed(
                snippet: snippet,
                commands: scriptCommands,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            ) else {
                return
            }
        }

        let needsClipboard = MacroRenderer.referencesClipboard(inResolvedContent: nestedResolved, captures: captures)
        let needsBrowserURL = MacroRenderer.referencesBrowserURL(inResolvedContent: nestedResolved, captures: captures)
        let contextSnapshot = resolveExpansionContextSnapshot(needsBrowserURL: needsBrowserURL, env: env)
        let hasFillIn: Bool
        if needsClipboard,
           nestedResolved.utf16.prefix(MacroDocument.maximumUTF16 + 1).count <= MacroDocument.maximumUTF16 {
            hasFillIn = MacroParser.hasFillIns(MacroParser.parse(nestedResolved))
        } else {
            hasFillIn = false
        }

        // Defer clipboard macro rendering until after `BoardHoldOff.untilFree` completes inside
        // `TextInjectionPipeline.injectOnMain`, so back-to-back expansions never read DevType's
        // own in-flight paste payload.
        if needsClipboard, !hasFillIn, scriptCommands.isEmpty {
            finishDeferredClipboardInject(
                snippet: snippet,
                triggerUTF16Length: triggerUTF16Length,
                lastEventUTF16Count: lastEventUTF16Count,
                swallowed: swallowed,
                terminator: terminator,
                eraseCountOverride: eraseCountOverride,
                erasePlan: erasePlan,
                selectedText: selectedText,
                quiescence: quiescence,
                armedFocusPID: armedFocusPID,
                textSuffix: textSuffix,
                gateFocus: gateFocus,
                trace: trace,
                triggerCaseShape: caseShape,
                captures: captures,
                contextSnapshot: contextSnapshot,
                expansionPolicyOverride: expansionPolicyOverride
            )
            return
        }

        let clipboardSnapshot: String? = needsClipboard
            ? readClipboardIfBoardFree(env: env, trace: trace)
            : nil
        let renderContext = MacroRenderContext(
            clipboardText: clipboardSnapshot ?? "",
            selectedText: selectedText,
            captures: captures,
            contextSnapshot: contextSnapshot
        )

        let firstPass = MacroRenderer.expand(
            content: snippet.replacementText,
            fillValues: [:],
            lookup: lookup,
            clipboardText: clipboardSnapshot,
            context: renderContext,
            caseShape: caseShape
        )
        trace?.markMacroRenderCompleted()

        if firstPass.needsFillIn {
            trace?.cancel()
            let fields = firstPass.fillFields
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let targetApp = armedFocusPID.flatMap { NSRunningApplication(processIdentifier: $0) }
                    ?? NSWorkspace.shared.frontmostApplication
                let presenter = self.presentFillIn
                guard let presenter else {
                    self.refuseAfterSwallow(
                        reason: "Fill-in required but no presenter wired",
                        drop: .fillInAborted,
                        erasePlan: erasePlan,
                        swallowed: swallowed
                    )
                    return
                }
                let preview: ([Int: String]) -> FillInPreview = { values in
                    MacroRenderer.preview(
                        content: snippet.replacementText,
                        fillValues: values,
                        lookup: lookup,
                        clipboardText: clipboardSnapshot,
                        context: renderContext,
                        caseShape: caseShape
                    )
                }
                let resolvedTargetPID = armedFocusPID ?? targetApp?.processIdentifier
                presenter(snippet.displayTitle, fields, preview) { values in
                    guard let values else {
                        Self.reactivateFillInTarget(
                            targetPID: resolvedTargetPID,
                            isTerminated: { targetApp?.isTerminated ?? true },
                            activate: { targetApp?.activate() },
                            completion: { outcome in
                                self.processingQueue.async {
                                    let reinjectKey: SwallowedKey
                                    let reason: String
                                    switch outcome {
                                    case .restored:
                                        reinjectKey = swallowed
                                        reason = "Fill-in cancelled"
                                    case .unavailable(let cause):
                                        reinjectKey = .notSwallowed
                                        reason = "Fill-in cancelled (target focus unavailable: \(cause.reason))"
                                    }
                                    self.refuseAfterSwallow(
                                        reason: reason,
                                        drop: .fillInAborted,
                                        erasePlan: erasePlan,
                                        swallowed: reinjectKey
                                    )
                                }
                            }
                        )
                        return
                    }
                    // When the user pinned the fill-in panel and switched to another app to
                    // copy values, closing the panel returns focus to that other app instead
                    // of the original target. Reactivate the captured target app with AX focus
                    // settlement and fail closed if focus never returns.
                    Self.reactivateFillInTarget(
                        targetPID: resolvedTargetPID,
                        isTerminated: { targetApp?.isTerminated ?? true },
                        activate: { targetApp?.activate() },
                        completion: { outcome in
                            self.processingQueue.async {
                                if case .unavailable(let cause) = outcome {
                                    self.refuseAfterSwallow(
                                        reason: "Fill-in target focus did not return: \(cause.reason)",
                                        drop: .focusMoved,
                                        erasePlan: erasePlan,
                                        swallowed: .notSwallowed
                                    )
                                    return
                                }
                                // Double-arm quiescence on panel close (panel Return must not abort).
                                let postPanel = self.inputClock.arm()
                                if !scriptCommands.isEmpty {
                                    let activeExecution = Self.activeScriptExecution(
                                        for: nestedResolved,
                                        approvedCommands: scriptCommands,
                                        fillValues: values
                                    )
                                    if !activeExecution.commands.isEmpty {
                                        self.executeScriptMacrosAndInject(
                                            snippet: snippet,
                                            commands: activeExecution.commands,
                                            fillValues: values,
                                            fillInputs: activeExecution.fillInputs,
                                            lookup: lookup,
                                            clipboardSnapshot: clipboardSnapshot,
                                            renderContext: renderContext,
                                            caseShape: caseShape,
                                            triggerUTF16Length: triggerUTF16Length,
                                            lastEventUTF16Count: lastEventUTF16Count,
                                            swallowed: swallowed,
                                            terminator: terminator,
                                            eraseCountOverride: eraseCountOverride,
                                            erasePlan: erasePlan,
                                            quiescence: postPanel,
                                            armedFocusPID: armedFocusPID,
                                            textSuffix: textSuffix,
                                            expansionPolicyOverride: expansionPolicyOverride
                                        )
                                        return
                                    }
                                }
                                let resolved = MacroRenderer.expand(
                                    content: snippet.replacementText,
                                    fillValues: values,
                                    lookup: lookup,
                                    clipboardText: clipboardSnapshot,
                                    context: renderContext,
                                    caseShape: caseShape
                                )
                                self.finishDeferredInject(
                                    snippet: snippet,
                                    triggerUTF16Length: triggerUTF16Length,
                                    lastEventUTF16Count: lastEventUTF16Count,
                                    swallowed: swallowed,
                                    terminator: terminator,
                                    eraseCountOverride: eraseCountOverride,
                                    erasePlan: erasePlan,
                                    resolved: resolved,
                                    clipboardSnapshot: clipboardSnapshot,
                                    quiescence: postPanel,
                                    armedFocusPID: armedFocusPID,
                                    textSuffix: textSuffix,
                                    fillValues: values,
                                    renderContext: renderContext,
                                    caseShape: caseShape,
                                    captures: captures,
                                    expansionPolicyOverride: expansionPolicyOverride
                                )
                            }
                        }
                    )
                }
            }
            return
        }

        if !scriptCommands.isEmpty {
            executeScriptMacrosAndInject(
                snippet: snippet,
                commands: scriptCommands,
                fillValues: [:],
                lookup: lookup,
                clipboardSnapshot: clipboardSnapshot,
                renderContext: renderContext,
                caseShape: caseShape,
                triggerUTF16Length: triggerUTF16Length,
                lastEventUTF16Count: lastEventUTF16Count,
                swallowed: swallowed,
                terminator: terminator,
                eraseCountOverride: eraseCountOverride,
                erasePlan: erasePlan,
                quiescence: quiescence,
                armedFocusPID: armedFocusPID,
                textSuffix: textSuffix,
                expansionPolicyOverride: expansionPolicyOverride,
                trace: trace
            )
            return
        }

        finishDeferredInject(
            snippet: snippet,
            triggerUTF16Length: triggerUTF16Length,
            lastEventUTF16Count: lastEventUTF16Count,
            swallowed: swallowed,
            terminator: terminator,
            eraseCountOverride: eraseCountOverride,
            erasePlan: erasePlan,
            resolved: firstPass,
            clipboardSnapshot: clipboardSnapshot,
            quiescence: quiescence,
            armedFocusPID: armedFocusPID,
            textSuffix: textSuffix,
            // §2.2: no panel came between the gate and the inject, so the element the gate
            // approved is the target. The fill-in and conflict-picker paths re-resolve: focus left
            // for the panel.
            gateFocus: gateFocus,
            trace: trace,
            renderContext: renderContext,
            caseShape: caseShape,
            captures: captures,
            expansionPolicyOverride: expansionPolicyOverride
        )
    }

    /// Off-pipeline typed AI path: fresh Secure Input + AX gates, selection cache, guarded erase,
    /// `endExpansion`, then `presentAITransform` on main. Model work must not run under `_isExpanding`.
    private func handleTypedAITransformExpand(
        snippet: SnippetModel,
        erasePlan: ErasePlan,
        swallowed: SwallowedKey,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?,
        clipboardSnapshot: String?
    ) {
        guard let kind = AITransformKind.named(snippet.aiTransform) else {
            refuseAfterSwallow(
                reason: "Unknown AI transform kind",
                drop: .aiTransformRefused,
                erasePlan: erasePlan,
                swallowed: swallowed
            )
            return
        }

        // For `.custom` the snippet body *is* the prompt — the kind contributes only a wrapper
        // that defers to it. A blank body is therefore not a transform, and refusing here (before
        // the guarded erase, alongside the unknown-kind guard) is what keeps the user's trigger
        // on screen instead of erasing it to run the model on nothing. `AITextTransformer`
        // refuses the same case for callers that get this far.
        guard kind == .custom else {
            continueTypedAITransformExpand(
                kind: kind,
                customInstructions: nil,
                erasePlan: erasePlan,
                swallowed: swallowed,
                quiescence: quiescence,
                armedFocusPID: armedFocusPID
            )
            return
        }

        let lookup = matchSnapshot.nestedResolver.lookup
        switch AIPromptTemplateRenderer.prepare(
            template: snippet.replacementText,
            lookup: lookup,
            clipboardText: clipboardSnapshot
        ) {
        case .ready(let expandedInstructions):
            continueTypedAITransformExpand(
                kind: kind,
                customInstructions: expandedInstructions,
                erasePlan: erasePlan,
                swallowed: swallowed,
                quiescence: quiescence,
                armedFocusPID: armedFocusPID
            )
        case .empty:
            refuseAfterSwallow(
                reason: "Custom AI transform has no instructions",
                drop: .aiTransformRefused,
                erasePlan: erasePlan,
                swallowed: swallowed
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.presentAITransformHint?(
                    Self.aiRefusedHintTitleKey,
                    Self.aiCustomInstructionsMissingHintKey
                )
            }
        case .failed(let failure):
            refuseAfterSwallow(
                reason: failure.message,
                drop: .renderFailed,
                erasePlan: erasePlan,
                swallowed: swallowed
            )
        case .needsFillIn(let fields, let renderContext):
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let targetApp = armedFocusPID.flatMap { NSRunningApplication(processIdentifier: $0) }
                    ?? NSWorkspace.shared.frontmostApplication
                guard let presenter = self.presentFillIn else {
                    self.processingQueue.async {
                        self.refuseAfterSwallow(
                            reason: "Fill-in required but no presenter wired",
                            drop: .fillInAborted,
                            erasePlan: erasePlan,
                            swallowed: swallowed
                        )
                    }
                    return
                }
                let preview: ([Int: String]) -> FillInPreview = { values in
                    AIPromptTemplateRenderer.preview(
                        template: snippet.replacementText,
                        fillValues: values,
                        lookup: lookup,
                        clipboardText: clipboardSnapshot,
                        context: renderContext
                    )
                }
                let resolvedTargetPID = armedFocusPID ?? targetApp?.processIdentifier
                presenter(snippet.displayTitle, fields, preview) { values in
                    guard let values else {
                        Self.reactivateFillInTarget(
                            targetPID: resolvedTargetPID,
                            isTerminated: { targetApp?.isTerminated ?? true },
                            activate: { targetApp?.activate() },
                            completion: { outcome in
                                self.processingQueue.async {
                                    let reinjectKey: SwallowedKey
                                    let reason: String
                                    switch outcome {
                                    case .restored:
                                        reinjectKey = swallowed
                                        reason = "Fill-in cancelled"
                                    case .unavailable(let cause):
                                        reinjectKey = .notSwallowed
                                        reason = "Fill-in cancelled (target focus unavailable: \(cause.reason))"
                                    }
                                    self.refuseAfterSwallow(
                                        reason: reason,
                                        drop: .fillInAborted,
                                        erasePlan: erasePlan,
                                        swallowed: reinjectKey
                                    )
                                }
                            }
                        )
                        return
                    }
                    Self.reactivateFillInTarget(
                        targetPID: resolvedTargetPID,
                        isTerminated: { targetApp?.isTerminated ?? true },
                        activate: { targetApp?.activate() },
                        completion: { outcome in
                            self.processingQueue.async {
                                if case .unavailable(let cause) = outcome {
                                    self.refuseAfterSwallow(
                                        reason: "Fill-in target focus did not return: \(cause.reason)",
                                        drop: .focusMoved,
                                        erasePlan: erasePlan,
                                        swallowed: .notSwallowed
                                    )
                                    return
                                }
                                let postPanel = self.inputClock.arm()
                                switch AIPromptTemplateRenderer.resolve(
                                    template: snippet.replacementText,
                                    fillValues: values,
                                    lookup: lookup,
                                    clipboardText: clipboardSnapshot,
                                    context: renderContext
                                ) {
                                case .ready(let expandedInstructions):
                                    self.continueTypedAITransformExpand(
                                        kind: kind,
                                        customInstructions: expandedInstructions,
                                        erasePlan: erasePlan,
                                        swallowed: swallowed,
                                        quiescence: postPanel,
                                        armedFocusPID: armedFocusPID
                                    )
                                case .empty:
                                    self.refuseAfterSwallow(
                                        reason: "Custom AI transform has no instructions",
                                        drop: .aiTransformRefused,
                                        erasePlan: erasePlan,
                                        swallowed: swallowed
                                    )
                                    DispatchQueue.main.async { [weak self] in
                                        guard let self else { return }
                                        self.presentAITransformHint?(
                                            Self.aiRefusedHintTitleKey,
                                            Self.aiCustomInstructionsMissingHintKey
                                        )
                                    }
                                case .failed(let failure):
                                    self.refuseAfterSwallow(
                                        reason: failure.message,
                                        drop: .renderFailed,
                                        erasePlan: erasePlan,
                                        swallowed: swallowed
                                    )
                                }
                            }
                        }
                    )
                }
            }
        }
    }

    private func continueTypedAITransformExpand(
        kind: AITransformKind,
        customInstructions: String?,
        erasePlan: ErasePlan,
        swallowed: SwallowedKey,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?
    ) {

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            // §8.3: the asynchronous focus query keeps the `.cannotComplete` retry on this main-
            // thread path by scheduling it; the gate and the guarded erase then share that one
            // resolution (§2.2) instead of each asking AX again. Everything after it — the
            // quiescence check included — runs once focus is known, so a scheduled retry cannot
            // let input typed during the settle slip past the gate.
            AXContextChecker.shared.queryFocusedElement { focus in
                if case .abort = self.inputClock.decide(quiescence) {
                    self.refuseAfterSwallow(
                        reason: "User input after arm — expand aborted",
                        drop: .userInputAfterArm,
                        erasePlan: erasePlan,
                        swallowed: swallowed
                    )
                    return
                }

                // Re-check gates live — SecureInputMonitor's 350ms poll is stale; passwords must
                // never reach the model.
                let snapshot = PermissionCoordinator.shared.cachedSnapshot
                let decision = AXContextChecker.shared.evaluateExpandGate(
                    canUseAX: snapshot.canUseAX,
                    canPostEvents: snapshot.canPostEvents,
                    focus: focus
                )
                let secureInput = AXContextChecker.isSecureEventInputEnabledLive()
                let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

                if secureInput {
                    self.refuseAfterSwallow(
                        reason: AXContextChecker.secureInputActiveReason,
                        drop: .secureInputLive,
                        erasePlan: erasePlan,
                        swallowed: swallowed,
                        refuseContext: .capture(
                            reason: AXContextChecker.secureInputActiveReason,
                            decision: decision
                        )
                    )
                    return
                }
                if decision.shouldBlock {
                    self.refuseAfterSwallow(
                        reason: decision.reason,
                        drop: .gateRefused,
                        erasePlan: erasePlan,
                        swallowed: swallowed,
                        refuseContext: .capture(reason: decision.reason, decision: decision)
                    )
                    return
                }
                if let armedFocusPID, currentPID != armedFocusPID {
                    self.refuseAfterSwallow(
                        reason: "Focus moved — expand aborted",
                        drop: .focusMoved,
                        erasePlan: erasePlan,
                        swallowed: swallowed
                    )
                    return
                }

                // Consume is single-use so a second trigger cannot reuse the same stale text.
                // Same-element check (CFEqual) makes the longer TTL safe.
                let weakAXBlocked = SelectionMonitor.shared.hasWeakAXBlockedSelection()
                // The element comes from the focus resolution this closure already holds (§2.2) —
                // `consumeSelection` runs no AX query of its own on this main-thread path.
                guard let selection = SelectionMonitor.shared.consumeSelection(
                    focusedElement: focus.element
                ) else {
                    self.refuseAfterSwallow(
                        reason: weakAXBlocked ? "AI selection weak-AX" : "AI selection unavailable",
                        drop: .aiTransformRefused,
                        erasePlan: erasePlan,
                        swallowed: swallowed
                    )
                    let hintKey = weakAXBlocked
                        ? Self.aiWeakAXHintKey
                        : Self.aiSelectionUnavailableHintKey
                    self.presentAITransformHint?(Self.aiSelectionHintTitleKey, hintKey)
                    return
                }
                guard SelectionReplacementGuard.triggerReplacedSelection(
                    selection.range,
                    caret: focus.element.flatMap { DeliveryVerifier.selectedRange(for: $0) },
                    triggerUTF16Count: erasePlan.utf16Count
                ) else {
                    self.refuseAfterSwallow(
                        reason: "AI selection was already replaced before the trigger",
                        drop: .aiTransformRefused,
                        erasePlan: erasePlan,
                        swallowed: swallowed
                    )
                    self.presentAITransformHint?(
                        Self.aiSelectionHintTitleKey,
                        Self.aiSelectionUnavailableHintKey
                    )
                    return
                }

                guard self.presentAITransform != nil else {
                    self.refuseAfterSwallow(
                        reason: "AI transform required but no presenter wired",
                        drop: .aiTransformRefused,
                        erasePlan: erasePlan,
                        swallowed: swallowed
                    )
                    return
                }

                let restoreOnCancel: String? = {
                    guard let expected = erasePlan.expectedText, !expected.isEmpty else { return nil }
                    return expected
                }()

                // This path owns no claimed inject operation, so its first write claims the
                // mutation itself, at the moment the first backspace is about to be posted (the
                // executor asks before each pair; only the first ask is a claim, and nothing
                // before it — the precondition's reads and settle — touches the field): a hold
                // that surrendered before it is refused here (the keys are already back in the
                // field, terminator first), and one that surrenders after cannot abandon an
                // erase that has begun.
                var mutationClaimed = false
                let claimMutation: () -> Bool = {
                    if mutationClaimed { return true }
                    mutationClaimed = self.pipeline.beginUnclaimedMutation()
                    return mutationClaimed
                }
                EraseExecutor.shared.performGuardedErase(
                    plan: erasePlan, focus: .resolved(focus.element), postingContinue: claimMutation
                ) { [weak self] erased in
                    guard let self else { return }
                    if !erased {
                        self.refuseAfterSwallow(
                            reason: "AI trigger erase failed",
                            drop: .aiTransformRefused,
                            erasePlan: erasePlan,
                            swallowed: swallowed
                        )
                        return
                    }
                    // Expansion ends here — panel owns the rest. Do not hold `_isExpanding`.
                    self.endExpansion()
                    let sourceApp = NSWorkspace.shared.frontmostApplication
                    let selectedText = selection.text
                    guard let presenter = self.presentAITransform else {
                        DevTypeLog.eventTap.error(
                            "[EventTap] AI transform presenter cleared after erase — trigger already removed"
                        )
                        return
                    }
                    presenter(selectedText, kind, sourceApp, customInstructions, restoreOnCancel)
                }
            }
        }
    }

    /// Expands a snippet chosen from the non-activating caret-anchored trigger autocomplete popup,
    /// looking up the `SnippetModel` in the current `SnippetMatchSnapshot` by `snippetID`.
    ///
    /// Erases only `typedPrefix` (the partial prefix sitting left of the caret) and routes through
    /// `performDeferredExpand` + `TextInjectionPipeline` so macros, fill-ins, and undo-expansion
    /// behave identically to normal typed trigger expansion.
    ///
    /// `acceptedInput` is armed when the accept key is swallowed. Input that reached the field after
    /// it, before this claims the pipeline, sits between the prefix and the caret, so it aborts.
    @discardableResult
    public func expandFromTriggerAutocomplete(
        snippetID: UUID,
        typedPrefix: String,
        focusPID: pid_t? = nil,
        context: FrontmostContext? = nil,
        acceptedInput: InputQuiescenceGuard? = nil
    ) -> Bool {
        guard let snippet = matchSnapshot.snippets.first(where: { $0.id == snippetID }) else {
            return false
        }
        return expandFromTriggerAutocomplete(
            snippet: snippet,
            typedPrefix: typedPrefix,
            focusPID: focusPID,
            context: context,
            acceptedInput: acceptedInput
        )
    }

    /// Expands `snippet` in place by erasing `typedPrefix` from the active field and injecting
    /// through `performDeferredExpand` + `TextInjectionPipeline`, preserving macros, fill-ins,
    /// and undo-expansion.
    @discardableResult
    public func expandFromTriggerAutocomplete(
        snippet: SnippetModel,
        typedPrefix: String,
        focusPID: pid_t? = nil,
        context: FrontmostContext? = nil,
        acceptedInput: InputQuiescenceGuard? = nil
    ) -> Bool {
        guard snippet.enabled, snippet.isTypedTriggerExpandable, !snippet.isSecret else {
            return false
        }
        guard !typedPrefix.isEmpty else {
            return false
        }
        guard !liveSecureInputProbe() else {
            notifyExpansionRefused(.secureInputLive)
            return false
        }

        // `context` is the app the list was built for. The rules are judged against the live one:
        // its window title or address may have changed while the popup was open.
        let effectiveContext = frontmostContext
        if let context, context.processID != effectiveContext.processID {
            return false
        }
        guard !effectiveContext.isMuted else {
            return false
        }

        // The same site and scope rules as a typed trigger, including the check of an address that
        // is not cached yet, which `performDeferredExpand` makes before it erases anything.
        let matchState = matchSnapshot
        let scopeContext = scopeMatchContext(for: effectiveContext, snapshot: matchState)
        guard snippet.appliesTo(
            context: scopeContext,
            compiledScope: matchState.compiledScopeRules[snippet.id]
        ) else {
            return false
        }
        let pendingURLContext = snippet.requiresDeferredURLVerification(for: scopeContext)
            ? effectiveContext
            : nil

        let snapshot = expansionEnvironment.permissionSnapshot()
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: effectiveContext.isTerminal
        )
        guard EventTapEngine.shouldSwallowTrigger(plan: plan) else {
            notifyExpansionRefused(.plannerRefused)
            return false
        }

        // Cancel any held ambiguous short trigger before claiming the inject pipeline.
        _ = heldCoordinator.cancelAll(reason: .longerTriggerWon)

        guard tryBeginExpansion() else {
            return false
        }

        // Checked after the claim: from here on, new keys are held as type-ahead instead of
        // reaching the field.
        if let acceptedInput, case .abort = inputClock.decide(acceptedInput) {
            endExpansion()
            return false
        }

        resetBuffer()

        // The acceptance key (Tab / Return / ⌘1–⌘9) was swallowed on the tap thread, so only
        // `typedPrefix` sits left of the caret in the active field.
        let erasePlan = ErasePlan(
            text: typedPrefix,
            caseInsensitive: !snippet.isCaseSensitive
        )
        let resolvedPID = focusPID ?? effectiveContext.processID
        let tapMatchedAt = expansionEnvironment.monotonicNow()
        let expansionPolicyOverride = effectiveContext.expansionPolicyOverride

        processingQueue.async { [weak self] in
            self?.performDeferredExpand(
                snippet: snippet,
                additionalCandidates: [],
                typedTrigger: typedPrefix,
                triggerUTF16Length: typedPrefix.utf16.count,
                lastEventUTF16Count: 0,
                swallowed: .notSwallowed,
                terminator: "",
                eraseCountOverride: nil,
                erasePlan: erasePlan,
                armedFocusPID: resolvedPID,
                textSuffix: "",
                caseShape: TriggerCaseShape.forExpansion(of: snippet, typedTrigger: typedPrefix),
                captures: [:],
                pendingURLContext: pendingURLContext,
                expansionPolicyOverride: expansionPolicyOverride,
                tapMatchedAt: tapMatchedAt
            )
        }
        return true
    }

    /// Whether text meant for the app `sourcePID` may go to whatever has focus now. A caller that
    /// named no app asked for the focused one.
    public static func isInsertTargetFrontmost(sourcePID: pid_t?, frontmostPID: pid_t?) -> Bool {
        sourcePID == nil || sourcePID == frontmostPID
    }

    /// Inject an AI transform result without erasing again (trigger erase already happened, or
    /// hotkey path replaces the live selection via paste). Always passes `erasePlan: .empty`
    /// and `secureClipboardPaste: true` — do not rely on `eraseCountOverride: 0` alone.
    ///
    /// `origin` must be declared so the prompt-leak guard knows whether this payload is
    /// model output (checked against the full static prompt corpus, refused on match) or
    /// authored text (never blocked). The only current caller restores an erased trigger
    /// on cancel; a future caller passing model output cannot forget the check.
    public func injectAITransformResult(
        text: String,
        snippet: SnippetModel? = nil,
        sourceApp: NSRunningApplication? = nil,
        origin: AIPromptLeakGuard.PayloadOrigin,
        completion: (() -> Void)? = nil
    ) {
        switch origin {
        case .aiResult(let sourceSelection):
            let verdict = AIPromptLeakGuard.injectionVerdict(payload: text, exempting: sourceSelection)
            guard verdict.isClean else {
                DevTypeLog.store.error(
                    "[EventTap] AI inject refused at boundary — prompt leak guard matched"
                )
                AIDiagnosticsStore.shared.recordFailure(
                    kind: "injection-boundary",
                    error: "promptEcho",
                    detail: "result still contained prompt text after generation checks"
                )
                completion?()
                return
            }
        case .authoredText:
            break
        }
        let work = { [weak self] in
            if let sourceApp {
                sourceApp.activate()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard let self else {
                    completion?()
                    return
                }
                guard Self.isInsertTargetFrontmost(
                    sourcePID: sourceApp?.processIdentifier,
                    frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                ) else {
                    DevTypeLog.eventTap.notice("[EventTap] insert dropped — its app is no longer frontmost")
                    completion?()
                    return
                }
                let snapshot = PermissionCoordinator.shared.cachedSnapshot
                let shellLike = AXContextChecker.shared.isFrontmostShellLikeContext(focus: .live)
                guard let plan = self.planAITransformInject(
                    text: text, snapshot: snapshot, shellLike: shellLike,
                    bundleID: self.cachedFrontmostBundleID
                ) else {
                    completion?()
                    return
                }

                let carrier = snippet ?? SnippetModel(
                    title: "AI",
                    triggerKeyword: "",
                    replacementText: text
                )
                let suspension = EventTapEngine.shared.suspendMatching(reason: "aiTransformInject")
                self.pipeline.inject(
                    snippet: carrier,
                    triggerLength: 0,
                    swallowed: .notSwallowed,
                    plan: plan,
                    erasePlan: .empty,
                    preResolvedText: text,
                    secureClipboardPaste: true,
                    completion: { _ in
                        suspension.release()
                        completion?()
                    }
                )
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// The planner's verdict on an AI transform's finished result, or `nil` after a refusal has
    /// been recorded.
    ///
    /// This refusal used to be a log line and a bare `completion?()`: the generated result was
    /// dropped and neither the matched-then-dropped counters nor the inject-outcome ring held any
    /// trace, so a report showed a transform that succeeded with no attempt to deliver it. It now
    /// lands in both, like every other abort of an AI transform (`aiTransformRefused`), with the
    /// planner's own reason on the outcome. No trigger key is owed back here — the trigger was
    /// erased before the model ran — so this is the recording half of `refuseAfterSwallow` only.
    func planAITransformInject(
        text: String,
        snapshot: PermissionSnapshot,
        shellLike: Bool,
        bundleID: String?
    ) -> InjectionPlan? {
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: shellLike,
            needsCursorHID: false,
            isMultiLine: text.contains(where: \.isNewline)
        )
        guard case .refuse(let reason) = plan else { return plan }
        let safeReason = DevTypeLog.boundedPublicIdentifier(reason, label: "injectRefusal")
        DevTypeLog.eventTap.notice(
            "[EventTap] AI inject refused — \(safeReason, privacy: .public)"
        )
        recordMatchDrop(
            reason: MatchDropReason.aiTransformRefused.rawValue,
            trigger: nil,
            bundleID: bundleID
        )
        PermissionCoordinator.shared.recordInjectOutcome(
            .refused(reason),
            refuseContext: nil,
            path: "aiTransformPlannerRefused"
        )
        notifyExpansionRefused(.aiTransformRefused)
        return nil
    }

    func finishDeferredInject(
        snippet: SnippetModel,
        triggerUTF16Length: Int,
        lastEventUTF16Count: Int,
        swallowed: SwallowedKey,
        terminator: String,
        eraseCountOverride: Int?,
        erasePlan: ErasePlan,
        resolved: MacroExpansionResult,
        clipboardSnapshot: String?,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?,
        textSuffix: String = "",
        gateFocus: AXUIElement? = nil,
        trace: ExpansionTraceRecorder? = nil,
        fillValues: [Int: String] = [:],
        renderContext: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:],
        expansionPolicyOverride: ExpansionPolicy? = nil
    ) {
        let env = expansionEnvironment
        if let failure = resolved.failure {
            refuseAfterSwallow(
                reason: failure.message,
                drop: .renderFailed,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }
        // A secret is never typed segment by segment: a Tab between two pieces could land the
        // password in whatever field takes focus. Ordinary snippets run their inline keys in order.
        if resolved.hasInlineKey, snippet.isSecret {
            refuseAfterSwallow(
                reason: TextInjectionPipeline.inlineKeyRefusalMessage,
                drop: .inlineKeyRefused,
                erasePlan: erasePlan,
                swallowed: swallowed,
                refusePath: InjectRefusalKind.inlineKeyRefusalPath,
                trace: trace
            )
            return
        }
        if case .abort = inputClock.decide(quiescence) {
            refuseAfterSwallow(
                reason: "User input after arm — expand aborted",
                drop: .userInputAfterArm,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }

        let mainProbe = Self.runOnMainSync { () -> (currentPID: pid_t?, shellLike: Bool) in
            let currentPID = env.frontmostPID()
            let shellLike = env.isFrontmostShellLikeContext(
                gateFocus.map { .resolved($0) } ?? .live
            )
            return (currentPID, shellLike)
        }

        if let armedFocusPID, mainProbe.currentPID != armedFocusPID {
            refuseAfterSwallow(
                reason: "Focus moved — expand aborted",
                drop: .focusMoved,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }

        let snapshot = env.permissionSnapshot()
        let shellLike = mainProbe.shellLike
        let needsCursor = InjectionPlanner.needsCursorHID(
            cursorOffset: resolved.cursorOffset,
            totalUTF16Length: resolved.text.utf16.count
        )
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: shellLike,
            needsCursorHID: needsCursor,
            isMultiLine: resolved.text.contains(where: \.isNewline),
            hasKeySegments: resolved.hasKeySegments
        )
        if case .refuse(let reason) = plan {
            refuseAfterSwallow(
                reason: reason,
                drop: .plannerRefused,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }

        let lookup = matchSnapshot.nestedResolver.lookup
        let keptDelimiterAction = TextInjectionPipeline.KeptDelimiterAction.plan(
            mode: expansionPolicyOverride?.delimiterMode ?? snippet.resolvedDelimiterMode,
            terminator: terminator,
            swallowed: swallowed,
            cursorOffset: resolved.cursorOffset,
            totalUTF16Length: resolved.text.utf16.count
        )
        let injectedText: String
        let appendedTail: String
        let replayKeptDelimiter: Bool
        switch keptDelimiterAction {
        case .none:
            injectedText = resolved.text + textSuffix
            appendedTail = textSuffix
            replayKeptDelimiter = false
        case .appendText(let kept):
            injectedText = resolved.text + kept + textSuffix
            appendedTail = kept + textSuffix
            replayKeptDelimiter = false
        case .replaySwallowedKey:
            injectedText = resolved.text + textSuffix
            appendedTail = textSuffix
            replayKeptDelimiter = true
        }
        var injectedSegments = resolved.segments
        if !appendedTail.isEmpty {
            if case .text(let lastText, let lastRanges)? = injectedSegments.last {
                injectedSegments[injectedSegments.count - 1] = .text(lastText + appendedTail, literalRanges: lastRanges)
            } else {
                injectedSegments.append(.text(appendedTail))
            }
        }

        pipeline.inject(
            snippet: snippet,
            triggerLength: triggerUTF16Length,
            swallowed: swallowed,
            clipboardOverride: clipboardSnapshot,
            lastEventCharacterCount: lastEventUTF16Count,
            plan: plan,
            terminator: terminator,
            eraseCountOverride: eraseCountOverride,
            erasePlan: erasePlan,
            preResolvedText: injectedText,
            preResolvedCursorOffset: resolved.cursorOffset,
            preResolvedLiteralRanges: resolved.literalRanges,
            preResolvedSegments: injectedSegments,
            trailingKeys: resolved.trailingKeys,
            snippetLookup: lookup,
            fillValues: fillValues,
            renderContext: renderContext,
            caseShape: caseShape,
            captures: captures,
            targetFocus: gateFocus.map { .resolved($0) } ?? .live,
            replayKeptDelimiter: replayKeptDelimiter,
            trace: trace
        ) { [weak self] outcome in
            self?.handlePipelineInjectOutcome(outcome, snippet: snippet)
            self?.endExpansion()
        }
    }

    /// Reads the live clipboard only when `PasteboardBroker` does not hold an active publication
    /// lease, keeping off-pipeline branches (typed AI transforms, fill-in panels, script macros)
    /// from reading DevType's own in-flight paste payload.
    private func readClipboardIfBoardFree(
        env: ExpansionEnvironment,
        trace: ExpansionTraceRecorder? = nil
    ) -> String? {
        let clipboard: String? = Self.runOnMainSync {
            guard self.pipeline.publicationGateRemaining() <= 0 else { return nil }
            return env.clipboardString()
        }
        trace?.markClipboardReadCompleted()
        return clipboard
    }

    /// Resolves an immutable `ExpansionContextSnapshot` on `processingQueue`.
    /// Calls `BrowserURLBridge.resolveBlocking` strictly when the snippet references a URL macro
    /// and `FrontmostContext.browserURL` is nil, bounded by `BrowserURLBridge.defaultQueryTimeout`.
    private func resolveExpansionContextSnapshot(
        needsBrowserURL: Bool,
        env: ExpansionEnvironment
    ) -> ExpansionContextSnapshot {
        let frontmost = contextLock.withLock { _frontmostContext }
        var resolvedBrowserURL = frontmost.browserURL
        if needsBrowserURL, resolvedBrowserURL == nil, let bundleID = frontmost.bundleID {
            let result = browserURLBridge.resolveBlocking(
                key: frontmost.urlCacheKey,
                bundleID: bundleID,
                timeout: BrowserURLBridge.defaultQueryTimeout
            )
            if let url = result.resolvedURL {
                resolvedBrowserURL = url
                if let key = frontmost.urlCacheKey {
                    contextLock.lock()
                    if _frontmostContext.urlCacheKey == key {
                        _frontmostContext.browserURL = url
                    }
                    contextLock.unlock()
                }
            }
        }
        return env.expansionContextSnapshot(frontmost, resolvedBrowserURL)
    }

    /// Hands a clipboard-macro snippet to `TextInjectionPipeline` with a deferred render closure
    /// that runs inside `injectOnMain` only after `BoardHoldOff.untilFree` completes.
    private func finishDeferredClipboardInject(
        snippet: SnippetModel,
        triggerUTF16Length: Int,
        lastEventUTF16Count: Int,
        swallowed: SwallowedKey,
        terminator: String,
        eraseCountOverride: Int?,
        erasePlan: ErasePlan,
        selectedText: String,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?,
        textSuffix: String = "",
        gateFocus: AXUIElement? = nil,
        trace: ExpansionTraceRecorder? = nil,
        triggerCaseShape: TriggerCaseShape = .asWritten,
        captures: [String: String] = [:],
        contextSnapshot: ExpansionContextSnapshot = .empty,
        expansionPolicyOverride: ExpansionPolicy? = nil
    ) {
        let env = expansionEnvironment
        if case .abort = inputClock.decide(quiescence) {
            refuseAfterSwallow(
                reason: "User input after arm — expand aborted",
                drop: .userInputAfterArm,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }

        let mainProbe = Self.runOnMainSync { () -> (currentPID: pid_t?, shellLike: Bool) in
            let currentPID = env.frontmostPID()
            let shellLike = env.isFrontmostShellLikeContext(
                gateFocus.map { .resolved($0) } ?? .live
            )
            return (currentPID, shellLike)
        }

        if let armedFocusPID, mainProbe.currentPID != armedFocusPID {
            refuseAfterSwallow(
                reason: "Focus moved — expand aborted",
                drop: .focusMoved,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            return
        }

        let snapshot = env.permissionSnapshot()
        let shellLike = mainProbe.shellLike
        let lookup = matchSnapshot.nestedResolver.lookup

        let deferredRender: (_ clipboardText: String) -> TextInjectionPipeline.DeferredMacroRenderOutcome = { clipboardText in
            let renderContext = MacroRenderContext(
                clipboardText: clipboardText,
                selectedText: selectedText,
                captures: captures,
                contextSnapshot: contextSnapshot
            )
            let resolved = MacroRenderer.expand(
                content: snippet.replacementText,
                fillValues: [:],
                lookup: lookup,
                clipboardText: clipboardText,
                context: renderContext,
                caseShape: triggerCaseShape
            )
            if let failure = resolved.failure {
                return .refuse(reason: failure.message, path: "macroPreparation")
            }
            if resolved.hasInlineKey, snippet.isSecret {
                return .refuse(
                    reason: TextInjectionPipeline.inlineKeyRefusalMessage,
                    path: InjectRefusalKind.inlineKeyRefusalPath
                )
            }
            let needsCursor = InjectionPlanner.needsCursorHID(
                cursorOffset: resolved.cursorOffset,
                totalUTF16Length: resolved.text.utf16.count
            )
            let plan = InjectionPlanner().plan(
                snapshot: snapshot,
                isTerminal: shellLike,
                needsCursorHID: needsCursor,
                isMultiLine: resolved.text.contains(where: \.isNewline),
                hasKeySegments: resolved.hasKeySegments
            )
            if case .refuse(let reason) = plan {
                return .refuse(reason: reason, path: "plannerRefused")
            }
            let keptDelimiterAction = TextInjectionPipeline.KeptDelimiterAction.plan(
                mode: expansionPolicyOverride?.delimiterMode ?? snippet.resolvedDelimiterMode,
                terminator: terminator,
                swallowed: swallowed,
                cursorOffset: resolved.cursorOffset,
                totalUTF16Length: resolved.text.utf16.count
            )
            let injectedText: String
            let appendedTail: String
            let replayKeptDelimiter: Bool
            switch keptDelimiterAction {
            case .none:
                injectedText = resolved.text + textSuffix
                appendedTail = textSuffix
                replayKeptDelimiter = false
            case .appendText(let kept):
                injectedText = resolved.text + kept + textSuffix
                appendedTail = kept + textSuffix
                replayKeptDelimiter = false
            case .replaySwallowedKey:
                injectedText = resolved.text + textSuffix
                appendedTail = textSuffix
                replayKeptDelimiter = true
            }
            var injectedSegments = resolved.segments
            if !appendedTail.isEmpty {
                if case .text(let lastText, let lastRanges)? = injectedSegments.last {
                    injectedSegments[injectedSegments.count - 1] = .text(lastText + appendedTail, literalRanges: lastRanges)
                } else {
                    injectedSegments.append(.text(appendedTail))
                }
            }
            return .ready(
                TextInjectionPipeline.DeferredMacroPayload(
                    text: injectedText,
                    cursorOffset: resolved.cursorOffset,
                    literalRanges: resolved.literalRanges,
                    segments: injectedSegments,
                    trailingKeys: resolved.trailingKeys,
                    clipboardText: clipboardText,
                    renderContext: renderContext,
                    plan: plan,
                    replayKeptDelimiter: replayKeptDelimiter
                )
            )
        }

        pipeline.inject(
            snippet: snippet,
            triggerLength: triggerUTF16Length,
            swallowed: swallowed,
            lastEventCharacterCount: lastEventUTF16Count,
            terminator: terminator,
            eraseCountOverride: eraseCountOverride,
            erasePlan: erasePlan,
            snippetLookup: lookup,
            caseShape: triggerCaseShape,
            captures: captures,
            targetFocus: gateFocus.map { .resolved($0) } ?? .live,
            trace: trace,
            deferredMacroRender: deferredRender,
            deferredClipboardReader: env.clipboardString
        ) { [weak self] outcome in
            self?.handlePipelineInjectOutcome(outcome, snippet: snippet)
            self?.endExpansion()
        }
    }

    func handlePipelineInjectOutcome(
        _ outcome: PermissionCoordinator.InjectOutcome,
        snippet: SnippetModel
    ) {
        if outcome.isConfirmedSuccess {
            DispatchQueue.main.async { [weak self] in
                self?.onExpansionSucceeded?(snippet)
            }
        } else if let refusalReason = outcome.expansionRefusalReason {
            notifyExpansionRefused(refusalReason)
        }
    }

    /// Validates policy and per-snippet SHA-256 trust before any subprocess is spawned.
    private func validateScriptExecutionAllowed(
        snippet: SnippetModel,
        commands: [ScriptCommandDescriptor],
        erasePlan: ErasePlan,
        swallowed: SwallowedKey,
        trace: ExpansionTraceRecorder? = nil
    ) -> Bool {
        if snippet.isSecret {
            refuseAfterSwallow(
                reason: "Shell/script macros are blocked in secret snippets",
                drop: .renderFailed,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            notifyScriptMacroHint(titleKey: "script.toast.blocked.title", messageKey: "script.error.secretBlocked")
            return false
        }
        guard ScriptMacroPreferences.isEnabled() else {
            refuseAfterSwallow(
                reason: "Shell/script macros are disabled in Preferences",
                drop: .renderFailed,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            notifyScriptMacroHint(titleKey: "script.toast.disabled.title", messageKey: "script.error.disabled")
            return false
        }
        guard let hash = ScriptMacroExtractor.contentHash(for: commands),
              ScriptTrustLedger.shared.isApproved(snippetID: snippet.id, contentHash: hash) else {
            refuseAfterSwallow(
                reason: "Shell/script macro requires approval",
                drop: .renderFailed,
                erasePlan: erasePlan,
                swallowed: swallowed,
                trace: trace
            )
            notifyScriptMacroHint(titleKey: "script.toast.unapproved.title", messageKey: "script.error.unapproved")
            return false
        }
        return true
    }

    /// Records refuse and reinjects the swallowed key while `isExpanding` still suppresses rematch.
    ///
    /// The one owner of "a matched expansion was abandoned after the claim": `drop` is required,
    /// so no abort can leave the matched-then-dropped report reading "none" for a trigger that
    /// matched, was swallowed and never expanded. The inject outcome below is the refuse reason;
    /// the drop is the count a reader rules failures out with.
    private func refuseAfterSwallow(
        reason: String,
        drop: MatchDropReason,
        erasePlan: ErasePlan,
        swallowed: SwallowedKey,
        refuseContext: PermissionCoordinator.InjectRefuseProvenance? = nil,
        refusePath: String? = nil,
        trace: ExpansionTraceRecorder? = nil
    ) {
        trace?.cancel()
        recordMatchDrop(
            reason: drop.rawValue,
            trigger: erasePlan.expectedText,
            bundleID: cachedFrontmostBundleID
        )
        // §8.2: the key's own `didSwallow` decides. This was a hard-coded `didSwallow: true`, and
        // the prefix-debounce fire — which swallows nothing — avoided a replay only because its
        // empty payload happened to fail `hasPayload` inside `reinjectSwallowedKey`.
        if swallowed.mustReinjectOnRefuse {
            _ = pipeline.reinjectSwallowedKey(swallowed)
        }
        let recordOutcome = expansionEnvironment.recordInjectOutcome
        DispatchQueue.main.async {
            recordOutcome(.refused(reason), refuseContext, refusePath)
        }
        if let refusalReason = drop.refusalReason {
            notifyExpansionRefused(refusalReason)
        }
        endExpansion()
    }

    /// Outcome of reactivating the original target app after a fill-in overlay closes.
    public enum FillInFocusRestoreOutcome: Equatable, Sendable {
        case restored
        case unavailable(SelectionReader.SourceUnavailability)
    }

    /// Reactivates `targetPID` when focus moved away while a fill-in panel was open (for example,
    /// after pinning the panel and switching to another app to copy text), polling through
    /// `SelectionReader.sourceFocusRetryDecision` with 2-poll Accessibility focus settlement and
    /// a Space-aware 1000 ms retry budget. Fails closed with `.unavailable(...)` when the target
    /// never returns, is terminated, or is replaced by another app.
    static func reactivateFillInTarget(
        targetPID: pid_t?,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        allowInitialThirdApp: Bool = true,
        frontmostPID: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        isTerminated: @escaping () -> Bool,
        activate: @escaping () -> Void,
        schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, action in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
        },
        axFocus: @escaping () -> SelectionReader.AXFocusObservation = {
            SelectionReader.observeLiveAXFocus()
        },
        maxPolls: Int = SelectionReader.sourceFocusMaxPolls,
        pollInterval: TimeInterval = SelectionReader.sourceFocusPollInterval,
        completion: @escaping (FillInFocusRestoreOutcome) -> Void
    ) {
        let resolvedPID = targetPID ?? 0
        if let unavailable = SelectionReader.sourceEntryUnavailability(
            sourcePID: resolvedPID,
            ownPID: ownPID,
            sourceTerminated: isTerminated
        ) {
            completion(.unavailable(unavailable))
            return
        }

        let initialFrontmostPID = allowInitialThirdApp ? frontmostPID() : nil
        let effectiveMaxPolls = min(max(0, maxPolls), SelectionReader.sourceFocusMaxPolls)

        if frontmostPID() != resolvedPID {
            activate()
        }

        func poll(remainingPolls: Int, previousFocus: SelectionReader.AXFocusObservation) {
            let currentPID = frontmostPID()
            let isToleratedInitialThirdApp = allowInitialThirdApp
                && initialFrontmostPID != nil
                && currentPID == initialFrontmostPID
            if let currentPID, currentPID != ownPID, currentPID != resolvedPID, !isToleratedInitialThirdApp {
                completion(.unavailable(.replacedByAnotherApp))
                return
            }

            let focus = currentPID == resolvedPID
                ? axFocus()
                : SelectionReader.AXFocusObservation.notObserved
            switch SelectionReader.sourceFocusRetryDecision(
                sourcePID: resolvedPID,
                frontmostPID: currentPID,
                sourceTerminated: isTerminated(),
                remainingPolls: remainingPolls,
                axFocus: focus,
                previousAXFocus: previousFocus
            ) {
            case .read:
                completion(.restored)
            case .wait(let next):
                schedule(pollInterval) {
                    poll(remainingPolls: next, previousFocus: focus)
                }
            case .fail:
                completion(.unavailable(isTerminated() ? .sourceTerminated : .focusNeverReturned))
            }
        }

        poll(remainingPolls: effectiveMaxPolls, previousFocus: .notObserved)
    }

    /// Whether a script expansion that failed after `_isExpanding` was released puts the swallowed
    /// delimiter back. Nothing was erased, so the trigger is still in the field and, like every
    /// other refusal, it should end with the key the user typed. But the expansion window is
    /// closed: keys typed since the arm reached the field already (and a hold surrender, which
    /// needs such a key, may have put this one back), so posting it now would land out of order or
    /// twice; and it must not go to another app or into a secure field. Those cases drop it.
    static func scriptAbortReinjectsSwallowedKey(
        mustReinject: Bool,
        userTypedSinceArm: Bool,
        secureInput: Bool,
        armedFocusPID: pid_t?,
        currentPID: pid_t?
    ) -> Bool {
        guard mustReinject, !userTypedSinceArm, !secureInput else { return false }
        if let armedFocusPID { return currentPID == armedFocusPID }
        return true
    }

    /// The refuse path for a script expansion after the runner started: records the drop and the
    /// outcome like `refuseAfterSwallow`, and reinjects the swallowed key when
    /// `scriptAbortReinjectsSwallowedKey` allows. It never calls `endExpansion` again — the
    /// window it would close may already belong to the next expansion. Runs on `processingQueue`.
    private func refuseScriptMacroAfterRelease(
        reason: String,
        erasePlan: ErasePlan,
        swallowed: SwallowedKey,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?
    ) {
        recordMatchDrop(
            reason: MatchDropReason.renderFailed.rawValue,
            trigger: erasePlan.expectedText,
            bundleID: cachedFrontmostBundleID
        )
        let userTypedSinceArm: Bool
        if case .abort = inputClock.decide(quiescence) {
            userTypedSinceArm = true
        } else {
            userTypedSinceArm = false
        }
        let probe = Self.runOnMainSync { () -> (secureInput: Bool, currentPID: pid_t?) in
            (
                AXContextChecker.isSecureEventInputEnabledLive(),
                NSWorkspace.shared.frontmostApplication?.processIdentifier
            )
        }
        if Self.scriptAbortReinjectsSwallowedKey(
            mustReinject: swallowed.mustReinjectOnRefuse,
            userTypedSinceArm: userTypedSinceArm,
            secureInput: probe.secureInput,
            armedFocusPID: armedFocusPID,
            currentPID: probe.currentPID
        ) {
            _ = pipeline.reinjectSwallowedKey(swallowed)
        }
        DispatchQueue.main.async {
            PermissionCoordinator.shared.recordInjectOutcome(.refused(reason))
        }
        notifyExpansionRefused(.renderFailed)
    }

    /// Filters upfront-approved script commands to only those inside active conditional branches
    /// and enabled `%fillpart:` sections for `fillValues`, paired with only the active visible
    /// fill-in inputs. Commands in unselected branches are never spawned.
    static func activeScriptExecution(
        for content: String,
        approvedCommands: [ScriptCommandDescriptor],
        fillValues: [Int: String]
    ) -> (commands: [ScriptCommandDescriptor], fillInputs: [String: String]) {
        guard !approvedCommands.isEmpty else { return ([], [:]) }
        let approvedSet = Set(approvedCommands)
        let tokens = MacroParser.parse(content)
        let activeCommands = MacroParser.activeScriptCommands(in: tokens, fillValues: fillValues)
            .filter { approvedSet.contains($0) }
        guard !activeCommands.isEmpty else { return ([], [:]) }
        let activeInputs = MacroParser.activeFillInputs(in: tokens, fillValues: fillValues)
        return (activeCommands, activeInputs)
    }

    /// Runs approved shell/script commands asynchronously off the tap and main threads without
    /// holding `_isExpanding`, then re-validates Secure Input, AX focus, and quiescence before
    /// injecting the final literal-provenance result.
    private func executeScriptMacrosAndInject(
        snippet: SnippetModel,
        commands: [ScriptCommandDescriptor],
        fillValues: [Int: String],
        fillInputs: [String: String] = [:],
        lookup: @escaping (String) -> String?,
        clipboardSnapshot: String?,
        renderContext: MacroRenderContext,
        caseShape: TriggerCaseShape,
        triggerUTF16Length: Int,
        lastEventUTF16Count: Int,
        swallowed: SwallowedKey,
        terminator: String,
        eraseCountOverride: Int?,
        erasePlan: ErasePlan,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?,
        textSuffix: String,
        expansionPolicyOverride: ExpansionPolicy? = nil,
        trace: ExpansionTraceRecorder? = nil
    ) {
        // Release `_isExpanding` before spawning so typing or event tap delivery is never blocked.
        endExpansion()

        let timeout = ScriptMacroPreferences.timeout()
        trace?.beginScriptMacro()
        ScriptMacroRunner.resolveAllAsync(
            commands: commands,
            timeout: timeout,
            fillInputs: fillInputs
        ) { [weak self] result in
            trace?.endScriptMacro()
            guard let self else {
                trace?.cancel()
                return
            }
            switch result {
            case .failure(let failure):
                trace?.cancel()
                self.processingQueue.async {
                    self.refuseScriptMacroAfterRelease(
                        reason: failure.localizationKey,
                        erasePlan: erasePlan,
                        swallowed: swallowed,
                        quiescence: quiescence,
                        armedFocusPID: armedFocusPID
                    )
                }
                self.notifyScriptMacroHint(
                    titleKey: "script.toast.failed.title",
                    messageKey: failure.localizationKey
                )

            case .success(let outputs):
                self.processingQueue.async {
                    self.completeScriptMacroInject(
                        snippet: snippet,
                        outputs: outputs,
                        fillValues: fillValues,
                        lookup: lookup,
                        clipboardSnapshot: clipboardSnapshot,
                        renderContext: renderContext,
                        caseShape: caseShape,
                        triggerUTF16Length: triggerUTF16Length,
                        lastEventUTF16Count: lastEventUTF16Count,
                        swallowed: swallowed,
                        terminator: terminator,
                        eraseCountOverride: eraseCountOverride,
                        erasePlan: erasePlan,
                        quiescence: quiescence,
                        armedFocusPID: armedFocusPID,
                        textSuffix: textSuffix,
                        expansionPolicyOverride: expansionPolicyOverride,
                        trace: trace
                    )
                }
            }
        }
    }

    private func completeScriptMacroInject(
        snippet: SnippetModel,
        outputs: [ScriptCommandDescriptor: String],
        fillValues: [Int: String],
        lookup: @escaping (String) -> String?,
        clipboardSnapshot: String?,
        renderContext: MacroRenderContext,
        caseShape: TriggerCaseShape,
        triggerUTF16Length: Int,
        lastEventUTF16Count: Int,
        swallowed: SwallowedKey,
        terminator: String,
        eraseCountOverride: Int?,
        erasePlan: ErasePlan,
        quiescence: InputQuiescenceGuard,
        armedFocusPID: pid_t?,
        textSuffix: String,
        expansionPolicyOverride: ExpansionPolicy? = nil,
        trace: ExpansionTraceRecorder? = nil
    ) {
        if case .abort = inputClock.decide(quiescence) {
            trace?.cancel()
            recordMatchDrop(
                reason: MatchDropReason.userInputAfterArm.rawValue,
                trigger: erasePlan.expectedText,
                bundleID: cachedFrontmostBundleID
            )
            DispatchQueue.main.async {
                PermissionCoordinator.shared.recordInjectOutcome(.refused("User input during script execution"))
            }
            notifyExpansionRefused(.userInputAfterArm)
            return
        }

        let mainProbe = Self.runOnMainSync { () -> (
            decision: AXContextChecker.ExpandGateDecision,
            secureInput: Bool,
            currentPID: pid_t?,
            shellLike: Bool
        ) in
            let snapshot = PermissionCoordinator.shared.cachedSnapshot
            let focus = AXContextChecker.shared.queryFocusedElement()
            let decision = AXContextChecker.shared.evaluateExpandGate(
                canUseAX: snapshot.canUseAX,
                canPostEvents: snapshot.canPostEvents,
                focus: focus
            )
            let secureInput = AXContextChecker.isSecureEventInputEnabledLive()
            let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let shellLike = AXContextChecker.shared.isFrontmostShellLikeContext(focus: .resolved(focus.element))
            return (decision, secureInput, currentPID, shellLike)
        }

        if mainProbe.secureInput {
            trace?.cancel()
            recordMatchDrop(
                reason: MatchDropReason.secureInputLive.rawValue,
                trigger: erasePlan.expectedText,
                bundleID: cachedFrontmostBundleID
            )
            DispatchQueue.main.async {
                PermissionCoordinator.shared.recordInjectOutcome(.refused(AXContextChecker.secureInputActiveReason))
            }
            notifyExpansionRefused(.secureInputLive)
            notifyScriptMacroHint(titleKey: "script.toast.blocked.title", messageKey: "script.error.secureInput")
            return
        }

        if mainProbe.decision.shouldBlock {
            trace?.cancel()
            recordMatchDrop(
                reason: MatchDropReason.gateRefused.rawValue,
                trigger: erasePlan.expectedText,
                bundleID: cachedFrontmostBundleID
            )
            DispatchQueue.main.async {
                PermissionCoordinator.shared.recordInjectOutcome(.refused(mainProbe.decision.reason))
            }
            notifyExpansionRefused(.gateRefused)
            return
        }

        if let armedFocusPID, mainProbe.currentPID != armedFocusPID {
            trace?.cancel()
            recordMatchDrop(
                reason: MatchDropReason.focusMoved.rawValue,
                trigger: erasePlan.expectedText,
                bundleID: cachedFrontmostBundleID
            )
            DispatchQueue.main.async {
                PermissionCoordinator.shared.recordInjectOutcome(.refused("Focus moved during script execution"))
            }
            notifyExpansionRefused(.focusMoved)
            return
        }

        var outputByKey: [String: String] = [:]
        for (descriptor, value) in outputs {
            outputByKey["\(descriptor.kind.rawValue)\u{0}\(descriptor.command)"] = value
        }

        var scriptEnv = renderContext.environment
        scriptEnv.scriptResolver = { kind, command in
            let key = "\(kind.rawValue)\u{0}\(command)"
            guard let output = outputByKey[key] else {
                return .failure(.unapproved)
            }
            return .success(output)
        }
        let scriptContext = MacroRenderContext(
            clipboardText: clipboardSnapshot ?? "",
            selectedText: renderContext.selectedText,
            now: renderContext.now,
            environment: scriptEnv
        )

        let resolved = MacroRenderer.expand(
            content: snippet.replacementText,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardSnapshot,
            now: renderContext.now,
            environment: scriptEnv,
            context: scriptContext,
            caseShape: caseShape
        )

        if let failure = resolved.failure {
            trace?.cancel()
            refuseScriptMacroAfterRelease(
                reason: failure.message,
                erasePlan: erasePlan,
                swallowed: swallowed,
                quiescence: quiescence,
                armedFocusPID: armedFocusPID
            )
            notifyScriptMacroHint(titleKey: "script.toast.failed.title", messageKey: "script.error.nonZeroExit")
            return
        }

        let snapshot = PermissionCoordinator.shared.cachedSnapshot
        let needsCursor = InjectionPlanner.needsCursorHID(
            cursorOffset: resolved.cursorOffset,
            totalUTF16Length: resolved.text.utf16.count
        )
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: mainProbe.shellLike,
            needsCursorHID: needsCursor,
            isMultiLine: resolved.text.contains(where: \.isNewline),
            hasKeySegments: resolved.hasKeySegments
        )
        if case .refuse(let reason) = plan {
            trace?.cancel()
            recordMatchDrop(
                reason: MatchDropReason.plannerRefused.rawValue,
                trigger: erasePlan.expectedText,
                bundleID: cachedFrontmostBundleID
            )
            DispatchQueue.main.async {
                PermissionCoordinator.shared.recordInjectOutcome(.refused(reason))
            }
            notifyExpansionRefused(.plannerRefused)
            return
        }

        let keptDelimiterAction = TextInjectionPipeline.KeptDelimiterAction.plan(
            mode: expansionPolicyOverride?.delimiterMode ?? snippet.resolvedDelimiterMode,
            terminator: terminator,
            swallowed: swallowed,
            cursorOffset: resolved.cursorOffset,
            totalUTF16Length: resolved.text.utf16.count
        )
        let injectedText: String
        let appendedTail: String
        let replayKeptDelimiter: Bool
        switch keptDelimiterAction {
        case .none:
            injectedText = resolved.text + textSuffix
            appendedTail = textSuffix
            replayKeptDelimiter = false
        case .appendText(let kept):
            injectedText = resolved.text + kept + textSuffix
            appendedTail = kept + textSuffix
            replayKeptDelimiter = false
        case .replaySwallowedKey:
            injectedText = resolved.text + textSuffix
            appendedTail = textSuffix
            replayKeptDelimiter = true
        }
        var injectedSegments = resolved.segments
        if !appendedTail.isEmpty {
            if case .text(let lastText, let lastRanges)? = injectedSegments.last {
                injectedSegments[injectedSegments.count - 1] = .text(lastText + appendedTail, literalRanges: lastRanges)
            } else {
                injectedSegments.append(.text(appendedTail))
            }
        }

        let suspension = suspendMatching(reason: "scriptMacroInject")
        pipeline.inject(
            snippet: snippet,
            triggerLength: triggerUTF16Length,
            swallowed: swallowed,
            clipboardOverride: clipboardSnapshot,
            lastEventCharacterCount: lastEventUTF16Count,
            plan: plan,
            terminator: terminator,
            eraseCountOverride: eraseCountOverride,
            erasePlan: erasePlan,
            preResolvedText: injectedText,
            preResolvedCursorOffset: resolved.cursorOffset,
            preResolvedLiteralRanges: resolved.literalRanges,
            preResolvedSegments: injectedSegments,
            trailingKeys: resolved.trailingKeys,
            snippetLookup: lookup,
            targetFocus: mainProbe.decision.focus.element.map { .resolved($0) } ?? .live,
            replayKeptDelimiter: replayKeptDelimiter,
            trace: trace
        ) { [weak self] outcome in
            suspension.release()
            self?.handlePipelineInjectOutcome(outcome, snippet: snippet)
        }
    }

    private func notifyScriptMacroHint(titleKey: String, messageKey: String) {
        DispatchQueue.main.async { [weak self] in
            self?.presentScriptMacroHint?(titleKey, messageKey)
        }
    }

    /// Hop to main for AppKit/AX without nested `main.sync` when already on main.
    private static func runOnMainSync<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }
}
