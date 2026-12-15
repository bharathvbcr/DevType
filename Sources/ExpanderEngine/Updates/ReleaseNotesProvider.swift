import Foundation

/// Loads the curated release notes bundled inside `Contents/Resources/ReleaseNotes.md`
/// by `Scripts/package-app.sh` so the user can view what changed in their installed
/// build while completely offline.
public enum ReleaseNotesProvider {
    public static let bundledFileName = "ReleaseNotes"
    public static let bundledFileExtension = "md"

    /// Returns the bundled release notes text for the given bundle (defaults to `.main`),
    /// bounded to `UpdateChecker.maximumNotesCharacters`, or `nil` when no notes file
    /// was bundled (for example, an unpackaged `swift run` build).
    public static func loadBundledReleaseNotes(
        bundle: Bundle = .main,
        maxCharacters: Int = UpdateChecker.maximumNotesCharacters
    ) -> String? {
        guard let url = bundle.url(
            forResource: bundledFileName,
            withExtension: bundledFileExtension
        ) else {
            return nil
        }
        return loadReleaseNotes(from: url, maxCharacters: maxCharacters)
    }

    /// Reads and bounds a Markdown release notes file from disk.
    public static func loadReleaseNotes(
        from url: URL,
        maxCharacters: Int = UpdateChecker.maximumNotesCharacters
    ) -> String? {
        guard let data = try? Data(contentsOf: url),
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxCharacters {
            return String(trimmed.prefix(maxCharacters)) + "\n\n…"
        }
        return trimmed
    }
}
