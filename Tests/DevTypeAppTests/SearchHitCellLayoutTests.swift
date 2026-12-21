import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SearchHitCellLayoutTests: XCTestCase {
    private let panelWidth: CGFloat = 640
    private let rowHeight: CGFloat = 48

    private let longTitle = String(repeating: "Long Palette Result Title ", count: 6)
    private let longPreview = String(repeating: "Detailed snippet replacement preview content ", count: 6)

    func testLongSnippetLabelsTruncateBeforeJumpKeyCapForNumbersOneThroughNine() {
        _ = NSApplication.shared
        let (container, cell) = makeCellContainer()
        let hit = makeSnippetHit(title: longTitle, replacement: longPreview)

        for jumpNumber in 1...9 {
            cell.configureSnippet(with: hit, jumpNumber: jumpNumber)
            layout(container, cell: cell)

            XCTAssertFalse(cell.jumpCap.isHidden, "Jump cap should be visible for jumpNumber \(jumpNumber)")
            XCTAssertEqual(cell.jumpCap.text, "⌘\(jumpNumber)")
            XCTAssertGreaterThanOrEqual(
                cell.jumpCap.frame.width,
                cell.jumpCap.fittingSize.width - 0.5,
                "Jump cap must not be compressed for jumpNumber \(jumpNumber)"
            )
            XCTAssertLessThan(
                cell.titleLabel.frame.maxX,
                cell.jumpCap.frame.minX,
                "Title label must not overlap jumpCap for jumpNumber \(jumpNumber)"
            )
            XCTAssertLessThan(
                cell.previewLabel.frame.maxX,
                cell.jumpCap.frame.minX,
                "Preview label must not overlap jumpCap for jumpNumber \(jumpNumber)"
            )
            XCTAssertLessThanOrEqual(
                cell.titleLabel.frame.maxX,
                cell.jumpCap.frame.minX - 8 + 0.5,
                "Title label should keep 8pt spacing before jumpCap for jumpNumber \(jumpNumber)"
            )
            XCTAssertLessThanOrEqual(
                cell.previewLabel.frame.maxX,
                cell.jumpCap.frame.minX - 8 + 0.5,
                "Preview label should keep 8pt spacing before jumpCap for jumpNumber \(jumpNumber)"
            )
        }
    }

    func testHighlightedSnippetLabelsTruncateBeforeJumpKeyCap() {
        _ = NSApplication.shared
        let (container, cell) = makeCellContainer()
        let hit = makeSnippetHit(
            title: longTitle,
            replacement: longPreview,
            highlights: [
                SearchHighlight(field: .title, ranges: [0..<4]),
                SearchHighlight(field: .content, ranges: [0..<8])
            ]
        )

        cell.configureSnippet(with: hit, jumpNumber: 3)
        layout(container, cell: cell)

        XCTAssertFalse(cell.jumpCap.isHidden)
        XCTAssertLessThan(cell.titleLabel.frame.maxX, cell.jumpCap.frame.minX)
        XCTAssertLessThan(cell.previewLabel.frame.maxX, cell.jumpCap.frame.minX)
        XCTAssertLessThan(cell.jumpCap.frame.maxX, cell.groupLabel.frame.minX)
    }

    func testReusedCellExpandsLabelsTowardGroupLabelWhenJumpNumberBecomesNil() {
        _ = NSApplication.shared
        let (container, cell) = makeCellContainer()
        let hit = makeSnippetHit(title: longTitle, replacement: longPreview)

        cell.configureSnippet(with: hit, jumpNumber: 1)
        layout(container, cell: cell)
        let titleMaxWithJump = cell.titleLabel.frame.maxX
        let previewMaxWithJump = cell.previewLabel.frame.maxX
        let jumpMinX = cell.jumpCap.frame.minX

        XCTAssertFalse(cell.jumpCap.isHidden)
        XCTAssertLessThan(titleMaxWithJump, jumpMinX)
        XCTAssertLessThan(previewMaxWithJump, jumpMinX)

        cell.configureSnippet(with: hit, jumpNumber: nil)
        layout(container, cell: cell)

        XCTAssertTrue(cell.jumpCap.isHidden)
        XCTAssertGreaterThan(
            cell.titleLabel.frame.maxX,
            titleMaxWithJump,
            "Title label should expand when reused without a jump keycap"
        )
        XCTAssertGreaterThan(
            cell.previewLabel.frame.maxX,
            previewMaxWithJump,
            "Preview label should expand when reused without a jump keycap"
        )
        XCTAssertLessThan(cell.titleLabel.frame.maxX, cell.groupLabel.frame.minX)
        XCTAssertLessThan(cell.previewLabel.frame.maxX, cell.groupLabel.frame.minX)

        cell.configureSnippet(with: hit, jumpNumber: 9)
        layout(container, cell: cell)

        XCTAssertFalse(cell.jumpCap.isHidden)
        XCTAssertEqual(cell.jumpCap.text, "⌘9")
        XCTAssertLessThan(cell.titleLabel.frame.maxX, cell.jumpCap.frame.minX)
        XCTAssertLessThan(cell.previewLabel.frame.maxX, cell.jumpCap.frame.minX)
    }

    func testCommandRowRespectsJumpKeyCapWhenEnabledAndExpandsWhenDisabled() {
        _ = NSApplication.shared
        let (container, cell) = makeCellContainer()
        let command = PaletteCommand(
            id: "test.long.command",
            section: .commands,
            trigger: "cmd",
            titleKey: longTitle,
            subtitleKey: "",
            aliases: [],
            action: .insert
        )

        let enabledHit = PaletteCommandHit(
            command: command,
            score: 100,
            insertText: longPreview,
            preview: longPreview
        )
        cell.configureCommand(enabledHit, jumpNumber: 2, loc: LocalizationManager.shared)
        layout(container, cell: cell)

        XCTAssertFalse(cell.jumpCap.isHidden)
        XCTAssertLessThan(cell.titleLabel.frame.maxX, cell.jumpCap.frame.minX)
        XCTAssertLessThan(cell.previewLabel.frame.maxX, cell.jumpCap.frame.minX)
        let titleMaxWithJump = cell.titleLabel.frame.maxX

        let disabledHit = PaletteCommandHit(
            command: command,
            score: 100,
            insertText: "",
            preview: longPreview,
            disabledReason: longPreview
        )
        cell.configureCommand(disabledHit, jumpNumber: 2, loc: LocalizationManager.shared)
        layout(container, cell: cell)

        XCTAssertTrue(cell.jumpCap.isHidden)
        XCTAssertGreaterThan(cell.titleLabel.frame.maxX, titleMaxWithJump)
        XCTAssertLessThan(cell.titleLabel.frame.maxX, cell.groupLabel.frame.minX)
        XCTAssertLessThan(cell.previewLabel.frame.maxX, cell.groupLabel.frame.minX)
    }

    func testAliasedSnippetShowsAliasBadgeTooltipsVoiceOverAndTruncatesBeforeJumpCap() {
        _ = NSApplication.shared
        let (container, cell) = makeCellContainer()
        let snippet = SnippetModel(
            title: longTitle,
            triggerKeyword: ":sig",
            triggerAliases: [":sign", ":s"],
            replacementText: longPreview
        )
        let aliasedHit = SearchHit(
            snippet: snippet,
            groupID: UUID(),
            groupName: "Work Snippets",
            score: 100,
            highlights: [],
            effectiveTrigger: ":sig",
            effectiveTriggers: [":sig", ":sign", ":s", ":sig"]
        )

        cell.configureSnippet(with: aliasedHit, jumpNumber: 4)
        layout(container, cell: cell)

        XCTAssertFalse(cell.aliasBadge.isHidden)
        XCTAssertEqual(cell.aliasBadge.accessibilityValue() as? String, "+2")
        XCTAssertEqual(cell.triggerPill.toolTip, ":sig, :sign, :s")
        XCTAssertEqual(cell.aliasBadge.toolTip, ":sig, :sign, :s")
        let axLabel = cell.accessibilityLabel() ?? ""
        XCTAssertTrue(axLabel.contains(":sig"))
        XCTAssertTrue(axLabel.contains(":sign"))
        XCTAssertTrue(axLabel.contains(":s"))

        XCTAssertGreaterThan(cell.aliasBadge.frame.minX, cell.triggerPill.frame.maxX)
        XCTAssertGreaterThan(cell.titleLabel.frame.minX, cell.aliasBadge.frame.maxX)
        XCTAssertLessThanOrEqual(cell.titleLabel.frame.maxX, cell.jumpCap.frame.minX - 8 + 0.5)
        XCTAssertLessThanOrEqual(cell.previewLabel.frame.maxX, cell.jumpCap.frame.minX - 8 + 0.5)

        let titleMinWithAlias = cell.titleLabel.frame.minX

        // Reusing for an alias-free snippet hides aliasBadge and pulls titleLabel back toward triggerPill
        let plainHit = makeSnippetHit(title: longTitle, replacement: longPreview)
        cell.configureSnippet(with: plainHit, jumpNumber: 4)
        layout(container, cell: cell)

        XCTAssertTrue(cell.aliasBadge.isHidden)
        XCTAssertNil(cell.aliasBadge.toolTip)
        XCTAssertLessThan(cell.titleLabel.frame.minX, titleMinWithAlias)

        // Reusing for a command also keeps aliasBadge hidden
        let command = PaletteCommand(
            id: "test.alias.reuse.command",
            section: .commands,
            trigger: "cmd",
            titleKey: "Command",
            subtitleKey: "",
            aliases: [],
            action: .insert
        )
        cell.configureCommand(
            PaletteCommandHit(command: command, score: 100, insertText: "ok", preview: "ok"),
            jumpNumber: 1,
            loc: LocalizationManager.shared
        )
        layout(container, cell: cell)
        XCTAssertTrue(cell.aliasBadge.isHidden)
    }

    func testAliasedSnippetMatchedByAliasKeepsMatchedTriggerInPillAndListsAllTriggers() {
        _ = NSApplication.shared
        let (container, cell) = makeCellContainer()
        let snippet = SnippetModel(
            title: "Work Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":sign", ":s"],
            replacementText: "Best regards"
        )
        let matchedAliasHit = SearchHit(
            snippet: snippet,
            groupID: UUID(),
            groupName: "Work",
            score: 100,
            highlights: [SearchHighlight(field: .trigger, ranges: [1..<5])],
            effectiveTrigger: ":sign",
            effectiveTriggers: [":sig", ":sign", ":s"]
        )

        cell.configureSnippet(with: matchedAliasHit, jumpNumber: nil)
        layout(container, cell: cell)

        XCTAssertEqual(cell.triggerPill.accessibilityValue() as? String, ":sign")
        XCTAssertFalse(cell.aliasBadge.isHidden)
        XCTAssertEqual(cell.aliasBadge.accessibilityValue() as? String, "+2")
        XCTAssertEqual(cell.triggerPill.toolTip, ":sig, :sign, :s")
        XCTAssertEqual(cell.aliasBadge.toolTip, ":sig, :sign, :s")
    }

    // MARK: - Helpers

    private func makeCellContainer() -> (NSView, SearchHitCellView) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: rowHeight))
        let cell = SearchHitCellView(frame: container.bounds)
        cell.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(cell)
        NSLayoutConstraint.activate([
            cell.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            cell.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            cell.topAnchor.constraint(equalTo: container.topAnchor),
            cell.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            cell.widthAnchor.constraint(equalToConstant: panelWidth),
            cell.heightAnchor.constraint(equalToConstant: rowHeight)
        ])
        return (container, cell)
    }

    private func layout(_ container: NSView, cell: SearchHitCellView) {
        cell.needsLayout = true
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()
    }

    private func makeSnippetHit(
        title: String,
        replacement: String,
        highlights: [SearchHighlight] = []
    ) -> SearchHit {
        let snippet = SnippetModel(
            title: title,
            triggerKeyword: ";long",
            replacementText: replacement
        )
        return SearchHit(
            snippet: snippet,
            groupID: UUID(),
            groupName: "Work Snippets",
            score: 100,
            highlights: highlights
        )
    }
}
