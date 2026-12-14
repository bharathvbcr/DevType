import Foundation

/// Builds canonical HTTPS links to DevType's repository guides and structured GitHub bug report
/// form.
///
/// Reuses `UpdateChecker.repositoryOwner` and `UpdateChecker.repositoryName` so every outbound
/// support and release URL stays pinned to the same GitHub repository.
public enum SupportLinks {
    /// Default branch hosting repository guides.
    public static let defaultBranch = "main"

    /// Hard ceiling for short single-line issue fields (`version`, `target_app`).
    public static let maximumFieldCharacters = 120

    /// Hard ceiling for `additional_context` in a GitHub issue query string.
    ///
    /// Full diagnostic reports can reach 800 KiB and must never be embedded in a URL query string
    /// (browsers and GitHub reject long URLs). Users export the redacted `.txt` report and attach
    /// it to the issue instead.
    public static let maximumAdditionalContextCharacters = 600

    /// Exact `macos_version` dropdown values from `.github/ISSUE_TEMPLATE/bug_report.yml`.
    public enum MacOSDropdownOption {
        public static let macOS26AppleSilicon = "macOS 26+ (Apple Silicon - M1/M2/M3/M4)"
        public static let macOS15AppleSilicon = "macOS 15 Sequoia (Apple Silicon)"
        public static let macOS15Intel = "macOS 15 Sequoia (Intel)"
        public static let macOS14AppleSilicon = "macOS 14 Sonoma (Apple Silicon)"
        public static let macOS14Intel = "macOS 14 Sonoma (Intel)"
        public static let other = "Other (Specify in description)"
    }

    public static var repositoryURL: URL {
        makeGitHubURL(path: "/\(UpdateChecker.repositoryOwner)/\(UpdateChecker.repositoryName)")
    }

    public static var userGuideURL: URL {
        repositoryBlobURL(relativePath: "docs/USER_GUIDE.md")
    }

    public static var supportFAQURL: URL {
        repositoryBlobURL(relativePath: "SUPPORT.md")
    }

    public static var permissionsGuideURL: URL {
        repositoryBlobURL(relativePath: "docs/PERMISSIONS_GUIDE.md")
    }

    /// True when the current binary is compiled for Apple Silicon (`arm64`).
    public static var isRunningOnAppleSilicon: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// Maps a macOS major version and CPU architecture to the exact `macos_version` dropdown
    /// string in `.github/ISSUE_TEMPLATE/bug_report.yml`.
    public static func macOSDropdownValue(
        majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        isAppleSilicon: Bool = isRunningOnAppleSilicon
    ) -> String {
        switch (majorVersion, isAppleSilicon) {
        case (26..., true):
            return MacOSDropdownOption.macOS26AppleSilicon
        case (15, true):
            return MacOSDropdownOption.macOS15AppleSilicon
        case (15, false):
            return MacOSDropdownOption.macOS15Intel
        case (14, true):
            return MacOSDropdownOption.macOS14AppleSilicon
        case (14, false):
            return MacOSDropdownOption.macOS14Intel
        default:
            return MacOSDropdownOption.other
        }
    }

    /// Returns the running bundle's version string when available.
    public static func currentAppVersionString(bundle: Bundle = .main) -> String? {
        if let parsed = AppVersion.current(bundle: bundle) {
            return parsed.rawValue
        }
        guard let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Builds a pre-filled GitHub issue URL targeting `.github/ISSUE_TEMPLATE/bug_report.yml`.
    ///
    /// Query item keys match the form field IDs (`version`, `macos_version`, `target_app`,
    /// `additional_context`). `additionalContext` is capped to `maximumAdditionalContextCharacters`
    /// so diagnostic reports cannot overflow browser or GitHub URL limits.
    public static func bugReportURL(
        appVersion: String? = currentAppVersionString(),
        macOSVersion: String = macOSDropdownValue(),
        targetApp: String? = nil,
        additionalContext: String? = nil
    ) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/\(UpdateChecker.repositoryOwner)/\(UpdateChecker.repositoryName)/issues/new"

        var items = [URLQueryItem(name: "template", value: "bug_report.yml")]
        if let version = sanitizedQueryValue(appVersion, maxLength: maximumFieldCharacters) {
            items.append(URLQueryItem(name: "version", value: version))
        }
        if let macOS = sanitizedQueryValue(macOSVersion, maxLength: maximumFieldCharacters) {
            items.append(URLQueryItem(name: "macos_version", value: macOS))
        }
        if let target = sanitizedQueryValue(targetApp, maxLength: maximumFieldCharacters) {
            items.append(URLQueryItem(name: "target_app", value: target))
        }
        if let context = sanitizedQueryValue(additionalContext, maxLength: maximumAdditionalContextCharacters) {
            items.append(URLQueryItem(name: "additional_context", value: context))
        }
        components.queryItems = items

        return components.url ?? repositoryURL
    }

    // MARK: - Private

    private static func repositoryBlobURL(relativePath: String) -> URL {
        makeGitHubURL(
            path: "/\(UpdateChecker.repositoryOwner)/\(UpdateChecker.repositoryName)/blob/\(defaultBranch)/\(relativePath)"
        )
    }

    private static func makeGitHubURL(path: String) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = path
        if let url = components.url {
            return url
        }
        return URL(string: "https://github.com")!
    }

    private static func sanitizedQueryValue(_ value: String?, maxLength: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxLength > 0 else { return nil }
        guard trimmed.count > maxLength else { return trimmed }
        if maxLength == 1 {
            return "…"
        }
        return String(trimmed.prefix(maxLength - 1)) + "…"
    }
}
