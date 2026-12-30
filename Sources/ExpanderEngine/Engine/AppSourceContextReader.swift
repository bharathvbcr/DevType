import AppKit
import Foundation

/// Window title and page address of one app, for rules limited to a site or window.
///
/// `nil` means the fact is not known, which rules that block treat as a possible match. An empty
/// title means the window is known to have none.
public struct AppSourceContext: Equatable, Sendable {
    public var windowTitle: String?
    public var browserURL: String?

    public init(windowTitle: String? = nil, browserURL: String? = nil) {
        self.windowTitle = windowTitle
        self.browserURL = browserURL
    }

    public static let unknown = AppSourceContext()
}

/// Finds the window and page an app is showing, so a site or window rule applies on every path
/// that acts on that app and not only to typed triggers.
public struct AppSourceContextReader: Sendable {
    /// Lock-only lookup, safe on the main thread and on hot paths.
    public let cached: @Sendable (_ bundleID: String?) -> AppSourceContext
    /// Bounded Accessibility lookup of what is open right now. Blocks, so never call it on main.
    public let live: @Sendable (_ bundleID: String?) -> AppSourceContext

    public init(
        cached: @escaping @Sendable (_ bundleID: String?) -> AppSourceContext,
        live: @escaping @Sendable (_ bundleID: String?) -> AppSourceContext
    ) {
        self.cached = cached
        self.live = live
    }

    public static let none = AppSourceContextReader(cached: { _ in .unknown }, live: { _ in .unknown })

    public static let system = AppSourceContextReader(
        cached: { EventTapEngine.shared.cachedSourceContext(for: $0) },
        live: { bundleID in
            guard let bundleID, !bundleID.isEmpty else {
                return EventTapEngine.shared.cachedSourceContext(for: bundleID)
            }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            guard let processID = (running.first(where: \.isActive) ?? running.first)?.processIdentifier else {
                return .unknown
            }
            let title = EventTapEngine.liveWindowTitle(pid: processID)
            guard BrowserURLBridge.resolutionStrategy(for: bundleID) != .unsupported else {
                return AppSourceContext(windowTitle: title)
            }
            let bridge = BrowserURLBridge.shared
            // Never prompts: Apple Events are used only when the user already allowed them.
            let url = bridge.currentPageURL(for: bundleID) ?? bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: processID, windowTitle: title ?? ""),
                bundleID: bundleID,
                mode: .nonPromptingAI
            ).resolvedURL
            return AppSourceContext(windowTitle: title, browserURL: url)
        }
    )

    func liveContext(for bundleID: String?) async -> AppSourceContext {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: live(bundleID))
            }
        }
    }
}

extension AppMuteStore {
    /// How far a mute check may go to learn which site or window is open.
    public enum ContextLookup: Sendable {
        /// Use what is already known. Required on the main thread and on hot paths.
        case cachedOnly
        /// Look the page and title up when a rule needs them. Ignored on the main thread.
        case live
    }

    /// Whether DevType must stay out of `bundleID` in the window it is showing: the app is muted, or
    /// a site or window rule blocks there. When such a rule could apply and the page or title
    /// cannot be found, the answer is `true`.
    public func isMutedInCurrentContext(
        _ bundleID: String,
        lookup: ContextLookup = .cachedOnly,
        reader: AppSourceContextReader = .system
    ) -> Bool {
        guard let ruleStore = contextRuleStore, ruleStore.hasContextRules(for: bundleID) else {
            return isMuted(bundleID)
        }
        // A cached page can be left behind by an in-page navigation, so look again when allowed to.
        let context = lookup == .live && !Thread.isMainThread ? reader.live(bundleID) : reader.cached(bundleID)
        return isMuted(bundleID, in: context)
    }

    /// Whether DevType must stay out of `bundleID` while it shows `context`.
    public func isMuted(_ bundleID: String, in context: AppSourceContext) -> Bool {
        guard let ruleStore = contextRuleStore, !bundleID.isEmpty else { return isMuted(bundleID) }
        return ruleStore.isBlocked(
            bundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL
        )
    }
}
