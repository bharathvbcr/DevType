import Foundation

/// Single declarative source of truth for macOS host-application compatibility metadata.
///
/// Unifies bundle-ID rules previously duplicated across `AXWriteCapabilityStore`,
/// `InjectTiming`, `AXContextChecker`, and `BrowserURLBridge`:
/// - synthetic paste swallowing (VS Code family and Electron forks),
/// - post-paste settle host classes (Chromium, Electron, Safari, Firefox, Office, JetBrains, Zed),
/// - dedicated terminal emulators and IDEs with integrated terminals,
/// - browser URL resolution strategies (Apple Events vs. off-tap AX fallback) and PWA detection.
public enum HostCompatibilityRegistry {
    /// Case-insensitive bundle-ID matcher evaluated against a canonicalized bundle ID.
    public enum BundleMatcher: Equatable, Sendable {
        case exact(String)
        case prefix(String)

        func matches(lowerBundleID: String) -> Bool {
            switch self {
            case .exact(let target):
                return lowerBundleID == target
            case .prefix(let prefix):
                return lowerBundleID.hasPrefix(prefix)
            }
        }
    }

    /// URL resolution tier for a recognized browser or installed web app.
    public enum BrowserURLStrategy: Equatable, Sendable {
        /// Supports macOS Apple Events active-tab URL queries (Safari/WebKit or Chromium dialect).
        case appleEvents
        /// No Apple Events tab-URL dictionary (e.g. Firefox, Zen) or standalone web app shell;
        /// resolve via bounded off-tap Accessibility `AXURL` / address-bar lookup.
        case accessibilityFallback
    }

    /// Declarative browser metadata stored inside a `HostProfile`.
    public struct BrowserProfile: Equatable, Sendable {
        public let browser: BrowserURLBridge.SupportedBrowser
        public let urlStrategy: BrowserURLStrategy

        public init(
            browser: BrowserURLBridge.SupportedBrowser,
            urlStrategy: BrowserURLStrategy
        ) {
            self.browser = browser
            self.urlStrategy = urlStrategy
        }
    }

    /// Declarative capability profile for one host family or application.
    public struct HostProfile: Equatable, Sendable {
        public let id: String
        public let matchers: [BundleMatcher]
        public let swallowsSyntheticPaste: Bool
        public let postPasteHostClass: InjectTiming.PostPasteHostClass?
        public let isTerminal: Bool
        public let isIDE: Bool
        public let browser: BrowserProfile?

        public init(
            id: String,
            matchers: [BundleMatcher],
            swallowsSyntheticPaste: Bool = false,
            postPasteHostClass: InjectTiming.PostPasteHostClass? = nil,
            isTerminal: Bool = false,
            isIDE: Bool = false,
            browser: BrowserProfile? = nil
        ) {
            self.id = id
            self.matchers = matchers
            self.swallowsSyntheticPaste = swallowsSyntheticPaste
            self.postPasteHostClass = postPasteHostClass
            self.isTerminal = isTerminal
            self.isIDE = isIDE
            self.browser = browser
        }

        func matches(lowerBundleID: String) -> Bool {
            matchers.contains { $0.matches(lowerBundleID: lowerBundleID) }
        }
    }

    // MARK: - Installed Web App (PWA) Detection & Canonicalization

    private static let safariWebAppPrefix = "com.apple.Safari.WebApp."

    /// Returns `true` when `bundleID` identifies an installed Chromium PWA
    /// (`<browser-bundle-id>.app.<32 a-p chars>`) or a macOS Safari Web App
    /// (`com.apple.Safari.WebApp.<UUID>`).
    public static func isInstalledWebApp(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return canonicalBundleID(bundleID) != bundleID
    }

    /// Collapses a Chromium installed web app (`<browser>.app.<32 a-p>`) or Safari Web App
    /// (`com.apple.Safari.WebApp.<UUID>`) to its host browser's bundle ID.
    public static func canonicalBundleID(_ bundleID: String) -> String {
        if bundleID.hasPrefix(safariWebAppPrefix),
           UUID(uuidString: String(bundleID.dropFirst(safariWebAppPrefix.count))) != nil {
            return "com.apple.Safari"
        }

        guard let marker = bundleID.range(of: ".app.", options: .backwards),
              marker.lowerBound != bundleID.startIndex else {
            return bundleID
        }
        let suffix = bundleID[marker.upperBound...]
        guard suffix.count == 32, suffix.allSatisfy({ $0 >= "a" && $0 <= "p" }) else {
            return bundleID
        }
        return String(bundleID[..<marker.lowerBound])
    }

    // MARK: - Declarative Host Table

    /// Ordered declarative host profiles. More specific rules appear before broad family prefixes
    /// (for example, Cursor's exact ToDesktop bundle ID appears before the generic `com.todesktop.`
    /// Electron prefix).
    public static let profiles: [HostProfile] = [

        // MARK: VS Code Family & Forks (swallow synthetic ⌘V, Electron timing, integrated terminal)

        HostProfile(
            id: "cursor",
            matchers: [.exact("com.todesktop.230313mzl4w4u92")],
            swallowsSyntheticPaste: true,
            postPasteHostClass: .electron,
            isIDE: true
        ),
        HostProfile(
            id: "vscode",
            matchers: [
                .prefix("com.microsoft.vscode"),
                .prefix("com.visualstudio.code")
            ],
            swallowsSyntheticPaste: true,
            postPasteHostClass: .electron,
            isIDE: true
        ),
        HostProfile(
            id: "windsurf",
            matchers: [
                .prefix("com.exafunction.windsurf"),
                .prefix("com.codeium.windsurf")
            ],
            swallowsSyntheticPaste: true,
            postPasteHostClass: .electron,
            isIDE: true
        ),
        HostProfile(
            id: "vscodium",
            matchers: [
                .exact("com.vscodium"),
                .prefix("com.vscodium.")
            ],
            swallowsSyntheticPaste: true,
            postPasteHostClass: .electron,
            isIDE: true
        ),
        HostProfile(
            id: "antigravity",
            matchers: [
                .exact("com.google.antigravity"),
                .prefix("com.google.antigravity.")
            ],
            swallowsSyntheticPaste: true,
            postPasteHostClass: .electron,
            isIDE: true
        ),

        // MARK: Native & JVM IDEs

        HostProfile(
            id: "jetbrains",
            matchers: [
                .prefix("com.jetbrains."),
                .exact("com.google.android.studio")
            ],
            postPasteHostClass: .jetbrains,
            isIDE: true
        ),
        HostProfile(
            id: "zed",
            matchers: [.prefix("dev.zed.zed")],
            postPasteHostClass: .zed,
            isIDE: true
        ),
        HostProfile(
            id: "native-ides",
            matchers: [
                .exact("com.apple.dt.xcode"),
                .prefix("com.apple.dt.xcode."),
                .prefix("com.sublimetext."),
                .exact("com.panic.nova"),
                .prefix("com.panic.nova."),
                .prefix("org.rstudio."),
                .prefix("com.rstudio."),
                .prefix("dev.vbcr.waylode"),
                .prefix("dev.vbcr.gitpulse"),
                .exact("com.gitpulse.desktop"),
                .prefix("com.gitpulse.desktop.")
            ],
            isIDE: true
        ),

        // MARK: Dedicated Terminals

        HostProfile(
            id: "terminals",
            matchers: [
                .exact("com.apple.terminal"),
                .exact("com.googlecode.iterm2"),
                .exact("com.mitchellh.ghostty"),
                .exact("net.kovidgoyal.kitty"),
                .exact("io.alacritty"),
                .exact("org.alacritty"),
                .exact("com.github.wez.wezterm"),
                .exact("dev.warp.warp-stable"),
                .exact("dev.warp.warp"),
                .exact("co.zeit.hyper"),
                .exact("org.tabby"),
                .exact("com.raphaelamorim.rio"),
                .exact("org.contourterminal.contour"),
                .exact("com.cmuxterm.app")
            ],
            isTerminal: true
        ),

        // MARK: Browsers — WebKit & Chromium (Accessibility URL Resolution)

        HostProfile(
            id: "safari",
            matchers: [
                .exact("com.apple.safari"),
                .exact("com.apple.safaritechnologypreview")
            ],
            postPasteHostClass: .safari,
            browser: BrowserProfile(browser: .safari, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "orion",
            matchers: [
                .exact("com.kagi.orion"),
                .prefix("com.kagi.orion.")
            ],
            postPasteHostClass: .safari,
            browser: BrowserProfile(browser: .orion, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "chrome",
            matchers: [
                .exact("com.google.chrome"),
                .prefix("com.google.chrome.")
            ],
            postPasteHostClass: .chromium,
            browser: BrowserProfile(browser: .chrome, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "arc",
            matchers: [.exact("company.thebrowser.browser")],
            postPasteHostClass: .chromium,
            browser: BrowserProfile(browser: .arc, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "brave",
            matchers: [
                .exact("com.brave.browser"),
                .prefix("com.brave.browser.")
            ],
            postPasteHostClass: .chromium,
            browser: BrowserProfile(browser: .brave, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "edge",
            matchers: [
                .exact("com.microsoft.edgemac"),
                .prefix("com.microsoft.edgemac.")
            ],
            postPasteHostClass: .chromium,
            browser: BrowserProfile(browser: .edge, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "vivaldi",
            matchers: [
                .exact("com.vivaldi.vivaldi"),
                .prefix("com.vivaldi.vivaldi.")
            ],
            postPasteHostClass: .chromium,
            browser: BrowserProfile(browser: .vivaldi, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "opera",
            matchers: [
                .exact("com.operasoftware.opera"),
                .prefix("com.operasoftware.opera.")
            ],
            postPasteHostClass: .chromium,
            browser: BrowserProfile(browser: .opera, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "chromium-oss",
            matchers: [.exact("org.chromium.chromium")],
            postPasteHostClass: .chromium
        ),

        // MARK: Browsers — Tier 2 (Accessibility Fallback)

        HostProfile(
            id: "firefox",
            matchers: [
                .exact("org.mozilla.firefox"),
                .prefix("org.mozilla.firefox"),
                .exact("org.mozilla.nightly"),
                .prefix("org.mozilla.")
            ],
            postPasteHostClass: .firefox,
            browser: BrowserProfile(browser: .firefox, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "zen",
            matchers: [
                .exact("app.zen-browser.zen"),
                .prefix("app.zen-browser.")
            ],
            postPasteHostClass: .firefox,
            browser: BrowserProfile(browser: .zen, urlStrategy: .accessibilityFallback)
        ),
        HostProfile(
            id: "tor",
            matchers: [.prefix("org.torproject.")],
            postPasteHostClass: .firefox
        ),

        // MARK: Electron Apps (non-paste-swallowing)

        HostProfile(
            id: "electron-apps",
            matchers: [
                .exact("com.tinyspeck.slackmacgap"),
                .exact("com.hnc.discord"),
                .exact("com.facebook.archon"),
                .exact("net.whatsapp.whatsapp"),
                .prefix("net.whatsapp.whatsapp."),
                .exact("com.microsoft.teams"),
                .exact("com.microsoft.teams2"),
                .exact("com.github.githubapp"),
                .exact("com.github.githubclient"),
                .exact("com.anthropic.claudefordesktop"),
                .exact("notion.id"),
                .exact("com.linear"),
                .exact("md.obsidian"),
                .prefix("com.todesktop."),
                .prefix("com.electron.")
            ],
            postPasteHostClass: .electron
        ),

        // MARK: Office Suites

        HostProfile(
            id: "office",
            matchers: [
                .exact("com.microsoft.word"),
                .exact("com.microsoft.excel"),
                .exact("com.microsoft.powerpoint"),
                .exact("com.microsoft.outlook"),
                .exact("com.microsoft.onenote.mac"),
                .prefix("org.libreoffice."),
                .prefix("org.openoffice."),
                .prefix("com.kingsoft.wpsoffice.")
            ],
            postPasteHostClass: .office
        )
    ]

    // MARK: - Queries

    private static func normalizedLowerBundleID(_ rawBundleID: String?) -> String? {
        guard let rawBundleID, !rawBundleID.isEmpty, rawBundleID != "nil" else { return nil }
        return canonicalBundleID(rawBundleID).lowercased()
    }

    /// Returns the first matching `HostProfile` for `bundleID` (after PWA canonicalization).
    public static func profile(for bundleID: String?) -> HostProfile? {
        guard let lower = normalizedLowerBundleID(bundleID) else { return nil }
        return profiles.first { $0.matches(lowerBundleID: lower) }
    }

    /// True when the editor binds ⌘V to `document.execCommand("paste")` and swallows synthetic
    /// clipboard pastes (VS Code, Cursor, Windsurf, VSCodium, Antigravity).
    public static func swallowsSyntheticPaste(bundleID: String) -> Bool {
        guard let lower = normalizedLowerBundleID(bundleID) else { return false }
        return profiles.contains { $0.swallowsSyntheticPaste && $0.matches(lowerBundleID: lower) }
    }

    /// Classifies `bundleID` into its built-in `InjectTiming.PostPasteHostClass`.
    public static func postPasteHostClass(for bundleID: String?) -> InjectTiming.PostPasteHostClass {
        guard let lower = normalizedLowerBundleID(bundleID) else { return .generic }
        for profile in profiles where profile.matches(lowerBundleID: lower) {
            if let hostClass = profile.postPasteHostClass {
                return hostClass
            }
        }
        return .generic
    }

    /// True for dedicated terminal emulators (including both `io.alacritty` and `org.alacritty`).
    public static func isTerminalBundleID(_ bundleID: String) -> Bool {
        guard let lower = normalizedLowerBundleID(bundleID) else { return false }
        return profiles.contains { $0.isTerminal && $0.matches(lowerBundleID: lower) }
    }

    /// True for IDEs that host integrated terminals (excluding dedicated terminal emulators).
    public static func isIDEBundleID(_ bundleID: String) -> Bool {
        guard let lower = normalizedLowerBundleID(bundleID) else { return false }
        if isTerminalBundleID(bundleID) { return false }
        // `com.todesktop.` covers Cursor and other Electron IDEs, matching legacy `AXContextChecker`.
        if lower.hasPrefix("com.todesktop.") { return true }
        return profiles.contains { $0.isIDE && $0.matches(lowerBundleID: lower) }
    }

    /// Browser descriptor for `bundleID` (after PWA canonicalization), or `nil` for non-browsers.
    /// Installed web apps (Chromium PWAs and Safari Web Apps) always override their URL strategy
    /// to `.accessibilityFallback` so DevType reads the PWA's own window rather than querying the
    /// parent browser's front window via Apple Events.
    public static func browserProfile(for bundleID: String?) -> BrowserProfile? {
        guard let rawBundleID = bundleID,
              let lower = normalizedLowerBundleID(rawBundleID) else {
            return nil
        }
        guard let matched = profiles.first(where: { $0.browser != nil && $0.matches(lowerBundleID: lower) }),
              let descriptor = matched.browser else {
            return nil
        }
        if isInstalledWebApp(rawBundleID) {
            return BrowserProfile(browser: descriptor.browser, urlStrategy: .accessibilityFallback)
        }
        return descriptor
    }
}
