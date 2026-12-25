import AppKit
import Carbon.HIToolbox
import ExpanderEngine

// MARK: - Shared Keyboard & VoiceOver Ergonomics

/// Shared window-level keyboard navigation helpers for manager windows.
enum KeyboardNavigation {
    /// Chord-forming modifier flags. Unlike `.deviceIndependentFlagsMask`, this excludes
    /// Caps Lock, `.numericPad`, and `.function`, so shortcuts and unmodified action keys
    /// keep working when Caps Lock is active or when using Forward Delete / Numpad Enter / arrows.
    static let chordModifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    /// Returns only the chord-forming modifiers present on `event`.
    static func chordModifiers(of event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection(chordModifierMask)
    }

    /// Returns `true` when `event` has no chord-forming modifiers (Caps Lock, `.numericPad`,
    /// and `.function` are ignored).
    static func hasNoChordModifiers(_ event: NSEvent) -> Bool {
        chordModifiers(of: event).isEmpty
    }

    /// Returns `true` when `event` matches exact chord-forming `modifiers` and `character`
    /// (with `keyCode` fallback when `charactersIgnoringModifiers` is unavailable).
    static func matchesKey(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags,
        character: String,
        keyCode: Int
    ) -> Bool {
        // Only the chord-forming modifiers count: `.deviceIndependentFlagsMask` also carries
        // Caps Lock (and the numeric-pad / function bits), so shortcuts with Caps Lock on would
        // otherwise stop matching.
        guard chordModifiers(of: event) == modifiers else { return false }
        if let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty {
            return chars == character.lowercased()
        }
        return Int(event.keyCode) == keyCode
    }

    /// Returns `true` when `event` is a pure Command-modified keystroke matching `character`
    /// (with `keyCode` fallback when `charactersIgnoringModifiers` is unavailable).
    static func matchesCommandKey(_ event: NSEvent, character: String, keyCode: Int) -> Bool {
        matchesKey(event, modifiers: .command, character: character, keyCode: keyCode)
    }

    /// Returns `true` when `event` matches exact chord-forming `modifiers` and `keyCode`
    /// (ignoring Caps Lock, `.numericPad`, and `.function`, which arrow keys carry).
    static func matchesKeyCode(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags,
        keyCode: Int
    ) -> Bool {
        guard chordModifiers(of: event) == modifiers else { return false }
        return Int(event.keyCode) == keyCode
    }

    /// Returns `true` when `event` has no chord modifiers and matches one of `keyCodes`.
    static func matchesUnmodifiedKey(_ event: NSEvent, keyCodes: [Int]) -> Bool {
        guard hasNoChordModifiers(event) else { return false }
        return keyCodes.contains(Int(event.keyCode))
    }

    /// Focuses `searchField` in its window and selects its current text so typing replaces it.
    @discardableResult
    static func focusSearchField(_ searchField: NSSearchField) -> Bool {
        guard let window = searchField.window else { return false }
        guard window.makeFirstResponder(searchField) else { return false }
        searchField.selectText(nil)
        return true
    }

    /// Handles `Command-F` by focusing and selecting `searchField`.
    static func handleSearchShortcut(_ event: NSEvent, searchField: NSSearchField) -> Bool {
        guard matchesCommandKey(event, character: "f", keyCode: kVK_ANSI_F) else {
            return false
        }
        _ = focusSearchField(searchField)
        return true
    }

    /// Returns `true` when `event` matches `Command-A`.
    static func isSelectAllShortcut(_ event: NSEvent) -> Bool {
        matchesCommandKey(event, character: "a", keyCode: kVK_ANSI_A)
    }

    /// Returns `true` when `event` matches `Command-D`.
    static func isDuplicateShortcut(_ event: NSEvent) -> Bool {
        matchesCommandKey(event, character: "d", keyCode: kVK_ANSI_D)
    }

    /// Returns `true` when `event` matches `Command-N`.
    static func isNewItemShortcut(_ event: NSEvent) -> Bool {
        matchesCommandKey(event, character: "n", keyCode: kVK_ANSI_N)
    }

    /// Returns `true` when `event` matches `Shift-Command-N` (Add Subgroup).
    static func isAddSubgroupShortcut(_ event: NSEvent) -> Bool {
        matchesKey(event, modifiers: [.shift, .command], character: "n", keyCode: kVK_ANSI_N)
    }

    /// Returns `true` when `event` matches `Control-Command-M` (Move to Group).
    static func isMoveToGroupShortcut(_ event: NSEvent) -> Bool {
        matchesKey(event, modifiers: [.control, .command], character: "m", keyCode: kVK_ANSI_M)
    }

    /// Returns `true` when `event` matches `Option-Command-Up Arrow` (Move Up).
    static func isMoveUpShortcut(_ event: NSEvent) -> Bool {
        matchesKeyCode(event, modifiers: [.option, .command], keyCode: kVK_UpArrow)
    }

    /// Returns `true` when `event` matches `Option-Command-Down Arrow` (Move Down).
    static func isMoveDownShortcut(_ event: NSEvent) -> Bool {
        matchesKeyCode(event, modifiers: [.option, .command], keyCode: kVK_DownArrow)
    }

    /// Returns `true` when `event` matches `Command-C`.
    static func isCopyShortcut(_ event: NSEvent) -> Bool {
        matchesCommandKey(event, character: "c", keyCode: kVK_ANSI_C)
    }

    /// Returns `true` when `event` is unmodified Delete or Forward Delete.
    static func isDeleteKey(_ event: NSEvent) -> Bool {
        matchesUnmodifiedKey(event, keyCodes: [kVK_Delete, kVK_ForwardDelete])
    }

    /// Returns `true` when `event` is unmodified Return or Numpad Enter.
    static func isConfirmKey(_ event: NSEvent) -> Bool {
        matchesUnmodifiedKey(event, keyCodes: [kVK_Return, kVK_ANSI_KeypadEnter])
    }

    /// Returns `true` when `event` is unmodified Space.
    static func isSpaceKey(_ event: NSEvent) -> Bool {
        matchesUnmodifiedKey(event, keyCodes: [kVK_Space])
    }

    /// Returns `true` when `event` is unmodified Escape.
    static func isEscapeKey(_ event: NSEvent) -> Bool {
        matchesUnmodifiedKey(event, keyCodes: [kVK_Escape])
    }
}

/// Shared `NSSearchFieldDelegate` that hands off keyboard focus between an `NSSearchField`
/// and its results `NSTableView`:
/// - Down Arrow / Return flushes any pending debounced filter, selects row 0 when no row is
///   selected and results exist, and moves focus into the table.
/// - Escape clears a non-empty query (invoking `onClearSearch`) or returns focus to the table
///   when the query is already empty.
final class SearchFieldTableHandoffDelegate: NSObject, NSSearchFieldDelegate {
    private weak var searchField: NSSearchField?
    private weak var tableView: NSTableView?
    private let onFlushPendingFilter: (() -> Void)?
    private let onClearSearch: (() -> Void)?
    private let onEmptyEscape: (() -> Void)?

    init(
        searchField: NSSearchField,
        tableView: NSTableView,
        onFlushPendingFilter: (() -> Void)? = nil,
        onClearSearch: (() -> Void)? = nil,
        onEmptyEscape: (() -> Void)? = nil
    ) {
        self.searchField = searchField
        self.tableView = tableView
        self.onFlushPendingFilter = onFlushPendingFilter
        self.onClearSearch = onClearSearch
        self.onEmptyEscape = onEmptyEscape
        super.init()
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)),
             #selector(NSResponder.insertNewline(_:)):
            return handoffToTable()
        case #selector(NSResponder.cancelOperation(_:)):
            return handleEscape()
        default:
            return false
        }
    }

    @discardableResult
    func handoffToTable() -> Bool {
        onFlushPendingFilter?()
        guard let tableView else { return false }
        if tableView.numberOfRows > 0 && tableView.selectedRowIndexes.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
        tableView.window?.makeFirstResponder(tableView)
        return true
    }

    @discardableResult
    func handleEscape() -> Bool {
        guard let searchField else { return false }
        if !searchField.stringValue.isEmpty {
            searchField.stringValue = ""
            onClearSearch?()
            return true
        }
        if let onEmptyEscape {
            onEmptyEscape()
            return true
        }
        if let tableView {
            tableView.window?.makeFirstResponder(tableView)
        }
        return true
    }
}

/// Connects an ordered list of views into a closed circular `nextKeyView` loop,
/// filtering with `KeyViewLoopCoordinator.isEligible` and clearing stale `nextKeyView`
/// links on excluded views.
enum KeyViewLoop {
    @discardableResult
    static func connect(_ views: [NSView]) -> [NSView] {
        var seen = Set<ObjectIdentifier>()
        var active: [NSView] = []
        for view in views {
            let id = ObjectIdentifier(view)
            guard seen.insert(id).inserted else { continue }
            if KeyViewLoopCoordinator.isEligible(view) {
                active.append(view)
            } else {
                view.nextKeyView = nil
            }
        }
        guard !active.isEmpty else { return [] }
        for index in active.indices {
            active[index].nextKeyView = active[(index + 1) % active.count]
        }
        return active
    }
}

/// Pure planner for restoring table selection across reloads.
///
/// Restores any previously selected IDs that still exist in `newIDs`. When none survive,
/// clamps to `min(anchorRow, newIDs.count - 1)` only when `clampWhenRemoved` is `true`
/// (e.g. after Delete, Move, or Disable mutations), and returns an empty `IndexSet` when
/// `clampWhenRemoved` is `false` (e.g. when search filtering removes the selected item).
enum TableSelectionRestoration {
    static func restoredSelection<ID: Hashable>(
        previousIDs: Set<ID>,
        anchorRow: Int?,
        newIDs: [ID],
        clampWhenRemoved: Bool
    ) -> IndexSet {
        guard !previousIDs.isEmpty, !newIDs.isEmpty else { return IndexSet() }
        let matching = IndexSet(newIDs.indices.filter { previousIDs.contains(newIDs[$0]) })
        if !matching.isEmpty {
            return matching
        }
        guard clampWhenRemoved, let anchorRow, anchorRow >= 0 else {
            return IndexSet()
        }
        let clamped = min(anchorRow, newIDs.count - 1)
        return IndexSet(integer: clamped)
    }
}

/// Coalesces and deduplicates rapid VoiceOver announcements (such as live search counts)
/// while allowing discrete transitions (bulk mode, action popover navigation) to post
/// immediately. Posts through `DevTypeAccessibility.announce` so VoiceOver availability and
/// `DevTypeAccessibility.isVoiceCaptureActive` suppression are always respected.
final class VoiceOverAnnouncementCoordinator {
    /// The "N results" announcement for a filtered list, plural-aware so a single hit reads
    /// "1 result". Shared by every list that announces its count, so the wording has one owner.
    static func resultsCountMessage(
        _ count: Int,
        localization: LocalizationManager = .shared
    ) -> String {
        localization.p("ax.announce.resultsCount", count: count, count)
    }

    typealias Poster = (String, NSAccessibilityPriorityLevel, Bool) -> Void
    typealias Scheduler = (TimeInterval, @escaping () -> Void) -> () -> Void

    private let coalesceInterval: TimeInterval
    private let post: Poster
    private let schedule: Scheduler
    private var cancelPending: (() -> Void)?
    private var lastAnnouncedMessage: String?

    init(
        coalesceInterval: TimeInterval = 0.25,
        post: @escaping Poster = { message, priority, allowDuringVoiceCapture in
            DevTypeAccessibility.announce(
                message,
                priority: priority,
                allowDuringVoiceCapture: allowDuringVoiceCapture
            )
        },
        schedule: @escaping Scheduler = VoiceOverAnnouncementCoordinator.defaultSchedule
    ) {
        self.coalesceInterval = coalesceInterval
        self.post = post
        self.schedule = schedule
    }

    deinit {
        cancelPending?()
    }

    func announceCoalesced(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium,
        allowDuringVoiceCapture: Bool = false,
        deduplicate: Bool = true
    ) {
        cancelPending?()
        cancelPending = nil
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cancelPending = schedule(coalesceInterval) { [weak self] in
            guard let self else { return }
            self.cancelPending = nil
            if deduplicate, self.lastAnnouncedMessage == trimmed {
                return
            }
            self.lastAnnouncedMessage = trimmed
            self.post(trimmed, priority, allowDuringVoiceCapture)
        }
    }

    func announceImmediate(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium,
        allowDuringVoiceCapture: Bool = false,
        deduplicate: Bool = true
    ) {
        cancelPending?()
        cancelPending = nil
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if deduplicate, lastAnnouncedMessage == trimmed {
            return
        }
        lastAnnouncedMessage = trimmed
        post(trimmed, priority, allowDuringVoiceCapture)
    }

    func reset(clearHistory: Bool = false) {
        cancelPending?()
        cancelPending = nil
        if clearHistory {
            lastAnnouncedMessage = nil
        }
    }

    private static func defaultSchedule(
        _ delay: TimeInterval,
        block: @escaping () -> Void
    ) -> () -> Void {
        let item = DispatchWorkItem(block: block)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
}

/// A spoken instruction that has to be over before something starts listening.
enum SpokenInstruction {
    /// AppKit does not report when VoiceOver has finished an announcement, so this waits as long as
    /// a short sentence takes. Cancelling the task ends the wait at once.
    @MainActor
    static func announceAndPause(
        _ message: String,
        pause: Duration = .seconds(3),
        post: (String) -> Void = { DevTypeAccessibility.announce($0, priority: .high) }
    ) async {
        post(message)
        try? await Task.sleep(for: pause)
    }
}

/// Couples an inline validation `NSTextField` with `VoiceOverAnnouncementCoordinator` so visual
/// validation messages and VoiceOver announcements stay in lockstep while preserving
/// `DevTypeAccessibility.isVoiceCaptureActive` suppression and `NSWorkspace.shared.isVoiceOverEnabled`.
final class InlineValidationFeedback {
    let label: NSTextField
    let coordinator: VoiceOverAnnouncementCoordinator
    private let hidesWhenCleared: Bool

    init(
        label: NSTextField,
        coordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        hidesWhenCleared: Bool = true
    ) {
        self.label = label
        self.coordinator = coordinator
        self.hidesWhenCleared = hidesWhenCleared
        label.setAccessibilityRole(.staticText)
    }

    /// Displays an inline error message and optionally posts a VoiceOver announcement through the
    /// shared coordinator.
    func showError(
        _ message: String,
        textColor: NSColor? = nil,
        priority: NSAccessibilityPriorityLevel = .high,
        allowDuringVoiceCapture: Bool = false,
        deduplicate: Bool = false,
        announce: Bool = true
    ) {
        label.stringValue = message
        if let textColor {
            label.textColor = textColor
        }
        label.toolTip = message
        label.isHidden = false
        label.setAccessibilityRole(.staticText)
        label.setAccessibilityValue(message)
        if announce {
            coordinator.announceImmediate(
                message,
                priority: priority,
                allowDuringVoiceCapture: allowDuringVoiceCapture,
                deduplicate: deduplicate
            )
        }
    }

    /// Displays a non-error inline status (such as "Available") and clears error deduplication
    /// history so a subsequent error is always announced.
    func showStatus(
        _ displayText: String,
        spokenText: String? = nil,
        textColor: NSColor? = nil,
        announce: Bool = false,
        priority: NSAccessibilityPriorityLevel = .medium
    ) {
        let spoken = spokenText ?? displayText
        label.stringValue = displayText
        if let textColor {
            label.textColor = textColor
        }
        label.toolTip = spoken
        label.isHidden = false
        label.setAccessibilityRole(.staticText)
        label.setAccessibilityValue(spoken)
        coordinator.reset(clearHistory: true)
        if announce {
            coordinator.announceImmediate(spoken, priority: priority, deduplicate: true)
        }
    }

    /// Clears the inline validation message and resets announcement deduplication history.
    func clear() {
        label.stringValue = ""
        label.toolTip = nil
        label.setAccessibilityValue("")
        if hidesWhenCleared {
            label.isHidden = true
        }
        coordinator.reset(clearHistory: true)
    }
}

/// Shared keyboard, selection, and VoiceOver ergonomics helper for manager list windows
/// (`SnippetManagerViewController` and `SecretManagerViewController`).
final class ManagerListErgonomics {
    struct SelectionSnapshot<ID: Hashable> {
        let ids: Set<ID>
        let anchorRow: Int?
    }

    let announcementCoordinator: VoiceOverAnnouncementCoordinator

    init(announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator()) {
        self.announcementCoordinator = announcementCoordinator
    }

    /// Captures the currently selected item IDs and first selected row before a table reload.
    func captureSelection<ID: Hashable>(
        in tableView: NSTableView,
        idAtRow: (Int) -> ID?
    ) -> SelectionSnapshot<ID> {
        let previousRows = tableView.selectedRowIndexes
        let ids = Set(previousRows.compactMap(idAtRow))
        return SelectionSnapshot(ids: ids, anchorRow: previousRows.first)
    }

    /// Restores selection after a reload via `TableSelectionRestoration`, clamping to the nearest
    /// surviving row only when `clampWhenRemoved` is `true`.
    @discardableResult
    func restoreSelection<ID: Hashable>(
        in tableView: NSTableView,
        snapshot: SelectionSnapshot<ID>,
        newIDs: [ID],
        clampWhenRemoved: Bool
    ) -> IndexSet {
        let rows = TableSelectionRestoration.restoredSelection(
            previousIDs: snapshot.ids,
            anchorRow: snapshot.anchorRow,
            newIDs: newIDs,
            clampWhenRemoved: clampWhenRemoved
        )
        guard !rows.isEmpty else { return rows }
        tableView.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first {
            tableView.scrollRowToVisible(first)
        }
        return rows
    }

    /// Updates `isEnabled` on selection-bound controls and returns `true` when any control's
    /// enabled state changed so callers can rebuild their key-view loop.
    @discardableResult
    func updateSelectionActionControls(
        _ controls: [NSControl],
        isEnabled: Bool
    ) -> Bool {
        var didChange = false
        for control in controls where control.isEnabled != isEnabled {
            control.isEnabled = isEnabled
            didChange = true
        }
        return didChange
    }

    /// Connects a closed key-view loop and inserts `emptyState.focusableCTAButton` (when visible)
    /// right after `anchor` (or at the end when `anchor` is omitted or absent).
    @discardableResult
    func connectKeyViewLoop(
        _ views: [NSView],
        emptyState: EmptyStateView?,
        after anchor: NSView? = nil
    ) -> [NSView] {
        var chain = views
        if let cta = emptyState?.focusableCTAButton {
            if let anchor, let index = chain.firstIndex(where: { $0 === anchor }) {
                chain.insert(cta, at: index + 1)
            } else {
                chain.append(cta)
            }
        }
        return KeyViewLoop.connect(chain)
    }

    /// Announces either an empty-state explanation or the plural-aware results count using the
    /// shared coalescing VoiceOver coordinator.
    func announceListUpdate(
        count: Int,
        emptyAnnouncement: String?,
        localization: LocalizationManager = .shared
    ) {
        if let emptyAnnouncement {
            announcementCoordinator.announceCoalesced(emptyAnnouncement)
        } else {
            announcementCoordinator.announceCoalesced(
                VoiceOverAnnouncementCoordinator.resultsCountMessage(count, localization: localization)
            )
        }
    }

    /// Posts an immediate VoiceOver announcement for discrete transitions (deletions, bulk mode,
    /// errors).
    func announceImmediate(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium,
        allowDuringVoiceCapture: Bool = false,
        deduplicate: Bool = true
    ) {
        announcementCoordinator.announceImmediate(
            message,
            priority: priority,
            allowDuringVoiceCapture: allowDuringVoiceCapture,
            deduplicate: deduplicate
        )
    }

    /// Returns `true` when `event` has no chord-forming modifiers so table key commands ignore
    /// modified Return/Delete chords.
    static func isUnmodifiedKeyCommand(_ event: NSEvent) -> Bool {
        KeyboardNavigation.hasNoChordModifiers(event)
    }

    func resetAnnouncements(clearHistory: Bool = false) {
        announcementCoordinator.reset(clearHistory: clearHistory)
    }
}
