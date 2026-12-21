import AppKit
import Foundation

/// Typed undo target stored by `AIUndoStore`.
public enum AIUndoEntry {
    /// Restores the original text in an external macOS application by replacing/erasing
    /// `transformedText` when the target app still matches `sourcePID`.
    case externalApp(originalText: String, transformedText: String?, sourcePID: pid_t?)
    /// Restores the original text inside an in-app DevType editor (such as `AISandboxSheet`)
    /// via a weak-capturing closure so `SourceAppDelivery` is never invoked for `.ownProcess`.
    case inAppEditor(originalText: String, undoAction: () -> Void)

    public var originalText: String {
        switch self {
        case .externalApp(let text, _, _), .inAppEditor(let text, _):
            return text
        }
    }
}

/// Stashes the pre-transform selection for AI replaces so the palette and status menu
/// can offer "Undo Last AI". Single-slot, process-local (not persisted).
///
/// The stash holds a copy of the user's selection text, so it stays scoped to the
/// replacement session without dying on source-app reactivation:
/// - Reactivating the source app or DevType itself preserves the stash.
/// - Switching to a third app clears the stash when `sourcePID` is known.
/// - Screen sleep, session resign (fast user switch / lock), or a 120-second TTL
///   clears the stash so selection text is never pinned in memory indefinitely.
public enum AIUndoStore {
    public static let ttl: TimeInterval = 120

    private static let lock = NSLock()
    private static var originalText: String?
    private static var transformedText: String?
    private static var stashedAt: Date?
    private static var sourcePID: pid_t?
    private static var inAppUndoAction: (() -> Void)?
    private static var stashGeneration: UInt64 = 0
    private static var ttlWorkItem: DispatchWorkItem?
    private static var _nowProvider: () -> Date = Date.init

    /// Injectable clock for deterministic TTL tests.
    static var nowProvider: () -> Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _nowProvider
        }
        set {
            lock.lock()
            _nowProvider = newValue
            lock.unlock()
        }
    }

    /// Installed once, on first use (`stash` is the only writer, so it forces
    /// installation). Block-based observers retained forever by the static — the
    /// store lives for the process. Main queue: `clear()` touches UI-adjacent state
    /// and callers already assume main-thread semantics.
    private static let lifecycleTokens: [NSObjectProtocol] = {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let activateToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let activatedPID = (
                notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            )?.processIdentifier
            handleActivatedApplication(pid: activatedPID)
        }
        let sleepToken = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { _ in clear() }
        let sessionResignToken = workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in clear() }
        return [activateToken, sleepToken, sessionResignToken]
    }()

    public static var hasUndo: Bool {
        let now = currentDate()
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        return originalText != nil
    }

    /// Preview of the stashed original (truncated), for palette rows.
    public static var preview: String? {
        let now = currentDate()
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        guard let text = originalText, !text.isEmpty else { return nil }
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 80 ? String(flat.prefix(77)) + "…" : flat
    }

    public static func stash(
        _ text: String,
        transformedText: String? = nil,
        sourcePID: pid_t? = nil
    ) {
        // Force the workspace observers to exist before the first value lands,
        // so there is no window where a stash can outlive its clear hooks.
        _ = lifecycleTokens
        let trimmed = text
        guard !trimmed.isEmpty else { return }

        let now = currentDate()
        lock.lock()
        ttlWorkItem?.cancel()
        stashGeneration &+= 1
        let generation = stashGeneration
        originalText = trimmed
        Self.transformedText = transformedText
        stashedAt = now
        Self.sourcePID = sourcePID
        inAppUndoAction = nil
        let workItem = DispatchWorkItem {
            clearIfGenerationMatches(generation)
        }
        ttlWorkItem = workItem
        lock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + ttl, execute: workItem)
    }

    /// Stashes an in-app editor transform (such as `AISandboxSheet`) so DevType's global
    /// Undo Last AI action invokes the editor's undo closure instead of external paste delivery.
    /// Callers must capture any sheet/window controller weakly inside `undoAction`.
    public static func stashInAppEditor(_ text: String, undoAction: @escaping () -> Void) {
        _ = lifecycleTokens
        let trimmed = text
        guard !trimmed.isEmpty else { return }

        let now = currentDate()
        lock.lock()
        ttlWorkItem?.cancel()
        stashGeneration &+= 1
        let generation = stashGeneration
        originalText = trimmed
        transformedText = nil
        stashedAt = now
        sourcePID = nil
        inAppUndoAction = undoAction
        let workItem = DispatchWorkItem {
            clearIfGenerationMatches(generation)
        }
        ttlWorkItem = workItem
        lock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + ttl, execute: workItem)
    }

    /// Non-consuming snapshot of the typed undo entry and its generation token,
    /// or `nil` when empty or expired. Call `consumeIfMatching(generation:)` after
    /// delivery confirms success so failed or refused undos keep the entry intact.
    public static func peekEntry() -> (entry: AIUndoEntry, generation: UInt64)? {
        let now = currentDate()
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        guard let value = originalText else {
            clearLocked()
            return nil
        }
        let entry: AIUndoEntry
        if let undoAction = inAppUndoAction {
            entry = .inAppEditor(originalText: value, undoAction: undoAction)
        } else {
            entry = .externalApp(
                originalText: value,
                transformedText: transformedText,
                sourcePID: sourcePID
            )
        }
        return (entry, stashGeneration)
    }

    /// Consumes the current undo entry only if its generation still matches `generation`.
    /// Prevents a late undo completion from clearing a newer transform's stash.
    @discardableResult
    public static func consumeIfMatching(generation: UInt64) -> Bool {
        let now = currentDate()
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        guard originalText != nil, stashGeneration == generation else {
            return false
        }
        clearLocked()
        return true
    }

    /// Returns and clears the typed undo entry, or `nil` when empty or expired.
    public static func consumeEntry() -> AIUndoEntry? {
        let now = currentDate()
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        guard let value = originalText else {
            clearLocked()
            return nil
        }
        let entry: AIUndoEntry
        if let undoAction = inAppUndoAction {
            entry = .inAppEditor(originalText: value, undoAction: undoAction)
        } else {
            entry = .externalApp(
                originalText: value,
                transformedText: transformedText,
                sourcePID: sourcePID
            )
        }
        clearLocked()
        return entry
    }

    /// Returns and clears the stashed original, or `nil` when empty or expired.
    public static func consume() -> String? {
        consumeEntry()?.originalText
    }

    /// Non-consuming read of the stashed original, or `nil` when empty or expired.
    ///
    /// Exists for `AIPromptLeakGuard.injectionVerdict` at the injection seam: both AI
    /// flows stash the source selection immediately before handing off the result, so
    /// the guard can exempt prompt clauses the author's own text contains without
    /// racing the later Undo flow (`consume()` stays exclusive to it).
    public static func stashedOriginal() -> String? {
        let now = currentDate()
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        return originalText
    }

    /// Drops the stashed original. Reached from the workspace observers and TTL timer
    /// above; also the test / reset hook.
    public static func clear() {
        lock.lock()
        clearLocked()
        lock.unlock()
    }

    /// Clears the stash only when it holds an `.inAppEditor` entry so dismissing an
    /// in-app editor never leaks or triggers stale undos while leaving external-app
    /// undo entries untouched.
    public static func clearInAppEditorUndo() {
        lock.lock()
        if inAppUndoAction != nil {
            clearLocked()
        }
        lock.unlock()
    }

    /// Evaluates an application activation event against the stashed `sourcePID`.
    /// Internal so tests can exercise third-app switching deterministically without
    /// spawning external processes.
    static func handleActivatedApplication(pid activatedPID: pid_t?) {
        let now = currentDate()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        guard originalText != nil else { return }
        guard let trackedSourcePID = sourcePID else { return }
        guard let activatedPID else { return }
        if activatedPID == trackedSourcePID || activatedPID == ownPID {
            return
        }
        clearLocked()
    }

    private static func currentDate() -> Date {
        lock.lock()
        let provider = _nowProvider
        lock.unlock()
        return provider()
    }

    private static func clearIfGenerationMatches(_ generation: UInt64) {
        lock.lock()
        if stashGeneration == generation {
            clearLocked()
        }
        lock.unlock()
    }

    private static func clearIfExpiredLocked(now: Date) {
        guard let stashedAt else { return }
        if now.timeIntervalSince(stashedAt) >= ttl {
            clearLocked()
        }
    }

    private static func clearLocked() {
        originalText = nil
        transformedText = nil
        stashedAt = nil
        sourcePID = nil
        inAppUndoAction = nil
        stashGeneration &+= 1
        ttlWorkItem?.cancel()
        ttlWorkItem = nil
    }
}
