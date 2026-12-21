import AppKit
import Carbon
import ExpanderEngine

// MARK: - §4.2 — a real shortcut model + recorder control
//
// `HotkeyManager` hardcoded `kVK_ANSI_Slash` + `cmdKey` with no picker and no
// defaults key. ⌘/ is Comment Line in Xcode, VS Code, JetBrains, and Sublime, so
// the app's headline shortcut was unusable for the audience it targets. This
// file adds the value type, the persistence, and the `NSView` that records a
// combination; Preferences wires them together.

/// A global shortcut: either a Carbon-registrable chord (`keyCode` + `carbonModifiers`)
/// or, for voice dictation only, a single hardware modifier key (`modifierOnly`) observed
/// through `EventTapEngine`.
struct DevTypeShortcut: Equatable, Codable {
    var keyCode: UInt32
    /// Carbon mask: `cmdKey | optionKey | controlKey | shiftKey`.
    var carbonModifiers: UInt32
    /// Non-nil only for single-modifier voice push-to-talk bindings (`Fn`, `Right ⌥`, etc.).
    var modifierOnly: VoiceModifierKey?

    init(keyCode: UInt32, carbonModifiers: UInt32, modifierOnly: VoiceModifierKey? = nil) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.modifierOnly = modifierOnly
    }

    static func modifierOnly(_ key: VoiceModifierKey) -> DevTypeShortcut {
        DevTypeShortcut(keyCode: UInt32(key.keyCode), carbonModifiers: 0, modifierOnly: key)
    }

    static let inlineSearchDefault = DevTypeShortcut(
        keyCode: UInt32(kVK_ANSI_Slash),
        carbonModifiers: UInt32(cmdKey)
    )

    /// Default AI palette: ⌘⌥A (avoids the ⌘/ Comment Line clash).
    static let aiPaletteDefault = DevTypeShortcut(
        keyCode: UInt32(kVK_ANSI_A),
        carbonModifiers: UInt32(cmdKey | optionKey)
    )

    /// Default Inline Completion: ⌥Space.
    static let inlineCompletionDefault = DevTypeShortcut(
        keyCode: UInt32(kVK_Space),
        carbonModifiers: UInt32(optionKey)
    )

    /// Default Voice Dictation: ⌘⌥V
    static let voiceDefault = DevTypeShortcut(
        keyCode: UInt32(kVK_ANSI_V),
        carbonModifiers: UInt32(cmdKey | optionKey)
    )

    /// Default Speak Selection: ⌘⌥S
    static let speakSelectionDefault = DevTypeShortcut(
        keyCode: UInt32(kVK_ANSI_S),
        carbonModifiers: UInt32(cmdKey | optionKey)
    )

    /// Default Cancel Active Task: ⌃⌥⌘X (three-modifier chord that avoids built-in and editor clashes).
    static let cancelActiveTaskDefault = DevTypeShortcut(
        keyCode: UInt32(kVK_ANSI_X),
        carbonModifiers: UInt32(controlKey | optionKey | cmdKey)
    )

    /// A Carbon shortcut with no modifier would swallow a plain key system-wide.
    var hasModifier: Bool { carbonModifiers != 0 }

    /// True when this binding is a single hardware modifier key handled by `EventTapEngine`.
    var isModifierOnly: Bool { modifierOnly != nil }

    /// Voice dictation accepts either a single modifier key or a legacy Carbon modifier chord.
    var isValidForVoice: Bool { hasModifier || isModifierOnly }

    // MARK: Conversion

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        return mask
    }

    /// `⌃⌥⇧⌘` in the canonical macOS order.
    var modifierSymbols: String {
        modifierKeyCaps.joined()
    }

    /// Individual keycaps in the same order macOS presents shortcut modifiers.
    /// This is the canonical presentation used by Home, Preferences, menus, and
    /// the shortcut reference instead of each surface hardcoding old defaults.
    var keyCaps: [String] {
        if let modifierOnly { return [modifierOnly.displayName] }
        return modifierKeyCaps + [Self.keyName(for: keyCode)]
    }

    private var modifierKeyCaps: [String] {
        var out: [String] = []
        if carbonModifiers & UInt32(controlKey) != 0 { out.append("⌃") }
        if carbonModifiers & UInt32(optionKey) != 0 { out.append("⌥") }
        if carbonModifiers & UInt32(shiftKey) != 0 { out.append("⇧") }
        if carbonModifiers & UInt32(cmdKey) != 0 { out.append("⌘") }
        return out
    }

    /// Human-readable form, e.g. `⌘/`, `⌥Space`, or `Right ⌥`.
    var displayString: String {
        if let modifierOnly { return modifierOnly.displayName }
        return modifierSymbols + Self.keyName(for: keyCode)
    }

    /// Layout-independent name for a virtual key code.
    ///
    /// Deliberately keyed on the **virtual key code**, not on
    /// `charactersIgnoringModifiers`: the inline-search jump handler used to
    /// parse characters and broke on layouts where digits need a modifier
    /// (§4.7). Same lesson applies here.
    static func keyName(for keyCode: UInt32) -> String {
        if let named = namedKeys[Int(keyCode)] { return named }
        return String(format: "Key %d", Int(keyCode))
    }

    private static let namedKeys: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
        kVK_ANSI_Slash: "/", kVK_ANSI_Grave: "`",
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "esc",
        kVK_LeftArrow: "←", kVK_RightArrow: "→",
        kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
        kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12"
    ]

    /// True for the default ⌘/ so Preferences can warn about the editor clash.
    var isDefaultInlineSearch: Bool { self == Self.inlineSearchDefault }

    var isDefaultAIPalette: Bool { self == Self.aiPaletteDefault }

    /// Menu equivalents only exist for a single character. A disabled shortcut advertises
    /// nothing, because a menu hint for a chord that will not fire is a lie.
    var menuKeyEquivalent: String {
        guard !HotkeyPreferences.shortcutsDisabled else { return "" }
        guard !isModifierOnly else { return "" }
        let name = Self.keyName(for: keyCode)
        return name.count == 1 ? name.lowercased() : ""
    }

    /// Carbon modifier mask translated to the four flags AppKit menus understand.
    var menuModifierFlags: NSEvent.ModifierFlags {
        guard !isModifierOnly else { return [] }
        var flags: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if carbonModifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if carbonModifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if carbonModifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        return flags
    }
}

/// The built-in Carbon shortcuts DevType registers for itself. Macros stay off this list:
/// they are a user-authored table, not a built-in binding.
enum BuiltInHotkey: CaseIterable {
    case inlineSearch
    case aiPalette
    case inlineCompletion
    case voiceDictation
    case speakSelection
    case pauseResumeSpeech
    case toggleExpansion
    case toggleMuteFrontmostApp
    case newSnippetFromSelection
    case newSnippetFromClipboard
    case editLastExpandedSnippet
    case cancelActiveTask
    case focusActivityHUD

    var logName: String {
        switch self {
        case .inlineSearch: return "inline search"
        case .aiPalette: return "AI palette"
        case .inlineCompletion: return "Inline completion"
        case .voiceDictation: return "Voice dictation"
        case .speakSelection: return "Speak selection"
        case .pauseResumeSpeech: return "Pause or resume speech"
        case .toggleExpansion: return "Toggle expansion"
        case .toggleMuteFrontmostApp: return "Mute or unmute frontmost app"
        case .newSnippetFromSelection: return "New snippet from selection"
        case .newSnippetFromClipboard: return "New snippet from clipboard"
        case .editLastExpandedSnippet: return "Edit last expanded snippet"
        case .cancelActiveTask: return "Cancel active task"
        case .focusActivityHUD: return "Focus Activity HUD"
        }
    }

    var defaultsKey: String {
        switch self {
        case .inlineSearch: return HotkeyPreferences.inlineSearchKey
        case .aiPalette: return HotkeyPreferences.aiPaletteKey
        case .inlineCompletion: return HotkeyPreferences.inlineCompletionKey
        case .voiceDictation: return HotkeyPreferences.voiceKey
        case .speakSelection: return HotkeyPreferences.speakSelectionKey
        case .pauseResumeSpeech: return HotkeyPreferences.pauseResumeSpeechKey
        case .toggleExpansion: return HotkeyPreferences.toggleExpansionKey
        case .toggleMuteFrontmostApp: return HotkeyPreferences.toggleMuteFrontmostAppKey
        case .newSnippetFromSelection: return HotkeyPreferences.newSnippetFromSelectionKey
        case .newSnippetFromClipboard: return HotkeyPreferences.newSnippetFromClipboardKey
        case .editLastExpandedSnippet: return HotkeyPreferences.editLastExpandedSnippetKey
        case .cancelActiveTask: return HotkeyPreferences.cancelActiveTaskKey
        case .focusActivityHUD: return HotkeyPreferences.focusActivityHUDKey
        }
    }

    var fallback: DevTypeShortcut? {
        switch self {
        case .inlineSearch: return .inlineSearchDefault
        case .aiPalette: return .aiPaletteDefault
        case .inlineCompletion: return .inlineCompletionDefault
        case .voiceDictation: return .voiceDefault
        case .speakSelection: return .speakSelectionDefault
        case .pauseResumeSpeech: return nil
        case .toggleExpansion: return nil
        case .toggleMuteFrontmostApp: return nil
        case .newSnippetFromSelection: return nil
        case .newSnippetFromClipboard: return nil
        case .editLastExpandedSnippet: return nil
        case .cancelActiveTask: return .cancelActiveTaskDefault
        case .focusActivityHUD: return nil
        }
    }
}

// MARK: - Persistence

/// §4.2 / §4.3: everything hotkey-shaped that used to have no UI and no
/// defaults key of its own.
enum HotkeyPreferences {
    static let inlineSearchKey = "devtype.hotkey.inlineSearch"
    static let aiPaletteKey = "devtype.hotkey.aiPalette"
    static let inlineCompletionKey = "devtype.hotkey.inlineCompletion"
    static let voiceKey = "devtype.voice.hotkey"
    static let speakSelectionKey = "devtype.hotkey.speakSelection"
    static let pauseResumeSpeechKey = "devtype.hotkey.pauseResumeSpeech"
    static let toggleExpansionKey = "devtype.hotkey.toggleExpansion"
    static let toggleMuteFrontmostAppKey = "devtype.hotkey.toggleMuteFrontmostApp"
    static let newSnippetFromSelectionKey = "devtype.hotkey.newSnippetFromSelection"
    static let newSnippetFromClipboardKey = "devtype.hotkey.newSnippetFromClipboard"
    static let editLastExpandedSnippetKey = "devtype.hotkey.editLastExpandedSnippet"
    static let cancelActiveTaskKey = "devtype.hotkey.cancelActiveTask"
    static let focusActivityHUDKey = "devtype.hotkey.focusActivityHUD"
    static let macrosKey = "devtype.hotkeyMacros"
    static let shortcutsDisabledKey = "devtype.hotkeys.disabled"

    /// Global kill switch for every Carbon hotkey DevType registers — inline search, the AI
    /// palette, and user macros. For people whose other tools fight over the same chords.
    /// Text expansion is untouched: triggers come through the event tap, not hotkeys, and the
    /// menu items still open the same panels by click.
    static var shortcutsDisabled: Bool {
        get { UserDefaults.standard.bool(forKey: shortcutsDisabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: shortcutsDisabledKey) }
    }

    /// Explicit unbound sentinel stored as JSON `Data` under a built-in shortcut's defaults key,
    /// distinct from an absent key (which still resolves to `kind.fallback` for new installs).
    private struct StoredShortcutRecord: Codable {
        var unbound: Bool
    }

    /// A stored shortcut that is present but unreadable falls back to the default; the fallback
    /// is logged so a shortcut that "reset itself" is explainable. Absent is the normal case,
    /// while an explicit unbound record resolves to `nil`.
    private static func storedShortcut(
        forKey key: String,
        fallback: DevTypeShortcut?,
        allowModifierOnly: Bool = false
    ) -> DevTypeShortcut? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return fallback }
        if let record = try? JSONDecoder().decode(StoredShortcutRecord.self, from: data),
           record.unbound {
            return nil
        }
        do {
            let decoded = try JSONDecoder().decode(DevTypeShortcut.self, from: data)
            let isValid = allowModifierOnly
                ? decoded.isValidForVoice
                : (decoded.hasModifier && !decoded.isModifierOnly)
            if isValid { return decoded }
            DevTypeLog.app.error(
                "[Hotkey] stored shortcut \(key, privacy: .public) has no modifier; \(fallback == nil ? "no default, leaving it unbound" : "using default", privacy: .public)"
            )
        } catch {
            DevTypeLog.app.error(
                "[Hotkey] stored shortcut \(key, privacy: .public) unreadable \(DevTypeLog.errorMetadata(error), privacy: .public); \(fallback == nil ? "no default, leaving it unbound" : "using default", privacy: .public)"
            )
        }
        if fallback == nil {
            // A hotkey with no default (Pause/Resume Speech) has nothing to fall back to: an
            // unusable stored binding would otherwise vanish without a trace.
            invalidStoredShortcutWithoutDefault(key)
        }
        return fallback
    }

    /// Called when a stored binding for a hotkey that has no default cannot be used. Fails loudly
    /// in debug builds; release builds log (above) and treat the hotkey as unbound. Tests replace it.
    static var invalidStoredShortcutWithoutDefault: (String) -> Void = { key in
        assertionFailure("Stored shortcut \(key) is unusable and the hotkey has no default to fall back to")
    }

    static func shortcut(for kind: BuiltInHotkey) -> DevTypeShortcut? {
        storedShortcut(
            forKey: kind.defaultsKey,
            fallback: kind.fallback,
            allowModifierOnly: kind == .voiceDictation
        )
    }

    static func setShortcut(_ shortcut: DevTypeShortcut?, for kind: BuiltInHotkey) {
        if let shortcut {
            guard let data = try? JSONEncoder().encode(shortcut) else { return }
            UserDefaults.standard.set(data, forKey: kind.defaultsKey)
        } else {
            guard let data = try? JSONEncoder().encode(StoredShortcutRecord(unbound: true)) else { return }
            UserDefaults.standard.set(data, forKey: kind.defaultsKey)
        }
    }

    static func reset(_ kind: BuiltInHotkey) {
        UserDefaults.standard.removeObject(forKey: kind.defaultsKey)
    }

    static var inlineSearchShortcut: DevTypeShortcut? {
        get { shortcut(for: .inlineSearch) }
        set { setShortcut(newValue, for: .inlineSearch) }
    }

    static func resetInlineSearchShortcut() { reset(.inlineSearch) }

    static var aiPaletteShortcut: DevTypeShortcut? {
        get { shortcut(for: .aiPalette) }
        set { setShortcut(newValue, for: .aiPalette) }
    }

    static func resetAIPaletteShortcut() { reset(.aiPalette) }

    static var inlineCompletionShortcut: DevTypeShortcut? {
        get { shortcut(for: .inlineCompletion) }
        set { setShortcut(newValue, for: .inlineCompletion) }
    }

    static func resetInlineCompletionShortcut() { reset(.inlineCompletion) }

    static var voiceShortcut: DevTypeShortcut? {
        get { shortcut(for: .voiceDictation) }
        set { setShortcut(newValue, for: .voiceDictation) }
    }

    static func resetVoiceShortcut() { reset(.voiceDictation) }

    static var speakSelectionShortcut: DevTypeShortcut? {
        get { shortcut(for: .speakSelection) }
        set { setShortcut(newValue, for: .speakSelection) }
    }

    static func resetSpeakSelectionShortcut() { reset(.speakSelection) }

    /// Optional global shortcut to pause or resume active speech playback. Ships unbound (`nil`)
    /// so upgrades never introduce Carbon hotkey collisions.
    static var pauseResumeSpeechShortcut: DevTypeShortcut? {
        get { shortcut(for: .pauseResumeSpeech) }
        set { setShortcut(newValue, for: .pauseResumeSpeech) }
    }

    static func resetPauseResumeSpeechShortcut() { reset(.pauseResumeSpeech) }

    /// Optional global shortcut to pause or resume text expansion. Ships unbound (`nil`)
    /// so upgrades never introduce Carbon hotkey collisions.
    static var toggleExpansionShortcut: DevTypeShortcut? {
        get { shortcut(for: .toggleExpansion) }
        set { setShortcut(newValue, for: .toggleExpansion) }
    }

    static func resetToggleExpansionShortcut() { reset(.toggleExpansion) }

    /// Optional global shortcut to mute or unmute the active external app. Ships unbound (`nil`)
    /// so upgrades never introduce Carbon hotkey collisions.
    static var toggleMuteFrontmostAppShortcut: DevTypeShortcut? {
        get { shortcut(for: .toggleMuteFrontmostApp) }
        set { setShortcut(newValue, for: .toggleMuteFrontmostApp) }
    }

    static func resetToggleMuteFrontmostAppShortcut() { reset(.toggleMuteFrontmostApp) }

    /// Optional global shortcut to create a snippet from the current selection. Ships unbound
    /// (`nil`) so upgrades never introduce Carbon hotkey collisions.
    static var newSnippetFromSelectionShortcut: DevTypeShortcut? {
        get { shortcut(for: .newSnippetFromSelection) }
        set { setShortcut(newValue, for: .newSnippetFromSelection) }
    }

    static func resetNewSnippetFromSelectionShortcut() { reset(.newSnippetFromSelection) }

    /// Optional global shortcut to create a snippet from the clipboard text. Ships unbound
    /// (`nil`) so upgrades never introduce Carbon hotkey collisions.
    static var newSnippetFromClipboardShortcut: DevTypeShortcut? {
        get { shortcut(for: .newSnippetFromClipboard) }
        set { setShortcut(newValue, for: .newSnippetFromClipboard) }
    }

    static func resetNewSnippetFromClipboardShortcut() { reset(.newSnippetFromClipboard) }

    /// Optional global shortcut to edit the most recently expanded snippet. Ships unbound
    /// (`nil`) so upgrades never introduce Carbon hotkey collisions.
    static var editLastExpandedSnippetShortcut: DevTypeShortcut? {
        get { shortcut(for: .editLastExpandedSnippet) }
        set { setShortcut(newValue, for: .editLastExpandedSnippet) }
    }

    static func resetEditLastExpandedSnippetShortcut() { reset(.editLastExpandedSnippet) }
    /// Global shortcut to cancel the topmost active task in `ActivityStatusHUDPanel`
    /// even when `EventTapEngine` is paused. Defaults to ⌃⌥⌘X; `nil` means explicitly unbound.
    static var cancelActiveTaskShortcut: DevTypeShortcut? {
        get { shortcut(for: .cancelActiveTask) }
        set { setShortcut(newValue, for: .cancelActiveTask) }
    }

    static func resetCancelActiveTaskShortcut() { reset(.cancelActiveTask) }

    /// Optional global shortcut to give `ActivityStatusHUDPanel` opt-in keyboard focus without
    /// activating DevType. Ships unbound (`nil`) so upgrades never introduce Carbon hotkey collisions.
    static var focusActivityHUDShortcut: DevTypeShortcut? {
        get { shortcut(for: .focusActivityHUD) }
        set { setShortcut(newValue, for: .focusActivityHUD) }
    }

    static func resetFocusActivityHUDShortcut() { reset(.focusActivityHUD) }

    /// §4.3: the macro list was readable only by hand-crafting JSON into
    /// `devtype.hotkeyMacros`. Writing goes through here so the Preferences UI
    /// and `HotkeyManager.loadMacros()` agree on the wire format.
    static func saveMacros(_ macros: [HotkeyMacroAction], defaults: UserDefaults = .standard) {
        // Never replace a value this build cannot read without keeping its bytes first.
        _ = HotkeyManager.loadMacros(defaults: defaults)
        let encodable = macros.map {
            StoredMacro(
                keyCode: $0.keyCode,
                modifiers: $0.modifiers,
                kind: $0.kind.rawValue,
                argument: $0.argument
            )
        }
        guard let data = try? JSONEncoder().encode(encodable) else { return }
        defaults.set(data, forKey: macrosKey)
    }

    /// Mirrors `HotkeyManager.CodableMacro` (which is private to that type).
    struct StoredMacro: Codable {
        var keyCode: UInt32
        var modifiers: UInt32
        var kind: String
        var argument: String
    }
}

/// Persists one built-in shortcut (or explicit unbound `nil`) and re-registers it when a
/// manager exists.
///
/// `failureLoc` is how Preferences tells the user Carbon refused the chord.
enum HotkeyBindingApply {
    /// Stands in for `manager.apply` (the `registerAll` path) on the non-nil manager branch.
    /// Nil in production. A test sets it to count that branch without Carbon registration;
    /// the defaults-only branch never calls it.
    static var commitApplyHook: ((DevTypeShortcut?, BuiltInHotkey) -> OSStatus)?

    /// `failureLoc` is the caller's choice to surface a Carbon refusal inline in Preferences.
    static func commit(
        _ shortcut: DevTypeShortcut?,
        kind: BuiltInHotkey,
        manager: HotkeyManager?,
        failureLoc: LocalizationManager? = nil,
        failureWindow: NSWindow? = nil,
        reload: () -> Void
    ) {
        guard let manager else {
            HotkeyPreferences.setShortcut(shortcut, for: kind)
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
            reload()
            return
        }
        // Hook replaces apply. Calling both would reach InstallEventHandler / RegisterEventHotKey.
        let status = commitApplyHook?(shortcut, kind) ?? manager.apply(shortcut, to: kind)
        if status != noErr, let failureLoc {
            let display = shortcut?.displayString ?? failureLoc.s("shortcut.none")
            DevTypeAlert.warn(
                title: failureLoc.s("prefs.hotkeys.failed.title"),
                message: failureLoc.s("prefs.hotkeys.failed.message", display, Int(status)),
                window: failureWindow
            )
        }
        reload()
    }

    /// Positional form of `commit` for the two palette preference panes. The labels on
    /// `commit` are what let Voice omit the failure presenter; spelling those labels at
    /// both palette call sites was itself a clone.
    static func apply(
        _ shortcut: DevTypeShortcut?,
        _ kind: BuiltInHotkey,
        _ manager: HotkeyManager?,
        _ loc: LocalizationManager,
        _ window: NSWindow?,
        _ reload: () -> Void
    ) {
        commit(shortcut, kind: kind, manager: manager, failureLoc: loc, failureWindow: window, reload: reload)
    }
}

// MARK: - Recorder control

/// A small `NSView` that captures one key-down plus modifier flags.
///
/// Click (or press Space/Return when focused) to arm, then press the
/// combination. `esc` cancels. A key without any modifier is rejected — a bare
/// global hotkey would swallow that key in every app.
final class ShortcutRecorderView: NSView, ThemeReactive {
    /// Fires with the newly recorded shortcut, or `nil` when cleared.
    var onChange: ((DevTypeShortcut?) -> Void)?

    /// When `true` (voice dictation only), a single modifier press-and-release (`Fn`, `Right ⌥`,
    /// `Left ⌥`, `Right ⌘`, `Control`) is accepted in addition to Carbon chords.
    let allowsModifierOnly: Bool

    private let recorderAccessibilityLabel: String
    /// The pill itself; the validation caption, when shown, sits below it.
    private var pillHeight: CGFloat { lastSnapshot.controlHeight }

    private(set) var shortcut: DevTypeShortcut? {
        didSet { needsDisplay = true; refreshAccessibility() }
    }

    private(set) var isRecording = false {
        didSet {
            if !isRecording { pendingModifierKey = nil }
            needsDisplay = true
            refreshAccessibility()
        }
    }

    private(set) var validationMessage: String? {
        didSet { updateValidationCaption() }
    }

    let errorCaptionLabel: NSTextField = {
        let label = DevTypeTheme.makeLabel(
            "",
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.statusOrange,
            wrapping: true
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isHidden = true
        label.dtSetAccessibilityElement(true)
        label.setAccessibilityRole(.staticText)
        return label
    }()

    private var collapsedHeightConstraint: NSLayoutConstraint?
    private var errorBottomConstraint: NSLayoutConstraint?

    private var pendingModifierKey: VoiceModifierKey?
    private var errorTopConstraint: NSLayoutConstraint?
    private var minWidthConstraint: NSLayoutConstraint?
    private var lastSnapshot: ThemeSnapshot
    private var lastAccessibilityValue: String?

    /// Internal test seam invoked whenever `refreshAccessibility()` posts `.valueChanged`.
    var valueChangedObserverForTesting: ((String) -> Void)?

    private let loc = LocalizationManager.shared

    init(
        shortcut: DevTypeShortcut?,
        accessibilityLabel: String,
        allowsModifierOnly: Bool = false
    ) {
        self.shortcut = shortcut
        self.recorderAccessibilityLabel = accessibilityLabel
        self.allowsModifierOnly = allowsModifierOnly
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .none
        layer?.cornerRadius = DevTypeTheme.Radius.control

        addSubview(errorCaptionLabel)
        let collapsed = heightAnchor.constraint(equalToConstant: pillHeight)
        collapsed.isActive = true
        collapsedHeightConstraint = collapsed

        let errorBottom = errorCaptionLabel.bottomAnchor.constraint(equalTo: bottomAnchor)
        errorBottom.isActive = false
        errorBottomConstraint = errorBottom

        let minWidth = widthAnchor.constraint(greaterThanOrEqualToConstant: lastSnapshot.scaled(150))
        let errorTop = errorCaptionLabel.topAnchor.constraint(equalTo: topAnchor, constant: pillHeight + 4)
        minWidthConstraint = minWidth
        errorTopConstraint = errorTop
        NSLayoutConstraint.activate([
            minWidth,
            errorTop,
            errorCaptionLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            errorCaptionLabel.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
        refreshAccessibility()
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        minWidthConstraint?.constant = snapshot.scaled(150)
        collapsedHeightConstraint?.constant = pillHeight
        errorTopConstraint?.constant = pillHeight + 4
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: lastSnapshot.scaled(150), height: lastSnapshot.controlHeight)
    }

    func setShortcut(_ newValue: DevTypeShortcut?) {
        validationMessage = nil
        shortcut = newValue
    }

    // MARK: Focus

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // A click-to-record field: like FocusRingTextField, its ring shows for click and
        // VoiceOver focus too, not only when Full Keyboard Access is on.
        dtAttachFocusRing(requiresFullKeyboardAccess: false)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            isRecording = false
            validationMessage = nil
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        beginRecording()
    }

    private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        DevTypeAccessibility.announce(loc.s("shortcut.recording"))
    }

    // MARK: Capture

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // While armed the control owns every combination, including ones the
        // menu would otherwise claim (⌘Q, ⌘W…). That is the whole point of a
        // recorder — otherwise you could never bind them.
        guard isRecording, window?.firstResponder === self else { return false }
        return capture(event)
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            // Space, Return, or keypad Enter arms the recorder for keyboard-only users.
            if KeyboardNavigation.isSpaceKey(event) || KeyboardNavigation.isConfirmKey(event) {
                beginRecording()
                return
            }
            super.keyDown(with: event)
            return
        }
        if !capture(event) { super.keyDown(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard allowsModifierOnly, isRecording, window?.firstResponder === self else {
            super.flagsChanged(with: event)
            return
        }
        let code = Int(event.keyCode)
        let relevantFlags = event.modifierFlags.intersection([
            .command, .option, .control, .shift, .function
        ])
        guard let modifierKey = VoiceModifierKey(keyCode: code) else {
            // Another modifier (e.g. Shift or Left Command) was touched; cancel any pending single modifier.
            if pendingModifierKey != nil {
                pendingModifierKey = nil
                needsDisplay = true
            }
            return
        }
        let expectedFlag = Self.eventModifierFlag(for: modifierKey)
        if relevantFlags.contains(expectedFlag) {
            if relevantFlags == expectedFlag {
                pendingModifierKey = modifierKey
            } else {
                pendingModifierKey = nil
            }
            needsDisplay = true
        } else if pendingModifierKey == modifierKey {
            pendingModifierKey = nil
            let recorded = DevTypeShortcut.modifierOnly(modifierKey)
            shortcut = recorded
            validationMessage = nil
            isRecording = false
            onChange?(recorded)
            DevTypeAccessibility.announce(loc.s("shortcut.saved", recorded.displayString))
        }
    }

    private static func eventModifierFlag(for key: VoiceModifierKey) -> NSEvent.ModifierFlags {
        switch key {
        case .fn: return .function
        case .rightOption, .leftOption: return .option
        case .rightCommand: return .command
        case .control, .rightControl: return .control
        }
    }

    private func capture(_ event: NSEvent) -> Bool {
        pendingModifierKey = nil
        let code = Int(event.keyCode)
        if code == kVK_Escape {
            validationMessage = nil
            isRecording = false
            DevTypeAccessibility.announce(loc.s("shortcut.cancelled"))
            return true
        }
        if code == kVK_Delete || code == kVK_ForwardDelete,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            shortcut = nil
            validationMessage = nil
            isRecording = false
            onChange?(nil)
            DevTypeAccessibility.announce(loc.s("shortcut.cleared"))
            return true
        }
        let carbon = DevTypeShortcut.carbonModifiers(from: event.modifierFlags)
        guard carbon != 0 else {
            // Reject a bare key and stay armed so the user can add a modifier.
            NSSound.beep()
            let message = loc.s("shortcut.needsModifier")
            validationMessage = message
            DevTypeAccessibility.announce(message)
            return true
        }
        let recorded = DevTypeShortcut(keyCode: UInt32(event.keyCode), carbonModifiers: carbon)
        shortcut = recorded
        validationMessage = nil
        isRecording = false
        onChange?(recorded)
        DevTypeAccessibility.announce(loc.s("shortcut.saved", recorded.displayString))
        return true
    }

    private func updateValidationCaption() {
        if let validationMessage, !validationMessage.isEmpty {
            errorCaptionLabel.stringValue = validationMessage
            errorCaptionLabel.isHidden = false
            collapsedHeightConstraint?.isActive = false
            errorBottomConstraint?.isActive = true
        } else {
            errorCaptionLabel.stringValue = ""
            errorCaptionLabel.isHidden = true
            errorBottomConstraint?.isActive = false
            collapsedHeightConstraint?.isActive = true
        }
        invalidateIntrinsicContentSize()
        needsDisplay = true
        refreshAccessibility()
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let highContrast = lastSnapshot.increaseContrast
        let borderWidth: CGFloat = (isRecording || validationMessage != nil)
            ? (highContrast ? 2.5 : 2)
            : lastSnapshot.borderWidth
        let inset = borderWidth / 2
        let pillBounds = NSRect(
            x: 0,
            y: max(0, bounds.height - pillHeight),
            width: bounds.width,
            height: min(pillHeight, bounds.height)
        )
        let rect = pillBounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        DevTypeTheme.contrastOverlay(highContrast ? 0.12 : 0.07).setFill()
        path.fill()
        let borderColor: NSColor
        if validationMessage != nil {
            borderColor = DevTypeTheme.statusOrange
        } else if isRecording {
            borderColor = DevTypeTheme.accent
        } else {
            borderColor = DevTypeTheme.contrastOverlay(highContrast ? 0.48 : 0.22)
        }
        borderColor.setStroke()
        path.lineWidth = borderWidth
        if isRecording && lastSnapshot.differentiateWithoutColor {
            let pattern: [CGFloat] = [4, 2]
            path.setLineDash(pattern, count: pattern.count, phase: 0)
        }
        path.stroke()

        DevTypeTheme.drawFocusRing(for: self, in: pillBounds, cornerRadius: 6)

        let text: String
        let color: NSColor
        if isRecording {
            let recordingText = pendingModifierKey?.displayName ?? loc.s("shortcut.recording")
            text = lastSnapshot.differentiateWithoutColor ? "● \(recordingText)" : recordingText
            color = DevTypeTheme.accentBright
        } else if let shortcut {
            text = shortcut.displayString
            color = DevTypeTheme.textPrimary
        } else {
            text = loc.s("shortcut.record")
            color = DevTypeTheme.textTertiary
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: lastSnapshot.font(for: .footnote, weight: .medium),
            .foregroundColor: color
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(
            at: NSPoint(
                x: pillBounds.minX + (pillBounds.width - size.width) / 2,
                y: pillBounds.minY + (pillBounds.height - size.height) / 2
            ),
            withAttributes: attributes
        )
    }

    // MARK: §5.1 accessibility

    override func accessibilityPerformPress() -> Bool {
        window?.makeFirstResponder(self)
        beginRecording()
        return true
    }

    private func refreshAccessibility() {
        dtSetAccessibilityElement(true)
        setAccessibilityRole(NSAccessibility.Role.button)
        setAccessibilityLabel(recorderAccessibilityLabel)
        let newValue = isRecording
            ? loc.s("shortcut.recording")
            : (shortcut?.displayString ?? loc.s("shortcut.none"))
        let valueChanged = lastAccessibilityValue != nil && lastAccessibilityValue != newValue
        lastAccessibilityValue = newValue
        setAccessibilityValue(newValue)
        if let validationMessage, !validationMessage.isEmpty {
            setAccessibilityHelp("\(validationMessage) \(loc.s("shortcut.help"))")
        } else {
            setAccessibilityHelp(loc.s("shortcut.help"))
        }
        if valueChanged, window != nil {
            valueChangedObserverForTesting?(newValue)
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
}
