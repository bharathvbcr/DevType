import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Tap callback and per-event handling.
extension EventTapEngine {
    /// Testable policy: whether this key should clear the ring buffer (no append / no match).
    public static func shouldResetBuffer(flags: CGEventFlags, keyCode: Int64) -> Bool {
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            return true
        }
        if KeyClassifier.action(forKeyCode: Int(keyCode)) == .clearBuffer {
            return true
        }
        if bufferResetKeyCodes.contains(keyCode) {
            return true
        }
        // Option / modified Backspace deletes a word or otherwise desyncs single-char removeLast.
        if keyCode == 51 {
            let modifiers: CGEventFlags = [.maskAlternate, .maskShift, .maskCommand, .maskControl]
            if !flags.intersection(modifiers).isEmpty {
                return true
            }
        }
        return false
    }

    /// Whether a key that reaches the field drops the selection it finds there. Shift with a
    /// caret-moving key extends the selection instead, and its own notification refreshes the cache.
    static func dismissesSelection(flags: CGEventFlags, keyCode: Int64) -> Bool {
        selectionDismissingKeyCodes.contains(keyCode) && !flags.contains(.maskShift)
    }

    /// Autorepeat must not append or match — holding a key floods the ring buffer.
    public static func shouldIgnoreForMatching(isAutorepeat: Bool) -> Bool {
        isAutorepeat
    }

    /// InjectionPlanner contract: never keep a swallow if expand is refused.
    /// Sync-safe refuse (cached snapshot + planner) must pass the key through; async refuse must reinject.
    public static func shouldSwallowTrigger(plan: InjectionPlan) -> Bool {
        if case .refuse = plan { return false }
        return true
    }

    /// True when a deferred refuse must restore the swallowed final key to the target field.
    public static func mustReinjectOnRefuse(didSwallow: Bool) -> Bool {
        didSwallow
    }


    /// A real key the tap hands to the field without matching it (matching suspended or disabled,
    /// Secure Input, autorepeat, a caret-moving or chorded key, a key racing the type-ahead
    /// replay). It reaches the field, so an operation in flight — an AI delivery, whose matching
    /// suspension is exactly why this branch is taken, or a replace confirm about to write focus —
    /// must see the input revision move. Only a key swallowed into type-ahead never does, and that
    /// path returns before any of these.
    private func noteBypassedRealKey() {
        pipeline.noteDeliveryInput()
    }

    /// The whole tap hot path. Extracted from the C callback so it can use `autoreleasepool`,
    /// early `return`s and instance state directly.
    ///
    /// Everything here must be safe off the main thread (§1.1): no AppKit, no synchronous AX IPC,
    /// no disk. AppKit-derived facts come from the caches refreshed by the app-switch /
    /// input-source observers (§2.3).
    func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout {
            handleTapDisabled(reason: .timeout)
            return Unmanaged.passUnretained(event)
        }
        if type == .tapDisabledByUserInput {
            handleTapDisabled(reason: .userInput)
            return Unmanaged.passUnretained(event)
        }

        let isSynthetic = event.getIntegerValueField(.eventSourceUserData) == SyntheticEventMarker.magicUserData
        var clockMark: InputClock.Mark?
        if !isSynthetic {
            if EventTapEngine.mouseDownTypes.contains(type) || type == .keyDown {
                clockMark = inputClock.mark(at: inputClock.seconds(fromEventTimestamp: event.timestamp))
            }
        }

        // Mouse clicks move the caret — buffer is no longer valid.
        if EventTapEngine.mouseDownTypes.contains(type) {
            // §8.3: and any keystrokes being held for an in-flight expansion must go out *now*,
            // at the caret they were typed at. Replaying them after the click would type them
            // wherever the user just clicked.
            lock.lock()
            let holdPID = _typeAhead.holdPID
            let wasHolding = _typeAhead.isHolding
            let stranded = _typeAhead.flushForCaretChange()
            let onPassiveOverlayEvent = _onPassiveOverlayEvent
            let onPassiveOverlayMouseDown = _onPassiveOverlayMouseDown
            let onTriggerAutocompleteMouseDown = _onTriggerAutocompleteMouseDown
            lock.unlock()
            if !isSynthetic, let onPassiveOverlayEvent {
                _ = onPassiveOverlayEvent(.dismissMouseDown)
            }
            onPassiveOverlayMouseDown?()
            onTriggerAutocompleteMouseDown?()
            // The click abandons an inject that has not begun writing. Its terminator is settled,
            // not typed: whether a post from here lands before or after the click is unverified,
            // and after it the caret is wherever the user clicked (see the surrender's doc).
            if wasHolding {
                surrenderHoldPuttingTerminatorBack(
                    heldFor: holdPID, reason: "caret moved (click)", postTerminator: false
                )
            }
            replayTypeAhead(stranded, heldFor: holdPID, reason: "caret moved (click)")
            cancelProactiveCompletionSchedule(reason: .mouseClick)
            resetBuffer()
            if !isSynthetic { onSelectionDismissed() }
            // §3.1: same rule as escape/arrows below — the caret moved, so the recorded expansion
            // no longer describes what sits in front of it. Clicks were the one caret move that
            // kept the record alive, which let a click + backspace within the undo window fire a
            // blind erase at the click position in AX-opaque hosts.
            pipeline.clearLastExpansion()
            // §3.1d: a click during an *in-flight* delivery moves the caret around text whose
            // final geometry the record cannot know. The counter is drained into that record's
            // input count when delivery completes; outside a delivery it is discarded at the next
            // `beginDeliveryWindow()`.
            pipeline.noteDeliveryInput()
            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            handleFlagsChanged(event)
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        // Voice modifier push-to-talk: any real key press aborts a pending modifier-only arm.
        // Runs off-main and never touches AppKit. Bare Escape cancellation of an active voice
        // session is handled below by `onEscapeKey` (PR #100), not here.
        if !isSynthetic {
            handleVoiceOtherKeyDown()
        }

        // §2.4: one lock acquisition for all gate flags instead of separate locks.
        lock.lock()
        let expanding = _isExpanding
        let enabled = _isEnabled
        let polledSecureFlag = _isSecureInputActive
        let suspended = _matchingSuspendCount > 0
        let replayInFlight = _replayInFlight
        let onEscapeKey = _onEscapeKey
        let onProactiveCompletionKey = _onProactiveCompletionKey
        let onPassiveOverlayEvent = _onPassiveOverlayEvent
        let onPassiveOverlayKey = _onPassiveOverlayKey
        let onTriggerAutocompleteKey = _onTriggerAutocompleteKey
        lock.unlock()

        // Pass through while inject+restore owns the critical section.
        // Must NOT swallow synthetic HID (backspace / ⌘V / arrows) we post ourselves.
        if expanding || isSynthetic {
            // §8.3: the expansion is still being delivered. Passing a real keystroke through here
            // is what let `a` land in front of `ScholarLM` — the paste was still in flight. Hold
            // it instead and replay after delivery, so ordering matches an instant expansion.
            if expanding, !isSynthetic {
                let admission = admitTypeAhead(event: event)
                // §3.1d: count before acting on the decision. The key itself counts when it is
                // field-touching; a flush additionally counts its replayed characters, which
                // land mid-delivery even when the trigger key was inert (F-key flush).
                let units = ExpansionUndoPolicy.deliveryInputUnits(
                    keyContaminates: admission.contaminatesBlindUndo,
                    flushReplayCount: admission.decision.replayCount
                )
                if units > 0 {
                    pipeline.noteDeliveryInput(units: units)
                } else if admission.decision != .swallow {
                    // A key that reaches the field but that no unit count describes (a dead
                    // key's marked accent, an F-key) is still not the field the erase was
                    // planned against. Move the revision; leave the undo counters alone.
                    pipeline.noteUncountedDeliveryKey()
                }
                switch admission.decision {
                case .swallow:
                    // Held for replay after delivery, so it never touches the field under the
                    // erase: it must not count as input that invalidates the expansion.
                    if let clockMark { inputClock.retract(clockMark) }
                    return nil
                case .flushThenPassThrough(let replay):
                    // Before the held keys: the terminator was typed before all of them.
                    surrenderHoldPuttingTerminatorBack(
                        heldFor: admission.holdPID, reason: "hold released early"
                    )
                    replayTypeAhead(replay, heldFor: admission.holdPID, reason: "hold released early")
                case .passThrough:
                    break
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Allow passive floating overlays (e.g. `.ghostText`) to accept on bare Tab or dismiss on
        // bare Escape without stealing focus or leaking the keystroke to the host app, and clear
        // the overlay on any other keystroke while passing that keystroke through.
        if let onPassiveOverlayEvent {
            let tapKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let tapIsAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let tapHasNoModifiers = event.flags.isDisjoint(with: [
                .maskCommand, .maskAlternate, .maskControl, .maskShift
            ])
            if !tapIsAutorepeat, tapHasNoModifiers, tapKeyCode == 48 {
                if onPassiveOverlayEvent(.acceptTab) {
                    noteBypassedRealKey()
                    resetBuffer()
                    pipeline.clearLastExpansion()
                    return nil
                }
            } else if !tapIsAutorepeat, tapHasNoModifiers, tapKeyCode == 53 {
                if onPassiveOverlayEvent(.dismissEscape) {
                    noteBypassedRealKey()
                    resetBuffer()
                    pipeline.clearLastExpansion()
                    return nil
                }
            } else {
                _ = onPassiveOverlayEvent(.dismissOtherKey)
            }
        }

        // Allow non-activating overlays (e.g. VoiceHUDPanel) to cancel on bare Escape without
        // stealing focus or leaking Escape to the frontmost app, even when snippet expansion is
        // disabled, suspended, or paused for Secure Input.
        if let onEscapeKey,
           event.getIntegerValueField(.keyboardEventKeycode) == 53,
           event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
           event.flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl, .maskShift]),
           onEscapeKey() {
            noteBypassedRealKey()
            resetBuffer()
            pipeline.clearLastExpansion()
            return nil
        }

        // Non-activating key interception for a visible caret-anchored trigger autocomplete popup:
        // Up/Down arrows navigate selection (preserving `ringBuffer`), Tab/Return/⌘1–⌘9 accept,
        // and bare Escape dismisses without leaking Escape to the host app.
        if let onTriggerAutocompleteKey {
            let acKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let acAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let decision = onTriggerAutocompleteKey(acKeyCode, event.flags, acAutorepeat)
            switch decision {
            case .ignore:
                break
            case .consumeKeepBuffer:
                return nil
            case .consumeResetBuffer:
                noteBypassedRealKey()
                resetBuffer()
                pipeline.clearLastExpansion()
                return nil
            }
        }

        // Non-activating key interception for a visible proactive completion chip:
        // Tab (accept full), Option+Right (accept next word), and bare Escape (dismiss).
        // Only swallows when the handler returns `true` (chip visible and handled).
        if let onProactiveCompletionKey,
           let action = Self.proactiveCompletionKeyAction(for: event),
           onProactiveCompletionKey(action) {
            noteBypassedRealKey()
            lock.withLock {
                ringBuffer.removeAll()
                layoutBuffer.clear()
                lastEventUTF16Count = 1
            }
            pipeline.clearLastExpansion()
            if action == .dismiss {
                cancelProactiveCompletionSchedule(reason: .dismissed)
            }
            return nil
        }

        // Allow passive non-activating caret overlays (e.g. GhostTextHUDPanel) to consume bare
        // Tab (keyCode 48) to accept or bare Esc (keyCode 53) to dismiss without stealing focus,
        // and to dismiss cleanly on any other real keystroke without blocking typing or matching.
        if let onPassiveOverlayKey {
            let passiveKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let passiveAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let decision = onPassiveOverlayKey(passiveKeyCode, event.flags, passiveAutorepeat)
            if decision == .consume {
                noteBypassedRealKey()
                resetBuffer()
                pipeline.clearLastExpansion()
                return nil
            }
        }

        // After the overlays: a key one of them consumed never reached the field. Before the
        // bypass branches below: matching being off does not keep the caret where it was.
        if Self.dismissesSelection(
            flags: event.flags, keyCode: event.getIntegerValueField(.keyboardEventKeycode)
        ) {
            onSelectionDismissed()
        }

        // The polled flag is refreshed from the main queue after a 350 ms poll, so it can say
        // "secure" for a while after the system stopped being. Trusting it blindly dropped every
        // key typed in that window from the buffer — a trigger typed right after leaving a
        // password field lost its first characters and never matched. One live read, only when
        // the flag claims secure, settles it and corrects the flag.
        var secureFlag = polledSecureFlag
        if secureFlag, !liveSecureInputProbe() {
            isSecureInputActive = false
            secureFlag = false
        }

        // A real key while `endExpansion` is still posting the replayed type-ahead lands in the
        // field before or after those characters, and the ring was seeded as if it knew which.
        // Matching on it could erase text that is not the trigger, so it bypasses like any other
        // input the buffer cannot account for.
        if replayInFlight {
            noteBypassedRealKey()
            pipeline.clearLastExpansion()
            discardStateForBypassedInput("keystroke raced the type-ahead replay")
            return Unmanaged.passUnretained(event)
        }

        // Holding the chord that accepted an AI result repeats it into the app while the result is
        // being delivered. That is the same press the panel already consumed, so the repeat is
        // swallowed here — before every bypass branch below would count it as input the delivery
        // could not account for and abort the replace as `.focusMoved`. Only the chord that began
        // the delivery in flight, and only its autorepeat: a fresh press, or any other key,
        // is real input and takes the normal path.
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
           pipeline.isRepeatOfDeliveryChord(DeliveryChord(
               keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags
           )) {
            return nil
        }

        guard enabled && !secureFlag && !suspended else {
            noteBypassedRealKey()
            pipeline.clearLastExpansion()
            let dismissReason: TriggerAutocompleteDismissReason = secureFlag
                ? .secureInput
                : (suspended ? .modalOverlayOpened : .disabled)
            notifyTriggerAutocompleteDismissed(reason: dismissReason)
            discardStateForBypassedInput(
                "keystroke bypassed matching (disabled/secure/suspended)"
            )
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if EventTapEngine.shouldIgnoreForMatching(isAutorepeat: isAutorepeat) {
            noteBypassedRealKey()
            pipeline.clearLastExpansion()
            notifyTriggerAutocompleteDismissed(reason: .bufferReset)
            // Autorepeat appends characters the matcher never sees (repeats are filtered from
            // matching), so from the first repeat on the buffer no longer describes the field:
            // `` `sl `` + a held `l` leaves the buffer at `` `sl `` while the field reads
            // `` `slllll ``, and the next `m` would complete a trigger that is not there. Same
            // integrity rule as above — the hold and the buffer both go.
            discardStateForBypassedInput("autorepeat input is invisible to matching")
            return Unmanaged.passUnretained(event)
        }

        if EventTapEngine.shouldResetBuffer(flags: flags, keyCode: keyCode) {
            noteBypassedRealKey()
            resetBuffer()
            notifyTriggerAutocompleteDismissed(reason: .bufferReset)
            // §3.1: escape / arrows / chorded keys mean the caret probably moved, so the recorded
            // expansion no longer describes the text sitting in front of the caret. Undoing after
            // that would erase whatever happens to be there now — drop the record instead.
            pipeline.clearLastExpansion()
            return Unmanaged.passUnretained(event)
        }

        // §2.3: stack scratch instead of `[UniChar](repeating: 0, count: 128)` — that was a
        // 256-byte heap allocation plus a zero-fill on every key event. The `String` is only
        // built when the key actually produced characters.
        var length = 0
        var unicodeStr = ""
        withUnsafeTemporaryAllocation(
            of: UniChar.self,
            capacity: EventTapEngine.unicodeScratchCapacity
        ) { scratch in
            guard let base = scratch.baseAddress else { return }
            var actual = 0
            event.keyboardGetUnicodeString(
                maxStringLength: EventTapEngine.unicodeScratchCapacity,
                actualStringLength: &actual,
                unicodeString: base
            )
            length = actual
            if actual > 0 {
                unicodeStr = String(utf16CodeUnits: base, count: actual)
            }
        }

        let shift = flags.contains(.maskShift)
        let physicalChar = USKeyboardLayout.character(forKeyCode: Int(keyCode), shift: shift)
            ?? unicodeStr.first
        let keyAction = KeyClassifier.action(forKeyCode: Int(keyCode))

        // §3.1: undo-expansion. A bare backspace within `InjectTiming.undoExpansionWindow` of a
        // delivered expansion reverts it — erase the injected text, put the trigger back. This is
        // the behaviour every competing expander ships, and all the machinery already existed in
        // the pipeline; nothing reached it.
        //
        // Deliberately narrow so it cannot fire by accident:
        //   - real key only (synthetic events were filtered above, so our own erase backspaces
        //     cannot re-enter here and walk backwards through the document),
        //   - autorepeat already filtered above, so holding backspace undoes at most once,
        //   - no modifiers: ⌥⌫ / ⌘⌫ delete by word or to line start, which is not an undo,
        //   - never while an expansion is in flight — already guaranteed, since the
        //     `expanding || isSynthetic` guard above returned early; re-reading it here would
        //     take `lock` again on the hot path for a value we have already proven false.
        // `undoLastExpansion()` is single-shot and does not block this callback (it hops to main
        // itself), and the erase still runs behind the erase-precondition guard — so if the user
        // typed more text after expanding, it refuses rather than destroying the field.
        // A preflight refusal returns the key only while its source context remains current.
        // Later input revokes queued undo through the shared injection continuation guard.
        if keyAction == .deleteLast,
           flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl, .maskShift]),
           pipeline.undoLastExpansion(
               heldBackspace: SwallowedKey(
                   didSwallow: true,
                   unicode: unicodeStr.isEmpty ? "\u{7F}" : unicodeStr,
                   keyCode: keyCode,
                   flags: []
               )
           ) {
            resetBuffer()
            return nil   // swallow: the undo replaces this backspace
        }

        // Dead-key composition (`length == 0` on a real `.literal` key): disarm blind undo
        // immediately so Backspace cannot erase a prior expansion mid-composition, while keeping
        // `ringBuffer` intact for a single pending dead key so an accented letter followed by a
        // trigger still matches cleanly. A chained dead key clears `ringBuffer`.
        if keyAction == .literal, length == 0 {
            noteBypassedRealKey()
            pipeline.clearLastExpansion()
            if heldCoordinator.cancelAll(reason: .unobservedInput) {
                DevTypeLog.debounce.debug("[Debounce] hold cancelled — dead-key composition started")
            }
            let eventTime = now()
            let deadKeyOutcome = lock.withLock {
                deadKeyComposition.recordDeadKey(at: eventTime)
            }
            if deadKeyOutcome == .clearBuffer {
                resetBuffer()
            }
            return Unmanaged.passUnretained(event)
        }

        // §3.1: any real key that mutates the field invalidates the "caret sits right after the
        // injected text" premise a *blind* (AX-opaque) undo rests on. Counted, not cleared:
        // readable fields can still widen over the typed tail; only the unverifiable blind path
        // refuses at a non-zero count. Runs after the undo check so the backspace that *is* the
        // undo never counts against the record it just consumed. No-op when no record exists.
        if keyAction == .deleteLast || length > 0 {
            pipeline.noteInputAfterExpansion()
        }

        // §2.3: cached frontmost facts, read before the layout buffer is touched. The mute
        // lookup, TIS, and the terminal check used to run per key. The physical-layout buffer
        // is Korean 2-Set only: updating or copying it on every other keystroke did work the
        // matcher ignores (`LayoutAwareMatcher` returns before reading it). The two locks are
        // never held together.
        contextLock.lock()
        let context = _frontmostContext
        let allowPhysical = _allowPhysicalFallback
        contextLock.unlock()

        // The proactive tail copies the whole 512-character context ring, and only a keystroke
        // that may schedule a proactive completion reads it — a feature that defaults off.
        // Resolve the handler before taking `lock`: the enabled provider must never run under it.
        let proactiveHandler: (@Sendable (ProactiveCompletionScheduleRequest) -> Void)?
        if keyAction != .deleteLast, length > 0, !context.isMutedOrUndetermined {
            let (handler, enabledProvider) = lock.withLock {
                (_onProactiveCompletionTriggered, _proactiveCompletionEnabledProvider)
            }
            if let handler, enabledProvider() {
                proactiveHandler = handler
            } else {
                proactiveHandler = nil
            }
        } else {
            proactiveHandler = nil
        }

        let eventTime = now()
        lock.lock()
        if keyAction == .deleteLast {
            if deadKeyComposition.recordDelete() == .clearBuffer {
                ringBuffer.removeAll()
                proactiveContextBuffer.removeAll()
                layoutBuffer.clear()
                lastEventUTF16Count = 1
            } else {
                ringBuffer.removeLast()
                proactiveContextBuffer.removeLast()
                lastEventUTF16Count = 1
            }
        } else if length > 0 {
            if deadKeyComposition.recordCommittedText(at: eventTime) == .clearBuffer {
                ringBuffer.removeAll()
                proactiveContextBuffer.removeAll()
                layoutBuffer.clear()
                lastEventUTF16Count = 1
            }
            // §2.3: the ring evicts its own oldest entry — no O(n) `removeFirst` memmove per key.
            ringBuffer.append(contentsOf: unicodeStr)
            proactiveContextBuffer.append(contentsOf: unicodeStr)
            // AX ranges are UTF-16; keep erase math in the same units.
            lastEventUTF16Count = max(1, unicodeStr.utf16.count)
        }
        if allowPhysical {
            if keyAction == .deleteLast {
                layoutBuffer.recordKeystroke(allowPhysicalFallback: true, delete: true)
            } else if length > 0, let physicalChar {
                layoutBuffer.recordKeystroke(
                    allowPhysicalFallback: true,
                    delete: false,
                    composed: unicodeStr,
                    physical: physicalChar
                )
            }
        } else if !layoutBuffer.isEmpty {
            // Drop stale 2-Set keystrokes once, when the input source leaves that layout.
            // Steady-state non-Korean keys see an empty buffer and do not walk it.
            layoutBuffer.clear()
        }
        // §2.3: hand the matcher `[Character]` directly. The old path built a `String` here that
        // `AbbreviationMatcher.match` immediately undid with `Array(buffer)`.
        let bufferCharacters = ringBuffer.makeArray()
        let proactiveTail = proactiveHandler == nil ? "" : String(proactiveContextBuffer.makeArray())
        let layoutSnapshot = allowPhysical ? layoutBuffer : LayoutBuffer.idle
        let lastUTF16Count = lastEventUTF16Count
        lock.unlock()

        // Any new keystroke or backspace immediately cancels pending/visible proactive completion.
        if keyAction == .deleteLast {
            cancelProactiveCompletionSchedule(reason: .backspace)
        } else if length > 0 {
            cancelProactiveCompletionSchedule(reason: .newKeystroke)
        }

        // Hot path: muted check + matcher + sync-safe planner gate only.
        // Heavy AX (secure/IME/focus) stays off-callback; refuse there reinjects the swallow.
        if context.isMuted {
            // The buffer above stayed in step with the field, but a hold armed before the app
            // was muted never sees this key, so its erase count is already short.
            if heldCoordinator.cancelAll(reason: .unobservedInput) {
                DevTypeLog.debounce.debug("[Debounce] hold cancelled — frontmost app is muted")
            }
            notifyTriggerAutocompleteDismissed(reason: .mutedApp)
            clearProactiveContextBuffer(reason: .muted)
            return Unmanaged.passUnretained(event)
        }

        // Dispatch keystroke-driven speculative cancellation and debounced typing-start prewarm
        // asynchronously onto a `.utility` task — never block or hop actors on the tap thread.
        if keyAction == .deleteLast || length > 0 {
            dispatchTypingActivityOffTap(isSecureInput: secureFlag, isMuted: context.isMutedOrUndetermined)
        }

        // Typed-repetition detection. Deliberately *after* the mute check and behind a live
        // Secure Input read, and it introduces no new retention: the phrase is the ring buffer
        // that already exists for matching, is already capped at 64 characters, and is already
        // emptied when Secure Input turns on. `TypedRepetitionDetector` keeps only a salted
        // hash of it. Runs on Return / Enter / Tab, so this is not a per-keystroke cost.
        if !context.isMuteUndetermined,
           KeyClassifier.endsPhrase(keyCode: Int(keyCode)),
           TypedRepetitionPreferences.isActive,
           !liveSecureInputProbe() {
            let phrase = String(bufferCharacters)
            if let candidate = repetitionDetector.record(
                phrase: phrase, bundleID: context.bundleID
            ) {
                let handler = onRepetitionNoticed
                DispatchQueue.main.async { handler?(candidate) }
            }
        }

        // §2.1: cached matcher — one reference copy, no rebuild.
        let snapshotState = matchSnapshot
        let scopeContext = scopeMatchContext(for: context, snapshot: snapshotState)
        let matchResult = findMatch(
            characters: bufferCharacters,
            layout: layoutSnapshot,
            allowPhysicalFallback: allowPhysical,
            snapshot: snapshotState,
            scopeContext: scopeContext
        )

        guard let match = matchResult else {
            // No match. If a shorter trigger is being held, this keystroke decides its fate:
            // either the user is still typing toward a longer trigger, or no longer trigger can
            // follow and the held one must fire now (with the characters typed meanwhile).
            //
            // Return replaces the selection or sends the message it was in, so nothing typed later
            // may still use it. Unless it fires a held trigger, which does.
            if keyCode == Int64(kVK_Return) || keyCode == Int64(kVK_ANSI_KeypadEnter), !heldCoordinator.hasHold {
                onSelectionDismissed()
            }
            resolveHeldExpansionOnNoMatch(
                typedNow: length > 0 ? unicodeStr : "",
                isDelete: keyAction == .deleteLast,
                prefixIndex: snapshotState.prefixIndex,
                bundleID: context.bundleID
            )
            let hasAutocompleteCandidates = updateTriggerAutocomplete(
                bufferCharacters: bufferCharacters,
                snapshot: snapshotState,
                context: context,
                scopeContext: scopeContext,
                includeExact: false
            )
            if hasAutocompleteCandidates {
                cancelProactiveCompletionSchedule(reason: .snippetMatched)
            } else if keyAction != .deleteLast,
                      length > 0,
                      let proactiveHandler,
                      !(isTriggerAutocompleteVisibleProvider?() ?? false) {
                scheduleProactiveCompletionIfEligible(
                    typedTail: proactiveTail,
                    lastCharacter: unicodeStr.last,
                    context: context,
                    onTriggered: proactiveHandler
                )
            }
            return Unmanaged.passUnretained(event)
        }

        if consumeSkipNextExpansionIfArmed() {
            if heldCoordinator.cancelAll(reason: .bufferReset) {
                DevTypeLog.debounce.debug("[Debounce] hold cancelled — skip-next suppressed match")
            }
            resetBuffer()
            recordMatchDrop(
                reason: "skipNextExpansion",
                trigger: match.fieldText,
                bundleID: context.bundleID
            )
            return Unmanaged.passUnretained(event)
        }

        // Snippet trigger always takes priority over proactive completions.
        cancelProactiveCompletionSchedule(reason: .snippetMatched)

        // A longer trigger won — drop any held shorter one and expand this normally. The final
        // key is swallowed as usual and the erase covers the whole matched trigger.
        if heldCoordinator.cancelAll(reason: .longerTriggerWon) {
            DevTypeLog.debounce.info("[Debounce] hold released — longer trigger matched and expands now")
        }

        // Prefix debounce: this trigger is a strict prefix of a longer one, so firing now would
        // make that longer trigger unreachable. Hold briefly instead. The key is NOT swallowed —
        // at this point we do not know which trigger the user is typing, and swallowing a key we
        // may never expand would silently eat input.
        // `fieldText` is nil for physical-Hangul matches, where the trigger cannot be
        // reconstructed — never hold one, since the erase could not be verified later.
        if let fieldText = match.fieldText,
           snapshotState.prefixIndex.isAmbiguous(
               trigger: fieldText,
               caseSensitive: match.snippet.isCaseSensitive,
               bundleID: context.bundleID
           ),
           Self.canHoldMatch(bundleID: context.bundleID) {
            holdExpansion(
                match: match,
                triggerText: fieldText,
                focusPID: context.processID,
                context: context
            )
            // Ambiguous hold compatibility: surface both the exact match and longer extensions
            // in the popup without disturbing the held expansion timer.
            _ = updateTriggerAutocomplete(
                bufferCharacters: bufferCharacters,
                snapshot: snapshotState,
                context: context,
                scopeContext: scopeContext,
                includeExact: true,
                forcedPrefix: fieldText
            )
            return Unmanaged.passUnretained(event)
        }

        // Exact match priority: an unambiguous immediate/delimited trigger is about to expand,
        // so dismiss any open trigger autocomplete popup immediately.
        notifyTriggerAutocompleteDismissed(reason: .exactMatchExpanded)

        let snapshot = expansionEnvironment.permissionSnapshot()
        // Dedicated terminals only on hot path (cached bundle ID); IDE shell needs AX → deferred.
        let isTerminal = context.isTerminal
        // This used to render the whole snippet first — macros, nested `{{snippet:…}}` lookups
        // and all — purely to derive `needsCursorHID` and `isMultiLine` for the call below.
        // `InjectionPlanner.plan` discards both (`_ = needsCursorHID`, `_ = isMultiLine`): they
        // are retained for API compatibility and inject-path logging, and are not refuse gates.
        // The decision rests entirely on AX, Post and terminal-ness, so the render was a full
        // macro expansion per expansion, inside the CGEventTap callback, for two values nobody
        // read. The real render still happens on the inject path, where its result is used.
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: isTerminal
        )
        guard EventTapEngine.shouldSwallowTrigger(plan: plan) else {
            // InjectionPlanner refuse — must not swallow (pass key through).
            //
            // This exit used to be completely silent: the trigger matched, the plan refused, the
            // key passed through and nothing anywhere recorded that an expansion had been decided
            // against. The refuse provenance in the report covers the *deferred* gate, not this
            // one, so a stale cached snapshot could turn off every expansion in the app while the
            // report showed all capabilities granted.
            recordMatchDrop(
                reason: "plannerRefused",
                trigger: match.fieldText,
                bundleID: context.bundleID
            )
            notifyExpansionRefused(.plannerRefused)
            return Unmanaged.passUnretained(event)
        }

        // §1.8: `_isSecureInputActive` comes from a 350 ms poll, so for up to 350 ms after a
        // password field takes focus a trigger would still be swallowed here and asynchronously
        // reinjected — REORDERING CHARACTERS IN A PASSWORD FIELD. `IsSecureEventInputEnabled()`
        // is a cheap non-IPC read; pay it once, only after a match (rare), before swallowing.
        // Deliberately does not mutate the polled flag: the monitor is edge-triggered, and
        // forcing it true here could latch matching off until the next real transition.
        if liveSecureInputProbe() {
            DevTypeLog.eventTap.notice(
                "[EventTap] live Secure Input check blocked a swallow (polled flag was stale)"
            )
            recordMatchDrop(
                reason: "secureInputLive",
                trigger: match.fieldText,
                bundleID: context.bundleID
            )
            notifyExpansionRefused(.secureInputLive)
            return Unmanaged.passUnretained(event)
        }

        let focusPID = context.processID
        // Atomic claim on the inject pipeline. The `expanding` check at the top of this callback
        // ran before matching; a held expansion's debounce timer can begin an expansion in the
        // gap. Expanding here as well would write into the field twice — instead treat this
        // keystroke exactly as if `expanding` had been true at entry: admit it to type-ahead so
        // it replays after the in-flight delivery.
        guard tryBeginExpansion() else {
            DevTypeLog.debounce.notice(
                "[Debounce] immediate expansion suppressed — held expansion already in flight"
            )
            recordMatchDrop(
                reason: "expansionInFlight",
                trigger: match.fieldText,
                bundleID: context.bundleID
            )
            let admission = admitTypeAhead(event: event)
            // §3.1d: same delivery-window rule as the callback's expanding gate — the claim
            // lost, so this key (and any flush it forces) lands inside the other delivery.
            let units = ExpansionUndoPolicy.deliveryInputUnits(
                keyContaminates: admission.contaminatesBlindUndo,
                flushReplayCount: admission.decision.replayCount
            )
            if units > 0 {
                pipeline.noteDeliveryInput(units: units)
            } else if admission.decision != .swallow {
                pipeline.noteUncountedDeliveryKey()
            }
            switch admission.decision {
            case .swallow:
                if let clockMark { inputClock.retract(clockMark) }
                return nil
            case .flushThenPassThrough(let replay):
                // The expansion this key lost the claim to may itself owe a terminator.
                surrenderHoldPuttingTerminatorBack(
                    heldFor: admission.holdPID, reason: "hold released early"
                )
                replayTypeAhead(replay, heldFor: admission.holdPID, reason: "hold released early")
            case .passThrough:
                break
            }
            return Unmanaged.passUnretained(event)
        }
        resetBuffer()
        let utf16Trigger = match.eraseCount
        let charCount = lastUTF16Count
        let swallowed = SwallowedKey(didSwallow: true, unicode: unicodeStr, keyCode: keyCode, flags: flags)
        // Same thread as every later key event, so none can reach `admit` before this is owed.
        pipeline.oweSwallowedKey(swallowed)
        let terminator = match.terminator
        let eraseOverride = match.source == .physical ? match.eraseCount : nil
        // Exact text expected left of the caret. Carries both unit systems (UTF-16 for AX
        // ranges, graphemes for backspaces) so neither path has to re-derive them.
        let erasePlan: ErasePlan
        if let fieldText = match.fieldText {
            erasePlan = ErasePlan.forMatch(
                matchedTrigger: fieldText,
                terminator: terminator,
                swallowed: swallowed,
                caseInsensitive: !match.snippet.isCaseSensitive
            )
        } else {
            erasePlan = .counted(match.eraseCount)
        }
        let matchedSnippet = match.snippet
        let matchedAdditionalCandidates = match.additionalCandidates
        let matchedTypedTrigger = match.fieldText
        let matchedCaptures = match.captures
        let pendingURLContext: FrontmostContext? = (match.needsURLVerification || context.needsAppRuleVerification)
            ? context
            : nil
        let expansionPolicyOverride = context.expansionPolicyOverride
        let tapMatchedAt = expansionEnvironment.monotonicNow()
        processingQueue.async { [weak self] in
            self?.performDeferredExpand(
                snippet: matchedSnippet,
                additionalCandidates: matchedAdditionalCandidates,
                typedTrigger: matchedTypedTrigger,
                triggerUTF16Length: utf16Trigger,
                lastEventUTF16Count: charCount,
                swallowed: swallowed,
                terminator: terminator,
                eraseCountOverride: eraseOverride,
                erasePlan: erasePlan,
                armedFocusPID: focusPID,
                caseShape: match.caseShape,
                captures: matchedCaptures,
                pendingURLContext: pendingURLContext,
                expansionPolicyOverride: expansionPolicyOverride,
                tapMatchedAt: tapMatchedAt
            )
        }
        return nil // Swallow only after sync-safe planner allow
    }

    /// The scope a trigger is judged against in `context`. Shared by typed matching and by a
    /// snippet chosen from the autocomplete popup, so both obey the same site and app rules.
    func scopeMatchContext(
        for context: FrontmostContext,
        snapshot: SnippetMatchSnapshot
    ) -> ScopeMatchContext {
        let canVerifyPendingURL = context.browserURL == nil
            && snapshot.requiresBrowserURLResolution(for: context.bundleID)
            && browserURLBridge.canResolveURL(for: context.bundleID)
        return ScopeMatchContext(
            bundleID: context.bundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL,
            executablePath: context.executablePath,
            allowPendingURLVerification: canVerifyPendingURL,
            expansionPolicyOverride: context.expansionPolicyOverride,
            compiledDelimiterSetOverride: context.compiledDelimiterSet
        )
    }

    // MARK: - Proactive completion tap helpers

    /// Pure classification of non-activating proactive completion chip control keys:
    /// bare `Tab` (accept full), `Option+Right` (accept next word), and bare `Escape` (dismiss).
    public static func proactiveCompletionKeyAction(
        keyCode: Int64,
        flags: CGEventFlags,
        isAutorepeat: Bool
    ) -> ProactiveCompletionKeyAction? {
        guard !isAutorepeat else { return nil }
        let noModifiers = flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl, .maskShift])
        if keyCode == Int64(kVK_Tab), noModifiers {
            return .acceptFull
        }
        if keyCode == Int64(kVK_Escape), noModifiers {
            return .dismiss
        }
        if keyCode == Int64(kVK_RightArrow),
           flags.contains(.maskAlternate),
           flags.isDisjoint(with: [.maskCommand, .maskControl, .maskShift]) {
            return .acceptNextWord
        }
        return nil
    }

    private static func proactiveCompletionKeyAction(for event: CGEvent) -> ProactiveCompletionKeyAction? {
        proactiveCompletionKeyAction(
            keyCode: event.getIntegerValueField(.keyboardEventKeycode),
            flags: event.flags,
            isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        )
    }

    private func scheduleProactiveCompletionIfEligible(
        typedTail: String,
        lastCharacter: Character?,
        context: FrontmostContext,
        onTriggered: @escaping @Sendable (ProactiveCompletionScheduleRequest) -> Void
    ) {
        // The tap callback already resolved the handler and the enabled provider for this key.
        let allowedProvider = lock.withLock { _proactiveCompletionAllowedProvider }
        guard allowedProvider(context.bundleID ?? "") else { return }
        guard !context.isMutedOrUndetermined else { return }

        proactiveCompletionScheduler.schedule(
            typedTail: typedTail,
            lastCharacter: lastCharacter,
            frontmostContext: context,
            onFire: onTriggered
        )
    }

    /// Dispatches speculative keystroke invalidation and cooldown-gated typing-start prewarming
    /// asynchronously onto a `.utility` task so the `CGEventTap` callback thread never touches
    /// AppKit, synchronous AX IPC, or actor hops.
    func dispatchTypingActivityOffTap(isSecureInput: Bool, isMuted: Bool) {
        let cancelHandler = proactiveSpeculativeCancelHandler
        let isSecure = isSecureInput || liveSecureInputProbe()
        let shouldPrewarm = claimProactivePrewarmSlotIfEligible(
            isSecureInput: isSecure,
            isMuted: isMuted
        )
        let prewarmHandler = shouldPrewarm ? proactivePrewarmHandler : nil
        Task.detached(priority: .utility) {
            cancelHandler()
            if let prewarmHandler {
                await prewarmHandler("typingStart")
            }
        }
    }

    /// Evaluates Secure Input, mute state, AI enablement, and the 1-second cooldown window under
    /// `proactivePrewarmLock` without touching AppKit or AX IPC.
    func claimProactivePrewarmSlotIfEligible(isSecureInput: Bool, isMuted: Bool) -> Bool {
        guard !isSecureInput, !isMuted, isAIEnabledProvider() else {
            return false
        }
        let current = now()
        let cooldown = max(AITransformRouter.defaultPrewarmCooldown, proactivePrewarmCooldown)
        return proactivePrewarmLock.withLock {
            if let last = _lastProactivePrewarmAt {
                let elapsed = current.timeIntervalSince(last)
                if elapsed >= 0, elapsed < cooldown {
                    return false
                }
            }
            _lastProactivePrewarmAt = current
            return true
        }
    }

    // MARK: - Trigger autocomplete tap helpers

    /// Dispatches a dismissal event to the trigger autocomplete hook if one is installed.
    private func notifyTriggerAutocompleteDismissed(reason: TriggerAutocompleteDismissReason) {
        let handler = lock.withLock { _onTriggerAutocompleteBufferChanged }
        handler?(.dismissed(reason: reason))
    }

    /// Queries `snapshot.prefixIndex` in O(log N + K) time on `TapRunLoopThread` with zero
    /// AppKit or AX IPC, notifying `onTriggerAutocompleteBufferChanged` with up to 7 matching
    /// in-scope candidates or `.dismissed(.noCandidates)`.
    @discardableResult
    private func updateTriggerAutocomplete(
        bufferCharacters: [Character],
        snapshot: SnippetMatchSnapshot,
        context: FrontmostContext,
        scopeContext: ScopeMatchContext,
        includeExact: Bool,
        forcedPrefix: String? = nil
    ) -> Bool {
        let (handler, enabledProvider, minLengthProvider) = lock.withLock {
            (
                _onTriggerAutocompleteBufferChanged,
                _triggerAutocompleteEnabledProvider,
                _triggerAutocompleteMinPrefixLengthProvider
            )
        }
        guard let handler else { return false }
        guard enabledProvider() else {
            handler(.dismissed(reason: .disabled))
            return false
        }
        guard !context.isMuted else {
            handler(.dismissed(reason: .mutedApp))
            return false
        }
        guard !liveSecureInputProbe() else {
            handler(.dismissed(reason: .secureInput))
            return false
        }

        let minLength = max(1, minLengthProvider())
        let candidatePrefixes: [String]
        if let forcedPrefix, forcedPrefix.count >= minLength {
            candidatePrefixes = [forcedPrefix]
        } else {
            candidatePrefixes = TriggerPrefixIndex.candidatePrefixes(
                from: bufferCharacters,
                minLength: minLength,
                maxLength: snapshot.prefixIndex.maxKeyLength
            )
        }

        // Until the page address is known, leave site-limited snippets out: offering one that the
        // site then refuses would swallow the accept key for nothing.
        var listingContext = scopeContext
        listingContext.allowPendingURLVerification = false
        for prefix in candidatePrefixes {
            let matches = snapshot.prefixIndex.prefixCandidates(
                for: prefix,
                context: listingContext,
                limit: 7,
                includeExact: includeExact
            )
            if !matches.isEmpty {
                handler(.updated(prefix: prefix, candidates: matches, context: context))
                return true
            }
        }

        handler(.dismissed(reason: .noCandidates))
        return false
    }
}
