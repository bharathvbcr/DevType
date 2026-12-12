import AppKit
import Carbon.HIToolbox
import ExpanderEngine

/// The narrowings the snippet list can actually be in.
///
/// Every case maps 1-to-1 with `SnippetFilterChip`. Secrets live in their own window and are
/// opened via the dedicated Secrets header button rather than represented as a list filter.
enum SnippetListFilter: Equatable, CaseIterable {
    case all
    case enabled
    case disabled
    case images
    case macros
    case conflicts
    case unused
    case tagged

    /// Every filter is rendered by exactly one chip: titles and highlighting come from here.
    var chip: SnippetFilterChip {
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

    var localizationKey: String { chip.localizationKey }
}
