import Foundation

/// Finds the host of the page a source browser is showing, for the per-site AI cloud policy.
public struct AISourcePageHostResolver: Sendable {
    /// Lock-only lookup for UI that must not wait, such as the cloud or on-device badge.
    let cached: @Sendable (_ bundleID: String?) -> String?
    /// Bounded lookup of the page open right now. May block, so it always runs off the caller.
    private let live: @Sendable (_ bundleID: String?) -> String?

    public init(
        cached: @escaping @Sendable (_ bundleID: String?) -> String?,
        live: @escaping @Sendable (_ bundleID: String?) -> String?
    ) {
        self.cached = cached
        self.live = live
    }

    public static let none = AISourcePageHostResolver(cached: { _ in nil }, live: { _ in nil })

    public static let browser = AISourcePageHostResolver(
        cached: { bundleID in
            host(ofPage: BrowserURLBridge.shared.cachedPageURL(for: bundleID))
        },
        live: { bundleID in
            guard BrowserURLBridge.shared.canResolveURL(for: bundleID) else { return nil }
            let host = host(ofPage: BrowserURLBridge.shared.currentPageURL(for: bundleID))
            if host == nil {
                DevTypeLog.store.info("[AI] browser page unknown; built-in site policy not applied")
            }
            return host
        }
    )

    func liveHost(for bundleID: String?) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: live(bundleID))
            }
        }
    }

    /// Host of `page`, which may lack a scheme when it was read from an address bar.
    public static func host(ofPage page: String?) -> String? {
        guard let page = page?.trimmingCharacters(in: .whitespacesAndNewlines), !page.isEmpty else {
            return nil
        }
        let absolute = page.contains("://") ? page : "https://\(page)"
        guard let host = URLComponents(string: absolute)?.host, !host.isEmpty else { return nil }
        return host.lowercased()
    }
}
