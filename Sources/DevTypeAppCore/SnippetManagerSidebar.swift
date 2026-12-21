import AppKit
import ExpanderEngine

/// Top-level collapsible sections in the Snippet Manager sidebar outline.
enum SnippetManagerSidebarSection: String, CaseIterable, Hashable {
    case smartViews
    case groups
    case mountedFolders
    case tags

    var localizationKey: String {
        switch self {
        case .smartViews: return "manager.sidebar.section.smartViews"
        case .groups: return "manager.groups.caption"
        case .mountedFolders: return "manager.sidebar.section.mountedFolders"
        case .tags: return "manager.sidebar.section.tags"
        }
    }
}

/// Active sidebar scope in the Snippet Manager.
enum SnippetManagerSidebarSelection: Equatable, Hashable {
    case allSnippets
    case pinned
    case group(UUID)
    case tag(String)
}

/// Stable identity key for nodes rendered by `NSOutlineView`.
enum SidebarNodeKey: Hashable {
    case section(SnippetManagerSidebarSection)
    case allSnippets
    case pinned
    case group(UUID)
    case unavailableMount(UUID)
    case tag(String)

    var selection: SnippetManagerSidebarSelection? {
        switch self {
        case .section, .unavailableMount: return nil
        case .allSnippets: return .allSnippets
        case .pinned: return .pinned
        case .group(let id): return .group(id)
        case .tag(let name): return .tag(name)
        }
    }

    static func from(_ selection: SnippetManagerSidebarSelection) -> SidebarNodeKey {
        switch selection {
        case .allSnippets: return .allSnippets
        case .pinned: return .pinned
        case .group(let id): return .group(id)
        case .tag(let name): return .tag(name)
        }
    }
}

/// Reference-type wrapper so `NSOutlineView` preserves expansion and selection identity across reloads.
final class SidebarNode: NSObject {
    let key: SidebarNodeKey

    init(key: SidebarNodeKey) {
        self.key = key
        super.init()
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? SidebarNode else { return false }
        return key == other.key
    }

    override var hash: Int {
        key.hashValue
    }
}

/// Dedicated pasteboard types keeping snippet drags and group drags strictly separate.
enum SnippetManagerDragType {
    static let snippet = NSPasteboard.PasteboardType("com.devtype.snippet-id")
    static let group = NSPasteboard.PasteboardType("com.devtype.group-id")
}

/// Pure serialization/deserialization helpers for Snippet Manager drag-and-drop payloads.
enum SnippetManagerDragPayload {
    static func makeSnippetItem(id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: SnippetManagerDragType.snippet)
        return item
    }

    static func makeGroupItem(id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: SnippetManagerDragType.group)
        return item
    }

    static func snippetIDs(from pasteboard: NSPasteboard) -> [UUID] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return snippetIDs(from: items)
    }

    static func snippetIDs(from items: [NSPasteboardItem]) -> [UUID] {
        var seen: Set<UUID> = []
        var result: [UUID] = []
        for item in items {
            if let raw = item.string(forType: SnippetManagerDragType.snippet),
               let id = UUID(uuidString: raw),
               seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    static func groupID(from pasteboard: NSPasteboard) -> UUID? {
        if let raw = pasteboard.string(forType: SnippetManagerDragType.group) {
            return UUID(uuidString: raw)
        }
        guard let items = pasteboard.pasteboardItems else { return nil }
        return groupID(from: items)
    }

    static func groupID(from items: [NSPasteboardItem]) -> UUID? {
        for item in items {
            if let raw = item.string(forType: SnippetManagerDragType.group),
               let id = UUID(uuidString: raw) {
                return id
            }
        }
        return nil
    }
}

/// Summary of an active tag across the snippet library for the sidebar Tags section.
struct SidebarTagEntry: Equatable {
    let name: String
    let count: Int

    static func build(from groups: [SnippetGroup]) -> [SidebarTagEntry] {
        var countsByLower: [String: Int] = [:]
        var displayByLower: [String: String] = [:]
        for group in groups {
            for snippet in group.snippets {
                var seenInSnippet: Set<String> = []
                for rawTag in snippet.tags {
                    let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let lower = trimmed.lowercased()
                    guard seenInSnippet.insert(lower).inserted else { continue }
                    if displayByLower[lower] == nil {
                        displayByLower[lower] = trimmed
                    }
                    countsByLower[lower, default: 0] += 1
                }
            }
        }
        return countsByLower.compactMap { lower, count in
            guard let display = displayByLower[lower] else { return nil }
            return SidebarTagEntry(name: display, count: count)
        }
        .sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}
