import AppKit
import CoreGraphics
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class PassiveCaretHUDAndInlineBarTests: XCTestCase {

    private let primaryScreen = CaretAnchorResolver.ScreenDescriptor(
        frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
        visibleFrame: CGRect(x: 0, y: 40, width: 1_920, height: 1_015),
        isPrimary: true
    )

    override func tearDown() {
        InlineRewriteBarPanel.close()
        AIPreviewPanel.close()
        PassiveCaretOverlayCoordinator.shared.dismiss(reason: .explicit)
        super.tearDown()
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
            orderFront: { _ in },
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(acceptedSuggestions, [suggestion])
        XCTAssertEqual(coordinator.lastDismissReason, .accepted)

        // Re-present and press bare Esc: consumes and hides without inserting.
        coordinator.presentSuggestion(suggestion)
        XCTAssertTrue(coordinator.isActive)
        let escDecision = coordinator.handleTapKeyDown(keyCode: 53, flags: [], isAutorepeat: false)
        XCTAssertEqual(escDecision, .consume)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
            orderFront: { _ in },
            insertCompletion: { _ in },
            installAppSwitchObserver: false
        )

        coordinator.presentSuggestion(.init(text: "hello"))
        XCTAssertTrue(coordinator.isActive)
        let otherKey = coordinator.handleTapKeyDown(keyCode: 0, flags: [], isAutorepeat: false)
        XCTAssertEqual(otherKey, .passThrough)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(coordinator.lastDismissReason, .otherKeystroke)

        coordinator.presentSuggestion(.init(text: "hello"))
        XCTAssertTrue(coordinator.isActive)
        coordinator.handleTapMouseDown()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(runCount, 2)
        XCTAssertEqual(InlineRewriteBarPanel.activeResultTextForTesting, "The quick brown fox v2")

        // Expand action hands off to 660x460 AIPreviewPanel without dropping generated text
        InlineRewriteBarPanel.triggerExpandForTesting()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(InlineRewriteBarPanel.didAnchorToCaretForTesting)
        InlineRewriteBarPanel.triggerReplaceForTesting()
        XCTAssertEqual(replacedTexts, ["The quick brown fox v3"])
        XCTAssertFalse(InlineRewriteBarPanel.isOpen)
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
