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

    /// Command-chord I/O is injectable so permission changes can be reproduced without
    /// sending keyboard input to another application.
    struct CommandEventIO {
        let canPost: () -> Bool
        let post: (CGEvent) -> Void
        let pause: () -> Void

        static var live: Self {
            Self(canPost: { CGPreflightPostEventAccess() },
                 post: { $0.post(tap: .cghidEventTap) },
                 pause: { usleep(useconds_t(InjectTiming.cmdVModifierGap * 1_000_000)) })
        }
    }

    private let commandEventIO: CommandEventIO
    /// The sole owner of keyboard-layout state. This class never calls TIS itself.
    private let layout: KeyboardLayoutState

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

    // MARK: - Unicode key events

    /// Posts a keyDown/keyUp carrying `unicode` (best-effort delivery; post ≠ guaranteed delivery).
    @discardableResult
    public func postUnicodeKeyEvent(unicode: String, keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard commandEventIO.canPost() else { return false }
        // §1.2: was a bare `CGEventSource(stateID:)` — the reinjected trigger key was therefore
        // seen by our own tap as user input and could re-trigger the same expansion.
        let source = makeTaggedEventSource()
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        down.flags = flags
        up.flags = flags
        if !unicode.isEmpty {
            let utf16 = Array(unicode.utf16)
            utf16.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                    up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                }
            }
        }
        commandEventIO.post(down)
        commandEventIO.post(up)
        return true
    }

    /// A virtual key paired with optional physical modifier keys and event flags.
    public struct KeyChord: Equatable, Sendable {
        public let keyCode: CGKeyCode
        public let modifiers: [CGKeyCode]
        public let flags: CGEventFlags

        public init(keyCode: CGKeyCode, modifiers: [CGKeyCode] = [], flags: CGEventFlags = []) {
            self.keyCode = keyCode
            self.modifiers = modifiers
            self.flags = flags
        }
    }

    /// One unit of a typed insert. Newlines and tabs in text are characters, not the Return or
    /// Tab keys; explicit `.key` events carry virtual key codes, optional modifier chords, and
    /// an optional post-key focus-settle pause.
    public enum UnicodeInsertEvent: Equatable {
        case text(String)
        case key(
            CGKeyCode,
            modifiers: [CGKeyCode] = [],
            flags: CGEventFlags = [],
            settleDelay: TimeInterval = 0
        )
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

    /// Compiles plain text and ordered inline `%key:` anchors into a single interleaved HID
    /// Unicode + key-chord stream. Returns `nil` when any text segment contains a disallowed
    /// control scalar, any anchor offset is out of bounds / off a scalar boundary, or any key
    /// name is unrecognized.
    public static func unicodeInsertEvents(
        for text: String,
        inlineKeys: [InlineKeyAnchor]
    ) -> [UnicodeInsertEvent]? {
        guard !inlineKeys.isEmpty else {
            return unicodeInsertEvents(for: text)
        }
        let utf16Count = text.utf16.count
        var events: [UnicodeInsertEvent] = []
        events.reserveCapacity(text.count + inlineKeys.count)
        var cursorUTF16 = 0

        for anchor in inlineKeys {
            guard anchor.offset >= cursorUTF16, anchor.offset <= utf16Count else { return nil }
            guard let chord = keyChord(forName: anchor.name) else { return nil }
            if anchor.offset > cursorUTF16 {
                let startUTF16 = text.utf16.index(text.utf16.startIndex, offsetBy: cursorUTF16)
                let endUTF16 = text.utf16.index(text.utf16.startIndex, offsetBy: anchor.offset)
                guard let startIndex = String.Index(startUTF16, within: text),
                      let endIndex = String.Index(endUTF16, within: text) else {
                    return nil
                }
                guard let segmentEvents = unicodeInsertEvents(for: String(text[startIndex..<endIndex])) else {
                    return nil
                }
                events.append(contentsOf: segmentEvents)
                cursorUTF16 = anchor.offset
            }
            events.append(.key(
                chord.keyCode,
                modifiers: chord.modifiers,
                flags: chord.flags,
                settleDelay: focusSettleDelay(for: chord)
            ))
        }

        if cursorUTF16 < utf16Count {
            let startUTF16 = text.utf16.index(text.utf16.startIndex, offsetBy: cursorUTF16)
            guard let startIndex = String.Index(startUTF16, within: text) else { return nil }
            guard let tailEvents = unicodeInsertEvents(for: String(text[startIndex...])) else {
                return nil
            }
            events.append(contentsOf: tailEvents)
        }

        return events
    }

    /// Number of key-down/key-up pairs posted by one `UnicodeInsertEvent`.
    static func keyPairCost(of event: UnicodeInsertEvent) -> Int {
        switch event {
        case .text:
            return 1
        case .key(_, let modifiers, _, _):
            return 1 + modifiers.count
        }
    }

    /// Posts `events` asynchronously across post-key settle pauses. Each burst stays inside
    /// `maxKeyPairsPerBurst`; a false continuation or failed post stops immediately.
    static func deliverUnicodeInsertAsync(
        events: [UnicodeInsertEvent],
        shouldContinue: @escaping () -> Bool,
        post: @escaping (UnicodeInsertEvent) -> Bool,
        schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void,
        completion: @escaping (Int) -> Void
    ) {
        guard !events.isEmpty else {
            completion(0)
            return
        }

        func step(from startIndex: Int, postedSoFar: Int) {
            var index = startIndex
            var posted = postedSoFar
            while index < events.count {
                guard shouldContinue() else {
                    completion(posted)
                    return
                }
                var chunkEnd = index
                var pairBudget = 0
                var settleAfterChunk: TimeInterval = 0
                while chunkEnd < events.count {
                    let cost = keyPairCost(of: events[chunkEnd])
                    if chunkEnd > index, pairBudget + cost > maxKeyPairsPerBurst {
                        break
                    }
                    pairBudget += cost
                    let eventDelay: TimeInterval
                    if case .key(_, _, _, let delay) = events[chunkEnd], delay > 0 {
                        eventDelay = delay
                    } else {
                        eventDelay = 0
                    }
                    chunkEnd += 1
                    if eventDelay > 0 {
                        settleAfterChunk = eventDelay
                        break
                    }
                }
                let chunkCount = chunkEnd - index
                let chunkStart = index
                let count = postKeyPairs(count: chunkCount, shouldContinue: shouldContinue) { offset in
                    post(events[chunkStart + offset])
                }
                posted += count
                index += count
                if count < chunkCount {
                    completion(posted)
                    return
                }
                if index < events.count, settleAfterChunk > 0 {
                    let nextIndex = index
                    let totalPosted = posted
                    schedule(settleAfterChunk) {
                        step(from: nextIndex, postedSoFar: totalPosted)
                    }
                    return
                }
            }
            completion(posted)
        }

        step(from: 0, postedSoFar: 0)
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

    /// Types `events` into the focused field synchronously. Returns how many events were posted.
    @discardableResult
    public func postUnicodeInsert(
        _ events: [UnicodeInsertEvent],
        shouldContinue: () -> Bool = { true }
    ) -> Int {
        let io = commandEventIO
        guard !events.isEmpty, io.canPost() else { return 0 }
        let source = makeTaggedEventSource()
        let check: () -> Bool = {
            io.canPost() && shouldContinue()
        }
        return Self.deliverUnicodeInsert(events: events, shouldContinue: check) { event in
            Self.postInsertEvent(event, source: source, shouldContinue: check, post: io.post)
        }
    }

    /// Executes `events` asynchronously on the main queue across focus-settle pauses, checking
    /// `CGPreflightPostEventAccess` (`commandEventIO.canPost`) and `shouldContinue` before each
    /// chunk and key pair. Releases any held modifier key if cancelled mid-chord.
    public func postUnicodeInsertAsync(
        _ events: [UnicodeInsertEvent],
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (Int) -> Void
    ) {
        let io = commandEventIO
        guard !events.isEmpty, io.canPost() else {
            completion(0)
            return
        }
        let source = makeTaggedEventSource()
        let check: () -> Bool = {
            io.canPost() && shouldContinue()
        }
        Self.deliverUnicodeInsertAsync(
            events: events,
            shouldContinue: check,
            post: { event in
                Self.postInsertEvent(event, source: source, shouldContinue: check, post: io.post)
            },
            schedule: { delay, action in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
            },
            completion: completion
        )
    }

    private static func modifierFlag(for keyCode: CGKeyCode) -> CGEventFlags {
        switch Int(keyCode) {
        case kVK_Shift, kVK_RightShift: return .maskShift
        case kVK_Command, kVK_RightCommand: return .maskCommand
        case kVK_Option, kVK_RightOption: return .maskOption
        case kVK_Control, kVK_RightControl: return .maskControl
        default: return []
        }
    }

    private static func postInsertEvent(
        _ event: UnicodeInsertEvent,
        source: CGEventSource?,
        shouldContinue: () -> Bool,
        post: (CGEvent) -> Void
    ) -> Bool {
        switch event {
        case .text(let text):
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                return false
            }
            if !text.isEmpty {
                let utf16 = Array(text.utf16)
                utf16.withUnsafeBufferPointer { buffer in
                    if let base = buffer.baseAddress {
                        down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                        up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                    }
                }
            }
            post(down)
            post(up)
            return true

        case .key(let keyCode, let modifiers, let flags, _):
            return postKeyChord(
                KeyChord(keyCode: keyCode, modifiers: modifiers, flags: flags),
                source: source,
                shouldContinue: shouldContinue,
                post: post
            )
        }
    }

    private static func postKeyChord(
        _ chord: KeyChord,
        source: CGEventSource?,
        shouldContinue: () -> Bool,
        post: (CGEvent) -> Void
    ) -> Bool {
        if chord.modifiers.isEmpty {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false) else {
                return false
            }
            if !chord.flags.isEmpty {
                down.flags = chord.flags
                up.flags = chord.flags
            }
            post(down)
            post(up)
            return true
        }

        // Pre-allocate every event (including modifier releases) before posting anything so a
        // mid-chord cancellation or CGEvent allocation failure can never strand a held modifier.
        var modDowns: [CGEvent] = []
        var modUps: [CGEvent] = []
        var runningFlags: CGEventFlags = []
        for modCode in chord.modifiers {
            runningFlags.insert(modifierFlag(for: modCode))
            guard let modDown = CGEvent(keyboardEventSource: source, virtualKey: modCode, keyDown: true),
                  let modUp = CGEvent(keyboardEventSource: source, virtualKey: modCode, keyDown: false) else {
                return false
            }
            modDown.flags = runningFlags
            modUp.flags = []
            modDowns.append(modDown)
            modUps.append(modUp)
        }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false) else {
            return false
        }
        let effectiveFlags = chord.flags.isEmpty ? runningFlags : chord.flags
        down.flags = effectiveFlags
        up.flags = effectiveFlags

        var heldUps: [CGEvent] = []
        for (index, modDown) in modDowns.enumerated() {
            guard shouldContinue() else {
                for modUp in heldUps.reversed() { post(modUp) }
                return false
            }
            post(modDown)
            heldUps.append(modUps[index])
        }
        guard shouldContinue() else {
            for modUp in heldUps.reversed() { post(modUp) }
            return false
        }
        post(down)
        post(up)
        for modUp in heldUps.reversed() { post(modUp) }
        return true
    }

    // MARK: - Trailing keys

    /// Posts `%key:` trailing keys after successful inject (enter/tab/arrows/chords…).
    public func postTrailingKeys(_ names: [String], shouldContinue: () -> Bool = { true }) {
        let io = commandEventIO
        guard !names.isEmpty, io.canPost() else { return }
        let source = makeTaggedEventSource()
        let check: () -> Bool = {
            io.canPost() && shouldContinue()
        }
        _ = Self.postKeyPairs(count: names.count, shouldContinue: check) { index in
            guard let chord = Self.keyChord(forName: names[index]) else { return false }
            return Self.postKeyChord(chord, source: source, shouldContinue: check, post: io.post)
        }
    }

    /// Maps an unmodified TextExpander `%key:` name to its virtual key code.
    public static func keyCode(forTrailingKeyName name: String) -> CGKeyCode? {
        guard let chord = keyChord(forName: name), chord.modifiers.isEmpty else { return nil }
        return chord.keyCode
    }

    /// Maps a TextExpander `%key:` name (including arrows, delete/backspace, navigation keys,
    /// and modifier chords like `shift-tab`) to a `KeyChord`.
    public static func keyChord(forName name: String) -> KeyChord? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }

        if let base = baseKeyCode(forNormalizedName: normalized) {
            return KeyChord(keyCode: base)
        }

        let separator: Character
        if normalized.contains("-") {
            separator = "-"
        } else if normalized.contains("+") {
            separator = "+"
        } else {
            return nil
        }

        let parts = normalized.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return nil }

        var modifiers: [CGKeyCode] = []
        var flags: CGEventFlags = []
        var baseStartIndex = 0

        while baseStartIndex < parts.count - 1 {
            let token = parts[baseStartIndex].trimmingCharacters(in: .whitespaces)
            guard let mod = modifierSpec(forNormalizedName: token) else { break }
            if !modifiers.contains(mod.keyCode) {
                modifiers.append(mod.keyCode)
            }
            flags.insert(mod.flag)
            baseStartIndex += 1
        }

        guard !modifiers.isEmpty else { return nil }
        let baseName = parts[baseStartIndex...].joined(separator: String(separator))
            .trimmingCharacters(in: .whitespaces)
        guard let baseKey = baseKeyCode(forNormalizedName: baseName) else { return nil }
        return KeyChord(keyCode: baseKey, modifiers: modifiers, flags: flags)
    }

    /// Focus-settle pause to wait after posting `chord` before typing the next chunk.
    public static func focusSettleDelay(for chord: KeyChord) -> TimeInterval {
        switch Int(chord.keyCode) {
        case kVK_Tab, kVK_Return, kVK_Escape:
            return InjectTiming.inlineKeyFocusSettleDelay
        default:
            return 0
        }
    }

    private static func modifierSpec(forNormalizedName token: String) -> (keyCode: CGKeyCode, flag: CGEventFlags)? {
        switch token {
        case "shift": return (CGKeyCode(kVK_Shift), .maskShift)
        case "cmd", "command", "meta": return (CGKeyCode(kVK_Command), .maskCommand)
        case "opt", "option", "alt": return (CGKeyCode(kVK_Option), .maskOption)
        case "ctrl", "control": return (CGKeyCode(kVK_Control), .maskControl)
        default: return nil
        }
    }

    private static func baseKeyCode(forNormalizedName name: String) -> CGKeyCode? {
        switch name {
        case "enter", "return": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "escape", "esc": return CGKeyCode(kVK_Escape)
        case "space": return CGKeyCode(kVK_Space)
        case "up", "uparrow", "up arrow": return CGKeyCode(kVK_UpArrow)
        case "down", "downarrow", "down arrow": return CGKeyCode(kVK_DownArrow)
        case "left", "leftarrow", "left arrow": return CGKeyCode(kVK_LeftArrow)
        case "right", "rightarrow", "right arrow": return CGKeyCode(kVK_RightArrow)
        case "backspace", "back": return CGKeyCode(kVK_Delete)
        case "delete", "forwarddelete", "forward-delete", "forward_delete", "fwddelete", "del":
            return CGKeyCode(kVK_ForwardDelete)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup", "page up", "page-up", "pgup": return CGKeyCode(kVK_PageUp)
        case "pagedown", "page down", "page-down", "pgdn": return CGKeyCode(kVK_PageDown)
        default: return nil
        }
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
            postCommandChord(
                character: "c", fallbackKey: CGKeyCode(kVK_ANSI_C),
                shouldContinue: continuation,
                schedule: { action in self.commandEventIO.pause(); action() },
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
        postCommandChord(
            character: "v", fallbackKey: CGKeyCode(kVK_ANSI_V), shouldContinue: shouldContinue,
            schedule: { action in
                DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.cmdVModifierGap, execute: action)
            },
            completion: completion
        )
    }

    /// One owner for copy and paste construction, permission checks, and modifier cleanup.
    /// All events, including Command-up, exist before any key is posted.
    private func postCommandChord(
        character: Character,
        fallbackKey: CGKeyCode,
        shouldContinue: @escaping () -> Bool,
        schedule: @escaping (@escaping () -> Void) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        guard commandEventIO.canPost(), shouldContinue(), let source = makeTaggedEventSource() else {
            completion(false)
            return
        }
        let command = CGKeyCode(kVK_Command)
        let letter = virtualKeyCode(for: character) ?? fallbackKey
        guard let commandDown = CGEvent(keyboardEventSource: source, virtualKey: command, keyDown: true),
              let commandUp = CGEvent(keyboardEventSource: source, virtualKey: command, keyDown: false),
              let letterDown = CGEvent(keyboardEventSource: source, virtualKey: letter, keyDown: true),
              let letterUp = CGEvent(keyboardEventSource: source, virtualKey: letter, keyDown: false) else {
            completion(false)
            return
        }
        commandDown.flags = .maskCommand
        commandUp.flags = []
        letterDown.flags = .maskCommand
        letterUp.flags = .maskCommand
        let io = commandEventIO
        Self.performCommandChord(
            shouldContinue: shouldContinue,
            canPost: io.canPost,
            postCommandDown: { io.post(commandDown); return true },
            postLetter: { io.post(letterDown); io.post(letterUp); return true },
            releaseCommand: { io.post(commandUp) },
            schedule: schedule,
            completion: completion
        )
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
        guard canPost(), shouldContinue(), postCommandDown() else {
            completion(false)
            return
        }
        schedule {
            guard canPost(), shouldContinue() else {
                releaseCommand()
                completion(false)
                return
            }
            guard postLetter() else {
                releaseCommand()
                completion(false)
                return
            }
            schedule {
                releaseCommand()
                completion(true)
            }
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
        guard count > 0 else { return 0 }
        guard commandEventIO.canPost() else {
            DevTypeLog.inject.error(
                "[Inject] backspace refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
            )
            return 0
        }
        let source = makeTaggedEventSource()
        let posted = Self.postKeyPairs(count: count, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { _ in
            if let bDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: true),
               let bUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Delete), keyDown: false) {
                commandEventIO.post(bDown)
                commandEventIO.post(bUp)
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
        guard count > 0 else {
            completion(true)
            return
        }
        let posted = sendBackspaces(count: count, shouldContinue: shouldContinue)
        let settle = Double(posted) * InjectTiming.backspacePerKeyDelay + InjectTiming.backspaceTrailingDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
            // `shouldContinue` already gated each pair. A completed post means the trigger is
            // gone; a later combo-box retarget must not report that as an incomplete erase.
            completion(Self.erasePostCompleted(requested: count, posted: posted))
        }
    }

    /// True when every requested backspace was handed to the HID tap. Pure for tests.
    /// A later continue-guard failure is a paste decision, not an incomplete erase.
    public static func erasePostCompleted(requested: Int, posted: Int) -> Bool {
        requested <= 0 || posted >= requested
    }

    // MARK: - Left arrows

    public func sendLeftArrows(count: Int, shouldContinue: () -> Bool = { true }) {
        guard count > 0 else { return }
        guard commandEventIO.canPost() else {
            DevTypeLog.inject.error(
                "[Inject] left-arrow refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
            )
            return
        }
        // §1.2: was a bare `CGEventSource(stateID:)`. Untagged arrows are visible to our own tap.
        let source = makeTaggedEventSource()
        let posted = Self.postKeyPairs(count: count, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { _ in
            if let aDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_LeftArrow), keyDown: true),
               let aUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_LeftArrow), keyDown: false) {
                commandEventIO.post(aDown)
                commandEventIO.post(aUp)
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
    }

    public func sendLeftArrowsAsync(count: Int, shouldContinue: @escaping () -> Bool = { true }, completion: @escaping () -> Void) {
        guard count > 0, count <= 4096 else {
            completion()
            return
        }
        sendLeftArrows(count: count, shouldContinue: shouldContinue)
        let settle = Double(count) * InjectTiming.arrowPerKeyDelay + InjectTiming.arrowTrailingDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: completion)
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
}
