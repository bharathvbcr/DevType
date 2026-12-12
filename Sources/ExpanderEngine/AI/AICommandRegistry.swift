import Foundation

/// Encodable target stored in `HotkeyMacroAction.argument` when `kind == .aiTransform`.
///
/// Built-in transforms store their canonical `AITransformKind.rawValue` (e.g. `"proofread"`).
/// Saved AI snippets store `"snippet:<UUID>"` so renames or trigger edits do not break the
/// binding, and deletions or disables are detected cleanly on press and in Preferences.
public enum AITransformHotkeyTarget: Equatable, Sendable {
    case builtIn(AITransformKind)
    case snippet(UUID)

    public static let snippetPrefix = "snippet:"

    public var argumentValue: String {
        switch self {
        case .builtIn(let kind):
            return kind.rawValue
        case .snippet(let id):
            return "\(Self.snippetPrefix)\(id.uuidString)"
        }
    }

    public static func parse(_ argument: String) -> AITransformHotkeyTarget? {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix(snippetPrefix) {
            let rawID = String(trimmed.dropFirst(snippetPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let uuid = UUID(uuidString: rawID) else { return nil }
            return .snippet(uuid)
        }
        guard let kind = AITransformKind.named(trimmed), kind != .custom else {
            return nil
        }
        return .builtIn(kind)
    }
}

/// Live resolution of a global AI hotkey target against the current snippet library.
public enum ResolvedAIHotkeyTarget: Equatable {
    case builtIn(AITransformKind)
    case snippet(SnippetModel, AITransformKind)
    case missingOrDisabledSnippet(UUID)
    case invalidReference(String)

    public var isStale: Bool {
        switch self {
        case .builtIn, .snippet:
            return false
        case .missingOrDisabledSnippet, .invalidReference:
            return true
        }
    }
}

/// Single source of truth for discovering saved custom AI commands and resolving AI hotkey
/// bindings.
///
/// Secret snippets are excluded unconditionally across every query so a secret can never appear
/// in `AIActionPanel`, become selectable in Hotkeys Preferences, or execute through a direct
/// AI hotkey.
public enum AICommandRegistry {
    /// Returns enabled, non-secret AI snippets eligible for presentation or execution.
    public static func savedCommands(
        in groups: [SnippetGroup],
        modelAvailable: Bool
    ) -> [SnippetModel] {
        savedCommands(from: groups.flatMap(\.snippets), modelAvailable: modelAvailable)
    }

    /// Returns enabled, non-secret AI snippets from a flat list.
    public static func savedCommands(
        from snippets: [SnippetModel],
        modelAvailable: Bool
    ) -> [SnippetModel] {
        snippets.filter { snippet in
            isEligibleSavedCommand(snippet, modelAvailable: modelAvailable)
        }
    }

    /// Whether a snippet is a runnable, non-secret AI command.
    public static func isEligibleSavedCommand(
        _ snippet: SnippetModel,
        modelAvailable: Bool
    ) -> Bool {
        guard !snippet.isSecret, snippet.enabled else { return false }
        guard let kind = AITransformKind.named(snippet.aiTransform) else { return false }
        if kind == .custom, AIActionSelection.normalized(snippet.replacementText) == nil {
            return false
        }
        if !modelAvailable, kind.requiresModel {
            return false
        }
        return true
    }

    /// Resolves a stored `HotkeyMacroAction.argument` against the current snippet library.
    public static func resolveHotkeyArgument(
        _ argument: String,
        in groups: [SnippetGroup]
    ) -> ResolvedAIHotkeyTarget {
        resolveHotkeyArgument(argument, in: groups.flatMap(\.snippets))
    }

    /// Resolves a stored `HotkeyMacroAction.argument` against a flat snippet list.
    public static func resolveHotkeyArgument(
        _ argument: String,
        in snippets: [SnippetModel]
    ) -> ResolvedAIHotkeyTarget {
        guard let target = AITransformHotkeyTarget.parse(argument) else {
            return .invalidReference(argument)
        }
        switch target {
        case .builtIn(let kind):
            return .builtIn(kind)
        case .snippet(let id):
            guard let snippet = snippets.first(where: { $0.id == id }),
                  !snippet.isSecret,
                  snippet.enabled,
                  let kind = AITransformKind.named(snippet.aiTransform) else {
                return .missingOrDisabledSnippet(id)
            }
            if kind == .custom, AIActionSelection.normalized(snippet.replacementText) == nil {
                return .missingOrDisabledSnippet(id)
            }
            return .snippet(snippet, kind)
        }
    }
}
