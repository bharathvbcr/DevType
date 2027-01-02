import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Snippet snapshot, cached context and flag accessors.
extension EventTapEngine {
    /// §2.1: the setter is the **only** place the matcher is built. The tap callback used to
    /// reconstruct `AbbreviationMatcher(snippets:)` on every keystroke — at 1000 snippets that is
    /// ~2000 dictionary inserts + ~1000 string allocations per typed character, inside a
    /// CGEventTap callback macOS disables when it runs long.
    public var snippets: [SnippetModel] {
        get {
            matchStateLock.lock()
            defer { matchStateLock.unlock() }
            return _matchSnapshot.snippets
        }
        set {
            matchStateLock.lock()
            let revision = _snapshotRevision &+ 1
            _snapshotRevision = revision
            let activeAutoCorrectionRules = _autoCorrectionRules
            matchStateLock.unlock()

            // Secrets are filtered out here, at the one door into the matcher, rather than at the
            // callers. A keychain-backed snippet must never be reachable by typing: Secure Input
            // means the trigger cannot be seen where it would be wanted, and everywhere else a
            // trigger that fires on typing would put a password into the chat window the user was
            // mid-sentence in. Filtering in the setter means no future caller can reintroduce it,
            // and the value is not in the struct to leak even if one tried.
            let matchable = newValue.filter(\.isTypedTriggerExpandable)

            // Build outside the lock: a rebuild can take milliseconds at large libraries and the
            // tap callback reads this lock on the keystroke path.
            // Nested lookup reads the cached bundle when the reference resolves. Do not filter
            // app scope into the snapshot (it is shared across apps) and do not call NSWorkspace
            // here — the tap path already refuses that.
            let snapshot = SnippetMatchSnapshot(
                snippets: matchable,
                revision: revision,
                frontmostBundleID: { [weak self] in self?.cachedFrontmostBundleID },
                autoCorrectionRules: activeAutoCorrectionRules
            )

            // Kept **unfiltered** for `silentNoExpandDiagnostics()` only. The matcher must never
            // see it: the whole point of the filter above is that a secret is not reachable from
            // the keystroke path. This copy carries triggers, and a secret's `replacementText` is
            // empty by construction (`SnippetModel.init`), so no value is retained here.
            libraryLock.lock()
            _fullLibrary = newValue.map { snippet in
                var stripped = snippet
                stripped.replacementText = snippet.isSecret ? "" : snippet.replacementText
                return stripped
            }
            libraryLock.unlock()

            matchStateLock.lock()
            // Last writer wins; a slower build must never clobber a newer one.
            if snapshot.revision >= _matchSnapshot.revision {
                _matchSnapshot = snapshot
            }
            matchStateLock.unlock()

            logOverlongTriggers(in: snapshot)
            if snapshot.hasAnyURLScopedSnippets {
                scheduleBrowserURLRefreshIfNeeded(for: frontmostContext, snapshot: snapshot)
            }
        }
    }

    /// Active auto-correction rules compiled into `matchSnapshot`.
    public var autoCorrectionRules: AutoCorrectionRuleSet {
        get {
            matchStateLock.lock()
            defer { matchStateLock.unlock() }
            return _autoCorrectionRules
        }
        set {
            updateAutoCorrectionRules(newValue)
        }
    }

    /// Atomically updates `autoCorrectionRules` and swaps in a fresh `SnippetMatchSnapshot`
    /// preserving the current snippets so the tap callback sees the new rules with zero rebuilds.
    public func updateAutoCorrectionRules(_ rules: AutoCorrectionRuleSet) {
        matchStateLock.lock()
        _autoCorrectionRules = rules
        let currentSnippets = _matchSnapshot.snippets
        let revision = _snapshotRevision &+ 1
        _snapshotRevision = revision
        matchStateLock.unlock()

        let snapshot = SnippetMatchSnapshot(
            snippets: currentSnippets,
            revision: revision,
            frontmostBundleID: { [weak self] in self?.cachedFrontmostBundleID },
            autoCorrectionRules: rules
        )

        matchStateLock.lock()
        if snapshot.revision >= _matchSnapshot.revision {
            _matchSnapshot = snapshot
        }
        matchStateLock.unlock()
    }

    /// Thread that last ran `applySnippetSnapshot`'s build. Direct `snippets` assignment
    /// does not update this; tests that assign the setter stay synchronous on purpose.
    public var lastSnippetSnapshotBuiltOnMain: Bool {
        matchStateLock.lock()
        defer { matchStateLock.unlock() }
        return _lastSnippetSnapshotBuiltOnMain
    }

    /// Rebuilds the matcher. A main-thread caller (the library listener during a UI save)
    /// queues the build so the snapshot is not constructed on the main thread. A caller
    /// that is already off main runs inline and may wait. The setter stays synchronous.
    public func applySnippetSnapshot(_ snippets: [SnippetModel], completion: (() -> Void)? = nil) {
        let build = { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.matchStateLock.lock()
            self._lastSnippetSnapshotBuiltOnMain = Thread.isMainThread
            self.matchStateLock.unlock()
            self.snippets = snippets
            completion?()
        }
        if Thread.isMainThread {
            snapshotQueue.async(execute: build)
        } else {
            build()
        }
    }

    /// §2.1: current immutable `(snippets, matcher)` pair. Cheap — one reference copy.
    public var matchSnapshot: SnippetMatchSnapshot {
        matchStateLock.lock()
        defer { matchStateLock.unlock() }
        return _matchSnapshot
    }

    /// §2.3: last known frontmost app context (bundle ID, PID, mute + terminal verdicts).
    /// Updated from the `didActivateApplication` observer, never read from AppKit on the tap thread.
    public var frontmostContext: FrontmostContext {
        contextLock.lock()
        defer { contextLock.unlock() }
        return _frontmostContext
    }

    public var cachedFrontmostBundleID: String? {
        contextLock.lock()
        defer { contextLock.unlock() }
        return _frontmostContext.bundleID
    }

    /// User pause flag. When false, matching is skipped but the tap may still be installed.
    /// Persisted across launches so a deliberate pause survives relaunch / rebuild.
    public var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock()
            let changed = _isEnabled != newValue || _temporaryPauseMode != nil
            cancelTemporaryPauseTimerLocked()
            _temporaryPauseMode = nil
            _isEnabled = newValue
            lock.unlock()
            if !newValue {
                // Pausing must silence everything already in motion, not just future matches: a
                // hold armed moments ago still has a live debounce timer, and firing it would
                // expand text while the user believes DevType is off.
                heldCoordinator.cancelAll(reason: .unobservedInput)
                clearProactiveContextBuffer(reason: .disabled)
                pipeline.cancelCurrentInjection()
            }
            UserDefaults.standard.set(!newValue, forKey: ProcessIdentity.userPausedDefaultsKey)
            if changed {
                notifyPauseStateChanged(nil)
            }
        }
    }

    /// Active temporary pause mode, if any (`.timed`, `.untilAppSwitch`, or `.skipNextExpansion`).
    public var temporaryPauseMode: TemporaryPauseMode? {
        lock.withLock { _temporaryPauseMode }
    }

    /// Pauses expansion for `duration` seconds, then resumes automatically.
    /// Does not persist `ProcessIdentity.userPausedDefaultsKey` so relaunching DevType starts enabled.
    public func pauseTemporarily(for duration: TimeInterval) {
        guard duration > 0 else {
            cancelTemporaryPause(resumeIfPaused: true)
            return
        }
        let deadline = now().addingTimeInterval(duration)
        let mode = TemporaryPauseMode.timed(until: deadline)
        lock.lock()
        cancelTemporaryPauseTimerLocked()
        let token = _temporaryPauseToken
        _isEnabled = false
        _temporaryPauseMode = mode
        let timer = DispatchSource.makeTimerSource(queue: processingQueue)
        timer.schedule(deadline: .now() + duration, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.handleTemporaryPauseTimerFired(token: token)
        }
        _temporaryPauseTimer = timer
        timer.resume()
        lock.unlock()

        heldCoordinator.cancelAll(reason: .unobservedInput)
        pipeline.cancelCurrentInjection()
        notifyPauseStateChanged(mode)
    }

    /// Pauses expansion until the user activates a different non-DevType application.
    /// Does not persist `ProcessIdentity.userPausedDefaultsKey` so relaunching DevType starts enabled.
    public func pauseUntilAppSwitch(originBundleID: String? = nil, originPID: pid_t? = nil) {
        let resolvedBundleID: String?
        let resolvedPID: pid_t?
        if originBundleID != nil || originPID != nil {
            resolvedBundleID = originBundleID
            resolvedPID = originPID
        } else if isDevTypeFrontmost() {
            resolvedBundleID = LastExternalAppTracker.shared.lastExternalApp?.bundleIdentifier
            resolvedPID = nil
        } else {
            let context = frontmostContext
            resolvedBundleID = context.bundleID
            resolvedPID = context.processID
        }
        let mode = TemporaryPauseMode.untilAppSwitch(
            originBundleID: resolvedBundleID,
            originPID: resolvedPID
        )
        lock.lock()
        cancelTemporaryPauseTimerLocked()
        _isEnabled = false
        _temporaryPauseMode = mode
        lock.unlock()

        heldCoordinator.cancelAll(reason: .unobservedInput)
        pipeline.cancelCurrentInjection()
        notifyPauseStateChanged(mode)
    }

    /// Keeps expansion enabled, but suppresses the next matched trigger once and then clears itself.
    public func armSkipNextExpansion() {
        lock.lock()
        cancelTemporaryPauseTimerLocked()
        _isEnabled = true
        _temporaryPauseMode = .skipNextExpansion
        lock.unlock()
        notifyPauseStateChanged(.skipNextExpansion)
    }

    /// Clears any active temporary pause mode and cancels any pending auto-resume timer.
    public func cancelTemporaryPause(resumeIfPaused: Bool = true) {
        var didChange = false
        lock.lock()
        if let previousMode = _temporaryPauseMode {
            cancelTemporaryPauseTimerLocked()
            _temporaryPauseMode = nil
            if resumeIfPaused, previousMode != .skipNextExpansion {
                _isEnabled = true
            }
            didChange = true
        }
        lock.unlock()
        if didChange {
            notifyPauseStateChanged(nil)
        }
    }

    func cancelTemporaryPauseTimerLocked() {
        _temporaryPauseToken &+= 1
        _temporaryPauseTimer?.cancel()
        _temporaryPauseTimer = nil
    }

    private func handleTemporaryPauseTimerFired(token: UInt64) {
        var resumed = false
        lock.lock()
        if _temporaryPauseToken == token, case .timed = _temporaryPauseMode {
            cancelTemporaryPauseTimerLocked()
            _temporaryPauseMode = nil
            _isEnabled = true
            resumed = true
        }
        lock.unlock()
        if resumed {
            notifyPauseStateChanged(nil)
        }
    }

    func resumeFromAppSwitchIfNeeded(newBundleID: String?, newPID: pid_t?) {
        var resumed = false
        lock.lock()
        if case .untilAppSwitch(let originBundleID, let originPID) = _temporaryPauseMode {
            let isSameOrigin: Bool
            if originBundleID != nil && originPID != nil {
                isSameOrigin = newBundleID == originBundleID && newPID == originPID
            } else if let originBundleID {
                isSameOrigin = newBundleID == originBundleID
            } else if let originPID {
                isSameOrigin = newPID == originPID
            } else {
                isSameOrigin = false
            }
            if !isSameOrigin {
                cancelTemporaryPauseTimerLocked()
                _temporaryPauseMode = nil
                _isEnabled = true
                resumed = true
            }
        }
        lock.unlock()
        if resumed {
            notifyPauseStateChanged(nil)
        }
    }

    func consumeSkipNextExpansionIfArmed() -> Bool {
        var consumed = false
        lock.lock()
        if _temporaryPauseMode == .skipNextExpansion {
            _temporaryPauseMode = nil
            consumed = true
        }
        lock.unlock()
        if consumed {
            notifyPauseStateChanged(nil)
        }
        return consumed
    }

    /// Whether a CGEvent tap is currently installed (independent of user pause).
    public var isTapRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isTapRunning
    }

    /// Whether the engine currently intends to keep a CGEvent tap installed (remains true across
    /// transient `start()` failures so the health monitor retries reinstall with backoff).
    public var wantsTapRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _wantsTapRunning
    }

    /// Whether `start()` has been called at all in this process.
    ///
    /// The window between the status item appearing and `PermissionCoordinator.start()`
    /// installing the tap is real — roughly 50ms at launch — and during it the tap is not
    /// running for the most ordinary reason there is: nobody has asked it to yet. Any status
    /// refresh landing in that window rendered Tap Failed, because "not running" was the only
    /// thing the display could see. Startup order alone cannot fix that; one more early
    /// refresh puts the flash straight back, which is why `setupStatusItem` carries a comment
    /// telling the next reader not to add one.
    public var hasAttemptedTapStart: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _hasAttemptedTapStart
    }

    /// True while an expansion inject + clipboard restore is in flight; matching is suppressed.
    public var isExpanding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isExpanding
    }

    /// When true, the tap still runs but abbreviation matching is skipped (fill-in panels, inline search).
    /// True while the suspend reference count is greater than zero.
    public var matchingSuspended: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _matchingSuspendCount > 0
    }

    /// Increment the matching-suspend reference count. Nested callers must pair with `resumeMatching()`.
    ///
    /// Prefer `suspendMatching(reason:)`, which returns an owned token. This bare pair is the
    /// primitive underneath it: balancing it correctly is the caller's problem, and every
    /// historical way of getting that wrong stops the app expanding anything at all.
    public func suspendMatching() {
        // Deliberately does **not** go through `suspendMatching(reason:)`: that returns an owned
        // token, and a discarded token deallocates immediately and releases itself, so the
        // suspension would end on the same line it began.
        performSuspend(id: nil, reason: "unattributed")
    }

    /// Decrement the matching-suspend reference count (clamped at zero). Matching resumes only when count hits 0.
    ///
    /// Clamping at zero is a safety net, not a licence: a spurious resume with another owner's
    /// suspension live *steals* it, and matching restarts under a panel that is still collecting
    /// keystrokes. `MatchingSuspension` exists so neither mistake is expressible.
    public func resumeMatching() {
        releaseSuspension(id: nil)
    }
}
