import AppKit
import XCTest
@testable import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class AccessibleFilterChipBarAndRowAuditTests: XCTestCase {
    private var savedLanguage: AppLanguage = .en
    private var savedDifferentiateOverride: Bool?
    private var savedIncreaseContrastOverride: Bool?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LocalizationManager.shared.language
        savedDifferentiateOverride = DevTypeAccessibility.differentiateWithoutColorOverride
        savedIncreaseContrastOverride = DevTypeAccessibility.increaseContrastOverride
        LocalizationManager.shared.language = .en
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        DevTypeAccessibility.announcementObserverForTesting = nil
        #if DEBUG
        RowAccessibilityDescriptor.debugAuditFailureHandlerForTesting = nil
        #endif
    }

    override func tearDown() {
        DevTypeAccessibility.announcementObserverForTesting = nil
        DevTypeAccessibility.differentiateWithoutColorOverride = savedDifferentiateOverride
        DevTypeAccessibility.increaseContrastOverride = savedIncreaseContrastOverride
        LocalizationManager.shared.language = savedLanguage
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot())
        #if DEBUG
        RowAccessibilityDescriptor.debugAuditFailureHandlerForTesting = nil
        #endif
        super.tearDown()
    }

    private enum SampleFilter: Int, Hashable {
        case first = 0
        case second = 1
        case third = 2
    }

    func testAccessibleFilterChipBarExposesRadioGroupNumericValuesAnnouncementsAndColorFreeCues() {
        var selectedFromCallback: [SampleFilter] = []
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let bar = AccessibleFilterChipBar<SampleFilter>(
            accessibilityLabel: "Sample filter group",
            announcementFormatter: { item in
                "\(item.title): \(item.count)"
            },
            onSelect: { filter in
                selectedFromCallback.append(filter)
            }
        )
        bar.setItems(
            [
                .init(filter: .first, title: "First (3)", count: 3),
                .init(filter: .second, title: "Second (2)", count: 2),
                .init(filter: .third, title: "Third (1)", count: 1)
            ],
            selected: .first
        )

        XCTAssertEqual(bar.stackView.accessibilityRole(), .radioGroup)
        XCTAssertEqual(bar.stackView.accessibilityLabel(), "Sample filter group")
        XCTAssertEqual(bar.chipButtons.count, 3)
        XCTAssertTrue(announcements.isEmpty, "Initial population must not post a VoiceOver announcement")

        for button in bar.chipButtons {
            XCTAssertTrue(button is AccessibleRadioChoiceControl)
            XCTAssertEqual(button.accessibilityRole(), .radioButton)
        }
        XCTAssertEqual(bar.chipButtons.map { $0.accessibilityValue() as? Int }, [1, 0, 0])

        bar.chipButtons[1].performClick(nil)
        XCTAssertEqual(bar.selectedFilter, .second)
        XCTAssertEqual(selectedFromCallback, [.second])
        XCTAssertEqual(bar.chipButtons.map { $0.accessibilityValue() as? Int }, [0, 1, 0])
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements.first?.0, "Second (2): 2")
        XCTAssertEqual(announcements.first?.1, .medium)

        DevTypeAccessibility.differentiateWithoutColorOverride = true
        let highContrastColorFree = ThemeSnapshot(
            increaseContrast: true,
            differentiateWithoutColor: true
        )
        bar.applyTheme(highContrastColorFree)

        let selectedChip = bar.chipButtons[1]
        let unselectedChip = bar.chipButtons[0]
        XCTAssertNotNil(selectedChip.image, "Selected chip must show a leading checkmark glyph when differentiateWithoutColor is enabled")
        XCTAssertEqual(selectedChip.imagePosition, .imageLeading)
        XCTAssertEqual(selectedChip.layer?.borderWidth, highContrastColorFree.strongBorderWidth)
        XCTAssertNil(unselectedChip.image)
        XCTAssertEqual(unselectedChip.layer?.borderWidth, highContrastColorFree.borderWidth)

        DevTypeAccessibility.differentiateWithoutColorOverride = false
        bar.applyTheme(ThemeSnapshot(differentiateWithoutColor: false))
        XCTAssertNil(selectedChip.image)
    }

    #if DEBUG
    func testRowAccessibilityDescriptorDebugAuditDetectsOmittedInteractiveControls() {
        var failures: [String] = []
        RowAccessibilityDescriptor.debugAuditFailureHandlerForTesting = { message in
            failures.append(message)
        }

        let row = NSView()
        let label = NSTextField(labelWithString: "Row title")
        let actionButton = NSButton(title: "Exclude", target: nil, action: nil)
        let toggle = NSSwitch()
        row.addSubview(label)
        row.addSubview(actionButton)

        // Omitting an enabled NSButton triggers the debug audit.
        row.dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .row, label: "Row title"))
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].contains("NSButton"))

        // Listing the NSButton in interactiveChildren passes the audit cleanly.
        failures.removeAll()
        row.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "Row title",
                interactiveChildren: [actionButton]
            )
        )
        XCTAssertTrue(failures.isEmpty)
        XCTAssertTrue(actionButton.isAccessibilityElement())
        XCTAssertEqual(row.accessibilityChildren() as? [NSView], [actionButton])

        // Omitting an enabled NSSwitch triggers the debug audit.
        row.addSubview(toggle)
        row.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "Row title",
                interactiveChildren: [actionButton]
            )
        )
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].contains("NSSwitch"))

        // Explicitly marking a decorative control non-interactive passes the audit.
        failures.removeAll()
        toggle.dtMarkNonInteractiveForRowAccessibility()
        row.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "Row title",
                interactiveChildren: [actionButton]
            )
        )
        XCTAssertTrue(failures.isEmpty)

        // Disabled controls do not trigger false positives.
        let disabledButton = NSButton(title: "Disabled", target: nil, action: nil)
        disabledButton.isEnabled = false
        row.addSubview(disabledButton)
        row.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "Row title",
                interactiveChildren: [actionButton]
            )
        )
        XCTAssertTrue(failures.isEmpty)
    }
    #endif

    func testSnippetImportPreviewSheetExposesRowButtonsAndAccessibleFilterChipBar() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeImportPreviewAX-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let payload = """
        [
          { "name": "Selection Snippet", "text": "Wrap {selection}", "keyword": ":sel" },
          { "name": "Plain Snippet", "text": "Hello", "keyword": ":plain" }
        ]
        """
        let source = directory.appendingPathComponent("Raycast.json")
        try payload.write(to: source, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: source)
        let previewSet = SnippetStore.previewImportAllModes(plan, against: [])

        let sheet = SnippetImportPreviewSheet(
            previewSet: previewSet,
            recomputePreviewSet: { SnippetStore.previewImportAllModes($0, against: []) },
            onConfirmPlan: { _, _ in },
            onCancel: nil
        )
        _ = sheet.view

        // Importable rows must expose their Exclude button via accessibilityChildren().
        XCTAssertGreaterThan(sheet.numberOfRows(in: sheet.tableView), 0)
        let importRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        let importChildren = try XCTUnwrap(importRow.accessibilityChildren() as? [NSView])
        XCTAssertEqual(importChildren.count, 1)
        XCTAssertTrue(importChildren[0] is NSButton)
        XCTAssertTrue(importChildren[0].isAccessibilityElement())

        // Filter chip bar starts hidden on Importable tab and exposes .radioGroup.
        XCTAssertTrue(sheet.filterChipBar.isHidden)
        XCTAssertEqual(sheet.filterChipBar.stackView.accessibilityRole(), .radioGroup)
        XCTAssertEqual(
            sheet.filterChipBar.stackView.accessibilityLabel(),
            LocalizationManager.shared.s("import.preview.filter.accessibility")
        )

        // Switch to Diagnostics tab and verify filter announcements and Quick-Fix + Exclude children.
        let tabControl = try XCTUnwrap(descendants(of: sheet.view).compactMap { $0 as? NSSegmentedControl }.first)
        tabControl.selectedSegment = SnippetImportPreviewSheet.ActiveTab.diagnostics.rawValue
        _ = tabControl.sendAction(tabControl.action, to: tabControl.target)
        XCTAssertFalse(sheet.filterChipBar.isHidden)

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        if sheet.filterChipBar.chipButtons.count > 1 {
            sheet.filterChipBar.chipButtons[1].performClick(nil)
            XCTAssertEqual(announcements.count, 1)
            XCTAssertFalse(announcements[0].isEmpty)
        }

        // Select All diagnostics so the downgraded actionable row is visible.
        sheet.filterChipBar.chipButtons[0].performClick(nil)
        XCTAssertGreaterThan(sheet.numberOfRows(in: sheet.tableView), 0)
        let diagnosticRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        let diagnosticChildren = try XCTUnwrap(diagnosticRow.accessibilityChildren() as? [NSView])
        XCTAssertGreaterThanOrEqual(
            diagnosticChildren.count,
            4,
            "Actionable diagnostic row must expose Convert, Strip, Keep Literal, and Exclude buttons"
        )
        for child in diagnosticChildren {
            XCTAssertTrue(child is NSButton)
            XCTAssertTrue(child.isAccessibilityElement())
        }
    }

    func testLibraryDiffReviewSheetLabelsRowsAndUsesAccessibleFilterChipBar() throws {
        let added = SnippetModel(title: "Added", triggerKeyword: ":add", replacementText: "new body")
        let modifiedBefore = SnippetModel(title: "Modified", triggerKeyword: ":mod", replacementText: "old body")
        var modifiedAfter = modifiedBefore
        modifiedAfter.replacementText = "updated body"
        let removed = SnippetModel(title: "Removed", triggerKeyword: ":rem", replacementText: "gone body")

        let baseline = [SnippetGroup(name: "General", snippets: [modifiedBefore, removed])]
        let candidate = [SnippetGroup(name: "General", snippets: [modifiedAfter, added])]
        let diff = LibraryDiff.compute(from: baseline, to: candidate)
        let backup = SnippetStore.LibraryBackup(
            url: URL(fileURLWithPath: "/tmp/2026-01-01-save.json"),
            createdAt: Date(),
            kind: .save,
            snippetCount: 2
        )

        let sheet = LibraryDiffReviewSheet(
            mode: .backupRestore(backup: backup),
            diff: diff,
            onAction: { _ in }
        )
        _ = sheet.view

        // Filter chip bar exposes .radioGroup, numeric values, and announcements.
        XCTAssertEqual(sheet.filterChipBar.stackView.accessibilityRole(), .radioGroup)
        XCTAssertEqual(
            sheet.filterChipBar.stackView.accessibilityLabel(),
            LocalizationManager.shared.s("library.diff.filter.accessibility")
        )
        XCTAssertEqual(sheet.filterChipBar.chipButtons.map { $0.accessibilityValue() as? Int }, [1, 0, 0, 0])

        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        sheet.selectFilter(.added)
        XCTAssertEqual(sheet.filterChipBar.chipButtons.map { $0.accessibilityValue() as? Int }, [0, 1, 0, 0])
        XCTAssertEqual(announcements.count, 1)
        XCTAssertFalse(announcements[0].isEmpty)

        // Differentiate without color shows checkmark on the selected filter chip.
        DevTypeAccessibility.differentiateWithoutColorOverride = true
        sheet.filterChipBar.applyTheme(ThemeSnapshot(differentiateWithoutColor: true))
        XCTAssertNotNil(sheet.filterChipBar.chipButtons[1].image)

        // Both group headers and diff cards are labeled via RowAccessibilityDescriptor.
        sheet.selectFilter(.all)
        let rowCount = sheet.numberOfRows(in: sheet.tableView)
        XCTAssertEqual(rowCount, 4, "Expected 1 group header + 3 snippet changes")

        let groupHeaderRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: 0))
        XCTAssertTrue(groupHeaderRow.isAccessibilityElement())
        XCTAssertEqual(groupHeaderRow.accessibilityRole(), .staticText)
        XCTAssertFalse((groupHeaderRow.accessibilityLabel() ?? "").isEmpty)
        let groupChildren = try XCTUnwrap(groupHeaderRow.accessibilityChildren() as? [NSView])
        XCTAssertEqual(groupChildren.count, 1)
        XCTAssertTrue(groupChildren[0] is NSButton)
        XCTAssertTrue(groupChildren[0].isAccessibilityElement())
        for subview in descendants(of: groupHeaderRow).dropFirst() where !groupChildren.contains(where: { $0 === subview }) {
            XCTAssertFalse(subview.isAccessibilityElement())
        }

        for rowIndex in 1..<rowCount {
            let diffRow = try XCTUnwrap(sheet.tableView(sheet.tableView, viewFor: nil, row: rowIndex))
            XCTAssertTrue(diffRow.isAccessibilityElement())
            XCTAssertEqual(diffRow.accessibilityRole(), .row)
            XCTAssertFalse((diffRow.accessibilityLabel() ?? "").isEmpty)
            XCTAssertFalse(((diffRow.accessibilityValue() as? String) ?? "").isEmpty)
            let rowChildren = try XCTUnwrap(diffRow.accessibilityChildren() as? [NSView])
            XCTAssertEqual(rowChildren.count, 1)
            XCTAssertTrue(rowChildren[0] is NSButton)
            XCTAssertTrue(rowChildren[0].isAccessibilityElement())
            for subview in descendants(of: diffRow).dropFirst() where !rowChildren.contains(where: { $0 === subview }) {
                XCTAssertFalse(subview.isAccessibilityElement())
            }
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }
}
