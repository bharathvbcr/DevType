import AppKit
import CoreGraphics
@testable import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class PassiveCaretHUDAndInlineBarTests: XCTestCase {

    private let primaryScreen = CaretAnchorResolver.ScreenDescriptor(
        frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
        visibleFrame: CGRect(x: 0, y: 40, width: 1_920, height: 1_015),
        isPrimary: true
    )

    override func setUp() {
        super.setUp()
        // The bar gives way to the full panel when the host Mac runs an assistive technology.
        DevTypeAccessibility.prefersKeyboardOperablePanelsOverride = false
    }

    override func tearDown() {
        DevTypeAccessibility.prefersKeyboardOperablePanelsOverride = nil
        InlineRewriteBarPanel.close()
        AIPreviewPanel.close()
        PassiveCaretOverlayCoordinator.shared.dismiss(reason: .explicit)
        super.tearDown()
    }

    private func waitUntil(_ delivered: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !delivered(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - GhostTextHUDPanel & PassiveCaretOverlayCoordinator

    func testGhostTextHUDPanelIsNonActivatingAndIgnoresMouseEvents() {
        let panel = GhostTextHUDPanel()
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        panel.updateSuggestion("completion text")
        panel.position(
            anchorRect: CGRect(x: 400, y: 500, width: 1, height: 18),
            screens: [primaryScreen]
        )
        XCTAssertTrue(panel.didAnchorToCaret)
        panel.close()
    }

    func testGhostTextHUDPanelFallsBackToPositionNearTopWhenBoundsUnavailable() {
        let panel = GhostTextHUDPanel()
        panel.updateSuggestion("fallback text")
        panel.position(anchorRect: nil, screens: [primaryScreen])
        XCTAssertFalse(panel.didAnchorToCaret)
        panel.close()
    }

    func testPassiveCoordinatorAcceptsOnBareTabAndDismissesOnBareEscapeWithoutSuspendingMatching() {
        var acceptedSuggestions: [PassiveCaretOverlayCoordinator.Suggestion] = []
        let anchor = CaretAnchorResolver.ResolvedAnchor(
            appKitRect: CGRect(x: 320, y: 540, width: 1, height: 18),
            axRect: CGRect(x: 320, y: 522, width: 1, height: 18),
            source: .characterRange
        )
        let coordinator = PassiveCaretOverlayCoordinator(
            isSecureInputActive: { false },
            isFrontmostAppMuted: { false },
            isModalOverlayActive: { false },
            anchorResolver: { _, completion in completion(.resolved(anchor)) },
            screensProvider: { [self.primaryScreen] },
            presentPanel: { _ in },
            insertCompletion: { acceptedSuggestions.append($0) },
            installAppSwitchObserver: false
        )

        let baselineSuspensions = EventTapEngine.shared.matchingSuspensionDiagnostics().count
        let suggestion = PassiveCaretOverlayCoordinator.Suggestion(text: " world!")
        coordinator.presentSuggestion(suggestion)

        XCTAssertTrue(coordinator.isActive)
        XCTAssertEqual(coordinator.activePanel?.canBecomeKey, false)
        XCTAssertEqual(coordinator.activePanel?.ignoresMouseEvents, true)
        XCTAssertEqual(
            EventTapEngine.shared.matchingSuspensionDiagnostics().count,
            baselineSuspensions,
            "Presenting passive ghost text must leave EventTapEngine matching unsuspended"
        )

        // Bare Tab consumes and inserts the completion.
        let tabDecision = coordinator.handleTapKeyDown(keyCode: 48, flags: [], isAutorepeat: false)
        XCTAssertEqual(tabDecision, .consume)
        runMainLoop(for: 0.05)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(acceptedSuggestions, [suggestion])
        XCTAssertEqual(coordinator.lastDismissReason, .accepted)

        // Re-present and press bare Esc: consumes and hides without inserting.
        coordinator.presentSuggestion(suggestion)
        XCTAssertTrue(coordinator.isActive)
        let escDecision = coordinator.handleTapKeyDown(keyCode: 53, flags: [], isAutorepeat: false)
        XCTAssertEqual(escDecision, .consume)
        runMainLoop(for: 0.05)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(acceptedSuggestions.count, 1)
        XCTAssertEqual(coordinator.lastDismissReason, .escapeKey)
    }

    func testPassiveCoordinatorDismissesOnMouseDownOtherKeystrokeAndBlocksSecureOrMutedContext() {
        var secureActive = false
        var muted = false
        let anchor = CaretAnchorResolver.ResolvedAnchor(
            appKitRect: CGRect(x: 320, y: 540, width: 1, height: 18),
            axRect: CGRect(x: 320, y: 522, width: 1, height: 18),
            source: .characterRange
        )
        let coordinator = PassiveCaretOverlayCoordinator(
            isSecureInputActive: { secureActive },
            isFrontmostAppMuted: { muted },
            isModalOverlayActive: { false },
            anchorResolver: { _, completion in completion(.resolved(anchor)) },
            screensProvider: { [self.primaryScreen] },
            presentPanel: { _ in },
            insertCompletion: { _ in },
            installAppSwitchObserver: false
        )

        coordinator.presentSuggestion(.init(text: "hello"))
        XCTAssertTrue(coordinator.isActive)
        let otherKey = coordinator.handleTapKeyDown(keyCode: 0, flags: [], isAutorepeat: false)
        XCTAssertEqual(otherKey, .passThrough)
        runMainLoop(for: 0.05)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(coordinator.lastDismissReason, .otherKeystroke)

        coordinator.presentSuggestion(.init(text: "hello"))
        XCTAssertTrue(coordinator.isActive)
        coordinator.handleTapMouseDown()
        runMainLoop(for: 0.05)
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(coordinator.lastDismissReason, .mouseDown)

        secureActive = true
        coordinator.presentSuggestion(.init(text: "secret"))
        XCTAssertFalse(coordinator.isActive, "Passive ghost text must stay disabled during Secure Input")
        secureActive = false

        muted = true
        coordinator.presentSuggestion(.init(text: "muted"))
        XCTAssertFalse(coordinator.isActive, "Passive ghost text must stay disabled in muted apps")
    }

    // MARK: - InlineRewriteBarPanel

    func testInlineRewriteBarRoutingPolicySeparatesShortAndLongSelections() {
        XCTAssertTrue(
            InlineRewriteBarPanel.shouldUseCompactBar(
                input: "Fix this short sentence.",
                kind: .rewrite,
                aboveWindow: nil
            )
        )
        let longText = String(repeating: "word ", count: 200)
        XCTAssertFalse(
            InlineRewriteBarPanel.shouldUseCompactBar(
                input: longText,
                kind: .rewrite,
                aboveWindow: nil
            )
        )
        let multiParagraph = "Line 1\nLine 2\nLine 3\nLine 4\nLine 5"
        XCTAssertFalse(
            InlineRewriteBarPanel.shouldUseCompactBar(
                input: multiParagraph,
                kind: .rewrite,
                aboveWindow: nil
            )
        )
        let dummyWindow = NSWindow()
        XCTAssertFalse(
            InlineRewriteBarPanel.shouldUseCompactBar(
                input: "Short in-app text",
                kind: .rewrite,
                aboveWindow: dummyWindow
            )
        )
    }

    func testInlineRewriteBarAnchorsStreamsWordDiffSupportsActionsAndExpandsToAIPreviewPanel() {
        let anchor = CaretAnchorResolver.ResolvedAnchor(
            appKitRect: CGRect(x: 420, y: 600, width: 80, height: 20),
            axRect: CGRect(x: 420, y: 460, width: 80, height: 20),
            source: .characterRange
        )
        var copiedTexts: [String] = []
        var replacedTexts: [String] = []
        var runCount = 0

        let runner: AIPreviewGenerationRunner = { _, _, _, _, onPartial, _, completion in
            runCount += 1
            let version = runCount
            onPartial("The quick brown")
            completion(.success("The quick brown fox v\(version)"))
            return AITransformDiscardHandle.unattached()
        }

        InlineRewriteBarPanel.present(
            input: "The slow brown fox",
            kind: .rewrite,
            sourceApp: nil,
            clipboardWriter: { text in
                copiedTexts.append(text)
                return true
            },
            anchorResolver: { _, completion in completion(.resolved(anchor)) },
            screensProvider: { [self.primaryScreen] },
            onReplace: { text, _ in replacedTexts.append(text) },
            generationRunner: runner,
            installDismissWatchers: false
        )

        waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == "The quick brown fox v1" }
        XCTAssertTrue(InlineRewriteBarPanel.isOpen)
        XCTAssertTrue(InlineRewriteBarPanel.didAnchorToCaretForTesting)
        XCTAssertEqual(InlineRewriteBarPanel.activeResultTextForTesting, "The quick brown fox v1")
        XCTAssertTrue(
            InlineRewriteBarPanel.activeDiffAttributedStringForTesting?.string.contains("quick") == true
        )

        // Copy action
        InlineRewriteBarPanel.triggerCopyForTesting()
        XCTAssertEqual(copiedTexts, ["The quick brown fox v1"])

        // Retry action
        InlineRewriteBarPanel.triggerRetryForTesting()
        waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == "The quick brown fox v2" }
        XCTAssertEqual(runCount, 2)
        XCTAssertEqual(InlineRewriteBarPanel.activeResultTextForTesting, "The quick brown fox v2")

        // Expand action hands off to 660x460 AIPreviewPanel without dropping generated text
        InlineRewriteBarPanel.triggerExpandForTesting()
        runMainLoop(for: 0.05)
        XCTAssertFalse(InlineRewriteBarPanel.isOpen)
        XCTAssertTrue(AIPreviewPanel.isOpen)
        XCTAssertEqual(AIPreviewPanel.activePanelSizeForTesting, AIPreviewPanel.panelSize)
        XCTAssertEqual(AIPreviewPanel.activeResultTextForTesting, "The quick brown fox v2")
        XCTAssertEqual(runCount, 2, "Expanding must preserve generated text without re-running generation")

        // Verify Replace action directly on InlineRewriteBarPanel
        AIPreviewPanel.close()
        InlineRewriteBarPanel.present(
            input: "The slow brown fox",
            kind: .rewrite,
            sourceApp: nil,
            anchorResolver: { _, completion in completion(.unavailable(.axError(.cannotComplete))) },
            screensProvider: { [self.primaryScreen] },
            onReplace: { text, _ in replacedTexts.append(text) },
            generationRunner: runner,
            installDismissWatchers: false
        )
        waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == "The quick brown fox v3" }
        XCTAssertFalse(InlineRewriteBarPanel.didAnchorToCaretForTesting)
        InlineRewriteBarPanel.triggerReplaceForTesting()
        XCTAssertEqual(replacedTexts, ["The quick brown fox v3"])
        XCTAssertFalse(InlineRewriteBarPanel.isOpen)
    }

    func testInlineBarKeepsReplaceAndCopyDisabledUntilTheResultCompletes() throws {
        let run = BarRun()
        presentBar(run)
        let partial = "The quick brown"
        run.partial?(partial)
        waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == partial }
        XCTAssertEqual(InlineRewriteBarPanel.activeResultTextForTesting, partial)
        XCTAssertFalse(try barButton("handleReplaceAction").isEnabled)
        XCTAssertFalse(try barButton("handleCopyAction").isEnabled)
        InlineRewriteBarPanel.triggerReplaceForTesting()
        InlineRewriteBarPanel.triggerCopyForTesting()
        XCTAssertEqual(run.replaced, [], "A cut-off result must not be inserted")
        XCTAssertEqual(run.copied, [], "A cut-off result must not be copied")
        XCTAssertTrue(InlineRewriteBarPanel.isOpen)

        let finished = "The quick brown fox"
        run.completion?(.success(finished))
        waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == finished }
        XCTAssertTrue(try barButton("handleReplaceAction").isEnabled)
        XCTAssertTrue(try barButton("handleCopyAction").isEnabled)

        // A straggling partial must not cut the finished text short again.
        run.partial?(partial)
        runMainLoop(for: 0.05)
        InlineRewriteBarPanel.triggerCopyForTesting()
        InlineRewriteBarPanel.triggerReplaceForTesting()
        XCTAssertEqual(run.copied, [finished])
        XCTAssertEqual(run.replaced, [finished])
    }

    func testInlineBarClearsOutputAGuardRejectedAndIgnoresLatePartials() throws {
        let partial = "The quick brown"
        let rejections: [AITransformError] = [.refusal, .promptEcho, .languageDrift, .unexpectedRewrite]
        for rejection in rejections {
            let run = BarRun()
            presentBar(run)
            run.partial?(partial)
            waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == partial }
            run.completion?(.failure(rejection))
            waitUntil { InlineRewriteBarPanel.activeResultTextForTesting?.isEmpty == true }
            run.partial?(partial)
            runMainLoop(for: 0.05)

            XCTAssertEqual(InlineRewriteBarPanel.activeResultTextForTesting, "", "\(rejection)")
            XCTAssertEqual(InlineRewriteBarPanel.activeDiffAttributedStringForTesting?.string, "", "\(rejection)")
            XCTAssertFalse(try barButton("handleReplaceAction").isEnabled, "\(rejection)")
            XCTAssertFalse(try barButton("handleCopyAction").isEnabled, "\(rejection)")
            InlineRewriteBarPanel.triggerReplaceForTesting()
            InlineRewriteBarPanel.triggerCopyForTesting()
            XCTAssertEqual(run.replaced, [], "\(rejection)")
            XCTAssertEqual(run.copied, [], "\(rejection)")
        }
    }

    func testInlineBarKeepsAUsefulPartialAfterATransportFailure() throws {
        let run = BarRun()
        presentBar(run)
        // Queued together, so the completion can overtake the coalesced partial.
        run.partial?("The quick brown")
        run.completion?(.failure(.decodingFailure))
        runMainLoop(for: 0.1)
        XCTAssertEqual(InlineRewriteBarPanel.activeResultTextForTesting, "The quick brown")
        XCTAssertTrue(try barButton("handleReplaceAction").isEnabled)
        InlineRewriteBarPanel.triggerReplaceForTesting()
        XCTAssertEqual(run.replaced, ["The quick brown"])
    }

    /// Only a finished result may seed the full panel; anything else has to run again there,
    /// queued behind the request the bar abandoned.
    func testExpandingAnUnfinishedOrFailedBarRerunsInsteadOfShowingThePartial() {
        let partial = "The quick brown"
        for failure in [nil, AITransformError.decodingFailure] {
            let run = BarRun()
            presentBar(run)
            run.partial?(partial)
            waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == partial }
            if let failure {
                run.completion?(.failure(failure))
                runMainLoop(for: 0.05)
            }
            InlineRewriteBarPanel.triggerExpandForTesting()
            runMainLoop(for: 0.05)

            XCTAssertFalse(InlineRewriteBarPanel.isOpen)
            XCTAssertTrue(AIPreviewPanel.isOpen)
            XCTAssertEqual(run.superseded.count, 2, "Expanding without a finished result must rerun")
            XCTAssertEqual(AIPreviewPanel.activeResultTextForTesting, "")
            if failure == nil {
                XCTAssertTrue(
                    run.superseded.last.flatMap { $0 } === run.handles.first,
                    "The rerun must wait for the abandoned request or it is refused as busy"
                )
            }
            AIPreviewPanel.close()
        }
    }

    /// Callbacks and side effects of one bar whose generation the test drives by hand.
    private final class BarRun {
        var partial: (@Sendable (String?) -> Void)?
        var completion: (@Sendable (Result<String, AITransformError>) -> Void)?
        /// One entry per generation started: the request it was told to wait for.
        var superseded: [AITransformDiscardHandle?] = []
        var handles: [AITransformDiscardHandle] = []
        var replaced: [String] = []
        var copied: [String] = []
    }

    private func presentBar(_ run: BarRun) {
        InlineRewriteBarPanel.present(
            input: "The slow brown fox",
            kind: .rewrite,
            sourceApp: nil,
            clipboardWriter: { text in
                run.copied.append(text)
                return true
            },
            anchorResolver: { _, completion in completion(.unavailable(.axError(.cannotComplete))) },
            screensProvider: { [self.primaryScreen] },
            onReplace: { text, _ in run.replaced.append(text) },
            generationRunner: { _, _, _, superseded, onPartial, _, completion in
                let handle = AITransformDiscardHandle.unattached()
                run.partial = onPartial
                run.completion = completion
                run.superseded.append(superseded)
                run.handles.append(handle)
                return handle
            },
            installDismissWatchers: false
        )
    }

    private func barButton(_ selector: String) throws -> NSButton {
        func descendants(of view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants(of: $0) }
        }
        let content = try XCTUnwrap(InlineRewriteBarPanel.activePanelForTesting?.contentView)
        let views = descendants(of: content)
        return try XCTUnwrap(
            views.compactMap { $0 as? NSButton }.first { $0.action == NSSelectorFromString(selector) }
        )
    }

    /// The per-app AI policy belongs to the app the text was captured from. The bar used to drop
    /// that bundle ID, so the router checked whatever app happened to be frontmost.
    func testInlineBarAppliesThePerAppAIPolicyOfTheCapturedSourceApp() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InlineBarPolicy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let rules = AppRuleStore(fileURL: directory.appendingPathComponent("app-rules.json"))
        rules.setAIEgressPolicy(.blockAI, for: "com.example.blocked")

        let backend = CountingTransformBackend()
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: backend,
            cloudBackend: backend,
            cloudAvailabilityProvider: { .available },
            providerModeProvider: { .automatic },
            isEnabledProvider: { true },
            frontmostBundleIDProvider: { "com.example.other" },
            appRuleStore: rules
        )

        InlineRewriteBarPanel.present(
            input: "The slow brown fox",
            kind: .rewrite,
            sourceApp: nil,
            sourceAppBundleID: "com.example.blocked",
            anchorResolver: { _, completion in completion(.unavailable(.axError(.cannotComplete))) },
            screensProvider: { [self.primaryScreen] },
            onReplace: { _, _ in XCTFail("A blocked app must never be replaced into") },
            router: router,
            installDismissWatchers: false
        )
        runMainLoop(for: 0.3)

        XCTAssertEqual(backend.callCount, 0, "A blocked source app must not reach any backend")
        XCTAssertEqual(InlineRewriteBarPanel.activeResultTextForTesting, "")
    }

    // MARK: - Source contracts

    func testWindowOrderingNonActivatingFrontDoesNotCallMakeKey() throws {
        let ordering = try SourceTree.text("Sources/DevTypeAppCore/WindowOrdering.swift")
        let body = try SourceTree.functionBody("static func orderNonActivatingFront(", in: ordering)
        XCTAssertTrue(body.contains("DTOrderFrontRegardlessCatchingException(window)"))
        XCTAssertFalse(body.contains("DTMakeKeyCatchingException"))
    }

    func testPassiveLaneNeverCallsSuspendMatchingOrMakeKey() throws {
        let hud = try SourceTree.text("Sources/DevTypeAppCore/GhostTextHUDPanel.swift")
        let coordinator = try SourceTree.text("Sources/DevTypeAppCore/PassiveCaretOverlayCoordinator.swift")
        for source in [hud, coordinator] {
            XCTAssertFalse(source.contains("suspendMatching("))
            XCTAssertFalse(source.contains("DTMakeKeyCatchingException"))
            XCTAssertFalse(source.contains("NSApp.activate"))
        }
        XCTAssertTrue(hud.contains("WindowOrdering.orderNonActivatingFront("))
    }
}

private final class CountingTransformBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "spy.inlineBar"
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int { lock.withLock { calls } }

    func availability() async -> AIModelAvailability { .available }

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        lock.withLock { calls += 1 }
        return .success(input)
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        after _: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        lock.withLock { calls += 1 }
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        once.complete(.success(input))
        return AITransformDiscardHandle(once: once)
    }
}
