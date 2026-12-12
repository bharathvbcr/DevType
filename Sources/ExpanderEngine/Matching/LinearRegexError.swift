import Foundation

/// Structured compilation errors produced by `LinearRegex`.
///
/// Lookarounds and backreferences are rejected by design to preserve the engine's
/// guaranteed $O(n \cdot m)$ worst-case execution time on the `CGEventTap` thread.
public enum LinearRegexError: Error, Equatable, Sendable {
    case emptyPattern
    case patternTooLong(limit: Int)
    case complexityLimitExceeded(limit: Int)
    case unsupportedLookaround(token: String)
    case unsupportedBackreference(token: String)
    case unsupportedFeature(token: String)
    case unclosedGroup
    case unmatchedClosingParen
    case unclosedCharacterClass
    case invalidEscape(String)
    case invalidCharacterRange
    case danglingQuantifier(Character)
    case invalidQuantifier
    case invalidGroupName(String)
    case duplicateGroupName(String)
    case invalidInlineFlag(String)

    /// True when the pattern uses a PCRE/backtracking construct intentionally excluded
    /// from the linear-time finite-automaton engine.
    public var isUnsupportedLinearFeature: Bool {
        switch self {
        case .unsupportedLookaround, .unsupportedBackreference, .unsupportedFeature:
            return true
        default:
            return false
        }
    }

    /// Concise English diagnostic describing the failure. UI layers localize the
    /// user-facing message and may include this detail for syntax diagnostics.
    public var detailDescription: String {
        switch self {
        case .emptyPattern:
            return "Pattern cannot be empty."
        case .patternTooLong(let limit):
            return "Pattern exceeds the \(limit)-character limit."
        case .complexityLimitExceeded(let limit):
            return "Pattern exceeds the \(limit)-state complexity limit."
        case .unsupportedLookaround(let token):
            return "Lookaround '\(token)' is not supported by the linear-time engine."
        case .unsupportedBackreference(let token):
            return "Backreference '\(token)' is not supported by the linear-time engine."
        case .unsupportedFeature(let token):
            return "'\(token)' is not supported by the linear-time engine."
        case .unclosedGroup:
            return "Unclosed '(' group."
        case .unmatchedClosingParen:
            return "Unmatched ')'."
        case .unclosedCharacterClass:
            return "Unclosed '[' character class."
        case .invalidEscape(let detail):
            return "Invalid escape sequence '\(detail)'."
        case .invalidCharacterRange:
            return "Invalid character range in '[...]'."
        case .danglingQuantifier(let quantifier):
            return "Nothing to repeat before '\(quantifier)'."
        case .invalidQuantifier:
            return "Invalid '{m,n}' repetition quantifier."
        case .invalidGroupName(let name):
            return "Invalid capture group name '\(name)'."
        case .duplicateGroupName(let name):
            return "Duplicate capture group name '\(name)'."
        case .invalidInlineFlag(let flag):
            return "Unsupported inline flag '\(flag)'."
        }
    }
}
