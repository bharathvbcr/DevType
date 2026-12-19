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

/// Local-first Apple Events bridge for querying active tab URLs in supported macOS browsers.
///
/// Guardrails:
/// - Never called from the `CGEventTap` thread.
/// - Never executes Apple Events unless the active snippet snapshot contains at least one enabled
///   URL-scoped snippet applicable to the frontmost browser.
/// - Enforces a strict timeout on every query so a stalled browser cannot block `processingQueue`.
/// - Degrades cleanly on Automation permission denial or unsupported browsers (e.g. Firefox).
public final class BrowserURLBridge {
    public static let shared = BrowserURLBridge()

    /// Default timeout for blocking cold-miss URL verification on `processingQueue`.
    public static let defaultQueryTimeout: TimeInterval = 0.25
    /// Short TTL for cached `(processID, windowTitle) -> URL` entries so single-page apps that
    /// change routes without updating the window title do not serve stale URLs indefinitely.
    public static let defaultCacheTTL: TimeInterval = 2.0
    /// Maximum cached `(processID, windowTitle) -> URL` entries retained in memory.
    public static let maxCacheEntries = 128
    /// Scripts allowed in flight at once: the one running plus one waiting. A caller past that
    /// bound gets `.timedOut` at once instead of queueing another script behind a stalled browser.
    public static let maxOutstandingScripts = 2

    /// Browsers with native macOS Apple Events active-tab URL scripting dictionaries.
    public enum SupportedBrowser: String, CaseIterable, Hashable, Sendable {
        case safari = "com.apple.Safari"
        case chrome = "com.google.Chrome"
        case arc = "company.thebrowser.Browser"
        case brave = "com.brave.Browser"
        case edge = "com.microsoft.edgemac"
        case vivaldi = "com.vivaldi.Vivaldi"
        case opera = "com.operasoftware.Opera"
        case orion = "com.kagi.orion"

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
            }
        }

        public init?(bundleID: String?) {
            guard let bundleID, !bundleID.isEmpty else { return nil }
            // Do not canonicalize installed PWA wrapper bundle IDs (`<browser>.app.<32-char>` or
            // `com.apple.Safari.WebApp.<UUID>`) to their parent browser: querying the parent
            // browser's front window via AppleScript would return the wrong window's URL.
            guard let match = Self.allCases.first(where: {
                $0.rawValue.caseInsensitiveCompare(bundleID) == .orderedSame
            }) else {
                return nil
            }
            self = match
        }

        var appleScriptSource: String {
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
            }
        }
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
        let storedAt: TimeInterval
    }

    private let lock = UnfairLock()
    private var cache: [BrowserURLCacheKey: CacheEntry] = [:]
    private var cacheOrder: [BrowserURLCacheKey] = []
    private var deniedBrowsers: Set<SupportedBrowser> = []
    private var inFlightKeys: Set<BrowserURLCacheKey> = []
    private var outstandingScripts = 0

    /// Concurrent queue for the callers that wait on a script, so `refreshAsync` never blocks
    /// its caller. The scripts themselves run on `scriptQueue`.
    private let queryQueue = DispatchQueue(
        label: "com.devtype.browser-url-bridge",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// One serial queue for every script. `NSAppleScript` is not safe to run concurrently, and a
    /// timed-out wait does not stop a script that is still running (AppleScript's own limit is 1 s),
    /// so a concurrent queue would add a thread for every keystroke that hits a stalled browser.
    private let scriptQueue = DispatchQueue(
        label: "com.devtype.browser-url-bridge.script",
        qos: .userInitiated
    )

    private let queryExecutor: (SupportedBrowser) -> QueryResult
    private let permissionProbe: (SupportedBrowser) -> AutomationPermissionStatus
    private let cacheTTL: TimeInterval
    private let now: () -> TimeInterval

    public init(
        queryExecutor: @escaping (SupportedBrowser) -> QueryResult = BrowserURLBridge.liveQueryActiveTabURL,
        permissionProbe: @escaping (SupportedBrowser) -> AutomationPermissionStatus = BrowserURLBridge.liveAutomationStatus,
        cacheTTL: TimeInterval = BrowserURLBridge.defaultCacheTTL,
        now: @escaping () -> TimeInterval = InputClock.monotonicNow
    ) {
        self.queryExecutor = queryExecutor
        self.permissionProbe = permissionProbe
        self.cacheTTL = cacheTTL
        self.now = now
    }

    // MARK: - Permission status (non-prompting)

    /// Returns the macOS Automation TCC status for `browser` without prompting the user.
    public func automationStatus(for browser: SupportedBrowser) -> AutomationPermissionStatus {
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

    /// True when `bundleID` names a supported browser whose Automation permission has not been denied.
    /// Fast, lock-only check safe to call on the `CGEventTap` thread.
    public func canResolveURL(for bundleID: String?) -> Bool {
        guard let browser = SupportedBrowser(bundleID: bundleID) else { return false }
        return lock.withLock { !deniedBrowsers.contains(browser) }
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

    /// Fast O(1) memory cache read safe for the `CGEventTap` thread.
    /// Evicts and returns `nil` once the entry has aged past `cacheTTL`.
    public func cachedURL(for key: BrowserURLCacheKey?) -> String? {
        guard let key else { return nil }
        let currentTime = now()
        return lock.withLock {
            guard let entry = cache[key] else { return nil }
            if cacheTTL >= 0, currentTime - entry.storedAt >= cacheTTL {
                cache.removeValue(forKey: key)
                cacheOrder.removeAll { $0 == key }
                return nil
            }
            return entry.url
        }
    }

    public func storeURL(_ url: String?, for key: BrowserURLCacheKey) {
        let timestamp = now()
        lock.withLock {
            if let url, !url.isEmpty {
                if cache[key] == nil {
                    cacheOrder.append(key)
                    if cacheOrder.count > Self.maxCacheEntries {
                        let evicted = cacheOrder.removeFirst()
                        cache.removeValue(forKey: evicted)
                    }
                }
                cache[key] = CacheEntry(url: url, storedAt: timestamp)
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
        timeout: TimeInterval = defaultQueryTimeout,
        completion: @escaping (QueryResult) -> Void
    ) {
        guard let browser = SupportedBrowser(bundleID: bundleID) else {
            completion(.unsupported)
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
    }

    /// Resolves the active tab URL for a cold cache miss on `processingQueue`, bounded by `timeout`.
    /// Never call this on the `CGEventTap` thread.
    public func resolveBlocking(
        key: BrowserURLCacheKey?,
        bundleID: String?,
        timeout: TimeInterval = defaultQueryTimeout
    ) -> QueryResult {
        if let cached = cachedURL(for: key) {
            return .url(cached)
        }
        guard let browser = SupportedBrowser(bundleID: bundleID) else {
            return .unsupported
        }
        if lock.withLock({ deniedBrowsers.contains(browser) }) {
            return .permissionDenied
        }
        let result = executeWithTimeout(browser: browser, timeout: timeout)
        recordQueryOutcome(result, browser: browser, key: key)
        return result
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

    private func recordQueryOutcome(_ result: QueryResult, browser: SupportedBrowser, key: BrowserURLCacheKey?) {
        switch result {
        case .url(let resolved):
            lock.withLock { _ = deniedBrowsers.remove(browser) }
            if let key {
                storeURL(resolved, for: key)
            }
        case .permissionDenied:
            lock.withLock { _ = deniedBrowsers.insert(browser) }
            if let key {
                storeURL(nil, for: key)
            }
        case .noActiveTab, .timedOut, .unsupported, .failed:
            break
        }
    }

    // MARK: - Live Apple Events / TCC probes

    public static func liveAutomationStatus(for browser: SupportedBrowser) -> AutomationPermissionStatus {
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
        guard let script = NSAppleScript(source: browser.appleScriptSource) else {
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
}
