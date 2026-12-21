import Foundation

/// Reason a scheduled or active proactive completion was cancelled.
public enum ProactiveCompletionCancelReason: String, Sendable, Equatable {
    case newKeystroke
    case backspace
    case mouseClick
    case focusChanged
    case secureInput
    case muted
    case snippetMatched
    case disabled
    case manual
    case dismissed
}

/// Snapshot emitted off `TapRunLoopThread` when the pause debounce timer fires.
public struct ProactiveCompletionScheduleRequest: Equatable, Sendable {
    public let generation: UInt64
    public let typedTail: String
    public let frontmostContext: EventTapEngine.FrontmostContext

    public init(
        generation: UInt64,
        typedTail: String,
        frontmostContext: EventTapEngine.FrontmostContext
    ) {
        self.generation = generation
        self.typedTail = typedTail
        self.frontmostContext = frontmostContext
    }
}

/// Pause-debounced completion scheduler that runs completely off `TapRunLoopThread`.
/// Every new keystroke, backspace, mouse click, focus switch, Secure Input transition,
/// mute state, or snippet match immediately cancels any pending debounce timer.
public final class ProactiveCompletionScheduler: @unchecked Sendable {
    public typealias TimerFactory = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> @Sendable () -> Void

    private let lock = UnfairLock()
    private let queue = DispatchQueue(label: "com.devtype.proactive-completion.scheduler", qos: .utility)
    private let debounceIntervalProvider: @Sendable () -> TimeInterval
    private let timerFactory: TimerFactory?

    private var generation: UInt64 = 0
    private var pendingCancel: (@Sendable () -> Void)?

    public init(
        debounceIntervalProvider: @escaping @Sendable () -> TimeInterval = {
            AIPreferences.proactiveCompletionDebounceInterval
        },
        timerFactory: TimerFactory? = nil
    ) {
        self.debounceIntervalProvider = debounceIntervalProvider
        self.timerFactory = timerFactory
    }

    deinit {
        cancel(reason: .manual)
    }

    /// Current monotonic generation token; increments on every schedule or cancel.
    public var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    /// True when the current buffer tail sits at a natural pause boundary (whitespace, clause
    /// punctuation, or a completed word of at least 3 characters) with enough context to predict.
    public static func isPauseBoundary(text: String, lastCharacter: Character?) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return false }

        if let lastCharacter {
            if lastCharacter.isWhitespace || lastCharacter.isNewline {
                return true
            }
            if Self.clausePunctuation.contains(lastCharacter) {
                return true
            }
        }

        // Allow triggering after pausing on a word of at least 3 word characters.
        var trailingWordLength = 0
        for char in text.reversed() {
            if char.isLetter || char.isNumber {
                trailingWordLength += 1
            } else {
                break
            }
        }
        return trailingWordLength >= 3
    }

    private static let clausePunctuation: Set<Character> = [",", ".", ";", ":", "!", "?", "-"]

    /// Schedules a pause-debounced completion check off the caller thread.
    /// Any previously pending timer is cancelled immediately.
    @discardableResult
    public func schedule(
        typedTail: String,
        lastCharacter: Character?,
        frontmostContext: EventTapEngine.FrontmostContext,
        onFire: @escaping @Sendable (ProactiveCompletionScheduleRequest) -> Void
    ) -> UInt64 {
        let previousCancel: (@Sendable () -> Void)?
        let scheduledGeneration: UInt64

        (previousCancel, scheduledGeneration) = lock.withLock {
            let prev = pendingCancel
            pendingCancel = nil
            generation &+= 1
            return (prev, generation)
        }
        previousCancel?()

        guard Self.isPauseBoundary(text: typedTail, lastCharacter: lastCharacter) else {
            return scheduledGeneration
        }

        let delay = max(0.0, debounceIntervalProvider())
        let request = ProactiveCompletionScheduleRequest(
            generation: scheduledGeneration,
            typedTail: typedTail,
            frontmostContext: frontmostContext
        )

        let fireBlock: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let isStillCurrent: Bool = self.lock.withLock {
                guard self.generation == scheduledGeneration else { return false }
                self.pendingCancel = nil
                return true
            }
            guard isStillCurrent else { return }
            onFire(request)
        }

        let cancelClosure: @Sendable () -> Void
        if let timerFactory {
            cancelClosure = timerFactory(delay, fireBlock)
        } else {
            let workItem = DispatchWorkItem(block: fireBlock)
            queue.asyncAfter(deadline: .now() + delay, execute: workItem)
            cancelClosure = { workItem.cancel() }
        }

        let cancelImmediately: Bool = lock.withLock {
            guard generation == scheduledGeneration else { return true }
            pendingCancel = cancelClosure
            return false
        }
        if cancelImmediately {
            cancelClosure()
        }

        return scheduledGeneration
    }

    /// Cancels any pending debounce timer immediately and advances the generation token.
    public func cancel(
        reason: ProactiveCompletionCancelReason,
        onCancel: (@Sendable (ProactiveCompletionCancelReason) -> Void)? = nil
    ) {
        let previousCancel: (@Sendable () -> Void)? = lock.withLock {
            generation &+= 1
            let prev = pendingCancel
            pendingCancel = nil
            return prev
        }
        previousCancel?()
        if let onCancel {
            queue.async {
                onCancel(reason)
            }
        }
    }
}
