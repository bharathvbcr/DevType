import Foundation

/// Shared URI scheme allowlist enforced across Markdown import conversion,
/// rich-text compilation, pasteboard export, and editor preview link clicks.
public enum MarkdownLinkPolicy {

    /// Schemes permitted in Markdown links (matched case-insensitively).
    public static let allowedSchemes: Set<String> = [
        "https",
        "http",
        "mailto"
    ]

    /// Returns `true` only when `url` declares an explicit, allowlisted scheme.
    /// Rejects relative, scheme-relative (`//...`), empty-scheme, and unlisted-scheme URLs.
    public static func isAllowed(_ url: URL) -> Bool {
        let rawScheme = URLComponents(url: url, resolvingAgainstBaseURL: false)?.scheme
            ?? (url.baseURL == nil ? url.scheme : nil)
        guard let scheme = rawScheme?.lowercased(), !scheme.isEmpty else {
            return false
        }
        return allowedSchemes.contains(scheme)
    }

    /// Returns `true` only when `rawValue` parses as a URL with an explicit, allowlisted scheme.
    public static func isAllowed(_ rawValue: String) -> Bool {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("//"),
              let url = URL(string: trimmed)
        else {
            return false
        }
        return isAllowed(url)
    }

    /// Validates an AppKit link value (`URL` / `NSURL` or `String` / `NSString`) from
    /// `NSTextViewDelegate.textView(_:clickedOnLink:at:)`.
    public static func isAllowed(link: Any) -> Bool {
        if let url = link as? URL {
            return isAllowed(url)
        }
        if let string = link as? String {
            return isAllowed(string)
        }
        return false
    }
}
