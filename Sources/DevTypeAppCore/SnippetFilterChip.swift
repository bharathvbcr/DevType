import AppKit
import Carbon.HIToolbox
import ExpanderEngine

/// The chips rendered in the manager's filter row.
///
/// Every chip narrows the snippet table in place. Secrets live in their own window and are
/// opened via the dedicated Secrets header button rather than disguised as a filter chip.
enum SnippetFilterChip: Int, CaseIterable {
    case all = 0
    case enabled = 1
    case disabled = 2
    case images = 4
    case macros = 5
    case conflicts = 6
    case unused = 7
    case tagged = 8

    var localizationKey: String {
        switch self {
        case .all: return "manager.filter.all"
        case .enabled: return "manager.filter.enabled"
        case .disabled: return "manager.filter.disabled"
        case .images: return "manager.filter.images"
        case .macros: return "manager.filter.macros"
        case .conflicts: return "manager.filter.conflicts"
        case .unused: return "manager.filter.unused"
        case .tagged: return "manager.filter.tagged"
        }
    }

    /// The narrowing this chip applies to the snippet table.
    var listFilter: SnippetListFilter {
        switch self {
        case .all: return .all
        case .enabled: return .enabled
        case .disabled: return .disabled
        case .images: return .images
        case .macros: return .macros
        case .conflicts: return .conflicts
        case .unused: return .unused
        case .tagged: return .tagged
        }
    }
}
