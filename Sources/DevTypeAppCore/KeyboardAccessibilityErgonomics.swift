import AppKit
import Carbon.HIToolbox
import ExpanderEngine

// MARK: - Shared Keyboard & VoiceOver Ergonomics

/// Shared window-level keyboard navigation helpers for manager windows.
enum KeyboardNavigation {
    /// Returns `true` when `event` is a pure Command-modified keystroke matching `character`
    /// (with `keyCode` fallback when `charactersIgnoringModifiers` is unavailable).
    static func matchesCommandKey(_ event: NSEvent, character: String, keyCode: Int) -> Bool {
        // Only the chord-forming modifiers count: `.deviceIndependentFlagsMask` also carries
        // Caps Lock (and the numeric-pad / function bits), so ⌘F with Caps Lock on would
        // otherwise stop matching.
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers == .command else { return false }
        if let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty {
            return chars == character.lowercased()
        }
        return Int(event.keyCode) == keyCode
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

    /// Returns `true` when `event` matches `Command-N`.
    static func isNewItemShortcut(_ event: NSEvent) -> Bool {
        matchesCommandKey(event, character: "n", keyCode: kVK_ANSI_N)
    }

    /// Returns `true` when `event` matches `Command-C`.
    static func isCopyShortcut(_ event: NSEvent) -> Bool {
        matchesCommandKey(event, character: "c", keyCode: kVK_ANSI_C)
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

    init(
        searchField: NSSearchField,
        tableView: NSTableView,
        onFlushPendingFilter: (() -> Void)? = nil,
        onClearSearch: (() -> Void)? = nil
    ) {
        self.searchField = searchField
        self.tableView = tableView
        self.onFlushPendingFilter = onFlushPendingFilter
        self.onClearSearch = onClearSearch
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
        if let tableView {
            tableView.window?.makeFirstResponder(tableView)
        }
        return true
    }
}

/// Connects an ordered list of views into a closed circular `nextKeyView` loop.
enum KeyViewLoop {
    static func connect(_ views: [NSView]) {
        let active = views.filter { !$0.isHidden }
        guard !active.isEmpty else { return }
        for index in active.indices {
            active[index].nextKeyView = active[(index + 1) % active.count]
        }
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
