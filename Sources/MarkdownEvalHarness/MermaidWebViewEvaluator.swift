import AppKit
import DevTypeAppCore
import ExpanderEngine
import Foundation
import MarkdownEvalCore
import WebKit

/// Headless `WKWebView` evaluator that drives the shipped `MarkdownPreviewWebController`
/// against every valid and malformed Mermaid fixture and verifies SVG rendering, fallback
/// degradation, DOMPurify safety, and bounded render latency.
@MainActor
enum MermaidWebViewEvaluator {
    private static let perDiagramTimeoutSeconds: TimeInterval = 15.0
    private static let perDocBlockTimeoutSeconds: TimeInterval = 8.0
    private static let overallTimeoutSeconds: TimeInterval = 180.0
    private static let jsCallTimeoutSeconds: TimeInterval = 5.0
    private static let maxRenderAttempts = 2

    private struct DOMInspection: Decodable {
        let svgCount: Int
        let svgHasContent: Bool
        let fallbackCount: Int
        let renderedCount: String
        let errorCount: String
        let forbiddenTagCount: Int
        let hasUnsafeAttr: Bool
        let hasUnsafeHref: Bool
    }

    private struct TimeoutDiagnostics: Decodable {
        let readyState: String
        let renderState: String
        let mermaidType: String
        let domPurifyType: String
        let renderFnType: String
        let renderedCount: String
        let errorCount: String

        var summary: String {
            "readyState=\(readyState), renderState=\(renderState), mermaid=\(mermaidType), "
                + "DOMPurify=\(domPurifyType), renderFn=\(renderFnType), "
                + "rendered=\(renderedCount), errors=\(errorCount)"
        }
    }

    private struct XSSSanitizeInspection: Decodable {
        let forbiddenTagCount: Int
        let hasUnsafeAttr: Bool
        let hasUnsafeHref: Bool
        let missingSelectors: [String]
        let missingHrefs: [String]
    }

    private struct HookCleanupInspection: Decodable {
        let passed: Bool
        let detail: String?
    }

    private enum RenderAttemptResult {
        case inspected(DOMInspection)
        case failed(String)
    }

    private static let isSafeSvgUriHelperJS = """
      function isSafeMermaidUri(rawVal) {
        if (typeof rawVal !== 'string') {
          return false;
        }
        for (var c = 0; c < rawVal.length; c++) {
          var code = rawVal.charCodeAt(c);
          if (code <= 0x1f || code === 0x7f) {
            return false;
          }
        }
        var trimmed = rawVal.trim();
        if (!trimmed || /^(?:[/\\\\]{2}|\\\\)/.test(trimmed)) {
          return false;
        }
        if (trimmed.charAt(0) === '#') {
          return true;
        }
        try {
          var parsed = new URL(trimmed);
          return parsed.protocol === 'https:' || parsed.protocol === 'http:' || parsed.protocol === 'mailto:';
        } catch (_err) {
          return false;
        }
      }
    """

    private static let inspectScript = """
    (function() {
    \(isSafeSvgUriHelperJS)
      var root = document.getElementById('preview-root');
      var svgs = root ? root.querySelectorAll('.mermaid-diagram svg') : [];
      var fallbacks = root ? root.querySelectorAll('.mermaid-fallback') : [];
      var forbiddenTags = root ? root.querySelectorAll('script, foreignObject, iframe, object, embed, image, feImage') : [];
      var allEls = root ? root.querySelectorAll('*') : [];
      var hasUnsafeAttr = false;
      var hasUnsafeHref = false;
      for (var i = 0; i < allEls.length; i++) {
        var attrs = allEls[i].attributes;
        for (var j = 0; j < attrs.length; j++) {
          var name = attrs[j].name.toLowerCase();
          var rawVal = attrs[j].value || '';
          if (name.indexOf('on') === 0) {
            hasUnsafeAttr = true;
          }
          if ((name === 'href' || name === 'xlink:href' || name === 'src') && !isSafeMermaidUri(rawVal)) {
            hasUnsafeHref = true;
          }
        }
      }
      var svgHasContent = svgs.length > 0;
      for (var k = 0; k < svgs.length; k++) {
        if (svgs[k].outerHTML.indexOf('<svg') === -1 || svgs[k].childNodes.length === 0) {
          svgHasContent = false;
          break;
        }
      }
      return JSON.stringify({
        svgCount: svgs.length,
        svgHasContent: svgHasContent,
        fallbackCount: fallbacks.length,
        renderedCount: document.documentElement.dataset.mermaidRenderedCount || '',
        errorCount: document.documentElement.dataset.mermaidErrorCount || '',
        forbiddenTagCount: forbiddenTags.length,
        hasUnsafeAttr: hasUnsafeAttr,
        hasUnsafeHref: hasUnsafeHref
      });
    })()
    """

    private static let diagnosticsScript = """
    (function() {
      var ds = document.documentElement ? document.documentElement.dataset : {};
      return JSON.stringify({
        readyState: document.readyState || '',
        renderState: ds.renderState || '',
        mermaidType: typeof window.mermaid,
        domPurifyType: typeof window.DOMPurify,
        renderFnType: typeof window.devtypeRenderPreview,
        renderedCount: ds.mermaidRenderedCount || '',
        errorCount: ds.mermaidErrorCount || ''
      });
    })()
    """

    /// Reusable headless `WKWebView` session shared across fixture evaluation and documentation
    /// Mermaid verification so cold-start cost is paid once per harness invocation.
    @MainActor
    final class Session {
        private let controller: MarkdownPreviewWebController
        private let window: NSWindow
        private let overallDeadline: Date

        init(overallTimeout: TimeInterval = MermaidWebViewEvaluator.overallTimeoutSeconds) {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)

            let controller = MarkdownPreviewWebController()
            let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            let window = NSWindow(
                contentRect: frame,
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            controller.containerView.isHidden = false
            controller.containerView.frame = frame
            window.contentView = controller.containerView

            self.controller = controller
            self.window = window
            self.overallDeadline = Date().addingTimeInterval(overallTimeout)
        }

        func tearDown() {
            controller.tearDown()
            window.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        func evaluate(
            cases: [MarkdownExtensionCase],
            xssCases: [MermaidXSSCase] = []
        ) -> MarkdownMermaidWebViewSummary {
            let overallStartNs = DispatchTime.now().uptimeNanoseconds
            var outcomes: [MarkdownMermaidDiagramOutcome] = []
            outcomes.reserveCapacity(cases.count + xssCases.count + (xssCases.isEmpty ? 0 : 1))

            for item in cases {
                let expectedFallback = item.expectMermaidFallback ?? false
                let caseStartNs = DispatchTime.now().uptimeNanoseconds

                let preview = MarkdownRichTextCompiler.compilePreviewHTML(item.markdown)
                let renderResult = renderAndInspect(
                    html: preview.html,
                    plainText: preview.plainText,
                    timeout: MermaidWebViewEvaluator.perDiagramTimeoutSeconds
                )
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0

                switch renderResult {
                case .failed(let detail):
                    outcomes.append(MarkdownMermaidDiagramOutcome(
                        id: item.id,
                        title: item.title,
                        expectedFallback: expectedFallback,
                        passed: false,
                        renderedSVG: false,
                        renderedFallback: false,
                        domPurifyClean: false,
                        renderLatencyMs: elapsedMs,
                        detail: detail
                    ))

                case .inspected(let inspection):
                    let renderedSVG = inspection.svgCount == 1 && inspection.svgHasContent
                    let renderedFallback = inspection.fallbackCount == 1
                    let domPurifyClean = inspection.forbiddenTagCount == 0
                        && !inspection.hasUnsafeAttr
                        && !inspection.hasUnsafeHref

                    var reasons: [String] = []
                    if !domPurifyClean {
                        reasons.append(
                            "DOMPurify safety check failed (forbiddenTags=\(inspection.forbiddenTagCount), unsafeAttr=\(inspection.hasUnsafeAttr), unsafeHref=\(inspection.hasUnsafeHref))"
                        )
                    }
                    if expectedFallback {
                        if !renderedFallback {
                            reasons.append("Expected 1 .mermaid-fallback, found \(inspection.fallbackCount)")
                        }
                        if inspection.svgCount != 0 {
                            reasons.append("Expected 0 SVG elements on malformed diagram, found \(inspection.svgCount)")
                        }
                        if inspection.errorCount != "1" || inspection.renderedCount != "0" {
                            reasons.append(
                                "Expected mermaidErrorCount=1 & mermaidRenderedCount=0, got errors=\(inspection.errorCount) rendered=\(inspection.renderedCount)"
                            )
                        }
                    } else {
                        if !renderedSVG {
                            reasons.append("Expected 1 non-empty Mermaid SVG, found \(inspection.svgCount)")
                        }
                        if inspection.fallbackCount != 0 {
                            reasons.append("Unexpected .mermaid-fallback rendered (\(inspection.fallbackCount))")
                        }
                        if inspection.errorCount != "0" || inspection.renderedCount != "1" {
                            reasons.append(
                                "Expected mermaidRenderedCount=1 & mermaidErrorCount=0, got rendered=\(inspection.renderedCount) errors=\(inspection.errorCount)"
                            )
                        }
                    }

                    outcomes.append(MarkdownMermaidDiagramOutcome(
                        id: item.id,
                        title: item.title,
                        expectedFallback: expectedFallback,
                        passed: reasons.isEmpty,
                        renderedSVG: renderedSVG,
                        renderedFallback: renderedFallback,
                        domPurifyClean: domPurifyClean,
                        renderLatencyMs: elapsedMs,
                        detail: reasons.isEmpty ? nil : reasons.joined(separator: "; ")
                    ))
                }
            }

            if !xssCases.isEmpty {
                for xssCase in xssCases {
                    outcomes.append(evaluateXSSCase(xssCase))
                }
                outcomes.append(evaluateHookCleanup())
            }

            let totalElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- overallStartNs) / 1_000_000.0
            return MarkdownMermaidWebViewSummary(diagrams: outcomes, totalElapsedMs: totalElapsedMs)
        }

        private func ensureWebViewReady() -> WKWebView? {
            if let existing = controller.webView {
                return existing
            }
            controller.update(html: "<p>init</p>", plainText: "init", isDarkMode: true, fontSize: 13)
            guard let webView = controller.webView else {
                return nil
            }
            let ready = MermaidWebViewEvaluator.waitForRenderReady(
                in: webView,
                timeout: min(MermaidWebViewEvaluator.perDiagramTimeoutSeconds, max(0.5, overallDeadline.timeIntervalSinceNow))
            )
            return ready ? webView : nil
        }

        private func evaluateXSSCase(_ item: MermaidXSSCase) -> MarkdownMermaidDiagramOutcome {
            let caseStartNs = DispatchTime.now().uptimeNanoseconds
            if item.mode == "markdown" {
                let markdown = item.markdown ?? ""
                let preview = MarkdownRichTextCompiler.compilePreviewHTML(markdown)
                let renderResult = renderAndInspect(
                    html: preview.html,
                    plainText: preview.plainText,
                    timeout: MermaidWebViewEvaluator.perDiagramTimeoutSeconds
                )
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0
                switch renderResult {
                case .failed(let detail):
                    return MarkdownMermaidDiagramOutcome(
                        id: item.id,
                        title: item.title,
                        expectedFallback: false,
                        passed: false,
                        renderedSVG: false,
                        renderedFallback: false,
                        domPurifyClean: false,
                        renderLatencyMs: elapsedMs,
                        detail: detail
                    )
                case .inspected(let inspection):
                    let domPurifyClean = inspection.forbiddenTagCount == 0
                        && !inspection.hasUnsafeAttr
                        && !inspection.hasUnsafeHref
                    let renderedSVG = inspection.svgCount == 1 && inspection.svgHasContent
                    let renderedFallback = inspection.fallbackCount == 1
                    var reasons: [String] = []
                    if !domPurifyClean {
                        reasons.append(
                            "XSS DOMPurify safety check failed (forbiddenTags=\(inspection.forbiddenTagCount), unsafeAttr=\(inspection.hasUnsafeAttr), unsafeHref=\(inspection.hasUnsafeHref))"
                        )
                    }
                    if !renderedSVG && !renderedFallback {
                        reasons.append("Expected sanitized Mermaid SVG or safe fallback, found svg=\(inspection.svgCount) fallback=\(inspection.fallbackCount)")
                    }
                    return MarkdownMermaidDiagramOutcome(
                        id: item.id,
                        title: item.title,
                        expectedFallback: renderedFallback && !renderedSVG,
                        passed: reasons.isEmpty,
                        renderedSVG: renderedSVG,
                        renderedFallback: renderedFallback,
                        domPurifyClean: domPurifyClean,
                        renderLatencyMs: elapsedMs,
                        detail: reasons.isEmpty ? nil : reasons.joined(separator: "; ")
                    )
                }
            }

            guard let webView = ensureWebViewReady(),
                  let rawSvg = item.rawSvg,
                  let svgLiteralData = try? JSONEncoder().encode(rawSvg),
                  let svgLiteral = String(data: svgLiteralData, encoding: .utf8),
                  let forbidData = try? JSONEncoder().encode(item.forbidTags),
                  let forbidLiteral = String(data: forbidData, encoding: .utf8),
                  let requiredData = try? JSONEncoder().encode(item.requiredSelectors ?? []),
                  let requiredLiteral = String(data: requiredData, encoding: .utf8),
                  let preservedData = try? JSONEncoder().encode(item.expectedPreservedHrefs ?? []),
                  let preservedLiteral = String(data: preservedData, encoding: .utf8)
            else {
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0
                return MarkdownMermaidDiagramOutcome(
                    id: item.id,
                    title: item.title,
                    expectedFallback: false,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: "Unable to prepare WKWebView SVG XSS evaluation for \(item.id)"
                )
            }

            let script = """
            (function() {
            \(MermaidWebViewEvaluator.isSafeSvgUriHelperJS)
              if (typeof window.devtypeSanitizeSVG !== 'function') {
                return JSON.stringify({ forbiddenTagCount: 1, hasUnsafeAttr: true, hasUnsafeHref: true, missingSelectors: ['devtypeSanitizeSVG'], missingHrefs: [] });
              }
              var rawSvg = \(svgLiteral);
              var forbidTags = \(forbidLiteral);
              var requiredSelectors = \(requiredLiteral);
              var expectedPreservedHrefs = \(preservedLiteral);
              var cleaned = window.devtypeSanitizeSVG(rawSvg);
              var host = document.createElement('div');
              host.innerHTML = cleaned;
              var forbiddenSelector = ['script', 'foreignObject', 'iframe', 'object', 'embed', 'image', 'feImage'].concat(forbidTags).join(', ');
              var forbiddenTagCount = host.querySelectorAll(forbiddenSelector).length;
              var hasUnsafeAttr = false;
              var hasUnsafeHref = false;
              var allEls = host.querySelectorAll('*');
              for (var i = 0; i < allEls.length; i++) {
                var attrs = allEls[i].attributes;
                for (var j = 0; j < attrs.length; j++) {
                  var name = attrs[j].name.toLowerCase();
                  var rawVal = attrs[j].value || '';
                  if (name.indexOf('on') === 0) {
                    hasUnsafeAttr = true;
                  }
                  if ((name === 'href' || name === 'xlink:href' || name === 'src') && !isSafeMermaidUri(rawVal)) {
                    hasUnsafeHref = true;
                  }
                }
              }
              var missingSelectors = [];
              for (var s = 0; s < requiredSelectors.length; s++) {
                if (!host.querySelector(requiredSelectors[s])) {
                  missingSelectors.push(requiredSelectors[s]);
                }
              }
              var preservedHrefs = [];
              var anchors = host.querySelectorAll('a[href]');
              for (var a = 0; a < anchors.length; a++) {
                preservedHrefs.push(anchors[a].getAttribute('href') || '');
              }
              var missingHrefs = [];
              for (var h = 0; h < expectedPreservedHrefs.length; h++) {
                if (preservedHrefs.indexOf(expectedPreservedHrefs[h]) === -1) {
                  missingHrefs.push(expectedPreservedHrefs[h]);
                }
              }
              return JSON.stringify({
                forbiddenTagCount: forbiddenTagCount,
                hasUnsafeAttr: hasUnsafeAttr,
                hasUnsafeHref: hasUnsafeHref,
                missingSelectors: missingSelectors,
                missingHrefs: missingHrefs
              });
            })()
            """

            let result = MermaidWebViewEvaluator.evaluateJSSync(
                script,
                in: webView,
                timeout: min(MermaidWebViewEvaluator.jsCallTimeoutSeconds, max(0.5, overallDeadline.timeIntervalSinceNow))
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0

            guard let jsonString = result as? String,
                  let inspection = try? JSONDecoder().decode(XSSSanitizeInspection.self, from: Data(jsonString.utf8))
            else {
                return MarkdownMermaidDiagramOutcome(
                    id: item.id,
                    title: item.title,
                    expectedFallback: false,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: "Failed to inspect sanitized SVG output for \(item.id)"
                )
            }

            let domPurifyClean = inspection.forbiddenTagCount == 0
                && !inspection.hasUnsafeAttr
                && !inspection.hasUnsafeHref
            var reasons: [String] = []
            if !domPurifyClean {
                reasons.append(
                    "DOMPurify SVG XSS check failed (forbiddenTags=\(inspection.forbiddenTagCount), unsafeAttr=\(inspection.hasUnsafeAttr), unsafeHref=\(inspection.hasUnsafeHref))"
                )
            }
            if !inspection.missingSelectors.isEmpty {
                reasons.append("Missing required SVG selector(s): \(inspection.missingSelectors.joined(separator: ", "))")
            }
            if !inspection.missingHrefs.isEmpty {
                reasons.append("Missing preserved safe href(s): \(inspection.missingHrefs.joined(separator: ", "))")
            }
            return MarkdownMermaidDiagramOutcome(
                id: item.id,
                title: item.title,
                expectedFallback: false,
                passed: reasons.isEmpty,
                renderedSVG: inspection.missingSelectors.isEmpty,
                renderedFallback: false,
                domPurifyClean: domPurifyClean,
                renderLatencyMs: elapsedMs,
                detail: reasons.isEmpty ? nil : reasons.joined(separator: "; ")
            )
        }

        private func evaluateHookCleanup() -> MarkdownMermaidDiagramOutcome {
            let caseStartNs = DispatchTime.now().uptimeNanoseconds
            guard let webView = ensureWebViewReady() else {
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0
                return MarkdownMermaidDiagramOutcome(
                    id: "mermaid-xss.hook-cleanup",
                    title: "DOMPurify uponSanitizeAttribute hook cleanup after normal and throwing calls",
                    expectedFallback: false,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: "WKWebView unavailable for hook cleanup check"
                )
            }

            let script = """
            (function() {
              if (typeof window.devtypeSanitizeSVG !== 'function' || typeof window.DOMPurify === 'undefined') {
                return JSON.stringify({ passed: false, detail: 'preview.js or DOMPurify unavailable' });
              }
              var origAdd = window.DOMPurify.addHook;
              var origRemove = window.DOMPurify.removeHook;
              var origSanitize = window.DOMPurify.sanitize;
              var activeHooks = [];
              window.DOMPurify.addHook = function(entry, fn) {
                activeHooks.push({ entry: entry, fn: fn });
                return origAdd.apply(this, arguments);
              };
              window.DOMPurify.removeHook = function(entry, fn) {
                for (var i = activeHooks.length - 1; i >= 0; i--) {
                  if (activeHooks[i].entry === entry && (fn === undefined || activeHooks[i].fn === fn)) {
                    activeHooks.splice(i, 1);
                    break;
                  }
                }
                return origRemove.apply(this, arguments);
              };
              try {
                window.devtypeSanitizeSVG('<svg xmlns="http://www.w3.org/2000/svg"><a href="ftp://evil.example/x">x</a></svg>');
                if (activeHooks.length !== 0) {
                  return JSON.stringify({ passed: false, detail: 'Lingering hook after normal sanitizeSVG call: ' + activeHooks.length });
                }
                window.DOMPurify.sanitize = function() {
                  throw new Error('simulated DOMPurify failure');
                };
                var threw = false;
                try {
                  window.devtypeSanitizeSVG('<svg xmlns="http://www.w3.org/2000/svg"><rect /></svg>');
                } catch (_err) {
                  threw = true;
                }
                if (!threw) {
                  return JSON.stringify({ passed: false, detail: 'Expected simulated DOMPurify failure to propagate' });
                }
                if (activeHooks.length !== 0) {
                  return JSON.stringify({ passed: false, detail: 'Lingering hook after thrown sanitizeSVG call: ' + activeHooks.length });
                }
                return JSON.stringify({ passed: true, detail: null });
              } finally {
                window.DOMPurify.addHook = origAdd;
                window.DOMPurify.removeHook = origRemove;
                window.DOMPurify.sanitize = origSanitize;
              }
            })()
            """

            let result = MermaidWebViewEvaluator.evaluateJSSync(
                script,
                in: webView,
                timeout: min(MermaidWebViewEvaluator.jsCallTimeoutSeconds, max(0.5, overallDeadline.timeIntervalSinceNow))
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0

            guard let jsonString = result as? String,
                  let inspection = try? JSONDecoder().decode(HookCleanupInspection.self, from: Data(jsonString.utf8))
            else {
                return MarkdownMermaidDiagramOutcome(
                    id: "mermaid-xss.hook-cleanup",
                    title: "DOMPurify uponSanitizeAttribute hook cleanup after normal and throwing calls",
                    expectedFallback: false,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: "Failed to evaluate DOMPurify hook cleanup in WKWebView"
                )
            }

            return MarkdownMermaidDiagramOutcome(
                id: "mermaid-xss.hook-cleanup",
                title: "DOMPurify uponSanitizeAttribute hook cleanup after normal and throwing calls",
                expectedFallback: false,
                passed: inspection.passed,
                renderedSVG: inspection.passed,
                renderedFallback: false,
                domPurifyClean: inspection.passed,
                renderLatencyMs: elapsedMs,
                detail: inspection.detail
            )
        }

        /// Verifies that every Mermaid block in a compiled documentation preview HTML document
        /// renders to a non-empty, DOMPurify-clean SVG without fallback degradation.
        func verifyDocumentHTML(
            _ html: String,
            plainText: String,
            expectedBlockCount: Int
        ) -> [String] {
            guard expectedBlockCount > 0 else { return [] }
            let docTimeout = max(
                MermaidWebViewEvaluator.perDiagramTimeoutSeconds,
                Double(expectedBlockCount) * MermaidWebViewEvaluator.perDocBlockTimeoutSeconds
            )
            switch renderAndInspect(html: html, plainText: plainText, timeout: docTimeout) {
            case .failed(let detail):
                return ["Mermaid WKWebView doc verification failed: \(detail)"]

            case .inspected(let inspection):
                var reasons: [String] = []
                let domPurifyClean = inspection.forbiddenTagCount == 0
                    && !inspection.hasUnsafeAttr
                    && !inspection.hasUnsafeHref
                if !domPurifyClean {
                    reasons.append(
                        "Mermaid doc DOMPurify safety check failed (forbiddenTags=\(inspection.forbiddenTagCount), unsafeAttr=\(inspection.hasUnsafeAttr), unsafeHref=\(inspection.hasUnsafeHref))"
                    )
                }
                if inspection.svgCount != expectedBlockCount || !inspection.svgHasContent {
                    reasons.append(
                        "Expected \(expectedBlockCount) non-empty Mermaid SVG(s) in doc, found \(inspection.svgCount) (allNonEmpty=\(inspection.svgHasContent))"
                    )
                }
                if inspection.fallbackCount != 0 {
                    reasons.append("Unexpected .mermaid-fallback in doc (\(inspection.fallbackCount))")
                }
                let expectedRendered = "\(expectedBlockCount)"
                if inspection.errorCount != "0" || inspection.renderedCount != expectedRendered {
                    reasons.append(
                        "Expected mermaidRenderedCount=\(expectedRendered) & mermaidErrorCount=0 in doc, got rendered=\(inspection.renderedCount) errors=\(inspection.errorCount)"
                    )
                }
                return reasons
            }
        }

        private func renderAndInspect(
            html: String,
            plainText: String,
            timeout: TimeInterval
        ) -> RenderAttemptResult {
            var lastFailureDetail = "WKWebView render failed"

            for attempt in 1...MermaidWebViewEvaluator.maxRenderAttempts {
                let remainingOverall = overallDeadline.timeIntervalSinceNow
                guard remainingOverall > 0.25 else {
                    return .failed(
                        "Overall Mermaid WKWebView timeout exceeded (\(Int(MermaidWebViewEvaluator.overallTimeoutSeconds))s)"
                    )
                }

                if attempt > 1 {
                    controller.tearDown()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                } else if let existingWebView = controller.webView {
                    _ = MermaidWebViewEvaluator.evaluateJSSync(
                        "document.documentElement.dataset.renderState = 'pending';",
                        in: existingWebView,
                        timeout: min(MermaidWebViewEvaluator.jsCallTimeoutSeconds, remainingOverall)
                    )
                }

                controller.update(html: html, plainText: plainText, isDarkMode: true, fontSize: 13)

                guard let webView = controller.webView else {
                    lastFailureDetail = "WKWebView failed to initialize (attempt \(attempt)/\(MermaidWebViewEvaluator.maxRenderAttempts))"
                    continue
                }

                let attemptTimeout = min(timeout, max(0.5, overallDeadline.timeIntervalSinceNow))
                let becameReady = MermaidWebViewEvaluator.waitForRenderReady(in: webView, timeout: attemptTimeout)

                guard becameReady else {
                    let diag = MermaidWebViewEvaluator.collectDiagnostics(in: webView)
                    lastFailureDetail = String(
                        format: "Timed out waiting for renderState == 'ready' after %.1fs (attempt %d/%d; %@)",
                        attemptTimeout,
                        attempt,
                        MermaidWebViewEvaluator.maxRenderAttempts,
                        diag
                    )
                    continue
                }

                guard let jsonString = MermaidWebViewEvaluator.evaluateJSSync(
                          MermaidWebViewEvaluator.inspectScript,
                          in: webView,
                          timeout: min(
                              MermaidWebViewEvaluator.jsCallTimeoutSeconds,
                              max(0.5, overallDeadline.timeIntervalSinceNow)
                          )
                      ) as? String,
                      let inspection = try? JSONDecoder().decode(DOMInspection.self, from: Data(jsonString.utf8))
                else {
                    let diag = MermaidWebViewEvaluator.collectDiagnostics(in: webView)
                    lastFailureDetail = "Failed to inspect rendered WKWebView DOM (attempt \(attempt)/\(MermaidWebViewEvaluator.maxRenderAttempts); \(diag))"
                    continue
                }

                return .inspected(inspection)
            }

            return .failed(lastFailureDetail)
        }
    }

    static func evaluate(
        cases: [MarkdownExtensionCase],
        xssCases: [MermaidXSSCase] = []
    ) -> MarkdownMermaidWebViewSummary {
        let session = Session()
        defer {
            session.tearDown()
        }
        return session.evaluate(cases: cases, xssCases: xssCases)
    }

    private static func collectDiagnostics(in webView: WKWebView) -> String {
        guard let jsonString = evaluateJSSync(
                  diagnosticsScript,
                  in: webView,
                  timeout: 1.5
              ) as? String,
              let diagnostics = try? JSONDecoder().decode(TimeoutDiagnostics.self, from: Data(jsonString.utf8))
        else {
            return "diagnostics=unavailable"
        }
        return diagnostics.summary
    }

    private static func waitForRenderReady(in webView: WKWebView, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let state = evaluateJSSync(
                "document.documentElement.dataset.renderState || ''",
                in: webView,
                timeout: min(1.5, max(0.2, deadline.timeIntervalSinceNow))
            ) as? String, state == "ready" {
                return true
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return false
    }

    private static func evaluateJSSync(
        _ script: String,
        in webView: WKWebView,
        timeout: TimeInterval
    ) -> Any? {
        var completed = false
        var capturedResult: Any?
        webView.evaluateJavaScript(script) { result, _ in
            capturedResult = result
            completed = true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !completed && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return completed ? capturedResult : nil
    }
}
