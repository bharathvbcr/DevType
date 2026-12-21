import AppKit
import Carbon
import ExpanderEngine

/// Optional hotkey macro (insertText / openURL / aiTransform — no shell/AppleScript).
struct HotkeyMacroAction: Equatable {
    enum Kind: String { case insertText, openURL, aiTransform }
    var id: UInt32
    var keyCode: UInt32
    var modifiers: UInt32
    var kind: Kind
    var argument: String
}

/// Registers global Carbon hotkeys for inline search (⌘/), AI palette, and optional text/URL macros.
final class HotkeyManager {
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var nextID: UInt32 = 1
    private var handlerInstalled = false
    private var builtInHotkeyIDs: [BuiltInHotkey: UInt32] = [:]
    private var builtInRegistrationStatus: [BuiltInHotkey: OSStatus] = [:]
    private var macroByID: [UInt32: HotkeyMacroAction] = [:]

    var onInlineSearch: (() -> Void)?
    var onAIPalette: (() -> Void)?
    var onInlineCompletion: (() -> Void)?
    var onVoiceDictation: (() -> Void)?
    var onSpeakSelection: (() -> Void)?
    var onPauseResumeSpeech: (() -> Void)?
    var onToggleExpansion: (() -> Void)?
    var onToggleMuteFrontmostApp: (() -> Void)?
    var onNewSnippetFromSelection: (() -> Void)?
    var onNewSnippetFromClipboard: (() -> Void)?
    var onEditLastExpandedSnippet: (() -> Void)?
    var onCancelActiveTask: (() -> Void)?
    var onFocusActivityHUD: (() -> Void)?
    var onVoiceDictationReleased: (() -> Void)?
    var onInsertText: ((String) -> Void)?
    var onOpenURL: ((String) -> Void)?
    var onRunAITransform: ((String) -> Void)?
    /// §4.2: `RegisterEventHotKey` failure used to be logged and dropped, so a
    /// shortcut claimed by another app silently did nothing forever. Preferences
    /// (and the app delegate) hook this to tell the user.
    /// Parameters: human-readable shortcut, OSStatus.
    var onRegistrationFailed: ((String, OSStatus) -> Void)?
    /// Device-local macros loaded from UserDefaults (`devtype.hotkeyMacros`).
    var macros: [HotkeyMacroAction] = HotkeyManager.loadMacros()

    /// §4.2: user-configurable, persisted in `devtype.hotkey.inlineSearch`.
    /// Defaults to ⌘/ for compatibility with the old hardcoded binding. `nil` means explicitly unbound.
    var inlineSearchShortcut: DevTypeShortcut? = HotkeyPreferences.inlineSearchShortcut

    /// Persisted in `devtype.hotkey.aiPalette`. Defaults to ⌘⌥A. `nil` means explicitly unbound.
    var aiPaletteShortcut: DevTypeShortcut? = HotkeyPreferences.aiPaletteShortcut

    /// Persisted in `devtype.hotkey.inlineCompletion`. Defaults to ⌥Space. `nil` means explicitly unbound.
    var inlineCompletionShortcut: DevTypeShortcut? = HotkeyPreferences.inlineCompletionShortcut

    /// Persisted in `devtype.voice.hotkey`. Defaults to ⌘⌥V. `nil` means explicitly unbound.
    var voiceShortcut: DevTypeShortcut? = HotkeyPreferences.voiceShortcut

    /// Persisted in `devtype.hotkey.speakSelection`. Defaults to ⌘⌥S. `nil` means explicitly unbound.
    var speakSelectionShortcut: DevTypeShortcut? = HotkeyPreferences.speakSelectionShortcut

    func isBuiltInRegistered(_ kind: BuiltInHotkey) -> Bool {
        builtInHotkeyIDs[kind] != nil
    }

    /// Persisted in `devtype.hotkey.pauseResumeSpeech`. Unbound (`nil`) by default.
    var pauseResumeSpeechShortcut: DevTypeShortcut? = HotkeyPreferences.pauseResumeSpeechShortcut

    /// Persisted in `devtype.hotkey.toggleExpansion`. Unbound (`nil`) by default.
    var toggleExpansionShortcut: DevTypeShortcut? = HotkeyPreferences.toggleExpansionShortcut

    /// Persisted in `devtype.hotkey.toggleMuteFrontmostApp`. Unbound (`nil`) by default.
    var toggleMuteFrontmostAppShortcut: DevTypeShortcut? = HotkeyPreferences.toggleMuteFrontmostAppShortcut

    /// Persisted in `devtype.hotkey.newSnippetFromSelection`. Unbound (`nil`) by default.
    var newSnippetFromSelectionShortcut: DevTypeShortcut? = HotkeyPreferences.newSnippetFromSelectionShortcut

    /// Persisted in `devtype.hotkey.newSnippetFromClipboard`. Unbound (`nil`) by default.
    var newSnippetFromClipboardShortcut: DevTypeShortcut? = HotkeyPreferences.newSnippetFromClipboardShortcut

    /// Persisted in `devtype.hotkey.editLastExpandedSnippet`. Unbound (`nil`) by default.
    var editLastExpandedSnippetShortcut: DevTypeShortcut? = HotkeyPreferences.editLastExpandedSnippetShortcut
    /// Persisted in `devtype.hotkey.cancelActiveTask`. Defaults to ⌃⌥⌘X. `nil` means explicitly unbound.
    var cancelActiveTaskShortcut: DevTypeShortcut? = HotkeyPreferences.cancelActiveTaskShortcut

    /// Persisted in `devtype.hotkey.focusActivityHUD`. Unbound (`nil`) by default.
    var focusActivityHUDShortcut: DevTypeShortcut? = HotkeyPreferences.focusActivityHUDShortcut

    func registerAll() {
        installHandlerIfNeeded()
        unregisterAll()
        lastMacroRegistrationFailures.removeAll()
        // The kill switch unregisters everything and registers nothing — checked here, at the
        // single choke point, so a toggle mid-session takes effect on the next registerAll()
        // and a rebind while disabled still persists without silently re-enabling.
        guard !HotkeyPreferences.shortcutsDisabled else {
            DevTypeLog.app.info("[App] hotkeys disabled by preference — nothing registered")
            return
        }
        for kind in BuiltInHotkey.allCases {
            register(kind)
        }
        for macro in macros where macro.keyCode != 0 {
            registerMacro(macro)
        }
    }

    /// Rebinds or unbinds one built-in shortcut, persists it, and re-registers.
    /// Returns `noErr` on success so Preferences can surface the failure inline
    /// as well as through `onRegistrationFailed`.
    @discardableResult
    func apply(_ shortcut: DevTypeShortcut?, to kind: BuiltInHotkey) -> OSStatus {
        HotkeyPreferences.setShortcut(shortcut, for: kind)
        switch kind {
        case .inlineSearch: inlineSearchShortcut = shortcut
        case .aiPalette: aiPaletteShortcut = shortcut
        case .inlineCompletion: inlineCompletionShortcut = shortcut
        case .voiceDictation: voiceShortcut = shortcut
        case .speakSelection: speakSelectionShortcut = shortcut
        case .pauseResumeSpeech: pauseResumeSpeechShortcut = shortcut
        case .toggleExpansion: toggleExpansionShortcut = shortcut
        case .toggleMuteFrontmostApp: toggleMuteFrontmostAppShortcut = shortcut
        case .newSnippetFromSelection: newSnippetFromSelectionShortcut = shortcut
        case .newSnippetFromClipboard: newSnippetFromClipboardShortcut = shortcut
        case .editLastExpandedSnippet: editLastExpandedSnippetShortcut = shortcut
        case .cancelActiveTask: cancelActiveTaskShortcut = shortcut
        case .focusActivityHUD: focusActivityHUDShortcut = shortcut
        }
        builtInRegistrationStatus[kind] = noErr
        registerAll()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        return builtInRegistrationStatus[kind] ?? noErr
    }

    /// Unbinds a built-in shortcut, persists the unbound state, and re-registers.
    func clear(_ kind: BuiltInHotkey) {
        _ = apply(nil, to: kind)
    }

    /// §4.3: replaces the macro list, persists it, and re-registers.
    ///
    /// Returns one entry per macro whose registration failed (human-readable
    /// shortcut + status). `onRegistrationFailed` alone was not enough: the app
    /// delegate suppresses it while Preferences is visible on the assumption that
    /// Preferences reports inline — but nothing checked macros there, so a chord
    /// owned by another app produced a table row that silently did nothing forever.
    @discardableResult
    func applyMacros(_ updated: [HotkeyMacroAction]) -> [(label: String, status: OSStatus)] {
        HotkeyPreferences.saveMacros(updated)
        macros = updated
        registerAll()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        return lastMacroRegistrationFailures
    }

    /// Failures from the most recent macro re-registration, surfaced by
    /// Preferences after `applyMacros(_:)`.
    private(set) var lastMacroRegistrationFailures: [(label: String, status: OSStatus)] = []

    static func loadMacros(defaults: UserDefaults = .standard) -> [HotkeyMacroAction] {
        PersistedFileLoader.preserveUndecodableDefaultsValue(
            store: "Hotkey macros", key: HotkeyPreferences.macrosKey, defaults: defaults
        ) { _ = try JSONDecoder().decode([CodableMacro].self, from: $0) }
        guard let data = defaults.data(forKey: HotkeyPreferences.macrosKey),
              let decoded = try? JSONDecoder().decode([CodableMacro].self, from: data) else {
            return []
        }
        return decoded.map {
            HotkeyMacroAction(
                id: 0,
                keyCode: $0.keyCode,
                modifiers: $0.modifiers,
                kind: HotkeyMacroAction.Kind(rawValue: $0.kind) ?? .insertText,
                argument: $0.argument
            )
        }
    }

    private struct CodableMacro: Codable {
        var keyCode: UInt32
        var modifiers: UInt32
        var kind: String
        var argument: String
    }

    /// The four-char signature every DevType hot key is registered under.
    private static let hotkeySignature = OSType(0x4454_5059) // DTYP

    /// Allocates an id and asks Carbon for the shortcut, retaining the returned ref on
    /// success. All four registration paths — the three built-ins and each macro —
    /// shared this verbatim and differ only in what they do with the outcome.
    private func claimHotkey(keyCode: UInt32, modifiers: UInt32) -> (id: UInt32, status: OSStatus) {
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            EventHotKeyID(signature: Self.hotkeySignature, id: id),
            GetEventDispatcherTarget(),
            0,
            &ref
        )
        if status == noErr, let ref { refs[id] = ref }
        return (id, status)
    }

    /// Registers one of the three built-in shortcuts. Returns the claimed id, or `nil`
    /// when Carbon refused — §4.2: a refusal is no longer a silent log-and-forget, so
    /// every one of these tells the user through `onRegistrationFailed`.
    private func registerBuiltIn(
        _ shortcut: DevTypeShortcut,
        named name: String
    ) -> (id: UInt32?, status: OSStatus) {
        let claim = claimHotkey(keyCode: shortcut.keyCode, modifiers: shortcut.carbonModifiers)
        let label = shortcut.displayString
        guard claim.status == noErr, refs[claim.id] != nil else {
            DevTypeLog.app.error(
                "[Hotkey] \(name, privacy: .public) registration failed shortcut=\(label, privacy: .public) status=\(claim.status, privacy: .public)"
            )
            onRegistrationFailed?(label, claim.status)
            return (nil, claim.status)
        }
        DevTypeLog.app.info("[Hotkey] \(name, privacy: .public) registered (\(label, privacy: .public))")
        return (claim.id, claim.status)
    }

    private func shortcut(for kind: BuiltInHotkey) -> DevTypeShortcut? {
        switch kind {
        case .inlineSearch: return inlineSearchShortcut
        case .aiPalette: return aiPaletteShortcut
        case .inlineCompletion: return inlineCompletionShortcut
        case .voiceDictation: return voiceShortcut
        case .speakSelection: return speakSelectionShortcut
        case .pauseResumeSpeech: return pauseResumeSpeechShortcut
        case .toggleExpansion: return toggleExpansionShortcut
        case .toggleMuteFrontmostApp: return toggleMuteFrontmostAppShortcut
        case .newSnippetFromSelection: return newSnippetFromSelectionShortcut
        case .newSnippetFromClipboard: return newSnippetFromClipboardShortcut
        case .editLastExpandedSnippet: return editLastExpandedSnippetShortcut
        case .cancelActiveTask: return cancelActiveTaskShortcut
        case .focusActivityHUD: return focusActivityHUDShortcut
        }
    }

    private func register(_ kind: BuiltInHotkey) {
        // §4.2: inline search was `kVK_ANSI_Slash` + `cmdKey`, hardcoded. Now read from
        // `HotkeyPreferences` so the Preferences recorder can rebind or unbind it.
        guard let binding = shortcut(for: kind) else {
            builtInRegistrationStatus[kind] = noErr
            DevTypeLog.app.info("[Hotkey] \(kind.logName, privacy: .public) unbound — skipping registration")
            return
        }
        if kind == .voiceDictation && binding.isModifierOnly {
            // Single-modifier voice triggers are handled by `EventTapEngine`, not Carbon.
            builtInRegistrationStatus[kind] = noErr
            DevTypeLog.app.info(
                "[Hotkey] \(kind.logName, privacy: .public) delegated to EventTap modifier trigger (\(binding.displayString, privacy: .public))"
            )
            return
        }
        let result = registerBuiltIn(binding, named: kind.logName)
        builtInRegistrationStatus[kind] = result.status
        if let id = result.id { builtInHotkeyIDs[kind] = id }
    }

    private func unregisterAll() {
        for (_, ref) in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
        builtInHotkeyIDs.removeAll()
        // §4.3: re-registering after an edit reuses fresh IDs; stale entries here
        // would keep firing removed macros.
        macroByID.removeAll()
    }

    private func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        var eventTypes = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyReleased)
            )
        ]
        // Ownership invariant: the refcon is `passUnretained`, which is safe ONLY because
        // AppDelegate owns this manager for the process lifetime (see AppDelegate) — Carbon
        // dispatch never retains it. If ownership ever moves, switch to `passRetained` plus a
        // release in `deinit` or every hotkey press becomes a use-after-free.
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // A failed handler installation means every registration "succeeds" while
        // nothing ever fires — the total-death shape §4.2 fixed for registration,
        // still open for dispatch. Fail loudly at both channels.
        let installStatus = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, event, refcon -> OSStatus in
                guard let event, let refcon else { return noErr }
                var hotKeyID = EventHotKeyID()
                GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                    HotkeyManager.fireReleased(manager)(id: hotKeyID.id)
                } else {
                    HotkeyManager.fire(manager)(id: hotKeyID.id)
                }
                return noErr
            },
            eventTypes.count,
            &eventTypes,
            refcon,
            nil
        )
        handlerInstalled = installStatus == noErr
        if installStatus != noErr {
            DevTypeLog.app.fault(
                "[Hotkey] handler installation failed status=\(installStatus, privacy: .public) — hotkeys will not fire"
            )
            onRegistrationFailed?("(all shortcuts)", installStatus)
        }
    }

    private func registerMacro(_ macro: HotkeyMacroAction) {
        let (id, status) = claimHotkey(keyCode: macro.keyCode, modifiers: macro.modifiers)
        if status == noErr, refs[id] != nil {
            var stored = macro
            stored.id = id
            macroByID[id] = stored
        } else {
            // §4.2/§4.3: macro registration failures were not even logged.
            let label = DevTypeShortcut(
                keyCode: macro.keyCode,
                carbonModifiers: macro.modifiers
            ).displayString
            DevTypeLog.app.error(
                "[Hotkey] macro registration failed shortcut=\(label, privacy: .public) status=\(status, privacy: .public)"
            )
            lastMacroRegistrationFailures.append((label, status))
            onRegistrationFailed?(label, status)
        }
    }

    private func fire(id: UInt32) {
        if let kind = builtInHotkeyIDs.first(where: { $0.value == id })?.key {
            DispatchQueue.main.async { [weak self] in
                switch kind {
                case .inlineSearch: self?.onInlineSearch?()
                case .aiPalette: self?.onAIPalette?()
                case .inlineCompletion: self?.onInlineCompletion?()
                case .voiceDictation: self?.onVoiceDictation?()
                case .speakSelection: self?.onSpeakSelection?()
                case .pauseResumeSpeech: self?.onPauseResumeSpeech?()
                case .toggleExpansion: self?.onToggleExpansion?()
                case .toggleMuteFrontmostApp: self?.onToggleMuteFrontmostApp?()
                case .newSnippetFromSelection: self?.onNewSnippetFromSelection?()
                case .newSnippetFromClipboard: self?.onNewSnippetFromClipboard?()
                case .editLastExpandedSnippet: self?.onEditLastExpandedSnippet?()
                case .cancelActiveTask: self?.onCancelActiveTask?()
                case .focusActivityHUD: self?.onFocusActivityHUD?()
                }
            }
            return
        }
        if let macro = macroByID[id] {
            DispatchQueue.main.async { [weak self] in
                guard !HotkeyPreferences.shortcutsDisabled else { return }
                switch macro.kind {
                case .insertText: self?.onInsertText?(macro.argument)
                case .openURL: self?.onOpenURL?(macro.argument)
                case .aiTransform: self?.onRunAITransform?(macro.argument)
                }
            }
        }
    }

    private func fireReleased(id: UInt32) {
        if builtInHotkeyIDs[.voiceDictation] == id {
            DispatchQueue.main.async { [weak self] in
                self?.onVoiceDictationReleased?()
            }
        }
    }
}
