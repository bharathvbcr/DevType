import AppKit
import ExpanderEngine
import Foundation

extension AppDelegate {
    /// Wires `EventTapEngine.shared` to `ProactiveCompletionCoordinator` so pause-debounced
    /// proactive completions stay completely off `TapRunLoopThread` and never steal focus.
    func wireProactiveCompletion() {
        let coordinator = ProactiveCompletionCoordinator()
        coordinator.onDeliver = { [weak self] payload in
            self?.injectProactiveCompletion(payload)
        }
        proactiveCompletionCoordinator = coordinator

        EventTapEngine.shared.onProactiveCompletionKey = { [weak coordinator] action in
            coordinator?.handleKeyAction(action) ?? false
        }
        EventTapEngine.shared.onProactiveCompletionTriggered = { [weak coordinator] request in
            coordinator?.handleScheduledTrigger(request)
        }
        EventTapEngine.shared.onProactiveCompletionCancelled = { [weak coordinator] reason in
            coordinator?.handleCancelled(reason)
        }
    }

    /// Delivers an accepted proactive completion chunk through `TextInjectionPipeline.shared.inject`
    /// with `erasePlan: .empty` and `secureClipboardPaste: true`, gated by `AIPromptLeakGuard`.
    func injectProactiveCompletion(_ payload: ProactiveCompletionCoordinator.DeliveryPayload) {
        guard !payload.text.isEmpty else { return }

        guard ProactiveCompletionContract.isCleanOfPromptLeak(
            payload.text,
            exempting: payload.exemptingPrefix
        ) else {
            DevTypeLog.store.error(
                "[AI] proactive completion refused at delivery boundary — prompt leak guard matched"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: "proactive-completion-boundary",
                error: "promptEcho",
                detail: "proactive completion contained prompt text at delivery boundary"
            )
            return
        }

        let sourceApp = payload.sourcePID.flatMap { NSRunningApplication(processIdentifier: $0) }
            ?? NSWorkspace.shared.frontmostApplication
        let snapshot = PermissionCoordinator.shared.cachedSnapshot
        let snippet = SnippetModel(
            title: "Proactive Completion",
            triggerKeyword: "",
            replacementText: payload.text
        )
        let needsCursor = InjectionPlanner.needsCursorHID(
            cursorOffset: nil,
            totalUTF16Length: payload.text.utf16.count
        )
        let isTerminal = AXContextChecker.shared.isFrontmostAppTerminal()
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: isTerminal,
            needsCursorHID: needsCursor,
            isMultiLine: payload.text.contains(where: \.isNewline)
        )
        if case .refuse = plan {
            return
        }

        let expectedPID = sourceApp?.processIdentifier
        let suspension = EventTapEngine.shared.suspendMatching(reason: "proactiveCompletionDelivery")
        TextInjectionPipeline.shared.inject(
            snippet: snippet,
            triggerLength: 0,
            swallowed: .notSwallowed,
            plan: plan,
            erasePlan: .empty,
            preResolvedText: payload.text,
            secureClipboardPaste: true,
            shouldContinue: {
                guard let expectedPID else { return true }
                return NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID
            },
            replacingSelection: nil,
            completion: { [weak self] _ in
                suspension.release()
                self?.refreshStatusItemUI()
            }
        )
    }
}
