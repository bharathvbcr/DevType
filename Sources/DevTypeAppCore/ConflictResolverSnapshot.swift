import AppKit
import Foundation
import ExpanderEngine

/// Stable, hashable identity key for one rendered conflict snippet occurrence.
struct ConflictSnippetTargetKey: Equatable, Hashable {
    let groupID: UUID
    let snippetID: UUID
    let occurrence: Int

    init(groupID: UUID, snippetID: UUID, occurrence: Int) {
        self.groupID = groupID
        self.snippetID = snippetID
        self.occurrence = occurrence
    }

    init(target: SnippetStore.TriggerConflictTarget) {
        self.groupID = target.groupID
        self.snippetID = target.snippetID
        self.occurrence = target.occurrence
    }
}

/// Flattened table row for the embedded Conflict Resolution Mode inside Snippet Manager.
///
/// Header rows are non-selectable group cards showing the conflict rule and affected count;
/// item rows map 1:1 to conflicting snippets so multi-selection and bulk actions continue
/// to operate on individual snippets.
enum ConflictTableRow: Equatable {
    case header(ConflictResolverSnapshot.Row)
    case item(ConflictResolverSnapshot.Row, ConflictResolverSnapshot.Item)

    var snippet: SnippetModel? {
        switch self {
        case .header: return nil
        case .item(_, let item): return item.snippet
        }
    }

    var item: ConflictResolverSnapshot.Item? {
        switch self {
        case .header: return nil
        case .item(_, let item): return item
        }
    }
}

/// One immutable projection of the library for the conflict resolver.
///
/// Detection, row contents, group labels, winner markings, and counts are all derived from the
/// same `groups` value. Keeping this separate from AppKit prevents the view from combining a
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
        let target: SnippetStore.TriggerConflictTarget
        let isWinner: Bool

        var targetKey: ConflictSnippetTargetKey {
            ConflictSnippetTargetKey(target: target)
        }
    }

    struct Row: Equatable {
        let conflict: SnippetStore.TriggerConflict
        let items: [Item]

        var affectedSnippetCount: Int { items.count }
    }

    let detectionEnabled: Bool
    let rows: [Row]

    private init(detectionEnabled: Bool, rows: [Row]) {
        self.detectionEnabled = detectionEnabled
        self.rows = rows
    }

    init(
        groups: [SnippetGroup],
        detectionEnabled: Bool,
        conflicts precomputedConflicts: [SnippetStore.TriggerConflict]? = nil
    ) {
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

        let detected = precomputedConflicts ?? SnippetStore.triggerConflicts(in: groups)
        rows = detected.map { conflict in
            var occurrenceByID: [UUID: Int] = [:]
            let items = conflict.snippetIDs.enumerated().compactMap { position, id -> Item? in
                let occurrence = occurrenceByID[id, default: 0]
                occurrenceByID[id] = occurrence + 1
                guard let candidates = locations[id], candidates.indices.contains(occurrence) else {
                    return nil
                }
                let located = candidates[occurrence]
                return Item(
                    snippet: located.snippet,
                    groupID: located.groupID,
                    groupName: located.groupName,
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

    /// Narrows the snapshot to conflict groups that involve at least one snippet in the selected
    /// sidebar group and/or matching the active search query, while retaining all participants of
    /// each matched conflict group so both sides of a collision remain visible.
    func filtered(
        groupID: UUID?,
        matchingSnippetIDs: Set<UUID>?
    ) -> ConflictResolverSnapshot {
        guard groupID != nil || matchingSnippetIDs != nil else { return self }
        let matchedRows = rows.filter { row in
            row.items.contains { item in
                let matchesGroup = groupID == nil || item.groupID == groupID
                let matchesQuery = matchingSnippetIDs == nil
                    || matchingSnippetIDs!.contains(item.snippet.id)
                return matchesGroup && matchesQuery
            }
        }
        return ConflictResolverSnapshot(detectionEnabled: detectionEnabled, rows: matchedRows)
    }

    /// Flattened header + item rows for rendering grouped conflicts in `NSTableView`.
    var tableRows: [ConflictTableRow] {
        var result: [ConflictTableRow] = []
        for row in rows {
            result.append(.header(row))
            for item in row.items {
                result.append(.item(row, item))
            }
        }
        return result
    }

    var conflictCount: Int { rows.count }

    /// Counts unique library entries, not row appearances. A snippet can participate in both a
    /// duplicate and case-shadow row, and must not inflate the summary.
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

/// Exact action identity retained by each conflict row control. `NSButton.tag` is an `Int`;
/// narrowing a UUID to `hashValue` permits collisions and randomized values. Keeping the rendered
/// occurrence target makes the action lossless and independently retained from the button's weak
/// target reference.
final class ConflictSnippetActionTarget: NSObject {
    let conflictTarget: SnippetStore.TriggerConflictTarget
    private let handler: (SnippetStore.TriggerConflictTarget) -> Void

    init(
        target: SnippetStore.TriggerConflictTarget,
        handler: @escaping (SnippetStore.TriggerConflictTarget) -> Void
    ) {
        self.conflictTarget = target
        self.handler = handler
    }

    @objc func invoke(_ sender: NSButton) {
        handler(conflictTarget)
    }
}

/// Explicit row geometry shared by the table delegate and row contents. Every additional snippet
/// adds one full summary height plus spacing; the enclosing table scroll view handles large rows.
enum ConflictResolverLayout {
    static let emptyRowHeight: CGFloat = 96
    static let snippetRowHeight: CGFloat = 86
    static let snippetSpacing: CGFloat = 8
    static let headerRowHeight: CGFloat = 24
    static let embeddedHeaderHeight: CGFloat = 40
    static let embeddedItemHeight: CGFloat = 104
    /// Card exterior (8) + content top/bottom (18) + header-to-list gap (8) + header (24).
    private static let rowChromeHeight: CGFloat = 58

    static func rowHeight(snippetCount: Int) -> CGFloat {
        guard snippetCount > 0 else { return emptyRowHeight }
        return rowChromeHeight
            + CGFloat(snippetCount) * snippetRowHeight
            + CGFloat(max(0, snippetCount - 1)) * snippetSpacing
    }
}
