import AppKit
import ExpanderEngine
import Foundation
import XCTest
@testable import DevTypeAppCore

final class SnippetMigrationWizardTests: XCTestCase {

    func testWizardStateRoutesCSVToColumnMapperAndNonCSVToPreview() {
        var state = SnippetMigrationWizardState()
        XCTAssertEqual(state.step, .chooseSource)
        XCTAssertEqual(state.selectedSource, .devTypeJSON)

        let csvURL = URL(fileURLWithPath: "/tmp/team.csv")
        let tsvURL = URL(fileURLWithPath: "/tmp/team.tsv")
        let jsonURL = URL(fileURLWithPath: "/tmp/raycast.json")
        let alfredURL = URL(fileURLWithPath: "/tmp/pack.alfredsnippets")

        XCTAssertTrue(SnippetMigrationWizardState.SourceOption.requiresColumnMapping(for: csvURL, source: .csv))
        XCTAssertTrue(SnippetMigrationWizardState.SourceOption.requiresColumnMapping(for: csvURL, source: .textExpander))
        XCTAssertTrue(SnippetMigrationWizardState.SourceOption.requiresColumnMapping(for: tsvURL, source: .csv))
        XCTAssertFalse(SnippetMigrationWizardState.SourceOption.requiresColumnMapping(for: jsonURL, source: .raycast))
        XCTAssertFalse(SnippetMigrationWizardState.SourceOption.requiresColumnMapping(for: alfredURL, source: .alfred))

        state.selectSource(.csv)
        let sample = SnippetImporter.CSVPreviewSample(
            fileName: "team.csv",
            totalRowCount: 3,
            columnCount: 4,
            headers: ["Trigger", "Replacement", "Title", "Group"],
            sampleRows: [[":hi", "Hello", "Greeting", "General"]],
            detectedDelimiter: .comma,
            detectedPreset: .custom,
            suggestedMapping: SnippetImporter.CSVMapping(
                triggerColumn: 0,
                replacementColumn: 1,
                titleColumn: 2,
                groupColumn: 3
            )
        )
        state.enterCSVMapping(url: csvURL, sample: sample)
        XCTAssertEqual(state.step, .mapColumns)
        XCTAssertTrue(state.usedColumnMapping)
        XCTAssertTrue(state.canContinueFromColumnMapping)
    }

    func testWizardColumnMappingValidationAndExclusiveRoleAssignment() {
        var state = SnippetMigrationWizardState()
        let sample = SnippetImporter.CSVPreviewSample(
            fileName: "custom.csv",
            totalRowCount: 2,
            columnCount: 3,
            headers: ["Col 1", "Col 2", "Col 3"],
            sampleRows: [["a", "b", "c"]],
            detectedDelimiter: .comma,
            detectedPreset: .custom,
            suggestedMapping: SnippetImporter.CSVMapping(
                triggerColumn: 0,
                replacementColumn: 1,
                titleColumn: 2,
                groupColumn: nil
            )
        )
        state.enterCSVMapping(url: URL(fileURLWithPath: "/tmp/custom.csv"), sample: sample)
        XCTAssertTrue(state.canContinueFromColumnMapping)

        // Assigning column 0 to Ignore invalidates mapping until Trigger is reassigned.
        state.assignColumn(0, role: .ignore)
        XCTAssertFalse(state.canContinueFromColumnMapping)
        XCTAssertEqual(state.csvMapping?.role(for: 0), .ignore)

        // Reassigning Trigger to column 2 restores validity and clears Title from column 2.
        state.assignColumn(2, role: .trigger)
        XCTAssertTrue(state.canContinueFromColumnMapping)
        XCTAssertEqual(state.csvMapping?.triggerColumn, 2)
        XCTAssertNil(state.csvMapping?.titleColumn)

        // Assigning Replacement to column 2 steals Trigger, so Trigger becomes unassigned (-1).
        state.assignColumn(2, role: .replacement)
        XCTAssertFalse(state.canContinueFromColumnMapping)
        XCTAssertEqual(state.csvMapping?.replacementColumn, 2)
        XCTAssertEqual(state.csvMapping?.triggerColumn, -1)
    }

    func testWizardPresetsAndBackNavigation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeWizardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("store.json"))
        let csvURL = tempDir.appendingPathComponent("items.csv")
        try Data("trigger,replacement\n;hi,Hello\n".utf8).write(to: csvURL)
        let plan = try SnippetImporter.prepareImport(from: csvURL)
        let preview = store.previewImport(plan)

        var state = SnippetMigrationWizardState()
        let sample = SnippetImporter.CSVPreviewSample(
            fileName: "items.csv",
            totalRowCount: 1,
            columnCount: 5,
            headers: ["group", "trigger", "title", "label", "replacement"],
            sampleRows: [["General", ";hi", "Hi", "", "Hello"]],
            detectedDelimiter: .comma,
            detectedPreset: .devType,
            suggestedMapping: SnippetImporter.CSVMapping(
                triggerColumn: 1,
                replacementColumn: 4,
                titleColumn: 2,
                groupColumn: 0,
                hasHeaderRow: true,
                stripFormulaApostrophe: true
            )
        )
        state.enterCSVMapping(url: csvURL, sample: sample)
        state.applyCSVPreset(.textExpander)
        XCTAssertEqual(state.selectedPreset, .textExpander)
        XCTAssertEqual(state.csvMapping?.triggerColumn, 0)
        XCTAssertEqual(state.csvMapping?.replacementColumn, 1)

        state.enterPreview(url: csvURL, preview: preview, fromCSVMapping: true)
        XCTAssertEqual(state.step, .preview)

        // Back from CSV preview returns to Step 2.
        state.goBack()
        XCTAssertEqual(state.step, .mapColumns)
        XCTAssertNil(state.preview)

        // Back from Step 2 returns to Step 1.
        state.goBack()
        XCTAssertEqual(state.step, .chooseSource)
        XCTAssertNil(state.csvPreview)

        // Non-CSV preview goes directly back to Step 1.
        state.enterPreview(url: csvURL, preview: preview, fromCSVMapping: false)
        XCTAssertEqual(state.step, .preview)
        state.goBack()
        XCTAssertEqual(state.step, .chooseSource)
    }

    func testWizardFailureMessagesAndSecretSkippedNoteLocalizedAcrossAllLanguages() {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let privateDetail = "/Users/private/secret.alfredsnippets"
        let newErrors: [Error] = [
            DevTypeJSONImporter.ImportError.pathNotFound(privateDetail),
            DevTypeJSONImporter.ImportError.parseFailed(privateDetail),
            RaycastImporter.ImportError.pathNotFound(privateDetail),
            RaycastImporter.ImportError.parseFailed(privateDetail),
            CSVImporter.ImportError.pathNotFound(privateDetail),
            CSVImporter.ImportError.parseFailed(privateDetail),
            CSVImporter.ImportError.invalidMapping,
            AlfredImporter.ImportError.pathNotFound(privateDetail),
            AlfredImporter.ImportError.invalidArchive(privateDetail),
            AlfredImporter.ImportError.unsafeArchivePath(privateDetail)
        ]

        for language in AppLanguage.concreteCases {
            let loc = LocalizationManager()
            loc.language = language
            for error in newErrors {
                let message = SnippetImportFlow.failureMessage(for: error, loc: loc)
                XCTAssertFalse(message.contains(privateDetail))
                XCTAssertFalse(message.contains("alert.import.failed"))
                XCTAssertGreaterThan(message.count, 10)
            }
            let noteText = SnippetImportFlow.localizedNote(.secretSnippetSkipped(3), loc: loc)
            XCTAssertTrue(noteText.contains("3"))
            XCTAssertFalse(noteText.contains("alert.import.note"))
        }
    }

    func testWizardLocalizationKeysExistInAllShippedTables() {
        let requiredKeys = [
            "import.preview.notes.title",
            "import.wizard.title",
            "import.wizard.step.source",
            "import.wizard.step.columns",
            "import.wizard.step.preview",
            "import.wizard.source.heading",
            "import.wizard.source.subtitle",
            "import.wizard.source.chooseFile",
            "import.wizard.source.hint.title",
            "import.wizard.csv.heading",
            "import.wizard.csv.summary",
            "import.wizard.csv.firstRowHeader",
            "import.wizard.csv.delimiter",
            "import.wizard.csv.delimiter.comma",
            "import.wizard.csv.delimiter.semicolon",
            "import.wizard.csv.delimiter.tab",
            "import.wizard.csv.preset",
            "import.wizard.csv.preset.custom",
            "import.wizard.csv.preset.devtype",
            "import.wizard.csv.preset.textexpander",
            "import.wizard.csv.role.trigger",
            "import.wizard.csv.role.replacement",
            "import.wizard.csv.role.title",
            "import.wizard.csv.role.group",
            "import.wizard.csv.role.ignore",
            "import.wizard.csv.column.fallback",
            "import.wizard.csv.status.valid",
            "import.wizard.csv.status.invalid",
            "import.wizard.action.back",
            "import.wizard.action.continuePreview"
        ] + SnippetMigrationWizardState.SourceOption.allCases.flatMap {
            [$0.titleKey, $0.subtitleKey, $0.hintKey]
        }

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in requiredKeys {
                XCTAssertNotNil(
                    table[key],
                    "Missing wizard localization key \"\(key)\" in \(language.rawValue)"
                )
            }
        }
    }

    @MainActor
    func testMigrationSheetCancelFiresOnceWithoutMutatingStore() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeWizardSheetTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("store.json"))
        let baselineGroups = store.loadGroups()

        var cancelCount = 0
        var commitCount = 0
        let sheet = SnippetMigrationSheet(
            hostWindow: nil,
            store: store,
            onCommit: { _, _ in commitCount += 1 },
            onCancel: { cancelCount += 1 }
        )
        _ = sheet.view

        sheet.finishCancelledIfNeeded()
        sheet.finishCancelledIfNeeded()

        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(commitCount, 0)
        XCTAssertEqual(store.loadGroups(), baselineGroups)
    }
}
