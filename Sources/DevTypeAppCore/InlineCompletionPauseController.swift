import AppKit
import ExpanderEngine
import Foundation

/// Phase 2 opt-in typing-pause controller for inline completion.
///
/// Remains completely detached (`EventTapEngine.shared.onTypingActivity = nil`) when
/// `AIPreferences.isInlineCompletionPauseEnabled` is `false` (Phase 1 default), so Phase 1
/// pays zero keystroke-path or timer overhead.
///
/// When opted in, schedules a `500 ms` pause timer after typing in an explicitly allowlisted
/// bundle ID (`AIPreferences.isInlineCompletionPauseAllowed(bundleID:)`). Cancels immediately
/// on new typing, caret reset, Secure Input, app switch, or when an overlay is already active.
final class InlineCompletionPauseController {
    private let delaySeconds: TimeInterval
    private let queue: DispatchQueue
    private let isAllowed: (String?) -> Bool
    private let isSecureInputActive: () -> Bool
    private let isOverlayActive: () -> Bool
    private let onPauseTriggered: (String) -> Void

    private let lock = UnfairLock()
    private var pendingWorkItem: DispatchWorkItem?
    private var armedBundleID: String?
    private var generation: UInt64 = 0

    init(
        delaySeconds: TimeInterval = AIPreferences.inlineCompletionPauseDelaySeconds,
        queue: DispatchQueue = .main,
        isAllowed: @escaping (String?) -> Bool = { AIPreferences.isInlineCompletionPauseAllowed(bundleID: $0) },
        isSecureInputActive: @escaping () -> Bool = { AXContextChecker.isSecureEventInputEnabledLive() },
        isOverlayActive: @escaping () -> Bool = {
            InteractiveOverlayCoordinator.shared.activeSession != nil
        },
        onPauseTriggered: @escaping (String) -> Void
    ) {
        self.delaySeconds = max(0, delaySeconds)
        self.queue = queue
        self.isAllowed = isAllowed
        self.isSecureInputActive = isSecureInputActive
        self.isOverlayActive = isOverlayActive
        self.onPauseTriggered = onPauseTriggered
    }

    deinit {
        cancel()
    }

    /// Invoked from `EventTapEngine.onTypingActivity` (off-main) or tests.
    func handleTypingActivity(bundleID: String?, isTypingCharacter: Bool) {
        guard isTypingCharacter,
              let bundleID,
              !bundleID.isEmpty,
              isAllowed(bundleID) else {
            cancel()
            return
        }

        let (item, token) = lock.withLock { () -> (DispatchWorkItem, UInt64) in
            pendingWorkItem?.cancel()
            generation &+= 1
            let currentGen = generation
            armedBundleID = bundleID
            let work = DispatchWorkItem { [weak self] in
                self?.fireIfCurrent(generation: currentGen, expectedBundleID: bundleID)
            }
            pendingWorkItem = work
            return (work, currentGen)
        }
        _ = token
        queue.asyncAfter(deadline: .now() + delaySeconds, execute: item)
    }

    /// Cancels any pending pause trigger immediately (e.g. on Secure Input, caret move, or app switch).
    func cancel() {
        lock.withLock {
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            armedBundleID = nil
            generation &+= 1
        }
    }

    var hasPendingTimer: Bool {
        lock.withLock { pendingWorkItem != nil }
    }

    private func fireIfCurrent(generation expectedGeneration: UInt64, expectedBundleID: String) {
        let shouldProceed: Bool = lock.withLock {
            guard generation == expectedGeneration, armedBundleID == expectedBundleID else {
                return false
            }
            pendingWorkItem = nil
            return true
        }
        guard shouldProceed else { return }
        guard !isSecureInputActive(),
              !isOverlayActive(),
              isAllowed(expectedBundleID) else {
            return
        }
        onPauseTriggered(expectedBundleID)
    }
}
