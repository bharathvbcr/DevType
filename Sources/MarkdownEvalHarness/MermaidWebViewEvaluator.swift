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
    private static let overallTimeoutSeconds: TimeInterval = 60.0
    private static let jsCallTimeoutSeconds: TimeInterval = 5.0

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

    private static let inspectScript = """
    (function() {
      var root = document.getElementById('preview-root');
      var svgs = root ? root.querySelectorAll('.mermaid-diagram svg') : [];
      var fallbacks = root ? root.querySelectorAll('.mermaid-fallback') : [];
      var forbiddenTags = root ? root.querySelectorAll('script, foreignObject, iframe, object, embed') : [];
      var allEls = root ? root.querySelectorAll('*') : [];
      var hasUnsafeAttr = false;
      var hasUnsafeHref = false;
      for (var i = 0; i < allEls.length; i++) {
        var attrs = allEls[i].attributes;
        for (var j = 0; j < attrs.length; j++) {
          var name = attrs[j].name.toLowerCase();
          var val = (attrs[j].value || '').trim().toLowerCase();
          if (name.indexOf('on') === 0) {
            hasUnsafeAttr = true;
          }
          if ((name === 'href' || name === 'xlink:href' || name === 'src') && val.indexOf('javascript:') === 0) {
            hasUnsafeHref = true;
          }
        }
      }
      var svgHasContent = svgs.length > 0
        && svgs[0].outerHTML.indexOf('<svg') !== -1
        && svgs[0].childNodes.length > 0;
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

    static func evaluate(cases: [MarkdownExtensionCase]) -> MarkdownMermaidWebViewSummary {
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

        defer {
            controller.tearDown()
            window.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let overallStartNs = DispatchTime.now().uptimeNanoseconds
        let overallDeadline = Date().addingTimeInterval(overallTimeoutSeconds)
        var outcomes: [MarkdownMermaidDiagramOutcome] = []
        outcomes.reserveCapacity(cases.count)

        for item in cases {
            let expectedFallback = item.expectMermaidFallback ?? false
            let caseStartNs = DispatchTime.now().uptimeNanoseconds

            let remainingOverall = overallDeadline.timeIntervalSinceNow
            guard remainingOverall > 0.25 else {
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0
                outcomes.append(MarkdownMermaidDiagramOutcome(
                    id: item.id,
                    title: item.title,
                    expectedFallback: expectedFallback,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: "Overall Mermaid WKWebView timeout exceeded (\(Int(overallTimeoutSeconds))s)"
                ))
                continue
            }

            if let existingWebView = controller.webView {
                _ = evaluateJSSync(
                    "document.documentElement.dataset.renderState = 'pending';",
                    in: existingWebView,
                    timeout: min(jsCallTimeoutSeconds, remainingOverall)
                )
            }

            let preview = MarkdownRichTextCompiler.compilePreviewHTML(item.markdown)
            controller.update(html: preview.html, plainText: preview.plainText, isDarkMode: true, fontSize: 13)

            guard let webView = controller.webView else {
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0
                outcomes.append(MarkdownMermaidDiagramOutcome(
                    id: item.id,
                    title: item.title,
                    expectedFallback: expectedFallback,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: "WKWebView failed to initialize"
                ))
                continue
            }

            let caseTimeout = min(perDiagramTimeoutSeconds, max(0.5, overallDeadline.timeIntervalSinceNow))
            let becameReady = waitForRenderReady(in: webView, timeout: caseTimeout)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- caseStartNs) / 1_000_000.0

            guard becameReady else {
                outcomes.append(MarkdownMermaidDiagramOutcome(
                    id: item.id,
                    title: item.title,
                    expectedFallback: expectedFallback,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: String(format: "Timed out waiting for renderState == 'ready' after %.1fs", caseTimeout)
                ))
                continue
            }

            guard let jsonString = evaluateJSSync(
                      inspectScript,
                      in: webView,
                      timeout: min(jsCallTimeoutSeconds, max(0.5, overallDeadline.timeIntervalSinceNow))
                  ) as? String,
                  let inspection = try? JSONDecoder().decode(DOMInspection.self, from: Data(jsonString.utf8))
            else {
                outcomes.append(MarkdownMermaidDiagramOutcome(
                    id: item.id,
                    title: item.title,
                    expectedFallback: expectedFallback,
                    passed: false,
                    renderedSVG: false,
                    renderedFallback: false,
                    domPurifyClean: false,
                    renderLatencyMs: elapsedMs,
                    detail: "Failed to inspect rendered WKWebView DOM"
                ))
                continue
            }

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

        let totalElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- overallStartNs) / 1_000_000.0
        return MarkdownMermaidWebViewSummary(diagrams: outcomes, totalElapsedMs: totalElapsedMs)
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
