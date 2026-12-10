import AppKit
import Foundation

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
    private static var stashedAt: Date?
    private static var sourcePID: pid_t?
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

    public static func stash(_ text: String, sourcePID: pid_t? = nil) {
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
        stashedAt = now
        Self.sourcePID = sourcePID
        let workItem = DispatchWorkItem {
            clearIfGenerationMatches(generation)
        }
        ttlWorkItem = workItem
        lock.unlock()

        DispatchQueue.main.asyncAfter(deadline: .now() + ttl, execute: workItem)
    }

    /// Returns and clears the stashed original, or `nil` when empty or expired.
    public static func consume() -> String? {
        let now = currentDate()
        lock.lock()
        defer { lock.unlock() }
        clearIfExpiredLocked(now: now)
        let value = originalText
        clearLocked()
        return value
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
        stashedAt = nil
        sourcePID = nil
        stashGeneration &+= 1
        ttlWorkItem?.cancel()
        ttlWorkItem = nil
    }
}
