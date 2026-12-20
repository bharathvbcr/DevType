import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class InteractiveOverlayPanelTests: XCTestCase {
    private let expectedOverlayBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .transient
    ]

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        InlineSearchPanel.close()
        AIActionPanel.close()
        AIPreviewPanel.close()
    }

    override func tearDown() {
        InlineSearchPanel.close()
        AIActionPanel.close()
        AIPreviewPanel.close()
        super.tearDown()
    }

    private func makeHostWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
    }

    private func activeFloatingGlassPanel(excluding existing: Set<ObjectIdentifier> = []) throws -> NSPanel {
        try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? NSPanel }
                .first { panel in
                    panel.isVisible
                        && panel.canBecomeKey
                        && panel.contentView is GlassContainerView
                        && !existing.contains(ObjectIdentifier(panel))
                }
        )
    }

    private func waitForInlineSearchPanel(timeout: TimeInterval = 2.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !InlineSearchPanel.isOpen && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return InlineSearchPanel.isOpen
    }

    // MARK: - Overlay collectionBehavior across all four interactive panels

    func testFillInPanelSetsFullScreenOverlayBehaviorOnlyWhenFreeFloating() {
        let field = FillField(id: 1, name: "Name", kind: .text, defaultValue: "")

        let freeFloating = FillInPanel.present(
            title: "Free-floating fill-in",
            fields: [field],
            aboveWindow: nil
        ) { _ in }
        defer { freeFloating.close() }
        XCTAssertEqual(freeFloating.collectionBehavior, expectedOverlayBehavior)
        freeFloating.close()

        let host = makeHostWindow()
        let anchored = FillInPanel.present(
            title: "Anchored fill-in",
            fields: [field],
            aboveWindow: host
        ) { _ in }
        defer { anchored.close() }
        XCTAssertFalse(anchored.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(anchored.worksWhenModal)
    }

    func testInlineSearchPanelSetsFullScreenOverlayBehavior() throws {
        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        InlineSearchPanel.open(mode: .insert) { _, _, _ in }
        XCTAssertTrue(waitForInlineSearchPanel(), "InlineSearchPanel should open asynchronously")
        let panel = try activeFloatingGlassPanel(excluding: existing)
        XCTAssertEqual(panel.collectionBehavior, expectedOverlayBehavior)
        InlineSearchPanel.close()
    }

    func testAIActionPanelSetsFullScreenOverlayBehaviorOnlyWhenFreeFloating() throws {
        let existingFree = Set(NSApp.windows.map(ObjectIdentifier.init))
        AIActionPanel.present(
            input: "Sample text",
            source: .live,
            aboveWindow: nil,
            onPick: { _, _ in }
        )
        let freeFloating = try activeFloatingGlassPanel(excluding: existingFree)
        XCTAssertEqual(freeFloating.collectionBehavior, expectedOverlayBehavior)
        AIActionPanel.close()

        let host = makeHostWindow()
        let existingAnchored = Set(NSApp.windows.map(ObjectIdentifier.init))
        AIActionPanel.present(
            input: "Sample text",
            source: .live,
            aboveWindow: host,
            onPick: { _, _ in }
        )
        let anchored = try activeFloatingGlassPanel(excluding: existingAnchored)
        XCTAssertFalse(anchored.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(anchored.worksWhenModal)
        AIActionPanel.close()
    }

    func testAIPreviewPanelSetsFullScreenOverlayBehaviorOnlyWhenFreeFloating() throws {
        let existingFree = Set(NSApp.windows.map(ObjectIdentifier.init))
        AIPreviewPanel.present(
            input: "**bold**",
            kind: .removeMarkdown,
            sourceApp: nil,
            aboveWindow: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in }
        )
        let freeFloating = try activeFloatingGlassPanel(excluding: existingFree)
        XCTAssertEqual(freeFloating.collectionBehavior, expectedOverlayBehavior)
        AIPreviewPanel.close()

        let host = makeHostWindow()
        let existingAnchored = Set(NSApp.windows.map(ObjectIdentifier.init))
        AIPreviewPanel.present(
            input: "**bold**",
            kind: .removeMarkdown,
            sourceApp: nil,
            aboveWindow: host,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in }
        )
        let anchored = try activeFloatingGlassPanel(excluding: existingAnchored)
        XCTAssertFalse(anchored.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(anchored.worksWhenModal)
        AIPreviewPanel.close()
    }

    // MARK: - Guardrails: DevTypeTheme.styleFloatingPanel & WindowOrdering activation policy

    func testStyleFloatingPanelDoesNotAddFullScreenOverlayCollectionBehavior() {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(panel)
        XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertFalse(panel.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    func testShouldPresentWithoutAppActivationRespectsAboveWindowAndActivationPolicy() {
        let nonActivatingPanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let regularPanel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let host = makeHostWindow()

        XCTAssertTrue(
            WindowOrdering.shouldPresentWithoutAppActivation(
                panel: nonActivatingPanel,
                aboveWindow: nil,
                activationPolicy: .accessory
            )
        )
        XCTAssertFalse(
            WindowOrdering.shouldPresentWithoutAppActivation(
                panel: nonActivatingPanel,
                aboveWindow: host,
                activationPolicy: .accessory
            )
        )
        XCTAssertFalse(
            WindowOrdering.shouldPresentWithoutAppActivation(
                panel: nonActivatingPanel,
                aboveWindow: nil,
                activationPolicy: .regular
            )
        )
        XCTAssertFalse(
            WindowOrdering.shouldPresentWithoutAppActivation(
                panel: regularPanel,
                aboveWindow: nil,
                activationPolicy: .accessory
            )
        )
    }
}
