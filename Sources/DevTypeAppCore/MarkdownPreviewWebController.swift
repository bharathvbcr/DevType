import AppKit
import ExpanderEngine
import WebKit

/// Focus-eligible container hosting the lazily created sandboxed `WKWebView` preview.
///
/// Keeping `acceptsFirstResponder = true` lets `KeyViewLoopCoordinator` include the preview pane
/// in the snippet editor's keyboard loop while preview mode is active, even before or after the
/// underlying `WKWebView` is materialized.
public final class MarkdownPreviewContainerView: NSView {
    override public var acceptsFirstResponder: Bool { true }
    override public var canBecomeKeyView: Bool { true }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override public func insertTab(_ sender: Any?) {
        window?.selectNextKeyView(self)
    }

    override public func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }
}

/// Serves only the bundled offline preview assets (`index.html`, `purify.min.js`, `mermaid.min.js`,
/// `preview.js`) on the private `devtype-preview://` scheme so strict CSP `script-src 'self'` works
/// without `file://` origin quirks or network access.
private final class MarkdownPreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "devtype-preview"
    static let host = "preview"
    static let resourceBundleName = "DevType_DevTypeAppCore"
    static let resourceSubdirectory = "MarkdownPreview"

    private static let allowedFiles: [String: String] = [
        "index.html": "text/html; charset=utf-8",
        "purify.min.js": "application/javascript; charset=utf-8",
        "mermaid.min.js": "application/javascript; charset=utf-8",
        "preview.js": "application/javascript; charset=utf-8"
    ]

    static func indexURL() -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = "/index.html"
        return components.url
    }

    static func resourceBundle() -> Bundle {
        let file = resourceBundleName + ".bundle"
        let candidates = [Bundle.main.resourceURL, Bundle.main.bundleURL]
        for candidate in candidates {
            if let url = candidate?.appendingPathComponent(file), let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return Bundle.module
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme?.lowercased() == Self.scheme,
              url.host?.lowercased() == Self.host else {
            urlSchemeTask.didFailWithError(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorUnsupportedURL)
            )
            return
        }

        let fileName = url.lastPathComponent
        guard let mimeType = Self.allowedFiles[fileName],
              let fileURL = Self.resolveAssetURL(named: fileName),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorResourceUnavailable)
            )
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mimeType,
                "Content-Length": "\(data.count)",
                "Cache-Control": "no-store"
            ]
        )
        if let response {
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(
                NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown)
            )
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // Synchronous local bundle reads finish immediately in `start`.
    }

    private static func resolveAssetURL(named fileName: String) -> URL? {
        let bundle = resourceBundle()
        let baseName = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        if let url = bundle.url(
            forResource: baseName,
            withExtension: ext,
            subdirectory: resourceSubdirectory
        ) {
            return url
        }
        return bundle.url(forResource: baseName, withExtension: ext)
    }
}

/// Manages a sandboxed, offline-only `WKWebView` for live Markdown & Mermaid diagram previews.
///
/// Security invariants:
/// - Uses `WKWebsiteDataStore.nonPersistent()` (no cookies, cache, or local storage persisted).
/// - Loads only local bundle assets via `devtype-preview://preview/index.html` under a strict CSP
///   (`default-src 'none'; style-src 'unsafe-inline'; script-src 'self'`).
/// - Cancels all in-WebView navigation away from `index.html`; clicked links are validated through
///   `MarkdownLinkPolicy.isAllowed(url:)` and opened externally via `openExternalURL`.
/// - Lazily constructs the `WKWebView` on demand and tears it down cleanly when the editor closes.
@MainActor
public final class MarkdownPreviewWebController: NSObject, WKNavigationDelegate, WKUIDelegate {
    private struct RenderPayload: Encodable {
        let html: String
        let theme: String
        let fontSize: Double
    }

    public let containerView = MarkdownPreviewContainerView()
    public private(set) var webView: WKWebView?
    private(set) var lastRenderedHTML = ""
    private(set) var lastRenderedPlainText = ""

    /// Injectable URL opener so tests can verify external link routing without launching a browser.
    var openExternalURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    private var accessibilityLabelText: String?
    private var isDocumentLoaded = false
    private var pendingPayload: RenderPayload?
    private var lastIsDarkMode = true
    private var lastFontSize: CGFloat = 13

    override public init() {
        super.init()
    }

    func configureAccessibility(label: String) {
        accessibilityLabelText = label
        containerView.setAccessibilityLabel(label)
        webView?.setAccessibilityLabel(label)
    }

    @discardableResult
    func ensureWebView() -> WKWebView {
        if let existing = webView {
            return existing
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.setURLSchemeHandler(
            MarkdownPreviewSchemeHandler(),
            forURLScheme: MarkdownPreviewSchemeHandler.scheme
        )

        let created = WKWebView(frame: containerView.bounds, configuration: configuration)
        created.translatesAutoresizingMaskIntoConstraints = false
        created.setValue(false, forKey: "drawsBackground")
        created.allowsBackForwardNavigationGestures = false
        created.allowsMagnification = false
        created.navigationDelegate = self
        created.uiDelegate = self
        if let accessibilityLabelText {
            created.setAccessibilityLabel(accessibilityLabelText)
        }

        containerView.addSubview(created)
        NSLayoutConstraint.activate([
            created.topAnchor.constraint(equalTo: containerView.topAnchor),
            created.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            created.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            created.bottomAnchor.constraint(equalTo: containerView.bottomAnchor)
        ])

        webView = created
        isDocumentLoaded = false

        if let indexURL = MarkdownPreviewSchemeHandler.indexURL() {
            created.load(URLRequest(url: indexURL))
        }
        return created
    }

    public func update(html: String, plainText: String, isDarkMode: Bool, fontSize: CGFloat) {
        lastRenderedHTML = html
        lastRenderedPlainText = plainText
        lastIsDarkMode = isDarkMode
        lastFontSize = fontSize

        let payload = RenderPayload(
            html: html,
            theme: isDarkMode ? "dark" : "light",
            fontSize: Double(fontSize)
        )
        pendingPayload = payload
        _ = ensureWebView()
        if isDocumentLoaded {
            flushPendingRender()
        }
    }

    func updateAppearance(isDarkMode: Bool, fontSize: CGFloat) {
        guard webView != nil else { return }
        update(
            html: lastRenderedHTML,
            plainText: lastRenderedPlainText,
            isDarkMode: isDarkMode,
            fontSize: fontSize
        )
    }

    func clear() {
        lastRenderedHTML = ""
        lastRenderedPlainText = ""
        let payload = RenderPayload(
            html: "",
            theme: lastIsDarkMode ? "dark" : "light",
            fontSize: Double(lastFontSize)
        )
        pendingPayload = payload
        if webView != nil, isDocumentLoaded {
            flushPendingRender()
        }
    }

    /// Stops any in-flight WebKit work, clears delegates, removes the `WKWebView` from the view
    /// hierarchy, and releases the instance so memory is reclaimed when the snippet editor closes.
    public func tearDown() {
        pendingPayload = nil
        isDocumentLoaded = false
        guard let activeWebView = webView else { return }
        activeWebView.stopLoading()
        activeWebView.navigationDelegate = nil
        activeWebView.uiDelegate = nil
        activeWebView.removeFromSuperview()
        webView = nil
    }

    /// Evaluates navigation policy for a URL request. Exposed internally so unit tests can assert
    /// link policy enforcement deterministically in addition to live `WKWebView` delegate callbacks.
    func navigationDecision(
        for url: URL?,
        navigationType: WKNavigationType
    ) -> WKNavigationActionPolicy {
        if let url,
           navigationType == .other,
           url.scheme?.lowercased() == MarkdownPreviewSchemeHandler.scheme,
           url.host?.lowercased() == MarkdownPreviewSchemeHandler.host,
           url.path == "/index.html" {
            return .allow
        }

        if navigationType == .linkActivated,
           let url,
           MarkdownLinkPolicy.isAllowed(url) {
            _ = openExternalURL(url)
        }
        return .cancel
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isDocumentLoaded = true
        flushPendingRender()
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let decision = navigationDecision(
            for: navigationAction.request.url,
            navigationType: navigationAction.navigationType
        )
        decisionHandler(decision)
    }

    // MARK: - WKUIDelegate

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil,
           let url = navigationAction.request.url,
           MarkdownLinkPolicy.isAllowed(url) {
            _ = openExternalURL(url)
        }
        return nil
    }

    // MARK: - Rendering

    private func flushPendingRender() {
        guard let webView, isDocumentLoaded, let payload = pendingPayload else { return }
        pendingPayload = nil
        guard let data = try? JSONEncoder().encode(payload),
              var json = String(data: data, encoding: .utf8) else {
            return
        }
        // Escape JS line separators so arbitrary Unicode text never breaks script evaluation.
        json = json
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        webView.evaluateJavaScript("window.devtypeRenderPreview(\(json));", completionHandler: nil)
    }
}
