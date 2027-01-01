import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// §8.1: every CGEvent this app posts, and nothing else. Zero AX, zero pasteboard.
///
/// Two rules hold for everything in here:
///
/// 1. **Every** event we post must carry `SyntheticEventMarker.magicUserData` in its source's
///    `userData`, because `EventTapEngine`'s callback uses exactly that to tell our own events
///    apart from the user's. An untagged event we post is indistinguishable from typing (§1.2).
/// 2. A posted arrow / backspace moves or deletes one **grapheme cluster**, never one UTF-16 code
///    unit. Anything converting an AX range into a key-press count has to convert units (§1.6).
public final class HIDKeyPoster: BackspacePosting {
    public static let shared = HIDKeyPoster()

    /// Command-chord and paced-typing I/O is injectable so permission changes and pacing delays
    /// can be reproduced deterministically without sending keyboard input to another application.
    struct CommandEventIO {
        let canPost: () -> Bool
        let post: (CGEvent) -> Void
        let pause: () -> Void
        let scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void
        let heldModifierFlags: () -> CGEventFlags
        /// Monotonic seconds. Decides when a used-up modifier wait may be spent again.
        let uptime: () -> TimeInterval

        init(
            canPost: @escaping () -> Bool,
            post: @escaping (CGEvent) -> Void,
            pause: @escaping () -> Void,
            scheduleAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            },
            heldModifierFlags: @escaping () -> CGEventFlags = { [] },
            uptime: @escaping () -> TimeInterval = InputClock.monotonicNow
        ) {
            self.canPost = canPost
            self.post = post
            self.pause = pause
            self.scheduleAfter = scheduleAfter
            self.heldModifierFlags = heldModifierFlags
            self.uptime = uptime
        }

        static var live: Self {
            Self(
                canPost: { CGPreflightPostEventAccess() },
                post: { $0.post(tap: .cghidEventTap) },
                pause: { usleep(useconds_t(InjectTiming.cmdVModifierGap * 1_000_000)) },
                heldModifierFlags: { CGEventSource.flagsState(.hidSystemState) }
            )
        }
    }

    private let commandEventIO: CommandEventIO
    /// The sole owner of keyboard-layout state. This class never calls TIS itself.
    private let layout: KeyboardLayoutState
    private let modifierWaitLock = NSLock()
    /// Release polls already spent by the current delivery. Guarded by `modifierWaitLock`.
    private var modifierWaitPollsUsed = 0
    /// When a delivery step last met a held modifier. Guarded by `modifierWaitLock`.
    private var lastModifierWaitUptime: TimeInterval?

    public init() {
        commandEventIO = .live
        layout = .shared
    }

    init(commandEventIO: CommandEventIO, layout: KeyboardLayoutState = .shared) {
        self.commandEventIO = commandEventIO
        self.layout = layout
    }

    // MARK: - Event source

    /// §1.2: the only sanctioned way to build a source. Tagging is not optional — an untagged
    /// reinjected key lands in the tap's ring buffer and can re-fire the snippet that produced it
    /// (`restoreTriggerAfterFailedPaste` runs from a deferred re-verify, long after `isExpanding`
    /// has already been cleared, so `isExpanding` is *not* a backstop).
    public func makeTaggedEventSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState)
        source?.userData = SyntheticEventMarker.magicUserData
        return source
    }

    /// Builds a synthetic keyDown/keyUp pair with explicit `flags` so events never inherit
    /// physical modifier flags if `makeTaggedEventSource()` fell back to `.hidSystemState`.
    private static func makeKeyEventPair(
        source: CGEventSource?,
        virtualKey: CGKeyCode,
        flags: CGEventFlags = []
    ) -> (down: CGEvent, up: CGEvent)? {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            return nil
        }
        down.flags = flags
        up.flags = flags
        return (down, up)
    }

    // MARK: - Physical modifier isolation

    /// The four physical modifier masks that can corrupt synthetic events if held in HID state.
    static let trackedPhysicalModifiers: CGEventFlags = [
        .maskAlternate,
        .maskShift,
        .maskControl,
        .maskCommand
    ]

    /// Computes which physically held modifiers conflict with `intendedFlags`.
    /// Unmodified events (`intendedFlags == []`) conflict with any of Option, Shift, Control, or
    /// Command; chords conflict with held modifiers outside their required mask.
    static func conflictingPhysicalModifiers(
        held: CGEventFlags,
        intendedFlags: CGEventFlags = []
    ) -> CGEventFlags {
        held.intersection(trackedPhysicalModifiers).subtracting(intendedFlags)
    }

    private static func conflictingModifierKeyCodes(for flags: CGEventFlags) -> [CGKeyCode] {
        var keyCodes: [CGKeyCode] = []
        if flags.contains(.maskAlternate) { keyCodes.append(CGKeyCode(kVK_Option)) }
        if flags.contains(.maskShift) { keyCodes.append(CGKeyCode(kVK_Shift)) }
        if flags.contains(.maskControl) { keyCodes.append(CGKeyCode(kVK_Control)) }
        if flags.contains(.maskCommand) { keyCodes.append(CGKeyCode(kVK_Command)) }
        return keyCodes
    }

    /// Posts tagged synthetic modifier key-up events (`SyntheticEventMarker.magicUserData`,
    /// `flags = []`) for each physically held modifier that conflicts with `intendedFlags`.
    private func neutralizeConflictingModifiers(
        intendedFlags: CGEventFlags = [],
        source: CGEventSource? = nil
    ) {
        let conflicting = Self.conflictingPhysicalModifiers(
            held: commandEventIO.heldModifierFlags(),
            intendedFlags: intendedFlags
        )
        guard !conflicting.isEmpty else { return }
        let eventSource = source ?? makeTaggedEventSource()
        for keyCode in Self.conflictingModifierKeyCodes(for: conflicting) {
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
                up.flags = []
                commandEventIO.post(up)
            }
        }
    }

    /// Takes one release poll from the allowance shared by every step of a delivery. Returns false
    /// once `InjectTiming.modifierReleaseTimeout` is used up; the allowance refills after
    /// `InjectTiming.modifierWaitRefillInterval` without a step meeting a held modifier.
    private func takeModifierWaitPoll() -> Bool {
        let maxPolls = max(
            1,
            Int((InjectTiming.modifierReleaseTimeout / InjectTiming.modifierReleasePollInterval).rounded())
        )
        let now = commandEventIO.uptime()
        modifierWaitLock.lock()
        defer { modifierWaitLock.unlock() }
        if let last = lastModifierWaitUptime, now - last >= InjectTiming.modifierWaitRefillInterval {
            modifierWaitPollsUsed = 0
        }
        lastModifierWaitUptime = now
        guard modifierWaitPollsUsed < maxPolls else { return false }
        modifierWaitPollsUsed += 1
        return true
    }

    /// Waits for conflicting physical modifiers to clear before running `proceed`. When no
    /// conflicting modifier is held, runs `proceed` synchronously with zero scheduling overhead.
    ///
    /// All steps of one delivery (erase, paste, cursor arrows) share a single
    /// `InjectTiming.modifierReleaseTimeout`. Waiting that long at every step would push ⌘V past the
    /// type-ahead hold, and the user's next key would then cancel the paste after the trigger was
    /// already erased. Once the wait is used up, a step that still finds a modifier held emits tagged
    /// modifier-up neutralization events and runs `proceed` at once.
    private func waitForConflictingModifiersAsync(
        intendedFlags: CGEventFlags = [],
        shouldContinue: @escaping () -> Bool,
        onAbort: @escaping () -> Void,
        proceed: @escaping () -> Void
    ) {
        let io = commandEventIO
        let initialConflicts = Self.conflictingPhysicalModifiers(
            held: io.heldModifierFlags(),
            intendedFlags: intendedFlags
        )
        guard !initialConflicts.isEmpty else {
            proceed()
            return
        }
        guard io.canPost(), shouldContinue() else {
            onAbort()
            return
        }

        func poll() {
            guard takeModifierWaitPoll() else {
                neutralizeConflictingModifiers(intendedFlags: intendedFlags)
                proceed()
                return
            }
            io.scheduleAfter(InjectTiming.modifierReleasePollInterval) {
                guard io.canPost(), shouldContinue() else {
                    onAbort()
                    return
                }
                let remaining = Self.conflictingPhysicalModifiers(
                    held: io.heldModifierFlags(),
                    intendedFlags: intendedFlags
                )
                guard !remaining.isEmpty else {
                    proceed()
                    return
                }
                poll()
            }
        }

        poll()
    }

    // MARK: - Unicode key events

    /// Posts a keyDown/keyUp carrying `unicode` (best-effort delivery; post ≠ guaranteed delivery).
    @discardableResult
    public func postUnicodeKeyEvent(unicode: String, keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard commandEventIO.canPost() else { return false }
        // §1.2: was a bare `CGEventSource(stateID:)` — the reinjected trigger key was therefore
        // seen by our own tap as user input and could re-trigger the same expansion.
        let source = makeTaggedEventSource()
        guard let pair = Self.makeKeyEventPair(source: source, virtualKey: keyCode, flags: flags) else {
            return false
        }
        if !unicode.isEmpty {
            let utf16 = Array(unicode.utf16)
            utf16.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    pair.down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                    pair.up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                }
            }
        }
        commandEventIO.post(pair.down)
        commandEventIO.post(pair.up)
        return true
    }

    /// One unit of a typed insert. Newlines and tabs are characters, not the Return or Tab keys.
    public enum UnicodeInsertEvent: Equatable {
        case text(String)
        case key(CGKeyCode)
    }

    /// `postKeyPairs` refuses a count above this and posts nothing. Bursts must stay at or under it.
    static let maxKeyPairsPerBurst = 4096

        /// Plans a typed insert. Returns nil when the text contains a control scalar that would
        /// delete or otherwise act as a command if posted as a key (backspace, delete, NUL,
        /// escape). Tab, CR, and LF are planned as the characters themselves — not as the Return
        /// or Tab keys — so a multiline snippet cannot submit Cursor's composer. A CR+LF pair is
        /// one newline.
    public static func unicodeInsertEvents(for text: String) -> [UnicodeInsertEvent]? {
        guard !text.isEmpty else { return [] }
        var events: [UnicodeInsertEvent] = []
        events.reserveCapacity(text.count)
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let values = characters[index].unicodeScalars.map(\.value)
            // Swift joins CR+LF into one grapheme. A lone CR still peeks at a following LF.
            // Both become a newline character, not the Return key: Cursor's composer sends
            // the chat on Return, which would submit a half-typed snippet.
            if values == [0x0D, 0x0A] || values == [0x0A] {
                events.append(.text("\n"))
            } else if values == [0x0D] {
                if index + 1 < characters.count,
                   characters[index + 1].unicodeScalars.map(\.value) == [0x0A] {
                    index += 1
                }
                events.append(.text("\n"))
            } else if values == [0x09] {
                events.append(.text("\t"))
            } else if values.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
                return nil
            } else {
                events.append(.text(String(characters[index])))
            }
            index += 1
        }
        return events
    }

    /// Posts `events` without sending them to another process. Each burst stays inside
    /// `maxKeyPairsPerBurst`; a failed post or a false continuation stops the count where it is.
    static func deliverUnicodeInsert(
        events: [UnicodeInsertEvent],
        shouldContinue: () -> Bool,
        post: (UnicodeInsertEvent) -> Bool
    ) -> Int {
        guard !events.isEmpty else { return 0 }
        var posted = 0
        var index = 0
        while index < events.count {
            let burst = min(maxKeyPairsPerBurst, events.count - index)
            let burstStart = index
            let count = postKeyPairs(count: burst, shouldContinue: shouldContinue) { offset in
                post(events[burstStart + offset])
            }
            posted += count
            index += count
            if count < burst { break }
        }
        return posted
    }

    /// Types `events` into the focused field. Returns how many events were posted.
    @discardableResult
    public func postUnicodeInsert(
        _ events: [UnicodeInsertEvent],
        shouldContinue: () -> Bool = { true }
    ) -> Int {
        postUnicodeInsertCore(events, shouldContinue: shouldContinue, neutralizeModifiers: true)
    }

    private func postUnicodeInsertCore(
        _ events: [UnicodeInsertEvent],
        shouldContinue: () -> Bool,
        neutralizeModifiers: Bool
    ) -> Int {
        let io = commandEventIO
        guard !events.isEmpty, io.canPost() else { return 0 }
        let source = makeTaggedEventSource()
        var needsNeutralization = neutralizeModifiers
        return Self.deliverUnicodeInsert(events: events, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { event in
            if needsNeutralization {
                needsNeutralization = false
                self.neutralizeConflictingModifiers(intendedFlags: [], source: source)
            }
            return Self.postInsertEvent(event, source: source, post: io.post)
        }
    }

    /// Non-blocking async form of `postUnicodeInsert` with optional per-keystroke pacing.
    ///
    /// When `keystrokeDelayMs == 0` and no conflicting physical modifier is held, runs the exact
    /// synchronous zero-delay path and invokes `completion` immediately with zero scheduling
    /// overhead. When `keystrokeDelayMs > 0`, spaces consecutive key pairs asynchronously via
    /// `scheduleAfter` and rechecks both `canPost()` and `shouldContinue()` before every pair.
    public func postUnicodeInsertAsync(
        _ events: [UnicodeInsertEvent],
        keystrokeDelayMs: Int = 0,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (Int) -> Void
    ) {
        let clampedMs = InjectTiming.clampedKeystrokeDelayMs(keystrokeDelayMs)
        let io = commandEventIO
        guard !events.isEmpty, io.canPost() else {
            completion(0)
            return
        }

        waitForConflictingModifiersAsync(
            intendedFlags: [],
            shouldContinue: shouldContinue,
            onAbort: { completion(0) },
            proceed: {
                guard clampedMs > 0 else {
                    completion(self.postUnicodeInsertCore(events, shouldContinue: shouldContinue, neutralizeModifiers: false))
                    return
                }

                let delay = Double(clampedMs) / 1_000.0
                let source = self.makeTaggedEventSource()
                var totalPosted = 0

                func runBurst(startingAt startIndex: Int) {
                    let remaining = events.count - startIndex
                    guard remaining > 0 else {
                        completion(totalPosted)
                        return
                    }
                    let burst = min(Self.maxKeyPairsPerBurst, remaining)
                    Self.postKeyPairsAsync(
                        count: burst,
                        delay: delay,
                        shouldContinue: { io.canPost() && shouldContinue() },
                        postPair: { offset in
                            Self.postInsertEvent(events[startIndex + offset], source: source, post: io.post)
                        },
                        scheduleAfter: io.scheduleAfter,
                        completion: { postedInBurst in
                            totalPosted += postedInBurst
                            let nextIndex = startIndex + postedInBurst
                            if postedInBurst < burst || nextIndex >= events.count {
                                completion(totalPosted)
                                return
                            }
                            io.scheduleAfter(delay) {
                                runBurst(startingAt: nextIndex)
                            }
                        }
                    )
                }

                runBurst(startingAt: 0)
            }
        )
    }

    private static func postInsertEvent(
        _ event: UnicodeInsertEvent, source: CGEventSource?, post: (CGEvent) -> Void
    ) -> Bool {
        let keyCode: CGKeyCode
        let unicode: String
        switch event {
        case .text(let text):
            keyCode = 0
            unicode = text
        case .key(let code):
            keyCode = code
            unicode = ""
        }
        guard let pair = makeKeyEventPair(source: source, virtualKey: keyCode, flags: []) else {
            return false
        }
        if !unicode.isEmpty {
            let utf16 = Array(unicode.utf16)
            utf16.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    pair.down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                    pair.up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                }
            }
        }
        post(pair.down)
        post(pair.up)
        return true
    }

    // MARK: - Inline & trailing keys

    /// A parsed `%key:` name: a virtual key code and the modifier it is pressed with.
    ///
    /// The only modifier a snippet can ask for is Shift, and only on Tab (`shift-tab`).
    /// Command, Control, Option and Fn chords are not parsed on purpose: a snippet library can be
    /// imported from anywhere, and a key macro that could post ⌘Q, ⌘A then Delete, or ⌃⌘Q would let
    /// a shared snippet quit, wipe or lock whatever the user is typing in.
    public struct KeyChord: Equatable {
        public let keyCode: CGKeyCode
        public let modifiers: CGEventFlags

        public init(keyCode: CGKeyCode, modifiers: CGEventFlags = []) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
    }

    /// Posts `%key:` keys sequentially (unmodified keys and `shift-tab`).
    public func postTrailingKeys(_ names: [String], shouldContinue: () -> Bool = { true }) {
        guard !names.isEmpty, commandEventIO.canPost() else { return }
        _ = Self.postKeyPairs(count: names.count, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { index in
            postKeySpec(names[index], shouldContinue: shouldContinue)
        }
    }

    /// Synchronously posts a single `%key:` name with guaranteed Shift key-up cleanup. Every
    /// posted `CGEvent` uses `makeTaggedEventSource()`.
    @discardableResult
    public func postKeySpec(_ name: String, shouldContinue: () -> Bool = { true }) -> Bool {
        guard let chord = Self.parseKeySpec(name) else { return false }
        if chord.modifiers.isEmpty {
            guard commandEventIO.canPost(), shouldContinue(),
                  let source = makeTaggedEventSource(),
                  let pair = Self.makeKeyEventPair(source: source, virtualKey: chord.keyCode, flags: []) else {
                return false
            }
            neutralizeConflictingModifiers(intendedFlags: [], source: source)
            commandEventIO.post(pair.down)
            commandEventIO.post(pair.up)
            return true
        }
        return withoutActuallyEscaping(shouldContinue) { continuation in
            var posted = false
            postModifierChord(
                chord,
                shouldContinue: continuation,
                schedule: { action in self.commandEventIO.pause(); action() },
                neutralizeModifiers: true,
                completion: { posted = $0 }
            )
            return posted
        }
    }

    /// Asynchronously posts a single `%key:` name with guaranteed Shift key-up cleanup.
    /// Unmodified keys complete synchronously on the caller's thread when no conflicting physical
    /// modifier is held; `shift-tab` schedules across `InjectTiming.cmdVModifierGap`.
    public func postKeySpecAsync(
        _ name: String,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (Bool) -> Void
    ) {
        guard let chord = Self.parseKeySpec(name) else {
            completion(false)
            return
        }
        let io = commandEventIO
        waitForConflictingModifiersAsync(
            intendedFlags: chord.modifiers,
            shouldContinue: shouldContinue,
            onAbort: { completion(false) },
            proceed: {
                if chord.modifiers.isEmpty {
                    guard io.canPost(), shouldContinue(),
                          let source = self.makeTaggedEventSource(),
                          let pair = Self.makeKeyEventPair(source: source, virtualKey: chord.keyCode, flags: []) else {
                        completion(false)
                        return
                    }
                    io.post(pair.down)
                    io.post(pair.up)
                    completion(true)
                    return
                }
                self.postModifierChord(
                    chord,
                    shouldContinue: shouldContinue,
                    schedule: { action in
                        io.scheduleAfter(InjectTiming.cmdVModifierGap, action)
                    },
                    neutralizeModifiers: false,
                    completion: completion
                )
            }
        )
    }

    /// Whether `name` is a `%key:` key DevType will press. The importer diagnostic
    /// (`SnippetImporter.keyMacroDiagnostics`) and the runtime share this one classifier.
    public static func isSupportedKeyName(_ name: String) -> Bool {
        parseKeySpec(name) != nil
    }

    /// Returns whether posting `name` typically moves focus between UI fields or submits a control.
    public static func isFocusMovingKey(_ name: String) -> Bool {
        guard let chord = parseKeySpec(name) else { return false }
        let code = Int(chord.keyCode)
        return code == kVK_Tab || code == kVK_Return || code == kVK_Escape
    }

    /// Parses a `%key:` name: one of the unmodified keys in `baseKeyCode(for:)`, or `shift-tab`
    /// (`shift+tab`). Every other name — a Command, Control, Option or Fn chord, a function key,
    /// a letter — is `nil`, so it is never pressed and every importer flags it
    /// `.unsupportedKeyMacro`.
    public static func parseKeySpec(_ raw: String) -> KeyChord? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        if let direct = baseKeyCode(for: normalized) {
            return KeyChord(keyCode: direct, modifiers: [])
        }
        switch normalized {
        case "shift-tab", "shift+tab":
            return KeyChord(keyCode: CGKeyCode(kVK_Tab), modifiers: .maskShift)
        default:
            return nil
        }
    }

    public static func keyCode(forTrailingKeyName name: String) -> CGKeyCode? {
        guard let chord = parseKeySpec(name), chord.modifiers.isEmpty else { return nil }
        return chord.keyCode
    }

    /// The modifier keys `flags` needs pressed, in press order. Shift is the only one a
    /// `KeyChord` can carry (`parseKeySpec`).
    private static func modifierKeySequence(for flags: CGEventFlags) -> [(keyCode: CGKeyCode, flag: CGEventFlags)] {
        var result: [(CGKeyCode, CGEventFlags)] = []
        if flags.contains(.maskShift) { result.append((CGKeyCode(kVK_Shift), .maskShift)) }
        return result
    }

    private static func baseKeyCode(for key: String) -> CGKeyCode? {
        switch key {
        case "enter", "return": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "escape", "esc": return CGKeyCode(kVK_Escape)
        case "space": return CGKeyCode(kVK_Space)
        case "up", "uparrow", "up-arrow": return CGKeyCode(kVK_UpArrow)
        case "down", "downarrow", "down-arrow": return CGKeyCode(kVK_DownArrow)
        case "left", "leftarrow", "left-arrow": return CGKeyCode(kVK_LeftArrow)
        case "right", "rightarrow", "right-arrow": return CGKeyCode(kVK_RightArrow)
        case "backspace", "delete": return CGKeyCode(kVK_Delete)
        case "forward-delete", "forwarddelete", "del", "fwd-delete", "fwddelete": return CGKeyCode(kVK_ForwardDelete)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup", "page-up", "pgup": return CGKeyCode(kVK_PageUp)
        case "pagedown", "page-down", "pgdn": return CGKeyCode(kVK_PageDown)
        default: return nil
        }
    }

    /// Posts a modifier chord reusing `performCommandChord`'s guaranteed modifier key-up cleanup:
    /// all `CGEvent`s (including every modifier key-up) are built via `makeTaggedEventSource()`
    /// before any event is posted, and modifier key-ups always run even on mid-flight cancellation.
    private func postModifierChord(
        _ chord: KeyChord,
        shouldContinue: @escaping () -> Bool,
        schedule: @escaping (@escaping () -> Void) -> Void,
        neutralizeModifiers: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        guard commandEventIO.canPost(), shouldContinue(), let source = makeTaggedEventSource() else {
            completion(false)
            return
        }
        let modifiers = Self.modifierKeySequence(for: chord.modifiers)
        guard !modifiers.isEmpty else {
            completion(false)
            return
        }
        var modDowns: [CGEvent] = []
        var activeFlags: CGEventFlags = []
        for entry in modifiers {
            activeFlags.insert(entry.flag)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: entry.keyCode, keyDown: true) else {
                completion(false)
                return
            }
            down.flags = activeFlags
            modDowns.append(down)
        }
        guard let keyPair = Self.makeKeyEventPair(
            source: source,
            virtualKey: chord.keyCode,
            flags: chord.modifiers
        ) else {
            completion(false)
            return
        }

        var modUps: [CGEvent] = []
        var remainingFlags = chord.modifiers
        for entry in modifiers.reversed() {
            remainingFlags.remove(entry.flag)
            guard let up = CGEvent(keyboardEventSource: source, virtualKey: entry.keyCode, keyDown: false) else {
                completion(false)
                return
            }
            up.flags = remainingFlags
            modUps.append(up)
        }

        let io = commandEventIO
        Self.performCommandChord(
            shouldContinue: shouldContinue,
            canPost: io.canPost,
            postCommandDown: {
                if neutralizeModifiers {
                    self.neutralizeConflictingModifiers(intendedFlags: chord.modifiers, source: source)
                }
                for event in modDowns { io.post(event) }
                return true
            },
            postLetter: {
                io.post(keyPair.down)
                io.post(keyPair.up)
                return true
            },
            releaseCommand: {
                for event in modUps { io.post(event) }
            },
            schedule: schedule,
            completion: completion
        )
    }

    // MARK: - Cmd+C

    /// Physical ⌘C: Command down → C → Command up. The copy half of the clipboard-fallback
    /// selection read (`PasteboardBroker.captureSelectionViaCopy`).
    ///
    /// Same shape as `postCmdVKeyEvents` for the same reasons: a flag-only chord fails under many
    /// IMEs, and bailing between Command-down and the letter must still release the modifier or
    /// it stays stuck down system-wide. Synchronous — the caller is already a bounded,
    /// user-gesture-only path that polls the pasteboard right after.
    @discardableResult
    public func postCmdCKeyEvents(shouldContinue: () -> Bool = { true }) -> Bool {
        // This scheduler runs inline: neither the continuation nor completion escapes this call.
        withoutActuallyEscaping(shouldContinue) { continuation in
            var posted = false
            let letter = virtualKeyCode(for: "c") ?? CGKeyCode(kVK_ANSI_C)
            postKeyChord(
                modifiers: [(CGKeyCode(kVK_Command), .maskCommand)],
                keyCode: letter,
                shouldContinue: continuation,
                schedule: { action in self.commandEventIO.pause(); action() },
                neutralizeModifiers: true,
                completion: { posted = $0 }
            )
            return posted
        }
    }

    /// A continuation check belongs at both the initial post and the modifier gap.
    /// Key-up events are cleanup and must still run when continuation is refused.
    public func postCmdVKeyEventsAsync(
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (Bool) -> Void
    ) {
        postPasteChordAsync(shortcut: nil, shouldContinue: shouldContinue, completion: completion)
    }

    // MARK: - Cmd+Z

    /// Physical ⌘Z: Command down → Z → Command up, using the active keyboard layout's keycode
    /// for `"z"` (falling back to `kVK_ANSI_Z`). Used by external-app AI undo so the host app's
    /// native undo stack reverts the AI paste without touching the user's clipboard.
    /// Every posted event carries `SyntheticEventMarker.magicUserData`, and any cancellation or
    /// permission revocation mid-chord releases Command before completing with `false`.
    public func postCmdZKeyEventsAsync(
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (Bool) -> Void
    ) {
        let keyCode = virtualKeyCode(for: "z") ?? CGKeyCode(kVK_ANSI_Z)
        let io = commandEventIO
        waitForConflictingModifiersAsync(
            intendedFlags: .maskCommand,
            shouldContinue: shouldContinue,
            onAbort: { completion(false) },
            proceed: {
                self.postKeyChord(
                    modifiers: [(CGKeyCode(kVK_Command), .maskCommand)],
                    keyCode: keyCode,
                    shouldContinue: shouldContinue,
                    schedule: { action in
                        io.scheduleAfter(InjectTiming.cmdVModifierGap, action)
                    },
                    neutralizeModifiers: false,
                    completion: completion
                )
            }
        )
    }

    /// Posts either a custom paste shortcut or the default layout-aware Command+V chord.
    /// Every posted event carries `SyntheticEventMarker.magicUserData`, and any cancellation
    /// mid-chord releases all pressed modifiers in reverse order before completing with `false`.
    public func postPasteChordAsync(
        shortcut: PasteShortcut?,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (Bool) -> Void
    ) {
        let modifiers: [(keyCode: CGKeyCode, flag: CGEventFlags)]
        let keyCode: CGKeyCode
        if let shortcut {
            guard shortcut.hasModifier else {
                completion(false)
                return
            }
            modifiers = shortcut.orderedModifierKeySpecs
            keyCode = CGKeyCode(shortcut.keyCode)
        } else {
            modifiers = [(CGKeyCode(kVK_Command), .maskCommand)]
            keyCode = virtualKeyCode(for: "v") ?? CGKeyCode(kVK_ANSI_V)
        }
        let intendedFlags = modifiers.reduce(into: CGEventFlags()) { $0.insert($1.flag) }
        let io = commandEventIO
        waitForConflictingModifiersAsync(
            intendedFlags: intendedFlags,
            shouldContinue: shouldContinue,
            onAbort: { completion(false) },
            proceed: {
                self.postKeyChord(
                    modifiers: modifiers,
                    keyCode: keyCode,
                    shouldContinue: shouldContinue,
                    schedule: { action in
                        io.scheduleAfter(InjectTiming.cmdVModifierGap, action)
                    },
                    neutralizeModifiers: false,
                    completion: completion
                )
            }
        )
    }

    /// One owner for copy and paste chord construction, permission checks, and modifier cleanup.
    /// All events, including every modifier-up, exist before any key is posted.
    private func postKeyChord(
        modifiers: [(keyCode: CGKeyCode, flag: CGEventFlags)],
        keyCode: CGKeyCode,
        shouldContinue: @escaping () -> Bool,
        schedule: @escaping (@escaping () -> Void) -> Void,
        neutralizeModifiers: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        guard !modifiers.isEmpty, commandEventIO.canPost(), shouldContinue(),
              let source = makeTaggedEventSource() else {
            completion(false)
            return
        }

        var modifierDownEvents: [CGEvent] = []
        var modifierUpEvents: [CGEvent] = []
        modifierDownEvents.reserveCapacity(modifiers.count)
        modifierUpEvents.reserveCapacity(modifiers.count)

        var cumulativeFlags: CGEventFlags = []
        for modifier in modifiers {
            let flagsBeforeThisModifier = cumulativeFlags
            cumulativeFlags.insert(modifier.flag)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: modifier.keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: modifier.keyCode, keyDown: false) else {
                completion(false)
                return
            }
            down.flags = cumulativeFlags
            // When released in reverse order, all earlier modifiers (0..<index) remain held.
            up.flags = flagsBeforeThisModifier
            modifierDownEvents.append(down)
            modifierUpEvents.append(up)
        }

        guard let keyPair = Self.makeKeyEventPair(
            source: source,
            virtualKey: keyCode,
            flags: cumulativeFlags
        ) else {
            completion(false)
            return
        }

        let io = commandEventIO
        let intendedFlags = cumulativeFlags
        Self.performKeyChord(
            modifierCount: modifiers.count,
            shouldContinue: shouldContinue,
            canPost: io.canPost,
            postModifierDown: { index in
                if index == 0, neutralizeModifiers {
                    self.neutralizeConflictingModifiers(intendedFlags: intendedFlags, source: source)
                }
                io.post(modifierDownEvents[index])
                return true
            },
            postKey: {
                io.post(keyPair.down)
                io.post(keyPair.up)
                return true
            },
            releaseModifier: { index in
                io.post(modifierUpEvents[index])
            },
            schedule: schedule,
            completion: completion
        )
    }

    /// Multi-modifier chord state machine driven by injected event/scheduler operations in tests.
    /// Releases every pressed modifier in reverse order if `canPost` or `shouldContinue` fails.
    static func performKeyChord(
        modifierCount: Int,
        shouldContinue: @escaping () -> Bool,
        canPost: @escaping () -> Bool,
        postModifierDown: @escaping (Int) -> Bool,
        postKey: @escaping () -> Bool,
        releaseModifier: @escaping (Int) -> Void,
        schedule: @escaping (@escaping () -> Void) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        guard modifierCount > 0 else {
            completion(false)
            return
        }
        var pressedCount = 0
        for index in 0..<modifierCount {
            guard canPost(), shouldContinue(), postModifierDown(index) else {
                for releaseIndex in stride(from: pressedCount - 1, through: 0, by: -1) {
                    releaseModifier(releaseIndex)
                }
                completion(false)
                return
            }
            pressedCount += 1
        }
        let releaseAllPressed: () -> Void = {
            for releaseIndex in stride(from: pressedCount - 1, through: 0, by: -1) {
                releaseModifier(releaseIndex)
            }
        }
        schedule {
            guard canPost(), shouldContinue() else {
                releaseAllPressed()
                completion(false)
                return
            }
            guard postKey() else {
                releaseAllPressed()
                completion(false)
                return
            }
            schedule {
                releaseAllPressed()
                completion(true)
            }
        }
    }

    /// The same sequence is driven by injected event/scheduler operations in tests.
    static func performCommandChord(
        shouldContinue: @escaping () -> Bool,
        canPost: @escaping () -> Bool,
        postCommandDown: () -> Bool,
        postLetter: @escaping () -> Bool,
        releaseCommand: @escaping () -> Void,
        schedule: @escaping (@escaping () -> Void) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        withoutActuallyEscaping(postCommandDown) { escapedDown in
            performKeyChord(
                modifierCount: 1,
                shouldContinue: shouldContinue,
                canPost: canPost,
                postModifierDown: { _ in escapedDown() },
                postKey: postLetter,
                releaseModifier: { _ in releaseCommand() },
                schedule: schedule,
                completion: completion
            )
        }
    }

    // MARK: - Virtual key lookup

    /// Virtual key code producing `targetChar` on the current layout, from the owner's snapshot.
    /// Safe on any queue (it never calls TIS). Not yet primed, missing layout data or an unmapped
    /// character returns nil; each command owns its fallback.
    public func virtualKeyCode(for targetChar: Character) -> CGKeyCode? {
        layout.keyCode(for: targetChar)
    }

    /// Recheck authority before each pair; once key-down posts, key-up is cleanup.
    static func postKeyPairs(count: Int, shouldContinue: () -> Bool, postPair: (Int) -> Bool) -> Int {
        guard count > 0, count <= maxKeyPairsPerBurst else { return 0 }
        var posted = 0
        for index in 0..<count {
            guard shouldContinue(), postPair(index) else { break }
            posted += 1
        }
        return posted
    }

    /// Non-blocking paced version of `postKeyPairs`. When `delay <= 0`, delegates directly to the
    /// synchronous zero-delay loop so local apps incur zero scheduling overhead.
    static func postKeyPairsAsync(
        count: Int,
        delay: TimeInterval,
        shouldContinue: @escaping () -> Bool,
        postPair: @escaping (Int) -> Bool,
        scheduleAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void,
        completion: @escaping (Int) -> Void
    ) {
        guard count > 0, count <= maxKeyPairsPerBurst else {
            completion(0)
            return
        }
        guard delay > 0 else {
            completion(postKeyPairs(count: count, shouldContinue: shouldContinue, postPair: postPair))
            return
        }

        var posted = 0
        func step(_ index: Int) {
            guard shouldContinue(), postPair(index) else {
                completion(posted)
                return
            }
            posted += 1
            if posted >= count {
                completion(posted)
                return
            }
            scheduleAfter(delay) {
                step(posted)
            }
        }
        step(0)
    }

    // MARK: - Backspaces

    /// Posts `count` delete key pairs. Returns the number of **pairs actually posted** — zero
    /// means nothing reached the field (Post Events revoked or every CGEvent creation failed),
    /// and anything below `count` is a partial erase. Callers on destructive paths must treat
    /// "fewer than requested" as a failure, never assume the erase happened.
    @discardableResult
    public func sendBackspaces(count: Int) -> Int {
        sendBackspaces(count: count, shouldContinue: { true })
    }

    @discardableResult
    public func sendBackspaces(count: Int, shouldContinue: () -> Bool) -> Int {
        sendBackspacesCore(count: count, shouldContinue: shouldContinue, neutralizeModifiers: true)
    }

    private func sendBackspacesCore(
        count: Int,
        shouldContinue: () -> Bool,
        neutralizeModifiers: Bool
    ) -> Int {
        guard count > 0 else { return 0 }
        guard commandEventIO.canPost() else {
            DevTypeLog.inject.error(
                "[Inject] backspace refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
            )
            return 0
        }
        let source = makeTaggedEventSource()
        var needsNeutralization = neutralizeModifiers
        let posted = Self.postKeyPairs(count: count, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { _ in
            if needsNeutralization {
                needsNeutralization = false
                self.neutralizeConflictingModifiers(intendedFlags: [], source: source)
            }
            if let pair = Self.makeKeyEventPair(source: source, virtualKey: CGKeyCode(kVK_Delete), flags: []) {
                commandEventIO.post(pair.down)
                commandEventIO.post(pair.up)
                return true
            }
            return false
        }
        if posted == 0 {
            DevTypeLog.inject.error(
                "[Inject] backspace CGEvent create failed count=\(count, privacy: .public) — Post Events may be revoked"
            )
        } else if posted < count {
            DevTypeLog.inject.notice(
                "[Inject] backspace CGEvent partial posted=\(posted, privacy: .public)/\(count, privacy: .public)"
            )
        }
        return posted
    }

    /// Async form of `sendBackspaces(count:)` used by destructive gates. `completion(true)` means
    /// **every** requested backspace was handed to the HID tap; `completion(false)` means none or
    /// only some were, so the caller must refuse to build on the erased state.
    public func sendBackspacesAsync(count: Int, completion: @escaping (Bool) -> Void) {
        sendBackspacesAsync(count: count, shouldContinue: { true }, completion: completion)
    }

    public func sendBackspacesAsync(count: Int, shouldContinue: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        sendBackspacesAsync(
            count: count,
            backspaceDelayMs: 0,
            shouldContinue: shouldContinue,
            completion: completion
        )
    }

    public func sendBackspacesAsync(
        count: Int,
        backspaceDelayMs: Int,
        shouldContinue: @escaping () -> Bool,
        completion: @escaping (Bool) -> Void
    ) {
        guard count > 0 else {
            completion(true)
            return
        }
        let clampedMs = InjectTiming.clampedBackspaceDelayMs(backspaceDelayMs)
        let io = commandEventIO
        waitForConflictingModifiersAsync(
            intendedFlags: [],
            shouldContinue: shouldContinue,
            onAbort: { completion(false) },
            proceed: {
                guard clampedMs > 0 else {
                    let posted = self.sendBackspacesCore(
                        count: count,
                        shouldContinue: shouldContinue,
                        neutralizeModifiers: false
                    )
                    let settle = Double(posted) * InjectTiming.backspacePerKeyDelay + InjectTiming.backspaceTrailingDelay
                    io.scheduleAfter(settle) {
                        // `shouldContinue` already gated each pair. A completed post means the trigger is
                        // gone; a later combo-box retarget must not report that as an incomplete erase.
                        completion(Self.erasePostCompleted(requested: count, posted: posted))
                    }
                    return
                }

                guard io.canPost() else {
                    DevTypeLog.inject.error(
                        "[Inject] backspace refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
                    )
                    completion(false)
                    return
                }

                let source = self.makeTaggedEventSource()
                let delay = Double(clampedMs) / 1_000.0
                Self.postKeyPairsAsync(
                    count: count,
                    delay: delay,
                    shouldContinue: { io.canPost() && shouldContinue() },
                    postPair: { _ in
                        if let pair = Self.makeKeyEventPair(
                            source: source,
                            virtualKey: CGKeyCode(kVK_Delete),
                            flags: []
                        ) {
                            io.post(pair.down)
                            io.post(pair.up)
                            return true
                        }
                        return false
                    },
                    scheduleAfter: io.scheduleAfter,
                    completion: { posted in
                        if posted == 0 {
                            DevTypeLog.inject.error(
                                "[Inject] backspace CGEvent create failed count=\(count, privacy: .public) — Post Events may be revoked"
                            )
                        } else if posted < count {
                            DevTypeLog.inject.notice(
                                "[Inject] backspace CGEvent partial posted=\(posted, privacy: .public)/\(count, privacy: .public)"
                            )
                        }
                        // Paced backspaces already spaced each pair; only wait the trailing settle delay.
                        io.scheduleAfter(InjectTiming.backspaceTrailingDelay) {
                            completion(Self.erasePostCompleted(requested: count, posted: posted))
                        }
                    }
                )
            }
        )
    }

    /// True when every requested backspace was handed to the HID tap. Pure for tests.
    /// A later continue-guard failure is a paste decision, not an incomplete erase.
    public static func erasePostCompleted(requested: Int, posted: Int) -> Bool {
        requested <= 0 || posted >= requested
    }

    // MARK: - Left arrows

    /// Posts up to `count` left-arrow pairs and returns how many were handed to the HID tap.
    @discardableResult
    public func sendLeftArrows(count: Int, shouldContinue: () -> Bool = { true }) -> Int {
        sendLeftArrowsCore(count: count, shouldContinue: shouldContinue, neutralizeModifiers: true)
    }

    private func sendLeftArrowsCore(
        count: Int,
        shouldContinue: () -> Bool,
        neutralizeModifiers: Bool
    ) -> Int {
        guard count > 0 else { return 0 }
        guard commandEventIO.canPost() else {
            DevTypeLog.inject.error(
                "[Inject] left-arrow refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
            )
            return 0
        }
        // §1.2: was a bare `CGEventSource(stateID:)`. Untagged arrows are visible to our own tap.
        let source = makeTaggedEventSource()
        var needsNeutralization = neutralizeModifiers
        let posted = Self.postKeyPairs(count: count, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { _ in
            if needsNeutralization {
                needsNeutralization = false
                self.neutralizeConflictingModifiers(intendedFlags: [], source: source)
            }
            if let pair = Self.makeKeyEventPair(source: source, virtualKey: CGKeyCode(kVK_LeftArrow), flags: []) {
                commandEventIO.post(pair.down)
                commandEventIO.post(pair.up)
                return true
            }
            return false
        }
        if posted == 0 {
            DevTypeLog.inject.error(
                "[Inject] left-arrow CGEvent create failed count=\(count, privacy: .public) — Post Events may be revoked"
            )
        } else if posted < count {
            DevTypeLog.inject.notice(
                "[Inject] left-arrow CGEvent partial posted=\(posted, privacy: .public)/\(count, privacy: .public)"
            )
        }
        return posted
    }

    /// Posts the arrows, waits for them to settle, then reports how many pairs went out. A
    /// `shouldContinue` that turned false mid-burst leaves the caret short of where the caller
    /// asked; only a full count proves the caret moved by `count` clusters.
    public func sendLeftArrowsAsync(
        count: Int,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (_ posted: Int) -> Void
    ) {
        guard count > 0, count <= 4_096 else {
            completion(0)
            return
        }
        let io = commandEventIO
        waitForConflictingModifiersAsync(
            intendedFlags: [],
            shouldContinue: shouldContinue,
            onAbort: { completion(0) },
            proceed: {
                let posted = self.sendLeftArrowsCore(
                    count: count,
                    shouldContinue: shouldContinue,
                    neutralizeModifiers: false
                )
                let settle = Double(posted) * InjectTiming.arrowPerKeyDelay + InjectTiming.arrowTrailingDelay
                io.scheduleAfter(settle) {
                    completion(posted)
                }
            }
        )
    }

    // MARK: - Right arrows

    public func sendRightArrows(count: Int, shouldContinue: () -> Bool = { true }) {
        sendRightArrowsCore(count: count, shouldContinue: shouldContinue, neutralizeModifiers: true)
    }

    private func sendRightArrowsCore(
        count: Int,
        shouldContinue: () -> Bool,
        neutralizeModifiers: Bool
    ) {
        guard count > 0 else { return }
        guard commandEventIO.canPost() else {
            DevTypeLog.inject.error(
                "[Inject] right-arrow refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
            )
            return
        }
        let source = makeTaggedEventSource()
        var needsNeutralization = neutralizeModifiers
        let posted = Self.postKeyPairs(
            count: count,
            shouldContinue: {
                commandEventIO.canPost() && shouldContinue()
            },
            postPair: { _ in
                if needsNeutralization {
                    needsNeutralization = false
                    self.neutralizeConflictingModifiers(intendedFlags: [], source: source)
                }
                if let pair = Self.makeKeyEventPair(source: source, virtualKey: CGKeyCode(kVK_RightArrow), flags: []) {
                    commandEventIO.post(pair.down)
                    commandEventIO.post(pair.up)
                    return true
                }
                return false
            }
        )
        if posted == 0 {
            DevTypeLog.inject.error(
                "[Inject] right-arrow CGEvent create failed count=\(count, privacy: .public) — Post Events may be revoked"
            )
        } else if posted < count {
            DevTypeLog.inject.notice(
                "[Inject] right-arrow CGEvent partial posted=\(posted, privacy: .public)/\(count, privacy: .public)"
            )
        }
    }

    public func sendRightArrowsAsync(count: Int, shouldContinue: @escaping () -> Bool = { true }, completion: @escaping () -> Void) {
        guard count > 0, count <= 4_096 else {
            completion()
            return
        }
        let io = commandEventIO
        waitForConflictingModifiersAsync(
            intendedFlags: [],
            shouldContinue: shouldContinue,
            onAbort: completion,
            proceed: {
                self.sendRightArrowsCore(
                    count: count,
                    shouldContinue: shouldContinue,
                    neutralizeModifiers: false
                )
                let settle = Double(count) * InjectTiming.arrowPerKeyDelay + InjectTiming.arrowTrailingDelay
                io.scheduleAfter(settle, completion)
            }
        )
    }

    // MARK: - Unit conversion

    /// §1.6: how many `kVK_LeftArrow` presses move the caret back over the last
    /// `utf16OffsetFromEnd` **UTF-16 code units** of `text`.
    ///
    /// This is the same class of bug `ErasePlan` was written to eliminate: AX selected-text ranges
    /// are UTF-16 code units, a posted arrow moves one grapheme cluster. `positionCursorIfNeeded`
    /// used the UTF-16 count directly, so `{{cursor}}` placed before an emoji, an astral CJK
    /// character or any combining sequence overshot — and because the AX caret path is correct,
    /// this only ever bit the HID fallback, i.e. Chrome/Electron, the majority path.
    ///
    /// If the offset lands inside a grapheme cluster (only reachable from a hand-built offset),
    /// the index rounds down to the cluster start, so we move over the whole cluster rather than
    /// splitting it.
    public static func leftArrowCount(text: String, utf16OffsetFromEnd: Int) -> Int {
        guard utf16OffsetFromEnd > 0 else { return 0 }
        let total = text.utf16.count
        guard utf16OffsetFromEnd < total else { return text.count }
        let rawIndex = String.Index(utf16Offset: total - utf16OffsetFromEnd, in: text)
        // Mid-cluster UTF-16 offsets (ZWJ emoji, flags) must round down to the
        // grapheme start; otherwise the suffix Character view can invent extra
        // clusters from a torn sequence and overshoot `text.count`.
        let splitIndex = text.rangeOfComposedCharacterSequence(at: rawIndex).lowerBound
        return text[splitIndex...].count
    }

    /// How many `kVK_RightArrow` presses advance the caret from a mid-text `cursorOffset`
    /// (UTF-16 offset from the start of `text`) to the end of `text`. Mirrors `leftArrowCount`
    /// so mid-text cursor undo moves forward by the exact grapheme count moved left at expansion.
    public static func rightArrowCount(text: String, cursorOffset: Int) -> Int {
        let total = text.utf16.count
        guard cursorOffset >= 0, cursorOffset < total else { return 0 }
        return leftArrowCount(text: text, utf16OffsetFromEnd: total - cursorOffset)
    }
}
