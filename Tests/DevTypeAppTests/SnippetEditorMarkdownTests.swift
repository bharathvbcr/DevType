import AppKit
import ExpanderEngine
import WebKit
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorMarkdownTests: XCTestCase {

    private var loc: LocalizationManager { .shared }
    private var guideWasDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
        // The editor shrinks to fit a small screen, and CI screens differ. These tests need room.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 2_560, height: 1_600)
    }

    override func tearDown() {
        WindowContentSizeLock.visibleFrameOverride = nil
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func settle(_ panel: NSWindow) {
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        runMainLoop(for: 0.05)
        panel.layoutIfNeeded()
    }

    private func waitForPreviewRender(
        in webView: WKWebView,
        timeout: TimeInterval = 10.0
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var state: String?
            let evalExpectation = expectation(description: "evaluate renderState")
            webView.evaluateJavaScript("document.documentElement.dataset.renderState || ''") { result, _ in
                state = result as? String
                evalExpectation.fulfill()
            }
            wait(for: [evalExpectation], timeout: 10)
            if state == "ready" {
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTFail("Timed out waiting for WKWebView markdown preview renderState == 'ready'")
    }

    private func evaluateJS(_ script: String, in webView: WKWebView) throws -> Any? {
        var value: Any?
        var capturedError: Error?
        let evalExpectation = expectation(description: "evaluateJS")
        webView.evaluateJavaScript(script) { result, error in
            value = result
            capturedError = error
            evalExpectation.fulfill()
        }
        wait(for: [evalExpectation], timeout: 5.0)
        if let capturedError {
            throw capturedError
        }
        return value
    }

    func testTurningOffPlainTextRevealsMarkdownBarAndPreviewWithinFixedFrame() throws {
        let group = SnippetGroup(name: "General")
        SnippetEditorSheet.present(
            from: nil,
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            completion: { _, _ in .refused(.failed("test host")) }
        )

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NSPanel }.first {
                $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
            }
        )
        let root = try XCTUnwrap(panel.contentView)
        let views = descendants(of: root)
        let buttons = views.compactMap { $0 as? NSButton }
        let textViews = views.compactMap { $0 as? NSTextView }

        defer {
            SnippetEditorSheet.dismiss()
            runMainLoop(for: 0.05)
        }

        let plainChip = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.plainText") })
        )
        let boldButton = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.markdown.bold") })
        )
        let previewButton = try XCTUnwrap(
            buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.markdown.preview") })
        )
        let replacementView = try XCTUnwrap(
            textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.replacement") })
        )
        let previewContainer = try XCTUnwrap(
            views.first(where: { $0 is MarkdownPreviewContainerView })
        )

        settle(panel)
        // Initially Plain Text is ON: Markdown bar is hidden and replacementView is plain text.
        XCTAssertFalse(replacementView.isRichText)
        XCTAssertTrue(boldButton.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(previewButton.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(previewContainer.isHiddenOrHasHiddenAncestor)

        // Turn Plain Text OFF: Markdown helper bar and Preview toggle become visible.
        plainChip.performClick(nil)
        settle(panel)
        XCTAssertFalse(boldButton.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(previewButton.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(replacementView.isRichText)

        // Wrap selected text using the Bold helper button.
        replacementView.string = "Hello world"
        replacementView.setSelectedRange(NSRange(location: 6, length: 5))
        boldButton.performClick(nil)
        settle(panel)
        XCTAssertEqual(replacementView.string, "Hello **world**")

        // Activate Preview mode: sandboxed WKWebView materializes and renders compiled Markdown.
        previewButton.performClick(nil)
        settle(panel)
        XCTAssertFalse(previewContainer.isHiddenOrHasHiddenAncestor)
        let webView = try XCTUnwrap(descendants(of: previewContainer).compactMap { $0 as? WKWebView }.first)
        try waitForPreviewRender(in: webView)
        let renderedText = try evaluateJS("document.getElementById('preview-root').innerText.trim()", in: webView) as? String
        XCTAssertEqual(renderedText, "Hello world")

        // Frame remains strictly 520x690.
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight, accuracy: 0.5)

        // Turn Plain Text back ON: Markdown bar hides and Preview exits + releases WKWebView.
        plainChip.performClick(nil)
        settle(panel)
        XCTAssertTrue(boldButton.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(previewContainer.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(descendants(of: previewContainer).compactMap { $0 as? WKWebView }.isEmpty)
    }

    func testMarkdownPreviewNavigationDelegateBlocksDisallowedSchemesAndOpensAllowedExternally() throws {
        let controller = MarkdownPreviewWebController()
        var openedURLs: [URL] = []
        controller.openExternalURL = { url in
            openedURLs.append(url)
            return true
        }

        // Initial sandboxed bundle load is allowed.
        let indexURL = try XCTUnwrap(URL(string: "devtype-preview://preview/index.html"))
        XCTAssertEqual(
            controller.navigationDecision(for: indexURL, navigationType: .other),
            .allow
        )

        // Allowlisted link clicks are cancelled inside WKWebView and routed externally.
        let allowedLinks = [
            "https://example.com",
            "HTTPS://EXAMPLE.COM/path",
            "http://example.com",
            "mailto:user@example.com"
        ]
        for raw in allowedLinks {
            let url = try XCTUnwrap(URL(string: raw))
            openedURLs.removeAll()
            XCTAssertEqual(
                controller.navigationDecision(for: url, navigationType: .linkActivated),
                .cancel,
                "WKWebView must never navigate in-place for \(raw)"
            )
            XCTAssertEqual(openedURLs, [url], "Expected allowlisted link \(raw) to open externally")
        }

        // Disallowed link clicks are cancelled and never opened externally.
        let disallowedLinks = [
            "file:///System/Applications/Calculator.app",
            "smb://server/share",
            "javascript:inert",
            "data:text/html,hi",
            "custom-marker:inert-test",
            "//example.com/scheme-relative"
        ]
        for raw in disallowedLinks {
            if let url = URL(string: raw) {
                openedURLs.removeAll()
                XCTAssertEqual(
                    controller.navigationDecision(for: url, navigationType: .linkActivated),
                    .cancel,
                    "Expected navigation policy to cancel \(raw)"
                )
                XCTAssertTrue(openedURLs.isEmpty, "Disallowed link \(raw) must never open externally")
            }
        }

        // Non-link external navigation (e.g. script redirect) is also blocked.
        let externalURL = try XCTUnwrap(URL(string: "https://example.com/redirect"))
        openedURLs.removeAll()
        XCTAssertEqual(
            controller.navigationDecision(for: externalURL, navigationType: .other),
            .cancel
        )
        XCTAssertTrue(openedURLs.isEmpty)
    }

    func testSandboxedWebViewRendersGFMTableAndMermaidSVGOffline() throws {
        let controller = MarkdownPreviewWebController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // A programmatic NSWindow defaults to isReleasedWhenClosed = true: close() would release
        // it once more than ARC expects, and the test's autorelease pool pop then crashes.
        window.isReleasedWhenClosed = false
        controller.containerView.isHidden = false
        controller.containerView.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
        window.contentView = controller.containerView
        defer {
            controller.tearDown()
            window.close()
        }

        let markdown = """
        | Engine | Mode |
        | :--- | ---: |
        | swift-markdown | Offline |

        ```mermaid
        graph TD
            A[Source] --> B[Preview]
        ```
        """
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(markdown)
        controller.update(html: preview.html, plainText: preview.plainText, isDarkMode: true, fontSize: 13)
        let webView = try XCTUnwrap(controller.webView)
        try waitForPreviewRender(in: webView)

        let tableCount = try evaluateJS("document.querySelectorAll('#preview-root table').length", in: webView) as? Int
        let svgCount = try evaluateJS("document.querySelectorAll('#preview-root .mermaid-diagram svg').length", in: webView) as? Int
        let errorCount = try evaluateJS("document.documentElement.dataset.mermaidErrorCount", in: webView) as? String

        XCTAssertEqual(tableCount, 1)
        XCTAssertEqual(svgCount, 1)
        XCTAssertEqual(errorCount, "0")
    }

    func testMalformedMermaidDegradesToFallbackWithoutThrowing() throws {
        let controller = MarkdownPreviewWebController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // A programmatic NSWindow defaults to isReleasedWhenClosed = true: close() would release
        // it once more than ARC expects, and the test's autorelease pool pop then crashes.
        window.isReleasedWhenClosed = false
        controller.containerView.isHidden = false
        controller.containerView.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
        window.contentView = controller.containerView
        defer {
            controller.tearDown()
            window.close()
        }

        let markdown = """
        Before diagram.

        ```mermaid
        graph TD
            A --> --> -->
        ```

        After diagram.
        """
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(markdown)
        controller.update(html: preview.html, plainText: preview.plainText, isDarkMode: false, fontSize: 13)
        let webView = try XCTUnwrap(controller.webView)
        try waitForPreviewRender(in: webView)

        let fallbackCount = try evaluateJS("document.querySelectorAll('#preview-root .mermaid-fallback').length", in: webView) as? Int
        let errorCount = try evaluateJS("document.documentElement.dataset.mermaidErrorCount", in: webView) as? String
        let bodyText = try evaluateJS("document.getElementById('preview-root').innerText", in: webView) as? String

        XCTAssertEqual(fallbackCount, 1)
        XCTAssertEqual(errorCount, "1")
        XCTAssertTrue(bodyText?.contains("Before diagram.") == true)
        XCTAssertTrue(bodyText?.contains("After diagram.") == true)
    }

    func testSandboxedWebViewRendersAllSixMermaidDiagramTypesWithDOMPurifySafety() throws {
        let controller = MarkdownPreviewWebController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        controller.containerView.isHidden = false
        controller.containerView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
        window.contentView = controller.containerView
        defer {
            controller.tearDown()
            window.close()
        }

        let validDiagrams: [(name: String, markdown: String)] = [
            (
                "flowchart",
                """
                ```mermaid
                flowchart TD
                    A[Start] --> B[Parse AST]
                    B --> C[Render WKWebView]
                ```
                """
            ),
            (
                "sequenceDiagram",
                """
                ```mermaid
                sequenceDiagram
                    Editor->>Compiler: compilePreviewHTML(source)
                    Compiler-->>Editor: PreviewHTMLOutput
                ```
                """
            ),
            (
                "stateDiagram-v2",
                """
                ```mermaid
                stateDiagram-v2
                    [*] --> Idle
                    Idle --> Parsing
                    Parsing --> Patched
                ```
                """
            ),
            (
                "gantt",
                """
                ```mermaid
                gantt
                    title Conformance Roadmap
                    section Phase 1
                    Harness :done, 2026-10-01, 5d
                ```
                """
            ),
            (
                "classDiagram",
                """
                ```mermaid
                classDiagram
                    MarkdownRichTextCompiler --> PreviewHTMLOutput
                ```
                """
            ),
            (
                "erDiagram",
                """
                ```mermaid
                erDiagram
                    SNIPPET ||--o{ TAG : has
                ```
                """
            )
        ]

        for diagram in validDiagrams {
            if let existing = controller.webView {
                _ = try evaluateJS("document.documentElement.dataset.renderState = 'pending';", in: existing)
            }
            let preview = MarkdownRichTextCompiler.compilePreviewHTML(diagram.markdown)
            controller.update(html: preview.html, plainText: preview.plainText, isDarkMode: true, fontSize: 13)
            let webView = try XCTUnwrap(controller.webView)
            try waitForPreviewRender(in: webView)

            let svgCount = try evaluateJS("document.querySelectorAll('#preview-root .mermaid-diagram svg').length", in: webView) as? Int
            let fallbackCount = try evaluateJS("document.querySelectorAll('#preview-root .mermaid-fallback').length", in: webView) as? Int
            let renderedCount = try evaluateJS("document.documentElement.dataset.mermaidRenderedCount", in: webView) as? String
            let errorCount = try evaluateJS("document.documentElement.dataset.mermaidErrorCount", in: webView) as? String
            let forbiddenTags = try evaluateJS(
                "document.querySelectorAll('#preview-root script, #preview-root foreignObject, #preview-root iframe, #preview-root object, #preview-root embed').length",
                in: webView
            ) as? Int

            XCTAssertEqual(svgCount, 1, "Expected SVG for Mermaid \(diagram.name)")
            XCTAssertEqual(fallbackCount, 0, "Expected no fallback for Mermaid \(diagram.name)")
            XCTAssertEqual(renderedCount, "1", "Expected mermaidRenderedCount=1 for \(diagram.name)")
            XCTAssertEqual(errorCount, "0", "Expected mermaidErrorCount=0 for \(diagram.name)")
            XCTAssertEqual(forbiddenTags, 0, "Expected DOMPurify-clean SVG for \(diagram.name)")
        }

        let malformedDiagrams: [(name: String, markdown: String)] = [
            (
                "malformed_syntax",
                """
                ```mermaid
                graph TD
                    A --> --> -->
                ```
                """
            ),
            (
                "malformed_empty",
                """
                ```mermaid
                ```
                """
            )
        ]

        for diagram in malformedDiagrams {
            if let existing = controller.webView {
                _ = try evaluateJS("document.documentElement.dataset.renderState = 'pending';", in: existing)
            }
            let preview = MarkdownRichTextCompiler.compilePreviewHTML(diagram.markdown)
            controller.update(html: preview.html, plainText: preview.plainText, isDarkMode: false, fontSize: 13)
            let webView = try XCTUnwrap(controller.webView)
            try waitForPreviewRender(in: webView)

            let svgCount = try evaluateJS("document.querySelectorAll('#preview-root .mermaid-diagram svg').length", in: webView) as? Int
            let fallbackCount = try evaluateJS("document.querySelectorAll('#preview-root .mermaid-fallback').length", in: webView) as? Int
            let renderedCount = try evaluateJS("document.documentElement.dataset.mermaidRenderedCount", in: webView) as? String
            let errorCount = try evaluateJS("document.documentElement.dataset.mermaidErrorCount", in: webView) as? String

            XCTAssertEqual(svgCount, 0, "Expected 0 SVGs for \(diagram.name)")
            XCTAssertEqual(fallbackCount, 1, "Expected 1 fallback for \(diagram.name)")
            XCTAssertEqual(renderedCount, "0", "Expected mermaidRenderedCount=0 for \(diagram.name)")
            XCTAssertEqual(errorCount, "1", "Expected mermaidErrorCount=1 for \(diagram.name)")
        }
    }

    func testClosingSnippetEditorReleasesWKWebView() throws {
        let group = SnippetGroup(name: "General")
        weak var weakWebView: WKWebView?

        try autoreleasepool {
            SnippetEditorSheet.present(
                from: nil,
                existing: nil,
                draft: nil,
                groups: [group],
                currentGroupID: group.id,
                loc: loc,
                completion: { _, _ in .refused(.failed("test host")) }
            )

            let panel = try XCTUnwrap(
                NSApp.windows.compactMap { $0 as? NSPanel }.first {
                    $0.isVisible && String(describing: type(of: $0)).contains("EditorKeyablePanel")
                }
            )
            let views = descendants(of: try XCTUnwrap(panel.contentView))
            let buttons = views.compactMap { $0 as? NSButton }
            let textViews = views.compactMap { $0 as? NSTextView }

            let plainChip = try XCTUnwrap(
                buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.plainText") })
            )
            let previewButton = try XCTUnwrap(
                buttons.first(where: { $0.accessibilityLabel() == loc.s("editor.markdown.preview") })
            )
            let replacementView = try XCTUnwrap(
                textViews.first(where: { $0.accessibilityLabel() == loc.s("ax.editor.replacement") })
            )
            let previewContainer = try XCTUnwrap(
                views.first(where: { $0 is MarkdownPreviewContainerView })
            )

            plainChip.performClick(nil)
            replacementView.string = "## Release Test"
            previewButton.performClick(nil)
            settle(panel)

            let createdWebView = try XCTUnwrap(
                descendants(of: previewContainer).compactMap { $0 as? WKWebView }.first
            )
            weakWebView = createdWebView
            XCTAssertNotNil(weakWebView)

            SnippetEditorSheet.dismiss()
        }

        runMainLoop(for: 0.1)
        XCTAssertNil(weakWebView, "Closing the snippet editor sheet must tear down and release WKWebView")
    }

    func testTextDidChangeIsScopedToReplacementEditor() {
        let group = SnippetGroup(name: "General")
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        _ = controller.view
        XCTAssertTrue(controller.replacementView.delegate === controller)

        let unrelatedTextView = NSTextView()
        controller.previewRefreshWorkItem?.cancel()
        controller.previewRefreshWorkItem = nil
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: unrelatedTextView))
        XCTAssertNil(
            controller.previewRefreshWorkItem,
            "A change notification from an unrelated text view must not schedule an editor refresh"
        )

        controller.textDidChange(
            Notification(name: NSText.didChangeNotification, object: controller.replacementView)
        )
        XCTAssertNotNil(controller.previewRefreshWorkItem)
        controller.previewRefreshWorkItem?.cancel()
        controller.previewRefreshWorkItem = nil
    }

    private final class ThreadSafeBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ value: Value) {
            storage = value
        }

        var value: Value {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            set {
                lock.lock()
                storage = newValue
                lock.unlock()
            }
        }
    }

    func testRefreshPreviewCompilesHTMLOffMainThreadAndAppliesOnMainActor() {
        let group = SnippetGroup(name: "General")
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        _ = controller.view
        defer { controller.tearDownMarkdownPreview() }

        // The stage speaks its preview only as "<trigger> expands to <preview>"; with no trigger
        // it says "No trigger yet" and nothing else. Give the snippet a trigger so the stage's
        // accessibility value can show whether the compiled preview reached it.
        controller.triggerField.stringValue = ":async"
        controller.triggerDidChange()
        controller.plainChip.isOn = false
        controller.updateMarkdownBarVisibility()
        controller.isMarkdownPreviewActive = true
        controller.replacementView.string = "## Async **Preview**"

        let compilerRanOnMainThread = ThreadSafeBox<Bool?>(nil)
        var appliedOnMainThread: Bool?
        let appliedExpectation = expectation(description: "async markdown preview applied on MainActor")

        controller.compilePreviewHTML = { markdown, literalRanges in
            compilerRanOnMainThread.value = Thread.isMainThread
            return MarkdownRichTextCompiler.compilePreviewHTML(markdown, literalRanges: literalRanges)
        }
        controller.onMarkdownPreviewApplied = { _ in
            appliedOnMainThread = Thread.isMainThread
            appliedExpectation.fulfill()
        }

        controller.refreshPreview()
        wait(for: [appliedExpectation], timeout: 5.0)

        XCTAssertEqual(compilerRanOnMainThread.value, false, "compilePreviewHTML must execute off the main thread")
        XCTAssertEqual(appliedOnMainThread, true, "markdownPreviewController.update and stage.updatePreview must run on @MainActor")
        XCTAssertTrue(controller.markdownPreviewController.lastRenderedHTML.contains("<strong>Preview</strong>"))
        XCTAssertEqual(controller.markdownPreviewController.lastRenderedPlainText, "Async Preview")
        let stageAX = controller.stage.accessibilityValue() as? String ?? ""
        XCTAssertTrue(stageAX.contains(":async"), "Expected the stage to name its trigger, got: \(stageAX)")
        XCTAssertTrue(stageAX.contains("Async Preview"), "Expected stage preview to reflect compiled text, got: \(stageAX)")
    }

    func testRapidSequentialEditsDiscardStaleBackgroundCompilationAndApplyFinalEditOnly() {
        let group = SnippetGroup(name: "General")
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        _ = controller.view
        defer { controller.tearDownMarkdownPreview() }

        controller.plainChip.isOn = false
        controller.updateMarkdownBarVisibility()
        controller.isMarkdownPreviewActive = true

        let firstStarted = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let finalApplied = expectation(description: "final edit applied")
        var appliedPlainTexts: [String] = []

        controller.compilePreviewHTML = { markdown, literalRanges in
            if markdown.contains("First Edit") {
                firstStarted.signal()
                _ = releaseFirst.wait(timeout: .now() + 5.0)
            }
            return MarkdownRichTextCompiler.compilePreviewHTML(markdown, literalRanges: literalRanges)
        }
        controller.onMarkdownPreviewApplied = { [weak controller] _ in
            guard let controller else { return }
            appliedPlainTexts.append(controller.markdownPreviewController.lastRenderedPlainText)
            if controller.markdownPreviewController.lastRenderedPlainText == "Final Edit" {
                finalApplied.fulfill()
            }
        }

        controller.replacementView.string = "**First Edit**"
        controller.refreshPreview()
        XCTAssertEqual(
            firstStarted.wait(timeout: .now() + 5.0),
            .success,
            "Expected first background compilation to start on worker queue"
        )

        // Queue rapid sequential edits while the first compilation is still in flight.
        controller.replacementView.string = "**Second Edit**"
        controller.refreshPreview()
        controller.replacementView.string = "**Final Edit**"
        controller.refreshPreview()

        // Allow the stale first compilation to finish; its revision token is now invalid.
        releaseFirst.signal()

        wait(for: [finalApplied], timeout: 5.0)
        runMainLoop(for: 0.05)

        XCTAssertEqual(appliedPlainTexts, ["Final Edit"], "Stale background results must be discarded")
        XCTAssertEqual(controller.markdownPreviewController.lastRenderedPlainText, "Final Edit")
        XCTAssertTrue(controller.markdownPreviewController.lastRenderedHTML.contains("<strong>Final Edit</strong>"))
    }

    func testClearingTextSwitchingAwayFromMarkdownAndClosingInvalidatePendingPreview() {
        let group = SnippetGroup(name: "General")
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        _ = controller.view
        defer { controller.tearDownMarkdownPreview() }

        func verifyCancellation(
            markdown: String,
            action: () -> Void
        ) {
            controller.plainChip.isOn = false
            controller.updateMarkdownBarVisibility()
            controller.isMarkdownPreviewActive = true
            controller.markdownPreviewController.clear()

            let started = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            var appliedCount = 0

            controller.compilePreviewHTML = { text, literalRanges in
                started.signal()
                _ = release.wait(timeout: .now() + 5.0)
                return MarkdownRichTextCompiler.compilePreviewHTML(text, literalRanges: literalRanges)
            }
            controller.onMarkdownPreviewApplied = { _ in
                appliedCount += 1
            }

            controller.replacementView.string = markdown
            controller.refreshPreview()
            XCTAssertEqual(started.wait(timeout: .now() + 5.0), .success)

            let revisionBefore = controller.previewRevision
            action()
            XCTAssertNotEqual(controller.previewRevision, revisionBefore, "Expected active revision token to be invalidated")

            release.signal()
            runMainLoop(for: 0.1)

            XCTAssertEqual(appliedCount, 0, "Invalidated background preview must never apply")
            XCTAssertTrue(controller.markdownPreviewController.lastRenderedHTML.isEmpty)
        }

        // 1. Clearing text cancels pending compilation and invalidates the revision token.
        verifyCancellation(markdown: "**Before Clear**") {
            controller.replacementView.string = ""
            controller.refreshPreview()
        }

        // 2. Switching away from Markdown mode cancels pending compilation and tears down preview.
        verifyCancellation(markdown: "**Before Plain Mode**") {
            controller.plainChip.isOn = true
            controller.updateMarkdownBarVisibility()
        }
        XCTAssertNil(controller.markdownPreviewController.webView)

        // 3. Closing / tearing down cancels pending compilation and releases WKWebView.
        verifyCancellation(markdown: "**Before Close**") {
            controller.tearDownMarkdownPreview()
        }
        XCTAssertNil(controller.markdownPreviewController.webView)
    }

    func testMermaidSVGSanitizerEnforcesURIHooksForbidsImageTagsAndCleansUpHooks() throws {
        let controller = MarkdownPreviewWebController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        controller.containerView.isHidden = false
        controller.containerView.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
        window.contentView = controller.containerView
        defer {
            controller.tearDown()
            window.close()
        }

        let preview = MarkdownRichTextCompiler.compilePreviewHTML("Ready")
        controller.update(html: preview.html, plainText: preview.plainText, isDarkMode: true, fontSize: 13)
        let webView = try XCTUnwrap(controller.webView)
        try waitForPreviewRender(in: webView)

        let script = """
        (function() {
          var payload = '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">'
            + '<image href="https://evil.example/pixel.png" />'
            + '<filter id="f1"><feImage href="data:image/png;base64,AA==" /><feGaussianBlur stdDeviation="1" /></filter>'
            + '<foreignObject><div><script>alert(1)</script></div></foreignObject>'
            + '<a href="javascript:alert(1)"><text>js</text></a>'
            + '<a href="java&#x09;script:alert(2)"><text>tab</text></a>'
            + '<a href="data:text/html,<script>alert(3)</script>"><text>data</text></a>'
            + '<a href="vbscript:msgbox(1)"><text>vbs</text></a>'
            + '<a href="ftp://evil.example/file"><text>ftp</text></a>'
            + '<a href="//evil.example/proto"><text>proto</text></a>'
            + '<a href="#internal-node"><text>frag</text></a>'
            + '<a href="https://example.com/docs"><text>docs</text></a>'
            + '</svg>';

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
            var cleaned = window.devtypeSanitizeSVG(payload);
            var hooksAfterNormal = activeHooks.length;
            var host = document.createElement('div');
            host.innerHTML = cleaned;
            var forbiddenCount = host.querySelectorAll('script, foreignObject, iframe, object, embed, image, feImage').length;
            var hrefs = Array.prototype.map.call(host.querySelectorAll('a[href]'), function(a) {
              return a.getAttribute('href');
            });

            window.DOMPurify.sanitize = function() { throw new Error('boom'); };
            var threw = false;
            try {
              window.devtypeSanitizeSVG('<svg></svg>');
            } catch (_err) {
              threw = true;
            }
            var hooksAfterThrow = activeHooks.length;

            return JSON.stringify({
              forbiddenCount: forbiddenCount,
              hrefs: hrefs,
              hasFilter: Boolean(host.querySelector('filter')),
              hooksAfterNormal: hooksAfterNormal,
              threw: threw,
              hooksAfterThrow: hooksAfterThrow
            });
          } finally {
            window.DOMPurify.addHook = origAdd;
            window.DOMPurify.removeHook = origRemove;
            window.DOMPurify.sanitize = origSanitize;
          }
        })()
        """

        let rawJSON = try XCTUnwrap(try evaluateJS(script, in: webView) as? String)
        struct SanitizerReport: Decodable {
            let forbiddenCount: Int
            let hrefs: [String]
            let hasFilter: Bool
            let hooksAfterNormal: Int
            let threw: Bool
            let hooksAfterThrow: Int
        }
        let report = try JSONDecoder().decode(SanitizerReport.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(report.forbiddenCount, 0)
        XCTAssertEqual(report.hrefs, ["#internal-node", "https://example.com/docs"])
        XCTAssertTrue(report.hasFilter)
        XCTAssertEqual(report.hooksAfterNormal, 0)
        XCTAssertTrue(report.threw)
        XCTAssertEqual(report.hooksAfterThrow, 0)
    }
}
