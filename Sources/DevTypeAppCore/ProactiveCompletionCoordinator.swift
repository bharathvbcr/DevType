import AppKit
import ExpanderEngine
import Foundation

/// Coordinates pause-debounced proactive completion generation, chip visibility state,
/// and non-activating `Tab` / `Option+Right` / `Escape` key handling.
///
/// Key-intercept reads (`handleKeyAction`) run on `TapRunLoopThread` using only an
/// `UnfairLock` — zero AppKit calls, zero AX IPC, and zero blocking on main.
final class ProactiveCompletionCoordinator: @unchecked Sendable {
    struct DeliveryPayload: Equatable, Sendable {
        let text: String
        let exemptingPrefix: String
        let sourcePID: pid_t?
    }

    private struct ActiveState {
        var generation: UInt64 = 0
        var suggestion: String?
        var prefix: String = ""
        var sourcePID: pid_t?
    }

    private let lock = UnfairLock()
    private var state = ActiveState()

    private let router: AITransformRouter
    private let assembler: ProactiveCompletionContextAssembler
    private let snippetsProvider: @Sendable () -> [SnippetModel]
    private let repetitionHintsProvider: @Sendable () -> [String]
    private let caretBoundsProvider: @Sendable (pid_t?) -> CGRect?
    private let presentChip: @Sendable (String, CGRect?) -> Void
    private let dismissChip: @Sendable () -> Void
    private let isSuppressedByTriggerAutocomplete: @Sendable () -> Bool

    /// Invoked on the main queue when the user accepts a full completion (`Tab`) or
    /// the next word (`Option+Right`).
    var onDeliver: (@Sendable (DeliveryPayload) -> Void)?

    init(
        router: AITransformRouter = .shared,
        assembler: ProactiveCompletionContextAssembler = ProactiveCompletionContextAssembler(),
        snippetsProvider: @escaping @Sendable () -> [SnippetModel] = { EventTapEngine.shared.snippets },
        repetitionHintsProvider: @escaping @Sendable () -> [String] = { [] },
        caretBoundsProvider: (@Sendable (pid_t?) -> CGRect?)? = nil,
        presentChip: (@Sendable (String, CGRect?) -> Void)? = nil,
        dismissChip: (@Sendable () -> Void)? = nil,
        isSuppressedByTriggerAutocomplete: @escaping @Sendable () -> Bool = {
            TriggerAutocompleteCoordinator.shared.isActive
        }
    ) {
        self.router = router
        self.assembler = assembler
        self.snippetsProvider = snippetsProvider
        self.repetitionHintsProvider = repetitionHintsProvider
        self.isSuppressedByTriggerAutocomplete = isSuppressedByTriggerAutocomplete
        self.caretBoundsProvider = caretBoundsProvider ?? { pid in
            let screenHeight: CGFloat
            if Thread.isMainThread {
                screenHeight = MainActor.assumeIsolated {
                    NSScreen.screens.first?.frame.height ?? 900
                }
            } else {
                screenHeight = DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        NSScreen.screens.first?.frame.height ?? 900
                    }
                }
            }
            return ProactiveCompletionChipPanel.queryAXCaretBounds(
                expectedPID: pid,
                primaryScreenHeight: screenHeight
            )
        }
        self.presentChip = presentChip ?? { suggestion, caretBounds in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ProactiveCompletionChipPanel.shared.show(
                        suggestion: suggestion,
                        caretBounds: caretBounds
                    )
                }
            }
        }
        self.dismissChip = dismissChip ?? {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    ProactiveCompletionChipPanel.shared.dismiss()
                }
            }
        }
    }

    /// True while a proactive completion chip is actively visible and ready for key interception.
    var isChipVisible: Bool {
        lock.withLock {
            guard let suggestion = state.suggestion else { return false }
            return !suggestion.isEmpty
        }
    }

    /// Current active suggestion text, or `nil` when hidden.
    var currentSuggestion: String? {
        lock.withLock { state.suggestion }
    }

    /// Called off `TapRunLoopThread` when `ProactiveCompletionScheduler` fires after a pause.
    func handleScheduledTrigger(_ request: ProactiveCompletionScheduleRequest) {
        guard !isSuppressedByTriggerAutocomplete() else {
            return
        }
        lock.withLock {
            state.generation = request.generation
        }

        let snippets = snippetsProvider()
        let repetitions = repetitionHintsProvider()
        let context = assembler.assemble(
            typedTail: request.typedTail,
            frontmostContext: request.frontmostContext,
            snippets: snippets,
            repetitionCandidates: repetitions,
            allowAXEnrichment: true
        )

        guard !context.effectivePrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        let targetPID = request.frontmostContext.processID
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let result = await self.router.completeProactively(
                context: context,
                providerModeOverride: .automatic
            )
            guard case .success(let suggestion) = result, !suggestion.isEmpty else {
                return
            }

            let isStillCurrent: Bool = self.lock.withLock {
                guard self.state.generation == request.generation else { return false }
                guard !self.isSuppressedByTriggerAutocomplete() else { return false }
                self.state.suggestion = suggestion
                self.state.prefix = context.effectivePrefix
                self.state.sourcePID = targetPID
                return true
            }
            guard isStillCurrent else { return }

            let caretBounds = self.caretBoundsProvider(targetPID)
            let stillVisible: Bool = self.lock.withLock {
                self.state.generation == request.generation
                    && self.state.suggestion == suggestion
                    && !self.isSuppressedByTriggerAutocomplete()
            }
            guard stillVisible else { return }
            self.presentChip(suggestion, caretBounds)
        }
    }

    /// Called off `TapRunLoopThread` when typing, backspace, click, focus change, Secure Input,
    /// mute, or snippet match invalidates pending/visible proactive completion state.
    func handleCancelled(_ reason: ProactiveCompletionCancelReason) {
        let hadVisible: Bool = lock.withLock {
            state.generation &+= 1
            let wasVisible = state.suggestion != nil
            state.suggestion = nil
            state.prefix = ""
            state.sourcePID = nil
            return wasVisible
        }
        Task.detached(priority: .utility) { [router] in
            await router.cancelProactiveCompletion()
        }
        if hadVisible {
            dismissChip()
        }
    }

    /// Invoked on `TapRunLoopThread` for `Tab`, `Option+Right`, or bare `Escape`.
    /// Returns `true` ONLY when a chip is visible and consumed the key.
    func handleKeyAction(_ action: EventTapEngine.ProactiveCompletionKeyAction) -> Bool {
        var delivery: DeliveryPayload?
        var nextChipText: String?
        var shouldDismiss = false

        let consumed: Bool = lock.withLock {
            guard let suggestion = state.suggestion, !suggestion.isEmpty else {
                return false
            }

            switch action {
            case .dismiss:
                state.generation &+= 1
                state.suggestion = nil
                state.prefix = ""
                state.sourcePID = nil
                shouldDismiss = true
                return true

            case .acceptFull:
                delivery = DeliveryPayload(
                    text: suggestion,
                    exemptingPrefix: state.prefix,
                    sourcePID: state.sourcePID
                )
                state.generation &+= 1
                state.suggestion = nil
                state.prefix = ""
                state.sourcePID = nil
                shouldDismiss = true
                return true

            case .acceptNextWord:
                let chunk = ProactiveCompletionContract.nextWordChunk(from: suggestion)
                guard !chunk.accepted.isEmpty else {
                    state.generation &+= 1
                    state.suggestion = nil
                    shouldDismiss = true
                    return true
                }
                delivery = DeliveryPayload(
                    text: chunk.accepted,
                    exemptingPrefix: state.prefix,
                    sourcePID: state.sourcePID
                )
                state.prefix.append(chunk.accepted)
                if chunk.remaining.isEmpty {
                    state.generation &+= 1
                    state.suggestion = nil
                    state.sourcePID = nil
                    shouldDismiss = true
                } else {
                    state.suggestion = chunk.remaining
                    nextChipText = chunk.remaining
                }
                return true
            }
        }

        guard consumed else { return false }

        if shouldDismiss {
            Task.detached(priority: .utility) { [router] in
                await router.cancelProactiveCompletion()
            }
            dismissChip()
        } else if let nextChipText {
            let pid = lock.withLock { state.sourcePID }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let caretBounds = self.caretBoundsProvider(pid)
                self.presentChip(nextChipText, caretBounds)
            }
        }

        if let delivery, let onDeliver {
            DispatchQueue.main.async {
                onDeliver(delivery)
            }
        }

        return true
    }

    /// Test seam to stage a visible suggestion without running a live model backend.
    func stageSuggestionForTesting(
        _ suggestion: String,
        prefix: String = "",
        sourcePID: pid_t? = nil
    ) {
        lock.withLock {
            state.generation &+= 1
            state.suggestion = suggestion
            state.prefix = prefix
            state.sourcePID = sourcePID
        }
    }
}
