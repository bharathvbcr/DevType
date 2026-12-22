import AppKit
import ApplicationServices
import Foundation

/// Cache key pairing a browser process ID with its active window title.
public struct BrowserURLCacheKey: Hashable, Sendable {
    public let processID: pid_t
    public let windowTitle: String

    public init(processID: pid_t, windowTitle: String) {
        self.processID = processID
        self.windowTitle = windowTitle
    }
}

/// Local-first browser URL resolver for supported macOS browsers and installed web apps.
///
/// All 10 supported browsers (Safari, Chrome, Arc, Brave, Edge, Vivaldi, Opera, Orion, Firefox,
/// Zen) and standalone installed web apps (Chromium PWAs and Safari Web Apps) resolve the active
/// tab URL via bounded, off-tap Accessibility (`AXWebArea` `AXURL` / address-bar) lookup so URL
/// scoping works with zero Apple Events entitlements or macOS Automation prompts.
///
/// Guardrails:
/// - Never executes Apple Events or Accessibility tree traversal on the `CGEventTap` thread.
/// - Snippet-scoped queries run only when an enabled URL-scoped snippet applies to the browser.
/// - AI web-app context queries run in `.nonPromptingAI` mode, checking `liveAutomationStatus(for:)`
///   without prompting and falling back to Tier 2 `liveAXQueryActiveURL` unless Automation is
///   already `.authorized`.
/// - Enforces a strict timeout, depth limit, and node visit cap on every query.
/// - Expires cache entries after `defaultCacheTTL` so SPA route changes do not serve stale URLs.
public final class BrowserURLBridge {
    public static let shared = BrowserURLBridge()

    /// Default timeout for blocking cold-miss URL verification on `processingQueue`.
    public static let defaultQueryTimeout: TimeInterval = 0.25
    /// Short TTL for cached `(processID, windowTitle) -> URL` entries so SPA navigations that
    /// keep the same window title expire promptly.
    public static let defaultCacheTTL: TimeInterval = 5.0
    /// Maximum cached `(processID, windowTitle) -> URL` entries retained in memory.
    public static let maxCacheEntries = 128
    /// Scripts allowed in flight at once: the one running plus one waiting. A caller past that
    /// bound gets `.timedOut` at once instead of queueing another script behind a stalled browser.
    public static let maxOutstandingScripts = 2
    /// Maximum BFS depth when traversing a browser window's Accessibility tree for `AXURL`.
    public static let maxAXSearchDepth = 8
    /// Maximum Accessibility nodes inspected during one bounded off-tap fallback lookup.
    public static let maxAXVisitedNodes = 80
    /// Maximum children inspected per Accessibility container during bounded BFS.
    private static let maxAXChildrenPerNode = 48

    /// Browsers supported for URL-scoped snippets across Tier 1 (Apple Events) and Tier 2 (AX).
    public enum SupportedBrowser: String, CaseIterable, Hashable, Sendable {
        case safari = "com.apple.Safari"
        case chrome = "com.google.Chrome"
        case arc = "company.thebrowser.Browser"
        case brave = "com.brave.Browser"
        case edge = "com.microsoft.edgemac"
        case vivaldi = "com.vivaldi.Vivaldi"
        case opera = "com.operasoftware.Opera"
        case orion = "com.kagi.orion"
        case firefox = "org.mozilla.firefox"
        case zen = "app.zen-browser.zen"

        public var bundleID: String { rawValue }

        public var displayName: String {
            switch self {
            case .safari: return "Safari"
            case .chrome: return "Google Chrome"
            case .arc: return "Arc"
            case .brave: return "Brave Browser"
            case .edge: return "Microsoft Edge"
            case .vivaldi: return "Vivaldi"
            case .opera: return "Opera"
            case .orion: return "Orion"
            case .firefox: return "Firefox"
            case .zen: return "Zen Browser"
            }
        }

        /// True when this browser exposes a native macOS Apple Events tab-URL dictionary.
        public var usesAppleEvents: Bool {
            switch self {
            case .safari, .chrome, .arc, .brave, .edge, .vivaldi, .opera, .orion:
                return true
            case .firefox, .zen:
                return false
            }
        }

        public init?(bundleID: String?) {
            guard let profile = HostCompatibilityRegistry.browserProfile(for: bundleID) else {
                return nil
            }
            self = profile.browser
        }

        var appleScriptSource: String? {
            switch self {
            case .safari, .orion:
                return """
                with timeout of 1 seconds
                    tell application id "\(rawValue)"
                        if (count of windows) > 0 then
                            return URL of current tab of front window
                        end if
                    end tell
                end timeout
                return ""
                """
            case .chrome, .arc, .brave, .edge, .vivaldi, .opera:
                return """
                with timeout of 1 seconds
                    tell application id "\(rawValue)"
                        if (count of windows) > 0 then
                            return URL of active tab of front window
                        end if
                    end tell
                end timeout
                return ""
                """
            case .firefox, .zen:
                return nil
            }
        }
    }

    /// Resolution tier chosen for a given frontmost bundle ID.
    public enum ResolutionStrategy: Equatable, Sendable {
        case appleEvents(SupportedBrowser)
        case accessibilityFallback(SupportedBrowser)
        case unsupported
    }

    /// Controls whether Tier 1 Apple Events may be invoked unconditionally for scriptable
    /// browsers or must stay strictly non-prompting and fall back to Tier 2 Accessibility.
    public enum ResolutionMode: Equatable, Sendable {
        /// Explicit URL-scoped snippet resolution: uses Tier 1 Apple Events for scriptable
        /// browsers and Tier 2 Accessibility for non-scriptable browsers and installed web apps.
        case snippetScoped
        /// Demand-driven AI web-app context: checks `automationStatus(for:)` without prompting,
        /// uses Tier 1 Apple Events only when `.authorized`, and falls back to Tier 2
        /// `liveAXQueryActiveURL` when Automation is `.notDetermined`, `.denied`, or unavailable.
        case nonPromptingAI
    }

    public enum AutomationPermissionStatus: Equatable, Sendable {
        case authorized
        case denied
        case notDetermined
        case notRunning
        case unsupported
    }

    public enum QueryResult: Equatable, Sendable {
        case url(String)
        case noActiveTab
        case permissionDenied
        case timedOut
        case unsupported
        case failed(String)

        public var resolvedURL: String? {
            if case .url(let value) = self { return value }
            return nil
        }
    }

    private struct CacheEntry {
        let url: String
        let storedAt: Date
    }

    private let lock = UnfairLock()
    private var cache: [BrowserURLCacheKey: CacheEntry] = [:]
    private var cacheOrder: [BrowserURLCacheKey] = []
    private var deniedBrowsers: Set<SupportedBrowser> = []
    private var inFlightKeys: Set<BrowserURLCacheKey> = []
    private var outstandingScripts = 0
    private var outstandingAXQueries = 0

    /// Concurrent queue for the callers that wait on a script or AX lookup, so `refreshAsync`
    /// never blocks its caller.
    private let queryQueue = DispatchQueue(
        label: "com.devtype.browser-url-bridge",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// One serial queue for every AppleScript. `NSAppleScript` is not safe to run concurrently,
    /// and a timed-out wait does not stop a script that is still running (AppleScript's own limit
    /// is 1 s), so a concurrent queue would add a thread for every keystroke that hits a stalled
    /// browser.
    private let scriptQueue = DispatchQueue(
        label: "com.devtype.browser-url-bridge.script",
        qos: .userInitiated
    )
    /// Dedicated serial off-tap queue for bounded Accessibility URL lookups.
    private let axQueue = DispatchQueue(
        label: "com.devtype.browser-url-bridge.ax",
        qos: .userInitiated
    )

    private let queryExecutor: (SupportedBrowser) -> QueryResult
    private let permissionProbe: (SupportedBrowser) -> AutomationPermissionStatus
    private let axURLResolver: (pid_t, TimeInterval) -> QueryResult
    private let processIDProvider: (String?) -> pid_t?
    private let cacheTTL: TimeInterval
    private let now: () -> Date

    public init(
        queryExecutor: @escaping (SupportedBrowser) -> QueryResult = BrowserURLBridge.liveQueryActiveTabURL,
        permissionProbe: @escaping (SupportedBrowser) -> AutomationPermissionStatus = BrowserURLBridge.liveAutomationStatus,
        axURLResolver: @escaping (pid_t, TimeInterval) -> QueryResult = BrowserURLBridge.liveAXQueryActiveURL,
        processIDProvider: ((String?) -> pid_t?)? = nil,
        cacheTTL: TimeInterval = BrowserURLBridge.defaultCacheTTL,
        now: @escaping () -> Date = Date.init
    ) {
        self.queryExecutor = queryExecutor
        self.permissionProbe = permissionProbe
        self.axURLResolver = axURLResolver
        self.processIDProvider = processIDProvider ?? Self.liveProcessID
        self.cacheTTL = max(0, cacheTTL)
        self.now = now
    }

    // MARK: - Strategy & Permission status (non-prompting)

    /// Returns the URL resolution tier for `bundleID` using `HostCompatibilityRegistry`.
    /// Installed web apps (Chromium PWAs, Safari Web Apps) always use `.accessibilityFallback`
    /// so DevType queries the PWA's own window instead of the parent browser's front window.
    public static func resolutionStrategy(for bundleID: String?) -> ResolutionStrategy {
        guard let profile = HostCompatibilityRegistry.browserProfile(for: bundleID) else {
            return .unsupported
        }
        switch profile.urlStrategy {
        case .appleEvents:
            return .appleEvents(profile.browser)
        case .accessibilityFallback:
            return .accessibilityFallback(profile.browser)
        }
    }

    /// Returns the macOS Automation TCC status for `browser` without prompting the user.
    public func automationStatus(for browser: SupportedBrowser) -> AutomationPermissionStatus {
        guard browser.usesAppleEvents else { return .unsupported }
        let probed = permissionProbe(browser)
        lock.withLock {
            if probed == .denied {
                deniedBrowsers.insert(browser)
            } else if probed == .authorized {
                deniedBrowsers.remove(browser)
            }
        }
        return probed
    }

    /// True when `bundleID` names a supported browser or installed web app whose URL can be
    /// resolved (and whose Automation permission has not been denied when using Apple Events in
    /// `.snippetScoped` mode). Fast, lock-only check safe to call on the `CGEventTap` thread.
    public func canResolveURL(
        for bundleID: String?,
        mode: ResolutionMode = .snippetScoped
    ) -> Bool {
        switch Self.resolutionStrategy(for: bundleID) {
        case .appleEvents(let browser):
            if mode == .nonPromptingAI {
                return true
            }
            return lock.withLock { !deniedBrowsers.contains(browser) }
        case .accessibilityFallback:
            return true
        case .unsupported:
            return false
        }
    }

    /// Clears a cached permission-denied flag (e.g. after the user updates System Settings).
    public func resetDeniedStatus(for browser: SupportedBrowser? = nil) {
        lock.withLock {
            if let browser {
                deniedBrowsers.remove(browser)
            } else {
                deniedBrowsers.removeAll()
            }
        }
    }

    // MARK: - Cache operations

    /// Fast O(1) memory cache read safe for the `CGEventTap` thread. Evicts and returns `nil`
    /// when the entry has exceeded `cacheTTL`.
    public func cachedURL(for key: BrowserURLCacheKey?) -> String? {
        guard let key else { return nil }
        let currentNow = now()
        return lock.withLock {
            guard let entry = cache[key] else { return nil }
            if currentNow.timeIntervalSince(entry.storedAt) > cacheTTL {
                cache.removeValue(forKey: key)
                cacheOrder.removeAll { $0 == key }
                return nil
            }
            return entry.url
        }
    }

    /// Fast bounded memory cache lookup for the most recent non-expired URL cached
    /// for `processID`, regardless of window title.
    public func cachedURL(forProcessID processID: pid_t) -> String? {
        guard processID > 0 else { return nil }
        let currentNow = now()
        return lock.withLock {
            for key in cacheOrder.reversed() where key.processID == processID {
                guard let entry = cache[key] else { continue }
                if currentNow.timeIntervalSince(entry.storedAt) <= cacheTTL {
                    return entry.url
                }
            }
            return nil
        }
    }

    /// Most recent non-expired URL cached for the running browser `bundleID`.
    public func cachedPageURL(for bundleID: String?) -> String? {
        guard canResolveURL(for: bundleID), let processID = processIDProvider(bundleID) else { return nil }
        return cachedURL(forProcessID: processID)
    }

    /// URL of the page `bundleID` is showing now. Unlike `resolveBlocking`, a warm cache is only
    /// the fallback: within its TTL the user may have moved to another page, and a privacy
    /// decision must follow the page that is open. Never call this on the `CGEventTap` thread.
    public func currentPageURL(
        for bundleID: String?,
        timeout: TimeInterval = defaultQueryTimeout
    ) -> String? {
        guard canResolveURL(for: bundleID), let processID = processIDProvider(bundleID) else { return nil }
        let result = executeAXWithTimeout(processID: processID, timeout: timeout)
        if case .url(let url) = result {
            return url
        }
        return cachedURL(forProcessID: processID)
    }

    private static func liveProcessID(for bundleID: String?) -> pid_t? {
        guard let bundleID else { return nil }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return (running.first(where: \.isActive) ?? running.first)?.processIdentifier
    }

    public func storeURL(_ url: String?, for key: BrowserURLCacheKey) {
        let currentNow = now()
        lock.withLock {
            if let url, !url.isEmpty {
                if cache[key] == nil {
                    cacheOrder.append(key)
                    if cacheOrder.count > Self.maxCacheEntries {
                        let evicted = cacheOrder.removeFirst()
                        cache.removeValue(forKey: evicted)
                    }
                }
                cache[key] = CacheEntry(url: url, storedAt: currentNow)
            } else {
                cache.removeValue(forKey: key)
                cacheOrder.removeAll { $0 == key }
            }
        }
    }

    public func invalidate(processID: pid_t) {
        lock.withLock {
            cache = cache.filter { $0.key.processID != processID }
            cacheOrder.removeAll { $0.processID == processID }
        }
    }

    public func invalidateAll() {
        lock.withLock {
            cache.removeAll()
            cacheOrder.removeAll()
        }
    }

    // MARK: - Background & bounded queries

    /// Refreshes the active tab URL asynchronously on `queryQueue` and caches it under `key`.
    /// Coalesces duplicate in-flight queries for the same `(processID, windowTitle)`.
    public func refreshAsync(
        key: BrowserURLCacheKey,
        bundleID: String?,
        mode: ResolutionMode = .snippetScoped,
        timeout: TimeInterval = defaultQueryTimeout,
        completion: @escaping (QueryResult) -> Void
    ) {
        let strategy = Self.resolutionStrategy(for: bundleID)
        switch strategy {
        case .unsupported:
            completion(.unsupported)
            return
        case .appleEvents(let browser):
            if mode == .nonPromptingAI {
                let shouldStart: Bool = lock.withLock {
                    guard !inFlightKeys.contains(key) else { return false }
                    inFlightKeys.insert(key)
                    return true
                }
                guard shouldStart else { return }
                queryQueue.async { [weak self] in
                    guard let self else { return }
                    let result = self.executeNonPromptingAI(
                        browser: browser,
                        key: key,
                        timeout: timeout
                    )
                    self.lock.withLock { _ = self.inFlightKeys.remove(key) }
                    completion(result)
                }
                return
            }

            let shouldStart: Bool = lock.withLock {
                guard !deniedBrowsers.contains(browser) else { return false }
                guard !inFlightKeys.contains(key) else { return false }
                inFlightKeys.insert(key)
                return true
            }
            guard shouldStart else {
                if lock.withLock({ deniedBrowsers.contains(browser) }) {
                    completion(.permissionDenied)
                }
                return
            }
            queryQueue.async { [weak self] in
                guard let self else { return }
                let result = self.executeWithTimeout(browser: browser, timeout: timeout)
                self.recordQueryOutcome(result, browser: browser, key: key)
                self.lock.withLock { _ = self.inFlightKeys.remove(key) }
                completion(result)
            }
        case .accessibilityFallback:
            guard key.processID > 0 else {
                completion(.noActiveTab)
                return
            }
            let shouldStart: Bool = lock.withLock {
                guard !inFlightKeys.contains(key) else { return false }
                inFlightKeys.insert(key)
                return true
            }
            guard shouldStart else { return }
            queryQueue.async { [weak self] in
                guard let self else { return }
                let result = self.executeAXWithTimeout(processID: key.processID, timeout: timeout)
                self.recordQueryOutcome(result, browser: nil, key: key)
                self.lock.withLock { _ = self.inFlightKeys.remove(key) }
                completion(result)
            }
        }
    }

    /// Resolves the active tab URL for a cold cache miss on `processingQueue`, bounded by `timeout`.
    /// Never call this on the `CGEventTap` thread.
    public func resolveBlocking(
        key: BrowserURLCacheKey?,
        bundleID: String?,
        mode: ResolutionMode = .snippetScoped,
        timeout: TimeInterval = defaultQueryTimeout
    ) -> QueryResult {
        if let cached = cachedURL(for: key) {
            return .url(cached)
        }
        switch Self.resolutionStrategy(for: bundleID) {
        case .unsupported:
            return .unsupported
        case .appleEvents(let browser):
            if mode == .nonPromptingAI {
                return executeNonPromptingAI(browser: browser, key: key, timeout: timeout)
            }
            if lock.withLock({ deniedBrowsers.contains(browser) }) {
                return .permissionDenied
            }
            let result = executeWithTimeout(browser: browser, timeout: timeout)
            recordQueryOutcome(result, browser: browser, key: key)
            return result
        case .accessibilityFallback:
            guard let pid = key?.processID, pid > 0 else {
                return .noActiveTab
            }
            let result = executeAXWithTimeout(processID: pid, timeout: timeout)
            recordQueryOutcome(result, browser: nil, key: key)
            return result
        }
    }

    /// Non-prompting AI resolution: uses Tier 1 Apple Events only when `automationStatus(for:)`
    /// is `.authorized`, otherwise falls back to Tier 2 `axURLResolver` (`liveAXQueryActiveURL`)
    /// without ever triggering an unsolicited macOS Automation TCC prompt.
    private func executeNonPromptingAI(
        browser: SupportedBrowser,
        key: BrowserURLCacheKey?,
        timeout: TimeInterval
    ) -> QueryResult {
        if automationStatus(for: browser) == .authorized {
            let result = executeWithTimeout(browser: browser, timeout: timeout)
            recordQueryOutcome(result, browser: browser, key: key)
            if case .permissionDenied = result, let pid = key?.processID, pid > 0 {
                let fallback = executeAXWithTimeout(processID: pid, timeout: timeout)
                recordQueryOutcome(fallback, browser: nil, key: key)
                return fallback
            }
            return result
        }
        guard let pid = key?.processID, pid > 0 else {
            return .noActiveTab
        }
        let fallback = executeAXWithTimeout(processID: pid, timeout: timeout)
        recordQueryOutcome(fallback, browser: nil, key: key)
        return fallback
    }

    private func executeWithTimeout(browser: SupportedBrowser, timeout: TimeInterval) -> QueryResult {
        let admitted: Bool = lock.withLock {
            guard outstandingScripts < Self.maxOutstandingScripts else { return false }
            outstandingScripts += 1
            return true
        }
        guard admitted else { return .timedOut }

        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = UnfairLock()
        var captured: QueryResult = .timedOut

        scriptQueue.async { [weak self, queryExecutor] in
            let outcome = queryExecutor(browser)
            resultLock.withLock { captured = outcome }
            if let self {
                self.lock.withLock { self.outstandingScripts -= 1 }
            }
            semaphore.signal()
        }

        let boundedTimeout = max(0.01, timeout)
        let waitResult = semaphore.wait(timeout: .now() + boundedTimeout)
        if waitResult == .timedOut {
            return .timedOut
        }
        return resultLock.withLock { captured }
    }

    private func executeAXWithTimeout(processID: pid_t, timeout: TimeInterval) -> QueryResult {
        let admitted: Bool = lock.withLock {
            guard outstandingAXQueries < Self.maxOutstandingScripts else { return false }
            outstandingAXQueries += 1
            return true
        }
        guard admitted else { return .timedOut }

        let boundedTimeout = max(0.01, timeout)
        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = UnfairLock()
        var captured: QueryResult = .timedOut

        axQueue.async { [weak self, axURLResolver] in
            let outcome = axURLResolver(processID, boundedTimeout)
            resultLock.withLock { captured = outcome }
            if let self {
                self.lock.withLock { self.outstandingAXQueries -= 1 }
            }
            semaphore.signal()
        }

        let waitResult = semaphore.wait(timeout: .now() + boundedTimeout)
        if waitResult == .timedOut {
            return .timedOut
        }
        return resultLock.withLock { captured }
    }

    private func recordQueryOutcome(_ result: QueryResult, browser: SupportedBrowser?, key: BrowserURLCacheKey?) {
        switch result {
        case .url(let resolved):
            if let browser {
                lock.withLock { _ = deniedBrowsers.remove(browser) }
            }
            if let key {
                storeURL(resolved, for: key)
            }
        case .permissionDenied:
            if let browser {
                lock.withLock { _ = deniedBrowsers.insert(browser) }
            }
            if let key {
                storeURL(nil, for: key)
            }
        case .noActiveTab, .timedOut, .unsupported, .failed:
            break
        }
    }

    // MARK: - Live Apple Events / TCC probes

    public static func liveAutomationStatus(for browser: SupportedBrowser) -> AutomationPermissionStatus {
        guard browser.usesAppleEvents else { return .unsupported }
        guard let target = NSAppleEventDescriptor(bundleIdentifier: browser.bundleID).aeDesc else {
            return .unsupported
        }
        // `typeWildCard` ('****' = 0x2A2A2A2A) with `askUserIfNeeded: false` never triggers a TCC prompt.
        let status = AEDeterminePermissionToAutomateTarget(
            target,
            AEEventClass(0x2A2A2A2A),
            AEEventID(0x2A2A2A2A),
            false
        )
        switch status {
        case 0:
            return .authorized
        case -1_743:
            return .denied
        case -1_744:
            return .notDetermined
        case -600:
            return .notRunning
        default:
            return .unsupported
        }
    }

    public static func liveQueryActiveTabURL(for browser: SupportedBrowser) -> QueryResult {
        guard let source = browser.appleScriptSource else {
            return .unsupported
        }
        guard let script = NSAppleScript(source: source) else {
            return .failed("Unable to compile AppleScript")
        }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let code = (errorDict[NSAppleScript.errorNumber] as? Int) ?? 0
            if code == -1_743 {
                return .permissionDenied
            }
            if code == -1_712 {
                return .timedOut
            }
            let message = (errorDict[NSAppleScript.errorMessage] as? String) ?? "AppleScript error \(code)"
            return .failed(message)
        }
        guard let raw = descriptor.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .noActiveTab
        }
        return .url(raw)
    }

    // MARK: - Live Accessibility URL fallback (Tier 2)

    /// Pure URL normalizer for values read from `AXURL`, `AXDocument`, or browser address bars.
    /// Accepts explicit `http`/`https`/`file` URLs as well as scheme-less host/path values from
    /// address bars (e.g. `mail.google.com/mail/u/0`), normalizing them to `https://…`.
    public static func normalizeAXURLCandidate(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("file://") {
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "file" || (url.host?.isEmpty == false) else {
                return nil
            }
            return trimmed
        }
        // Address bars often omit the scheme (e.g. "github.com/org/repo" or "localhost:3000/app").
        if lower.contains("://") {
            return nil
        }
        let candidate = "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let host = url.host,
              !host.isEmpty,
              host.contains(".") || host.lowercased() == "localhost" else {
            return nil
        }
        return candidate
    }

    /// Pure predicate identifying browser address-bar labels and AX identifiers across WebKit
    /// (Safari, Orion), Chromium (Chrome, Arc, Brave, Edge, Vivaldi, Opera), and Gecko (Firefox, Zen).
    static func isAddressBarIdentifierOrLabel(_ text: String?) -> Bool {
        guard let lower = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !lower.isEmpty else {
            return false
        }
        return lower.contains("address")
            || lower.contains("url")
            || lower.contains("location")
            || lower.contains("omnibox")
            || lower.contains("search with")
    }

    /// Pure predicate pruning leaf and non-URL-bearing AX roles during bounded BFS so tab strips
    /// and toolbar buttons do not exhaust `maxAXVisitedNodes` before reaching `AXWebArea` or the
    /// address bar.
    static func shouldDescendIntoAXRole(_ role: String?) -> Bool {
        guard let role, !role.isEmpty else { return true }
        switch role {
        case "AXWebArea", "AXTextField", "AXComboBox",
             "AXButton", "AXCheckBox", "AXRadioButton", "AXRadioGroup",
             "AXPopUpButton", "AXMenuButton", "AXMenu", "AXMenuBar", "AXMenuItem",
             "AXStaticText", "AXImage", "AXProgressIndicator", "AXSlider",
             "AXIncrementor", "AXList", "AXOutline", "AXTable", "AXColumn",
             "AXRow", "AXCell", "AXHeading", "AXLink", "AXTab", "AXRuler",
             "AXGrowArea", "AXSheet", "AXDrawer", "AXScrollBar", "AXValueIndicator",
             "AXBusyIndicator", "AXColorWell", "AXDisclosureTriangle",
             "AXRelevanceIndicator", "AXSplitter":
            return false
        default:
            return true
        }
    }

    /// Internal test seam abstracting Accessibility tree reads so bounded BFS traversal,
    /// address-bar classification, and URL normalization can run headlessly over synthetic
    /// in-memory node trees without calling live macOS `AXUIElement` or TCC APIs.
    protocol AXURLNodeReader {
        associatedtype Node

        func isProcessTrusted() -> Bool
        func applicationNode(processID: pid_t, timeout: Float) -> Node
        func elementAttribute(_ attribute: CFString, of node: Node, timeout: Float) -> Node?
        func stringAttribute(_ attribute: CFString, of node: Node, timeout: Float) -> String?
        func urlAttribute(_ attribute: CFString, of node: Node, timeout: Float) -> String?
        func children(of node: Node, timeout: Float) -> [Node]
        func firstWindow(of node: Node, timeout: Float) -> Node?
    }

    private struct LiveAXURLNodeReader: AXURLNodeReader {
        func isProcessTrusted() -> Bool {
            AXIsProcessTrusted()
        }

        func applicationNode(processID: pid_t, timeout: Float) -> AXUIElement {
            let appElement = AXUIElementCreateApplication(processID)
            AXUIElementSetMessagingTimeout(appElement, timeout)
            return appElement
        }

        func elementAttribute(_ attribute: CFString, of node: AXUIElement, timeout: Float) -> AXUIElement? {
            BrowserURLBridge.copyAXElement(from: node, attribute: attribute, timeout: timeout)
        }

        func stringAttribute(_ attribute: CFString, of node: AXUIElement, timeout: Float) -> String? {
            BrowserURLBridge.copyAXString(from: node, attribute: attribute, timeout: timeout)
        }

        func urlAttribute(_ attribute: CFString, of node: AXUIElement, timeout: Float) -> String? {
            AXUIElementSetMessagingTimeout(node, timeout)
            var ref: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(node, attribute, &ref)
            guard status == .success, let ref else { return nil }
            if let url = ref as? URL {
                return url.absoluteString
            }
            return ref as? String
        }

        func children(of node: AXUIElement, timeout: Float) -> [AXUIElement] {
            BrowserURLBridge.copyAXChildren(of: node, timeout: timeout)
        }

        func firstWindow(of node: AXUIElement, timeout: Float) -> AXUIElement? {
            BrowserURLBridge.copyFirstAXWindow(of: node, timeout: timeout)
        }
    }

    /// Bounded off-tap Accessibility lookup for the active URL of `processID`.
    /// Walks up from the focused element to find an enclosing `AXWebArea` (or focused address bar),
    /// then checks `AXURL` / `AXDocument` on the active window before running a depth-, role-, and
    /// node-capped BFS for an `AXWebArea` `AXURL` or address-bar field.
    public static func liveAXQueryActiveURL(processID: pid_t, timeout: TimeInterval) -> QueryResult {
        queryAXActiveURL(processID: processID, timeout: timeout, reader: LiveAXURLNodeReader())
    }

    static func queryAXActiveURL<Reader: AXURLNodeReader>(
        processID: pid_t,
        timeout: TimeInterval,
        reader: Reader,
        currentTime: () -> CFAbsoluteTime = CFAbsoluteTimeGetCurrent
    ) -> QueryResult {
        guard processID > 0 else { return .noActiveTab }
        guard reader.isProcessTrusted() else { return .permissionDenied }

        let boundedTimeout = max(0.01, timeout)
        let deadline = currentTime() + boundedTimeout
        let axTimeout = Float(min(boundedTimeout, 0.1))

        let appElement = reader.applicationNode(processID: processID, timeout: axTimeout)

        // Fast path: walk up from the focused element to an enclosing AXWebArea (typical when
        // typing inside a webpage input) or read the focused address bar directly.
        if let focusedElement = reader.elementAttribute(
            kAXFocusedUIElementAttribute as CFString,
            of: appElement,
            timeout: axTimeout
        ) {
            if let directURL = readAXURLAttribute(of: focusedElement, reader: reader, timeout: axTimeout) {
                return .url(directURL)
            }
            if let focusedURL = resolveURLFromFocusedElement(
                focusedElement,
                reader: reader,
                timeout: axTimeout,
                deadline: deadline,
                currentTime: currentTime
            ) {
                return .url(focusedURL)
            }
        }

        if currentTime() >= deadline {
            return .timedOut
        }

        let windowElement = reader.elementAttribute(
            kAXFocusedWindowAttribute as CFString,
            of: appElement,
            timeout: axTimeout
        ) ?? reader.elementAttribute(
            kAXMainWindowAttribute as CFString,
            of: appElement,
            timeout: axTimeout
        ) ?? reader.firstWindow(of: appElement, timeout: axTimeout)
        guard let windowElement else {
            return .noActiveTab
        }

        if let windowURL = readAXURLAttribute(of: windowElement, reader: reader, timeout: axTimeout) {
            return .url(windowURL)
        }

        var queue: [(element: Reader.Node, depth: Int)] = [(windowElement, 0)]
        var head = 0
        var visited = 0
        var addressBarCandidate: String?

        while head < queue.count, visited < maxAXVisitedNodes {
            if currentTime() >= deadline {
                return addressBarCandidate.map { .url($0) } ?? .timedOut
            }
            let current = queue[head]
            head += 1
            visited += 1

            let role = reader.stringAttribute(
                kAXRoleAttribute as CFString,
                of: current.element,
                timeout: axTimeout
            )
            if role == "AXWebArea" {
                if let webURL = readAXURLAttribute(of: current.element, reader: reader, timeout: axTimeout) {
                    return .url(webURL)
                }
            } else if role == "AXTextField" || role == "AXComboBox" {
                if addressBarCandidate == nil,
                   isAddressBarElement(current.element, reader: reader, timeout: axTimeout) {
                    if let fieldURL = readAXURLAttribute(of: current.element, reader: reader, timeout: axTimeout) {
                        addressBarCandidate = fieldURL
                    } else if let value = reader.stringAttribute(
                                  kAXValueAttribute as CFString,
                                  of: current.element,
                                  timeout: axTimeout
                              ),
                              let normalized = normalizeAXURLCandidate(value) {
                        addressBarCandidate = normalized
                    }
                }
            }

            guard current.depth < maxAXSearchDepth, shouldDescendIntoAXRole(role) else { continue }
            for child in reader.children(of: current.element, timeout: axTimeout).prefix(maxAXChildrenPerNode) {
                queue.append((child, current.depth + 1))
            }
        }

        if let addressBarCandidate {
            return .url(addressBarCandidate)
        }
        return .noActiveTab
    }

    private static func resolveURLFromFocusedElement<Reader: AXURLNodeReader>(
        _ focusedElement: Reader.Node,
        reader: Reader,
        timeout: Float,
        deadline: CFAbsoluteTime,
        currentTime: () -> CFAbsoluteTime
    ) -> String? {
        var current: Reader.Node? = focusedElement
        var steps = 0
        while let element = current, steps <= maxAXSearchDepth {
            if currentTime() >= deadline {
                return nil
            }
            let role = reader.stringAttribute(kAXRoleAttribute as CFString, of: element, timeout: timeout)
            if role == "AXWebArea" {
                if let webURL = readAXURLAttribute(of: element, reader: reader, timeout: timeout) {
                    return webURL
                }
            } else if steps == 0, role == "AXTextField" || role == "AXComboBox",
                      isAddressBarElement(element, reader: reader, timeout: timeout) {
                if let fieldURL = readAXURLAttribute(of: element, reader: reader, timeout: timeout) {
                    return fieldURL
                }
                if let value = reader.stringAttribute(kAXValueAttribute as CFString, of: element, timeout: timeout),
                   let normalized = normalizeAXURLCandidate(value) {
                    return normalized
                }
            } else if role == "AXWindow" || role == "AXApplication" {
                break
            }
            current = reader.elementAttribute(kAXParentAttribute as CFString, of: element, timeout: timeout)
            steps += 1
        }
        return nil
    }

    private static func copyFirstAXWindow(of appElement: AXUIElement, timeout: Float) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(appElement, timeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, "AXWindows" as CFString, &ref)
        guard status == .success, let array = ref as? [AnyObject], let first = array.first,
              CFGetTypeID(first) == AXUIElementGetTypeID() else {
            return nil
        }
        // swiftlint:disable:next force_cast
        return first as! AXUIElement
    }

    private static func copyAXElement(
        from element: AXUIElement,
        attribute: CFString,
        timeout: Float
    ) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, timeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard status == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        // swiftlint:disable:next force_cast
        return ref as! AXUIElement
    }

    private static func copyAXString(
        from element: AXUIElement,
        attribute: CFString,
        timeout: Float
    ) -> String? {
        AXUIElementSetMessagingTimeout(element, timeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard status == .success else { return nil }
        return ref as? String
    }

    private static func readAXURLAttribute<Reader: AXURLNodeReader>(
        of element: Reader.Node,
        reader: Reader,
        timeout: Float
    ) -> String? {
        for attribute in ["AXURL" as CFString, kAXDocumentAttribute as CFString] {
            guard let raw = reader.urlAttribute(attribute, of: element, timeout: timeout),
                  let normalized = normalizeAXURLCandidate(raw) else {
                continue
            }
            return normalized
        }
        return nil
    }

    private static func isAddressBarElement<Reader: AXURLNodeReader>(
        _ element: Reader.Node,
        reader: Reader,
        timeout: Float
    ) -> Bool {
        let attributes: [CFString] = [
            kAXDescriptionAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXPlaceholderValueAttribute as CFString,
            "AXRoleDescription" as CFString,
            "AXDOMIdentifier" as CFString,
            kAXIdentifierAttribute as CFString
        ]
        return attributes.contains { attribute in
            isAddressBarIdentifierOrLabel(reader.stringAttribute(attribute, of: element, timeout: timeout))
        }
    }

    private static func copyAXChildren(of element: AXUIElement, timeout: Float) -> [AXUIElement] {
        AXUIElementSetMessagingTimeout(element, timeout)
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref)
        guard status == .success, let array = ref as? [AnyObject] else {
            return []
        }
        var children: [AXUIElement] = []
        children.reserveCapacity(min(array.count, maxAXChildrenPerNode))
        for item in array.prefix(maxAXChildrenPerNode) {
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { continue }
            // swiftlint:disable:next force_cast
            children.append(item as! AXUIElement)
        }
        return children
    }
}

extension BrowserURLBridge.AXURLNodeReader {
    func firstWindow(of node: Node, timeout: Float) -> Node? {
        nil
    }
}
