import Foundation
import ExpanderEngine

/// One immutable projection of the library for the conflict resolver.
///
/// Detection, row contents, group labels, winner markings, and counts are all derived from the
/// same `groups` value. Keeping this separate from AppKit prevents the sheet from combining a
/// conflict scan from one disk read with snippet details from another.
struct ConflictResolverSnapshot: Equatable {
    enum EmptyState: Equatable {
        case detectionDisabled
        case noConflicts
    }

    struct Item: Equatable {
        let snippet: SnippetModel
        let groupID: UUID
        let groupName: String
        let effectiveTrigger: String
        /// The trigger slot (`.primary` or `.alias(raw:)`) through which this snippet participates
        /// in the conflict.
        let triggerSlot: SnippetStore.TriggerSlot
        let target: SnippetStore.TriggerConflictTarget
        let isWinner: Bool
    }

    struct Row: Equatable {
        let conflict: SnippetStore.TriggerConflict
        let items: [Item]

        var affectedSnippetCount: Int { items.count }
    }

    let groups: [SnippetGroup]
    let detectionEnabled: Bool
    let rows: [Row]

    init(groups: [SnippetGroup], detectionEnabled: Bool) {
        self.groups = groups
        self.detectionEnabled = detectionEnabled
        guard detectionEnabled else {
            rows = []
            return
        }

        struct LocatedSnippet {
            let snippet: SnippetModel
            let groupID: UUID
            let groupName: String
            let occurrence: Int
        }

        let tree = SnippetGroupTree(groups: groups)

        // Store occurrences rather than a single dictionary value. UUIDs are the canonical
        // identity, but a malformed imported document may duplicate one; the UI must still show
        // the complete detector output instead of silently collapsing a row.
        var locations: [UUID: [LocatedSnippet]] = [:]
        for group in groups {
            var occurrenceByID: [UUID: Int] = [:]
            for snippet in group.snippets {
                let occurrence = occurrenceByID[snippet.id, default: 0]
                occurrenceByID[snippet.id] = occurrence + 1
                locations[snippet.id, default: []].append(
                    LocatedSnippet(
                        snippet: snippet,
                        groupID: group.id,
                        groupName: group.name,
                        occurrence: occurrence
                    )
                )
            }
        }

        rows = SnippetStore.triggerConflicts(in: groups).map { conflict in
            var occurrenceByID: [UUID: Int] = [:]
            let items = conflict.snippetIDs.enumerated().compactMap { position, id -> Item? in
                guard let candidates = locations[id], !candidates.isEmpty else {
                    return nil
                }
                let occurrence = occurrenceByID[id, default: 0]
                occurrenceByID[id] = occurrence + 1
                // A single snippet can participate via multiple trigger slots (e.g. primary +
                // alias in an intra-snippet duplicate or prefix shadow). Malformed imports with
                // duplicate UUIDs have multiple entries in `candidates`.
                let located: LocatedSnippet
                if candidates.indices.contains(occurrence) {
                    located = candidates[occurrence]
                } else if candidates.count == 1 {
                    located = candidates[0]
                } else {
                    return nil
                }
                let slot: SnippetStore.TriggerSlot = conflict.triggerSlots.indices.contains(position)
                    ? conflict.triggerSlots[position]
                    : .primary
                let effectiveTrigger: String
                switch slot {
                case .primary:
                    effectiveTrigger = tree.effectiveTrigger(for: located.snippet, in: located.groupID)
                case .alias(let raw):
                    var aliased = located.snippet
                    aliased.triggerKeyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    effectiveTrigger = tree.effectiveTrigger(for: aliased, in: located.groupID)
                }
                return Item(
                    snippet: located.snippet,
                    groupID: located.groupID,
                    groupName: located.groupName,
                    effectiveTrigger: effectiveTrigger,
                    triggerSlot: slot,
                    target: SnippetStore.TriggerConflictTarget(
                        groupID: located.groupID,
                        snippet: located.snippet,
                        occurrence: located.occurrence
                    ),
                    isWinner: Self.isWinner(
                        snippet: located.snippet,
                        position: position,
                        conflict: conflict
                    )
                )
            }
            return Row(conflict: conflict, items: items)
        }
    }

    var conflictCount: Int { rows.count }

    /// Counts unique library entries, not row appearances. A snippet can participate in both a
    /// duplicate and case-shadow row, and must not inflate the sheet summary.
    var affectedSnippetCount: Int {
        Set(rows.flatMap { row in
            row.items.map {
                "\($0.target.groupID.uuidString):\($0.target.snippetID.uuidString):\($0.target.occurrence)"
            }
        }).count
    }

    var emptyState: EmptyState? {
        guard rows.isEmpty else { return nil }
        return detectionEnabled ? .noConflicts : .detectionDisabled
    }

    private static func isWinner(
        snippet: SnippetModel,
        position: Int,
        conflict: SnippetStore.TriggerConflict
    ) -> Bool {
        switch conflict.kind {
        case .emptyTrigger:
            return false
        case .duplicateTrigger, .prefixShadow:
            return position == 0
        case .caseShadow:
            // The matcher checks its exact/case-sensitive table before the folded table. Every
            // sensitive spelling therefore wins at its exact spelling; the insensitive entry
            // still handles other casing and is the partially shadowed participant.
            return snippet.isCaseSensitive
        }
    }
}

/// Result of live-validating a candidate renamed trigger in `SnippetConflictResolverSheet`.
enum ConflictInlineRenameValidation: Equatable {
    case valid(String)
    case empty
    case tooLong(limit: Int)
    case conflict(SnippetStore.TriggerConflict)

    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }
}

/// Live trigger validator shared by the inline rename editor and unit tests.
/// Delegates collision rules to `SnippetTriggerAuthoringValidator` and enforces the matcher's
/// ring-buffer cap (`AbbreviationMatcher.matchableTriggerLimit`).
enum ConflictInlineRenameValidator {
    static func validate(
        rawTrigger: String,
        slot: SnippetStore.TriggerSlot = .primary,
        for snippet: SnippetModel,
        in groups: [SnippetGroup],
        detectionEnabled: Bool = SnippetStore.isConflictDetectionEnabled
    ) -> ConflictInlineRenameValidation {
        let trimmed = rawTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        let tree = SnippetGroupTree(groups: groups)
        let groupID = tree.groupID(forSnippetID: snippet.id)

        var lengthProbe = snippet
        lengthProbe.triggerKeyword = trimmed
        let effectiveTrigger = groupID.map {
            tree.effectiveTrigger(for: lengthProbe, in: $0)
        } ?? trimmed
        if effectiveTrigger.count > AbbreviationMatcher.matchableTriggerLimit {
            return .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        }

        var candidate = snippet
        switch slot {
        case .primary:
            candidate.triggerKeyword = trimmed
        case .alias(let raw):
            // The model drops an alias that repeats the primary or a sibling, so the duplicate
            // never reaches the detector and saving would silently delete the alias.
            let siblings = snippet.triggerAliases.filter { $0 != raw }
            if detectionEnabled, trimmed == snippet.triggerKeyword || siblings.contains(trimmed) {
                let groupName = groups.first { $0.id == groupID }?.name ?? SnippetDocument.defaultGroupName
                return .conflict(SnippetStore.TriggerConflict(
                    kind: .duplicateTrigger,
                    trigger: trimmed,
                    snippetIDs: [snippet.id, snippet.id],
                    groupNames: [groupName, groupName]
                ))
            }
            if let aliasIndex = candidate.triggerAliases.firstIndex(of: raw) {
                candidate.triggerAliases[aliasIndex] = trimmed
            } else {
                candidate.triggerAliases.append(trimmed)
            }
        }

        if let conflict = SnippetTriggerAuthoringValidator.conflict(
            for: candidate,
            excludingID: snippet.id,
            groups: groups,
            groupID: groupID,
            detectionEnabled: detectionEnabled
        ) {
            return .conflict(conflict)
        }
        return .valid(trimmed)
    }
}

/// Theme-scaled row geometry shared by `SnippetConflictResolverSheet.tableView(_:heightOfRow:)`
/// and `ConflictRowView`. Every additional snippet adds one full scaled summary height plus
/// spacing; the enclosing table scroll view handles large rows.
struct ConflictResolverLayout: Equatable, Sendable {
    let snapshot: ThemeSnapshot

    init(snapshot: ThemeSnapshot = ThemeSnapshot()) {
        self.snapshot = snapshot
    }

    var emptyRowHeight: CGFloat {
        snapshot.rowHeight(base: 96)
    }

    var snippetRowHeight: CGFloat {
        max(snapshot.scaled(86), snapshot.controlHeight * 2 + snapshot.scaled(6) + 16)
    }

    /// Extra vertical space added to a snippet item row while its inline trigger-rename editor
    /// (text field, Save/Cancel controls, and live validation feedback) is expanded.
    var inlineRenameExtraHeight: CGFloat {
        max(snapshot.scaled(76), snapshot.controlHeight + snapshot.scaled(50))
    }

    var snippetSpacing: CGFloat {
        snapshot.scaled(8)
    }

    var headerRowHeight: CGFloat {
        max(snapshot.scaled(24), ceil(snapshot.font(for: .caption2, weight: .semibold).pointSize * 1.4) + 8)
    }

    /// Card exterior (8) + content top/bottom (18) + header-to-list gap (8) + header.
    private var rowChromeHeight: CGFloat {
        snapshot.scaled(34) + headerRowHeight
    }

    func snippetItemHeight(isRenaming: Bool) -> CGFloat {
        isRenaming ? snippetRowHeight + inlineRenameExtraHeight : snippetRowHeight
    }

    func rowHeight(snippetCount: Int, hasExpandedInlineRename: Bool = false) -> CGFloat {
        guard snippetCount > 0 else { return emptyRowHeight }
        let base = rowChromeHeight
            + CGFloat(snippetCount) * snippetRowHeight
            + CGFloat(max(0, snippetCount - 1)) * snippetSpacing
        return hasExpandedInlineRename ? base + inlineRenameExtraHeight : base
    }

    // Default 1.0× convenience accessors for unit tests and base-scale callers.
    private static let baseline = ConflictResolverLayout()
    static var emptyRowHeight: CGFloat { baseline.emptyRowHeight }
    static var snippetRowHeight: CGFloat { baseline.snippetRowHeight }
    static var inlineRenameExtraHeight: CGFloat { baseline.inlineRenameExtraHeight }
    static var snippetSpacing: CGFloat { baseline.snippetSpacing }
    static var headerRowHeight: CGFloat { baseline.headerRowHeight }

    static func snippetItemHeight(isRenaming: Bool) -> CGFloat {
        baseline.snippetItemHeight(isRenaming: isRenaming)
    }

    static func rowHeight(snippetCount: Int, hasExpandedInlineRename: Bool = false) -> CGFloat {
        baseline.rowHeight(snippetCount: snippetCount, hasExpandedInlineRename: hasExpandedInlineRename)
    }
}
