import Foundation

/// Records which classification tier resolved an `AppIntentContext`.
public enum AppIntentResolutionSource: String, Sendable, Codable, Equatable {
    case appRuleOverride
    case legacyVoiceOverride
    case browserURL
    case bundleID
    case fallback
}

/// Resolved writing-surface context carried across AI action ranking and transform pipelines.
public struct AppIntentContext: Sendable, Codable, Equatable {
    public let bundleID: String?
    public let browserURL: String?
    public let profile: AppIntentProfile
    public let source: AppIntentResolutionSource

    public init(
        bundleID: String?,
        browserURL: String?,
        profile: AppIntentProfile,
        source: AppIntentResolutionSource
    ) {
        self.bundleID = bundleID
        self.browserURL = browserURL
        self.profile = profile
        self.source = source
    }

    public static let neutral = AppIntentContext(
        bundleID: nil,
        browserURL: nil,
        profile: .neutral,
        source: .fallback
    )
}

/// Unified app-surface classifier shared by Voice dictation and AI transforms.
///
/// Evaluation order (strict):
/// 1. `AppRuleStore` per-app `aiIntentProfile` override
/// 2. Legacy `VoicePreferences.perAppToneOverrides` fallback
/// 3. `BrowserURLBridge` active tab URL host rules
/// 4. Native macOS bundle ID rules (email, chat, AI clients, code editors, docs)
/// 5. `.neutral` fallback
public enum AppIntentClassifier {

    /// Classifies an active target using explicit dependencies for deterministic testing.
    public static func classify(
        bundleID: String?,
        browserURL: String? = nil,
        appRuleStore: AppRuleStore = .shared,
        legacyToneOverrides: [String: String]? = nil
    ) -> AppIntentContext {
        let normalizedBundleID = normalizedIdentifier(bundleID)
        let normalizedURL = normalizedIdentifier(browserURL)

        if let normalizedBundleID,
           let ruleProfile = appRuleStore.aiIntentProfile(for: normalizedBundleID) {
            return AppIntentContext(
                bundleID: normalizedBundleID,
                browserURL: normalizedURL,
                profile: ruleProfile,
                source: .appRuleOverride
            )
        }

        let overrides = legacyToneOverrides ?? VoicePreferences.perAppToneOverrides
        if let normalizedBundleID,
           let legacyTone = legacyToneOverride(for: normalizedBundleID, in: overrides) {
            return AppIntentContext(
                bundleID: normalizedBundleID,
                browserURL: normalizedURL,
                profile: AppIntentProfile(toneCategory: legacyTone),
                source: .legacyVoiceOverride
            )
        }

        if let normalizedURL,
           let urlProfile = profile(forBrowserURL: normalizedURL) {
            return AppIntentContext(
                bundleID: normalizedBundleID,
                browserURL: normalizedURL,
                profile: urlProfile,
                source: .browserURL
            )
        }

        if let normalizedBundleID {
            let nativeProfile = profile(forBundleID: normalizedBundleID)
            if nativeProfile != .neutral {
                return AppIntentContext(
                    bundleID: normalizedBundleID,
                    browserURL: normalizedURL,
                    profile: nativeProfile,
                    source: .bundleID
                )
            }
        }

        return AppIntentContext(
            bundleID: normalizedBundleID,
            browserURL: normalizedURL,
            profile: .neutral,
            source: .fallback
        )
    }

    /// Resolves a default `AppIntentProfile` from a native macOS bundle identifier.
    public static func profile(forBundleID bundleID: String?) -> AppIntentProfile {
        guard let normalized = normalizedIdentifier(bundleID)?.lowercased() else {
            return .neutral
        }

        if emailBundleIDs.contains(normalized) {
            return .email
        }
        if workChatBundleIDs.contains(normalized) {
            return .workChat
        }
        if personalChatBundleIDs.contains(normalized) {
            return .personalChat
        }
        if aiClientBundleIDs.contains(normalized) {
            return .aiClient
        }
        if codeBundleIDs.contains(normalized) || normalized.hasPrefix("com.jetbrains.") {
            return .code
        }
        if docsBundleIDs.contains(normalized) {
            return .docs
        }
        return .neutral
    }

    /// Resolves an `AppIntentProfile` from a browser URL's host (and path when needed),
    /// returning `nil` when the URL does not match a known web app surface.
    public static func profile(forBrowserURL rawURL: String?) -> AppIntentProfile? {
        guard let rawURL = normalizedIdentifier(rawURL) else { return nil }
        let parsed = URL(string: rawURL) ?? URL(string: "https://\(rawURL)")
        guard let host = parsed?.host?.lowercased(), !host.isEmpty else { return nil }
        let path = parsed?.path.lowercased() ?? ""

        if matchesAnyHost(host, in: aiClientHosts) {
            return .aiClient
        }
        if matchesAnyHost(host, in: emailHosts)
            || (matchesHost(host, domain: "icloud.com") && path.hasPrefix("/mail")) {
            return .email
        }
        if matchesAnyHost(host, in: workChatHosts) {
            return .workChat
        }
        if matchesAnyHost(host, in: personalChatHosts) {
            return .personalChat
        }
        if matchesAnyHost(host, in: codeHosts) {
            return .code
        }
        if matchesAnyHost(host, in: docsHosts)
            || (matchesHost(host, domain: "atlassian.net") && path.hasPrefix("/wiki")) {
            return .docs
        }
        return nil
    }

    // MARK: - Private Rules

    private static func normalizedIdentifier(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func legacyToneOverride(
        for bundleID: String,
        in overrides: [String: String]
    ) -> ToneCategory? {
        if let exactRaw = overrides[bundleID], let tone = ToneCategory(rawValue: exactRaw) {
            return tone
        }
        if let matched = overrides.first(where: {
            $0.key.caseInsensitiveCompare(bundleID) == .orderedSame
        })?.value {
            return ToneCategory(rawValue: matched)
        }
        return nil
    }

    private static func matchesAnyHost(_ host: String, in domains: Set<String>) -> Bool {
        domains.contains { matchesHost(host, domain: $0) }
    }

    private static func matchesHost(_ host: String, domain: String) -> Bool {
        host == domain || host.hasSuffix("." + domain)
    }

    private static let emailBundleIDs: Set<String> = [
        "com.apple.mail",
        "com.google.gmail",
        "com.readdle.smartemail-mac",
        "com.superhuman.electron",
        "com.microsoft.outlook",
        "com.freron.mailmate",
        "com.mimestream.mimestream",
        "com.postbox-inc.postbox",
        "org.mozilla.thunderbird"
    ]

    private static let workChatBundleIDs: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "com.microsoft.teams2",
        "com.microsoft.teams",
        "com.hnc.discord",
        "ru.keepcoder.telegram",
        "net.whatsapp.whatsapp",
        "com.facebook.archon",
        "us.zoom.xos"
    ]

    private static let personalChatBundleIDs: Set<String> = [
        "com.apple.mobilesms",
        "org.whispersystems.signal-desktop"
    ]

    private static let aiClientBundleIDs: Set<String> = [
        "com.anthropic.claudefordesktop",
        "com.openai.chat",
        "com.todesktop.230313mzl4w4u92",
        "com.cursor.cursor",
        "com.exafunction.windsurf",
        "ai.perplexity.mac"
    ]

    private static let codeBundleIDs: Set<String> = [
        "com.apple.terminal",
        "com.apple.dt.xcode",
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "com.jetbrains.intellij",
        "com.sublimetext.4",
        "dev.zed.zed",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "com.panic.nova",
        "com.barebones.bbedit"
    ]

    private static let docsBundleIDs: Set<String> = [
        "notion.id",
        "com.apple.notes",
        "com.apple.iwork.pages",
        "com.microsoft.word",
        "md.obsidian",
        "com.craft.craft",
        "net.shinyfrog.bear",
        "com.ulyssesapp.mac",
        "abnerworks.typora",
        "com.linear"
    ]

    private static let aiClientHosts: Set<String> = [
        "chatgpt.com",
        "chat.openai.com",
        "claude.ai",
        "gemini.google.com",
        "aistudio.google.com",
        "perplexity.ai",
        "poe.com",
        "copilot.microsoft.com",
        "grok.com",
        "chat.deepseek.com",
        "chat.mistral.ai"
    ]

    private static let emailHosts: Set<String> = [
        "mail.google.com",
        "outlook.live.com",
        "outlook.office.com",
        "outlook.office365.com",
        "mail.yahoo.com",
        "mail.proton.me",
        "mail.protonmail.com",
        "fastmail.com",
        "mail.hey.com",
        "app.superhuman.com"
    ]

    private static let workChatHosts: Set<String> = [
        "app.slack.com",
        "slack.com",
        "teams.microsoft.com",
        "teams.live.com",
        "discord.com",
        "chat.google.com",
        "app.element.io"
    ]

    private static let personalChatHosts: Set<String> = [
        "messenger.com",
        "messages.google.com",
        "web.whatsapp.com",
        "web.telegram.org"
    ]

    private static let codeHosts: Set<String> = [
        "github.com",
        "gitlab.com",
        "bitbucket.org",
        "codepen.io",
        "codesandbox.io",
        "stackblitz.com",
        "replit.com",
        "vscode.dev",
        "github.dev",
        "colab.research.google.com"
    ]

    private static let docsHosts: Set<String> = [
        "docs.google.com",
        "notion.so",
        "notion.site",
        "coda.io",
        "quip.com",
        "paper.dropbox.com",
        "craft.do",
        "overleaf.com",
        "linear.app"
    ]
}
