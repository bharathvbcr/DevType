import Foundation
#if canImport(AppKit)
import AppKit
#endif

extension SnippetStore {
    // MARK: - Coalesced background disk persistence

    /// True while one or more in-memory mutations have not yet landed on disk.
    var hasPendingUnflushedWrites: Bool {
        flushStateLock.lock()
        defer { flushStateLock.unlock() }
        return pendingMutationGeneration != flushedGeneration
    }

    /// Number of full-library disk writes performed by `writeGroupsToDisk` on this store.
    var observedDiskWriteCountForTesting: Int {
        flushStateLock.lock()
        defer { flushStateLock.unlock() }
        return diskWriteCountForTesting
    }

    func recordDiskWriteForTesting() {
        flushStateLock.lock()
        diskWriteCountForTesting += 1
        flushStateLock.unlock()
    }

    /// Marks the current in-memory generation as durable on disk and invalidates any
    /// older queued debounced flush token. Call only after a synchronous disk write,
    /// conflict adoption, or relocation has updated `_cachedGroups` and `savedDigest`.
    func markDiskStateCleanLocked() {
        flushStateLock.lock()
        pendingMutationGeneration &+= 1
        flushedGeneration = pendingMutationGeneration
        scheduledFlushGeneration &+= 1
        flushStateLock.unlock()
    }

    /// Installs the `NSApplication.willTerminateNotification` observer modeled on
    /// `DebouncedSidecarWriter` so pending mutations flush synchronously before exit.
    func installTerminateHook() {
        #if canImport(AppKit)
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            _ = self?.flushPendingWrites()
        }
        #endif
    }

    /// Schedules a debounced background flush for `token`. Any newer mutation or explicit
    /// `flushPendingWrites()` advances `scheduledFlushGeneration` and supersedes this tick.
    func scheduleDebouncedFlush(for token: UInt64) {
        if flushInterval == 0 {
            flushQueue.async { [weak self] in
                _ = self?.performDiskFlushIfCurrent(token)
            }
            return
        }
        flushQueue.asyncAfter(deadline: .now() + flushInterval) { [weak self] in
            _ = self?.performDiskFlushIfCurrent(token)
        }
    }

    /// Blocks until the latest in-memory generation has been persisted to disk (or failed)
    /// and returns the resulting `SaveOutcome`.
    ///
    /// Safe to call from termination hooks, CLI commands, and resource-coupled transactions.
    /// Never acquires `rmwLock` on `flushQueue`, so it cannot deadlock against `rmwLock`.
    @discardableResult
    public func flushPendingWrites() -> SaveOutcome {
        flushStateLock.lock()
        // Invalidate any queued debounced write so it cannot re-run redundantly after us.
        scheduledFlushGeneration &+= 1
        flushStateLock.unlock()
        return flushQueue.sync {
            self.performDiskFlush()
        }
    }

    @discardableResult
    private func performDiskFlushIfCurrent(_ token: UInt64) -> SaveOutcome? {
        flushStateLock.lock()
        let isCurrent = token == scheduledFlushGeneration
        flushStateLock.unlock()
        guard isCurrent else { return nil }
        return performDiskFlush()
    }

    /// Acquires `diskWriteLock` and flushes all dirty in-memory generations to disk.
    @discardableResult
    func performDiskFlush() -> SaveOutcome {
        diskWriteLock.lock()
        defer { diskWriteLock.unlock() }
        return performDiskFlushHoldingWriteLock()
    }

    /// Caller must hold `diskWriteLock`. Loops until every in-memory generation that arrived
    /// before or during the disk write has landed on disk, or until a write fails/blocks.
    @discardableResult
    func performDiskFlushHoldingWriteLock() -> SaveOutcome {
        var lastOutcome: SaveOutcome = .saved
        while true {
            lock.lock()
            let snapshot = _cachedGroups
            flushStateLock.lock()
            let targetGeneration = pendingMutationGeneration
            let alreadyFlushed = (targetGeneration == flushedGeneration)
            flushStateLock.unlock()
            lock.unlock()

            if alreadyFlushed {
                return blockedReason() ?? lastOutcome
            }

            guard let groups = snapshot else {
                return hardFailure() ?? blockedReason() ?? .saved
            }

            let write = writeGroupsToDisk(
                groups,
                force: false,
                bypassHardFailure: false,
                safetyKind: nil
            )
            let outcome = write.outcome

            guard outcome.didSave else {
                DevTypeLog.store.error(
                    "[Store] Deferred flush did not land outcome=\(outcome.diagnosticLabel, privacy: .public)"
                )
                saveBlockLock.lock()
                if _saveBlocked == nil {
                    _saveBlocked = outcome
                }
                saveBlockLock.unlock()
                publishSaveFailure(outcome)
                return outcome
            }

            lastOutcome = outcome
            flushStateLock.lock()
            if targetGeneration > flushedGeneration {
                flushedGeneration = targetGeneration
            }
            let stillDirty = (pendingMutationGeneration != flushedGeneration)
            flushStateLock.unlock()

            publishSaveFailure(nil)

            if !stillDirty {
                if secretPurgeEnabled {
                    requestOrphanSecretCleanupRetry()
                }
                return outcome
            }
        }
    }
}
