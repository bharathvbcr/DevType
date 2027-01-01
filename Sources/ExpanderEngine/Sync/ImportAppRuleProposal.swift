import Foundation

extension SnippetImporter {
    /// Structured proposal parsed from an Espanso `config/*.yml` app-specific rule.
    ///
    /// Surfaced in the App Rules tab of `SnippetImportPreviewSheet` so the user can inspect
    /// target apps, regex window-title filters, activated `match/_*.yml` files, bind unresolved
    /// `filter_exec` / `filter_class` patterns to macOS bundle IDs, and toggle per-rule global
    /// `AppMuteStore` mutes before commit.
    public struct AppRuleProposal: Equatable, Identifiable, Sendable {
        public enum ResolutionStatus: Equatable, Sendable {
            /// Target apps resolved cleanly to bundle IDs (or rule is window-title-only).
            case resolved
            /// `filter_exec` or `filter_class` could not be mapped unambiguously to a macOS bundle ID.
            case unresolved
            /// User explicitly chose to skip this rule in the preview workbench.
            case skipped
            /// Rule's regex was unsupported by `LinearRegex` (e.g. lookaround) and skipped.
            case unsupportedRegex
        }

        public let id: UUID
        /// Config filename (e.g. `vscode.yml`), never a full private filesystem path.
        public let configName: String
        /// Raw Espanso `filter_exec` regex pattern, if declared.
        public let filterExec: String?
        /// Raw Espanso `filter_class` regex pattern, if declared.
        public let filterClass: String?
        /// Validated `LinearRegex`-compatible `filter_title` regex pattern, if declared.
        public let filterTitleRegex: String?
        /// True when the Espanso config declares `enable: false`.
        public let disablesExpansion: Bool
        /// Resolved or user-bound macOS bundle identifiers.
        public let resolvedBundleIDs: [String]
        /// Basenames/relative names of `match/_*.yml` files activated by this config's
        /// `extra_includes` / `includes` (never full private filesystem paths).
        public let activatedMatchFiles: [String]
        /// Names of `SnippetGroup` entries in the import plan scoped by this rule.
        public let affectedGroupNames: [String]
        /// Current resolution state of this rule.
        public let status: ResolutionStatus
        /// When `disablesExpansion == true`, controls whether commit adds `resolvedBundleIDs`
        /// globally to `AppMuteStore.shared` (`true`) or restricts them to imported groups (`false`).
        public let applyGlobalMute: Bool

        public init(
            id: UUID = UUID(),
            configName: String,
            filterExec: String? = nil,
            filterClass: String? = nil,
            filterTitleRegex: String? = nil,
            disablesExpansion: Bool = false,
            resolvedBundleIDs: [String] = [],
            activatedMatchFiles: [String] = [],
            affectedGroupNames: [String] = [],
            status: ResolutionStatus = .resolved,
            applyGlobalMute: Bool = false
        ) {
            self.id = id
            self.configName = configName
            self.filterExec = filterExec
            self.filterClass = filterClass
            self.filterTitleRegex = filterTitleRegex
            self.disablesExpansion = disablesExpansion
            self.resolvedBundleIDs = resolvedBundleIDs
            self.activatedMatchFiles = activatedMatchFiles
            self.affectedGroupNames = affectedGroupNames
            self.status = status
            self.applyGlobalMute = applyGlobalMute
        }

        /// True when this rule can be toggled for global `AppRuleStore` muting on commit
        /// (either a bundle-ID app mute or a window-title context rule).
        public var canApplyGlobalMute: Bool {
            disablesExpansion
                && status == .resolved
                && (!resolvedBundleIDs.isEmpty || !(filterTitleRegex?.isEmpty ?? true))
        }

        /// True when this rule requires or accepts interactive bundle-ID binding.
        public var hasAppFilter: Bool {
            !(filterExec?.isEmpty ?? true) || !(filterClass?.isEmpty ?? true)
        }
    }

    /// User remediation applied to a single `AppRuleProposal` inside `SnippetImportPreviewSheet`.
    public struct AppRuleRemediation: Equatable, Sendable {
        /// User-bound macOS bundle IDs replacing an unresolved `filter_exec` / `filter_class` filter.
        public var boundBundleIDs: [String]?
        /// User explicitly skipped this rule.
        public var isSkipped: Bool
        /// User override for whether an `enable: false` rule applies globally to `AppMuteStore`.
        public var applyGlobalMute: Bool?

        public init(
            boundBundleIDs: [String]? = nil,
            isSkipped: Bool = false,
            applyGlobalMute: Bool? = nil
        ) {
            self.boundBundleIDs = boundBundleIDs
            self.isSkipped = isSkipped
            self.applyGlobalMute = applyGlobalMute
        }
    }
}

/// Deterministic resolver mapping unambiguous Espanso `filter_exec` / `filter_class` values
/// to macOS bundle identifiers. Ambiguous or custom-path executables (such as `"wezterm"`)
/// remain unresolved so the user can bind them interactively in the App Rules workbench.
public enum EspansoAppResolver {
    private static let knownBundleIDsByToken: [String: String] = [
        "code": "com.microsoft.VSCode",
        "vscode": "com.microsoft.VSCode",
        "visual studio code": "com.microsoft.VSCode",
        "chrome": "com.google.Chrome",
        "google chrome": "com.google.Chrome",
        "safari": "com.apple.Safari",
        "firefox": "org.mozilla.firefox",
        "slack": "com.tinyspeck.slackmacgap",
        "terminal": "com.apple.Terminal",
        "iterm": "com.googlecode.iterm2",
        "iterm2": "com.googlecode.iterm2",
        "xcode": "com.apple.dt.Xcode",
        "notes": "com.apple.Notes",
        "mail": "com.apple.mail",
        "obsidian": "md.obsidian",
        "notion": "notion.id",
        "arc": "company.thebrowser.Browser",
        "cursor": "com.todesktop.230313mzl4w4u92",
        "warp": "dev.warp.Warp-Stable",
        "ghostty": "com.mitchellh.ghostty",
        "alacritty": "org.alacritty",
        "kitty": "net.kovidgoyal.kitty",
        "zed": "dev.zed.Zed",
        "figma": "com.figma.Desktop",
        "linear": "com.linear",
        "discord": "com.hnc.Discord",
        "messages": "com.apple.MobileSMS",
        "textedit": "com.apple.TextEdit"
    ]

    /// Attempts to resolve an Espanso `filter_exec` or `filter_class` pattern to a macOS bundle ID.
    /// Returns `nil` when the pattern is ambiguous, uses complex regex syntax, or refers to an
    /// unknown/custom-path app so the preview workbench can prompt the user to bind it.
    public static func resolveBundleID(filterExec: String?, filterClass: String?) -> String? {
        if let filterClass, let resolved = resolveSingleToken(filterClass) {
            return resolved
        }
        if let filterExec, let resolved = resolveSingleToken(filterExec) {
            return resolved
        }
        return nil
    }

    private static func resolveSingleToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip common regex anchors (`^`, `$`) and escaped dots (`\.`) when checking literal IDs.
        var candidate = trimmed
        if candidate.hasPrefix("^") { candidate.removeFirst() }
        if candidate.hasSuffix("$") { candidate.removeLast() }
        let unescaped = candidate.replacingOccurrences(of: "\\.", with: ".")

        // Reject complex regex metacharacters — those cannot map unambiguously to a single bundle ID.
        let regexMetas = CharacterSet(charactersIn: "|()[]*+?{}\\")
        if unescaped.rangeOfCharacter(from: regexMetas) != nil {
            return nil
        }

        // Exact reverse-DNS bundle identifier (e.g. `com.microsoft.VSCode`, `md.obsidian`).
        if looksLikeBundleIdentifier(unescaped) {
            return unescaped
        }

        // Extract `.app` bundle name from a macOS executable path like
        // `/Applications/Visual Studio Code.app/Contents/MacOS/Electron`.
        if let appName = extractAppBundleName(from: unescaped),
           let mapped = knownBundleIDsByToken[appName.lowercased()] {
            return mapped
        }

        // Plain well-known app token (e.g. `Slack`, `Terminal`, `Code`).
        let lastComponent = (unescaped as NSString).lastPathComponent
        let normalized = lastComponent
            .replacingOccurrences(of: ".app", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return knownBundleIDsByToken[normalized]
    }

    private static func looksLikeBundleIdentifier(_ value: String) -> Bool {
        guard !value.contains("/"), !value.contains(" "), value.contains(".") else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        return parts.allSatisfy { segment in
            !segment.isEmpty && segment.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }

    private static func extractAppBundleName(from path: String) -> String? {
        let components = (path as NSString).pathComponents
        for component in components where component.lowercased().hasSuffix(".app") {
            let name = String(component.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return nil
    }
}
