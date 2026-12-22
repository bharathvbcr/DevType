import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Unit coverage for the pieces the snippet editor and Snippets page wrap with.
@MainActor
final class WrappingPrimitivesTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        super.tearDown()
    }

    private func chip(_ title: String) -> ToggleChip {
        ToggleChip(title: title, symbol: "tag", isOn: false, help: "", target: nil, action: nil)
    }

    private func host(_ view: NSView, width: CGFloat) -> NSView {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        host.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.topAnchor),
            view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            view.widthAnchor.constraint(equalToConstant: width)
        ])
        host.layoutSubtreeIfNeeded()
        return host
    }

    func testFlowRowInsertsInReadingOrderAndRewrapsOnRemoval() {
        let first = chip("First option"), last = chip("Last option")
        let row = AdaptiveFlowRow(views: [first, last])
        let host = host(row, width: 260)
        XCTAssertEqual(row.rowCountForTesting, 1)

        let added = (0..<4).map { chip("Suggestion \($0)") }
        for item in added {
            row.insertArrangedView(item, at: row.arrangedViews.count - 1)
        }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(row.arrangedViews, [first] + added + [last])
        XCTAssertGreaterThan(row.rowCountForTesting, 1)
        for view in row.arrangedViews {
            XCTAssertTrue(row.bounds.insetBy(dx: -0.5, dy: -0.5).contains(view.frame), "\(view.frame) leaves \(row.bounds)")
        }

        for item in added { row.removeArrangedView(item) }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(row.arrangedViews, [first, last])
        XCTAssertTrue(added.allSatisfy { $0.superview == nil })
        XCTAssertEqual(row.rowCountForTesting, 1)
    }

    func testFlowRowTakesOnlyTheHeightItsRowsNeed() {
        let row = AdaptiveFlowRow(views: (0..<6).map { chip("Suggestion \($0)") }, rowSpacing: 8)
        let filler = NSView()
        filler.translatesAutoresizingMaskIntoConstraints = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        host.addSubview(row)
        host.addSubview(filler)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: host.topAnchor),
            row.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            filler.topAnchor.constraint(equalTo: row.bottomAnchor),
            filler.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            filler.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            filler.bottomAnchor.constraint(equalTo: host.bottomAnchor)
        ])
        host.layoutSubtreeIfNeeded()
        let rows = CGFloat(row.rowCountForTesting)
        XCTAssertGreaterThan(rows, 1)
        XCTAssertEqual(row.frame.height, rows * row.arrangedViews[0].frame.height + (rows - 1) * 8, accuracy: 1)
    }

    func testTokenFieldMovesToItsOwnLineOnceItHasTokensToShow() {
        let field = GlassTokenField(style: .caption2, weight: .medium)
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        let row = AdaptiveFlowRow(views: [chip("Enabled"), field])
        let host = host(row, width: 300)
        XCTAssertEqual(row.rowCountForTesting, 1)
        field.objectValue = ["correspondence", "customer-success", "weekly"]
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(row.rowCountForTesting, 2)
        XCTAssertEqual(field.frame.width, 300, accuracy: 1)
    }

    func testAnOverlongChipStaysInsideItsRow() {
        let long = chip(String(repeating: "An extraordinarily long group name ", count: 6))
        let row = AdaptiveFlowRow(views: [chip("Enabled"), long])
        _ = host(row, width: 300)
        XCTAssertEqual(row.rowCountForTesting, 2)
        XCTAssertLessThanOrEqual(long.frame.maxX, row.bounds.maxX + 0.5)
    }

    func testTokenFieldGrowsToShowEveryToken() {
        let field = GlassTokenField(style: .caption2, weight: .medium)
        field.objectValue = ["one"]
        let host = host(field, width: 200)
        let oneLine = field.frame.height

        field.objectValue = (1...12).map { "alias-number-\($0)" }
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(field.frame.height, oneLine * 2)

        field.objectValue = []
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(field.frame.height, oneLine + 0.5)
    }

    func testTagStripShowsWholePillsAndCountsTheRest() {
        let overflow: (Int) -> CGFloat = { _ in 20 }
        func shown(_ available: CGFloat, total: Int = 4) -> Int {
            SnippetTagStrip.visibleCount(
                pillWidths: [60, 60, 60], total: total, available: available, spacing: 4, overflowWidth: overflow
            )
        }
        XCTAssertEqual(shown(212), 3) // 60+4+60+4+60 + 4+20
        XCTAssertEqual(shown(211), 2)
        XCTAssertEqual(shown(188, total: 3), 3, "no +N pill is needed when every tag fits")
        XCTAssertEqual(shown(84), 1)
        XCTAssertEqual(shown(83), 0)
        XCTAssertEqual(shown(0), 0)

        let strip = SnippetTagStrip()
        strip.setTags(["correspondence", "customer-success", "weekly", "extra"])
        _ = host(strip, width: 110)
        XCTAssertEqual(strip.visibleTagPills.count, 1)
        XCTAssertEqual(strip.overflowText, "+3")

        // A pill given less room than its own padding is a constraint conflict, hidden or not.
        strip.setTags(["one"])
        strip.superview?.layoutSubtreeIfNeeded()
        XCTAssertNil(strip.overflowText)
        for pill in strip.subviews {
            XCTAssertFalse(pill.translatesAutoresizingMaskIntoConstraints)
            XCTAssertGreaterThanOrEqual(pill.frame.width, 16)
        }

        let narrow = SnippetTagStrip()
        narrow.setTags(["correspondence", "customer-success", "weekly", "extra"])
        _ = host(narrow, width: 90)
        XCTAssertEqual(narrow.visibleTagPills.count, 1, "one shortened tag says more than a bare count")
        XCTAssertLessThan(narrow.visibleTagPills[0].frame.maxX, 90)
        XCTAssertEqual(narrow.overflowText, "+3")
    }
}
