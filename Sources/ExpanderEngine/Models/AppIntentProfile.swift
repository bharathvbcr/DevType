/// Unified writing-surface intent profile shared by Voice dictation and AI transforms.
///
/// Replaces Voice-only bundle-ID matching with a cross-surface classification spanning
/// native apps and browser web apps (via `BrowserURLBridge`).
public enum AppIntentProfile: String, CaseIterable, Sendable, Codable, Hashable {
    case email
    case workChat
    case personalChat
    case aiClient
    case code
    case docs
    case neutral

    /// Maps a legacy Voice `ToneCategory` into its unified `AppIntentProfile`.
    public init(toneCategory: ToneCategory) {
        switch toneCategory {
        case .email:
            self = .email
        case .workChat:
            self = .workChat
        case .personalChat:
            self = .personalChat
        case .code:
            self = .code
        case .neutral:
            self = .neutral
        }
    }

    /// Backward-compatible projection for `VoiceSessionSnapshot`, `TranscriptionSteeringPrompt`,
    /// and Voice correction policy.
    public var voiceToneCategory: ToneCategory {
        switch self {
        case .email, .docs:
            return .email
        case .workChat:
            return .workChat
        case .personalChat:
            return .personalChat
        case .code:
            return .code
        case .aiClient, .neutral:
            return .neutral
        }
    }

    /// Short (< 30 tokens) system steering clause appended to eligible AI prose/prompt
    /// transforms. Every non-nil string is registered in `AIPromptLeakGuard` so small
    /// local models cannot echo it into user documents.
    public var aiSteeringPrompt: String? {
        switch self {
        case .email:
            return "Writing context is a professional email. Use clear, polite prose suitable for email."
        case .workChat:
            return "Writing context is workplace chat. Keep phrasing concise and conversational for teammates."
        case .personalChat:
            return "Writing context is a casual personal chat. Keep phrasing relaxed and natural."
        case .aiClient:
            return "Writing context is an AI assistant prompt. Favor clear structure, explicit goals, and concise constraints."
        case .code:
            return "Writing context is a code editor. Preserve technical terms, identifiers, and casing conventions."
        case .docs:
            return "Writing context is structured documentation. Favor clear, formal, well-organized prose."
        case .neutral:
            return nil
        }
    }

    /// Built-in AI actions ranked first in `AIActionPanel` for this writing surface.
    /// Remaining built-in actions follow in their canonical `AITransformKind.builtInPalette` order.
    public var prioritizedActions: [AITransformKind] {
        switch self {
        case .email:
            return [.proofread, .formal, .rewrite, .condense, .friendly]
        case .workChat:
            return [.proofread, .condense, .rewrite, .friendly, .bulletize]
        case .personalChat:
            return [.proofread, .friendly, .rewrite, .condense, .translate]
        case .aiClient:
            return [.promptEnhance, .condense, .expand, .bulletize, .rewrite]
        case .code:
            return [
                .fixCode,
                .explainCode,
                .generateDocstring,
                .generateUnitTests,
                .gitCommitMessage,
                .toJson,
                .sqlQuery,
                .explainRegex
            ]
        case .docs:
            return [.proofread, .rewrite, .toMarkdown, .bulletize, .toTable, .condense, .expand]
        case .neutral:
            return []
        }
    }
}
