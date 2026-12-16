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
        let io = commandEventIO
        guard !events.isEmpty, io.canPost() else { return 0 }
        let source = makeTaggedEventSource()
        return Self.deliverUnicodeInsert(events: events, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { event in
            Self.postInsertEvent(event, source: source, post: io.post)
        }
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
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return false
        }
        if !unicode.isEmpty {
            let utf16 = Array(unicode.utf16)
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
    }

    // MARK: - Inline & trailing keys

    /// A parsed `%key:` specification: virtual key code plus optional modifier flags.
    public struct KeyChord: Equatable {
        public let keyCode: CGKeyCode
        public let modifiers: CGEventFlags

        public init(keyCode: CGKeyCode, modifiers: CGEventFlags = []) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
    }

    /// Posts `%key:` keys sequentially (supporting navigation keys and modifier chords).
    public func postTrailingKeys(_ names: [String], shouldContinue: () -> Bool = { true }) {
        guard !names.isEmpty, commandEventIO.canPost() else { return }
        _ = Self.postKeyPairs(count: names.count, shouldContinue: {
            commandEventIO.canPost() && shouldContinue()
        }) { index in
            postKeySpec(names[index], shouldContinue: shouldContinue)
        }
    }

    /// Synchronously posts a single `%key:` spec (plain key or modifier chord) with guaranteed
    /// modifier key-up cleanup. Every posted `CGEvent` uses `makeTaggedEventSource()`.
    @discardableResult
    public func postKeySpec(_ name: String, shouldContinue: () -> Bool = { true }) -> Bool {
        guard let chord = Self.parseKeySpec(name, virtualKeyLookup: { self.virtualKeyCode(for: $0) }) else {
            return false
        }
        if chord.modifiers.isEmpty {
            guard commandEventIO.canPost(), shouldContinue(),
                  let source = makeTaggedEventSource(),
                  let down = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false) else {
                return false
            }
            commandEventIO.post(down)
            commandEventIO.post(up)
            return true
        }
        return withoutActuallyEscaping(shouldContinue) { continuation in
            var posted = false
            postModifierChord(
                chord,
                shouldContinue: continuation,
                schedule: { action in self.commandEventIO.pause(); action() },
                completion: { posted = $0 }
            )
            return posted
        }
    }

    /// Asynchronously posts a single `%key:` spec (plain key or modifier chord) with guaranteed
    /// modifier key-up cleanup. Unmodified keys complete synchronously on the caller's thread;
    /// modifier chords schedule across `InjectTiming.cmdVModifierGap` on the main queue.
    public func postKeySpecAsync(
        _ name: String,
        shouldContinue: @escaping () -> Bool = { true },
        completion: @escaping (Bool) -> Void
    ) {
        guard let chord = Self.parseKeySpec(name, virtualKeyLookup: { self.virtualKeyCode(for: $0) }) else {
            completion(false)
            return
        }
        if chord.modifiers.isEmpty {
            guard commandEventIO.canPost(), shouldContinue(),
                  let source = makeTaggedEventSource(),
                  let down = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false) else {
                completion(false)
                return
            }
            commandEventIO.post(down)
            commandEventIO.post(up)
            completion(true)
            return
        }
        postModifierChord(
            chord,
            shouldContinue: shouldContinue,
            schedule: { action in
                DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.cmdVModifierGap, execute: action)
            },
            completion: completion
        )
    }

    /// Returns whether `name` is a recognized `%key:` key or modifier chord.
    public static func isSupportedKeyName(_ name: String) -> Bool {
        parseKeySpec(name) != nil
    }

    /// Returns whether posting `name` typically moves focus between UI fields or submits a control.
    public static func isFocusMovingKey(_ name: String) -> Bool {
        guard let chord = parseKeySpec(name) else { return false }
        let code = Int(chord.keyCode)
        return code == kVK_Tab || code == kVK_Return || code == kVK_Escape
    }

    /// Parses a `%key:` name such as `"tab"`, `"shift-tab"`, `"forward-delete"`, or `"cmd-a"`.
    public static func parseKeySpec(
        _ raw: String,
        virtualKeyLookup: ((Character) -> CGKeyCode?)? = nil
    ) -> KeyChord? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }

        if let direct = baseKeyCode(for: normalized, virtualKeyLookup: virtualKeyLookup) {
            return KeyChord(keyCode: direct, modifiers: [])
        }

        let unified = normalized.replacingOccurrences(of: "+", with: "-")
        let parts = unified.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, !parts.contains(where: \.isEmpty) else { return nil }

        var flags: CGEventFlags = []
        var index = 0
        while index < parts.count - 1 {
            guard let modifier = modifierFlag(for: parts[index]) else { break }
            flags.insert(modifier)
            index += 1
        }
        guard !flags.isEmpty else { return nil }

        let keyPart = parts[index...].joined(separator: "-")
        guard let keyCode = baseKeyCode(for: keyPart, virtualKeyLookup: virtualKeyLookup) else {
            return nil
        }
        return KeyChord(keyCode: keyCode, modifiers: flags)
    }

    public static func keyCode(forTrailingKeyName name: String) -> CGKeyCode? {
        guard let chord = parseKeySpec(name), chord.modifiers.isEmpty else { return nil }
        return chord.keyCode
    }

    private static func modifierFlag(for token: String) -> CGEventFlags? {
        switch token {
        case "shift": return .maskShift
        case "cmd", "command", "meta": return .maskCommand
        case "opt", "option", "alt": return .maskAlternate
        case "ctrl", "control": return .maskControl
        case "fn": return .maskSecondaryFn
        default: return nil
        }
    }

    private static func modifierKeySequence(for flags: CGEventFlags) -> [(keyCode: CGKeyCode, flag: CGEventFlags)] {
        var result: [(CGKeyCode, CGEventFlags)] = []
        if flags.contains(.maskCommand) { result.append((CGKeyCode(kVK_Command), .maskCommand)) }
        if flags.contains(.maskControl) { result.append((CGKeyCode(kVK_Control), .maskControl)) }
        if flags.contains(.maskAlternate) { result.append((CGKeyCode(kVK_Option), .maskAlternate)) }
        if flags.contains(.maskShift) { result.append((CGKeyCode(kVK_Shift), .maskShift)) }
        if flags.contains(.maskSecondaryFn) { result.append((CGKeyCode(kVK_Function), .maskSecondaryFn)) }
        return result
    }

    private static func baseKeyCode(
        for key: String,
        virtualKeyLookup: ((Character) -> CGKeyCode?)? = nil
    ) -> CGKeyCode? {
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
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        case "f6": return CGKeyCode(kVK_F6)
        case "f7": return CGKeyCode(kVK_F7)
        case "f8": return CGKeyCode(kVK_F8)
        case "f9": return CGKeyCode(kVK_F9)
        case "f10": return CGKeyCode(kVK_F10)
        case "f11": return CGKeyCode(kVK_F11)
        case "f12": return CGKeyCode(kVK_F12)
        case "f13": return CGKeyCode(kVK_F13)
        case "f14": return CGKeyCode(kVK_F14)
        case "f15": return CGKeyCode(kVK_F15)
        case "f16": return CGKeyCode(kVK_F16)
        case "f17": return CGKeyCode(kVK_F17)
        case "f18": return CGKeyCode(kVK_F18)
        case "f19": return CGKeyCode(kVK_F19)
        case "f20": return CGKeyCode(kVK_F20)
        default:
            guard key.count == 1, let char = key.first else { return nil }
            if let mapped = virtualKeyLookup?(char) { return mapped }
            return ansiAlphanumericKeyCode(for: char)
        }
    }

    private static func ansiAlphanumericKeyCode(for char: Character) -> CGKeyCode? {
        switch char {
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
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
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: false) else {
            completion(false)
            return
        }
        keyDown.flags = chord.modifiers
        keyUp.flags = chord.modifiers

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
                for event in modDowns { io.post(event) }
                return true
            },
            postLetter: {
                io.post(keyDown)
                io.post(keyUp)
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
        postKeyChord(
            modifiers: modifiers,
            keyCode: keyCode,
            shouldContinue: shouldContinue,
            schedule: { action in
                DispatchQueue.main.asyncAfter(deadline: .now() + InjectTiming.cmdVModifierGap, execute: action)
            },
            completion: completion
        )
    }

    /// One owner for copy and paste chord construction, permission checks, and modifier cleanup.
    /// All events, including every modifier-up, exist before any key is posted.
    private func postKeyChord(
        modifiers: [(keyCode: CGKeyCode, flag: CGEventFlags)],
        keyCode: CGKeyCode,
        shouldContinue: @escaping () -> Bool,
        schedule: @escaping (@escaping () -> Void) -> Void,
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

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            completion(false)
            return
        }
        keyDown.flags = cumulativeFlags
        keyUp.flags = cumulativeFlags

        let io = commandEventIO
        Self.performKeyChord(
            modifierCount: modifiers.count,
            shouldContinue: shouldContinue,
            canPost: io.canPost,
            postModifierDown: { index in
                io.post(modifierDownEvents[index])
                return true
            },
            postKey: {
                io.post(keyDown)
                io.post(keyUp)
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

    /// Posts up to `count` left-arrow pairs and returns how many were handed to the HID tap.
    @discardableResult
    public func sendLeftArrows(count: Int, shouldContinue: () -> Bool = { true }) -> Int {
        guard count > 0 else { return 0 }
        guard commandEventIO.canPost() else {
            DevTypeLog.inject.error(
                "[Inject] left-arrow refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
            )
            return 0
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
        guard count > 0, count <= 4096 else {
            completion(0)
            return
        }
        let posted = sendLeftArrows(count: count, shouldContinue: shouldContinue)
        let settle = Double(posted) * InjectTiming.arrowPerKeyDelay + InjectTiming.arrowTrailingDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
            completion(posted)
        }
    }

    // MARK: - Right arrows

    public func sendRightArrows(count: Int, shouldContinue: () -> Bool = { true }) {
        guard count > 0 else { return }
        guard commandEventIO.canPost() else {
            DevTypeLog.inject.error(
                "[Inject] right-arrow refused — CGPreflightPostEventAccess false at post time count=\(count, privacy: .public)"
            )
            return
        }
        let source = makeTaggedEventSource()
        let posted = Self.postKeyPairs(
            count: count,
            shouldContinue: {
                commandEventIO.canPost() && shouldContinue()
            },
            postPair: { _ in
                if let aDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_RightArrow), keyDown: true),
                   let aUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_RightArrow), keyDown: false) {
                    commandEventIO.post(aDown)
                    commandEventIO.post(aUp)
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
        sendRightArrows(count: count, shouldContinue: shouldContinue)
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

    /// How many `kVK_RightArrow` presses advance the caret from a mid-text `cursorOffset`
    /// (UTF-16 offset from the start of `text`) to the end of `text`. Mirrors `leftArrowCount`
    /// so mid-text cursor undo moves forward by the exact grapheme count moved left at expansion.
    public static func rightArrowCount(text: String, cursorOffset: Int) -> Int {
        let total = text.utf16.count
        guard cursorOffset >= 0, cursorOffset < total else { return 0 }
        return leftArrowCount(text: text, utf16OffsetFromEnd: total - cursorOffset)
    }
}
