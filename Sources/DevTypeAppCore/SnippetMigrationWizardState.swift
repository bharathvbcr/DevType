import ExpanderEngine
import Foundation
import UniformTypeIdentifiers

/// Pure, value-semantic state machine driving `SnippetMigrationSheet`.
///
/// Keeping step transitions, source metadata, CSV mapping mutations, and validation
/// free of AppKit dependencies makes every wizard transition directly unit-testable.
struct SnippetMigrationWizardState: Equatable {

    enum Step: Int, Equatable, CaseIterable {
        case chooseSource = 1
        case mapColumns = 2
        case preview = 3
    }

    enum SourceOption: String, CaseIterable, Equatable {
        case devTypeJSON
        case raycast
        case alfred
        case textExpander
        case espanso
        case csv

        var titleKey: String {
            switch self {
            case .devTypeJSON: return "import.wizard.source.devtype.title"
            case .raycast: return "import.wizard.source.raycast.title"
            case .alfred: return "import.wizard.source.alfred.title"
            case .textExpander: return "import.wizard.source.textexpander.title"
            case .espanso: return "import.wizard.source.espanso.title"
            case .csv: return "import.wizard.source.csv.title"
            }
        }

        var subtitleKey: String {
            switch self {
            case .devTypeJSON: return "import.wizard.source.devtype.subtitle"
            case .raycast: return "import.wizard.source.raycast.subtitle"
            case .alfred: return "import.wizard.source.alfred.subtitle"
            case .textExpander: return "import.wizard.source.textexpander.subtitle"
            case .espanso: return "import.wizard.source.espanso.subtitle"
            case .csv: return "import.wizard.source.csv.subtitle"
            }
        }

        var hintKey: String {
            switch self {
            case .devTypeJSON: return "import.wizard.source.devtype.hint"
            case .raycast: return "import.wizard.source.raycast.hint"
            case .alfred: return "import.wizard.source.alfred.hint"
            case .textExpander: return "import.wizard.source.textexpander.hint"
            case .espanso: return "import.wizard.source.espanso.hint"
            case .csv: return "import.wizard.source.csv.hint"
            }
        }

        var symbolName: String {
            switch self {
            case .devTypeJSON: return "curlybraces"
            case .raycast: return "bolt.fill"
            case .alfred: return "archivebox.fill"
            case .textExpander: return "doc.text.fill"
            case .espanso: return "folder.fill"
            case .csv: return "tablecells.fill"
            }
        }

        var allowsDirectories: Bool {
            switch self {
            case .textExpander, .espanso:
                return true
            case .devTypeJSON, .raycast, .alfred, .csv:
                return false
            }
        }

        var allowedContentTypes: [UTType] {
            switch self {
            case .devTypeJSON, .raycast:
                return [.json]
            case .alfred:
                let alfredType = UTType(filenameExtension: "alfredsnippets") ?? .zip
                return [alfredType, .zip]
            case .textExpander:
                var types: [UTType] = [.folder, .commaSeparatedText]
                if let te = UTType(filenameExtension: "textexpandersettings") {
                    types.append(te)
                }
                if let backup = UTType(filenameExtension: "textexpanderbackup") {
                    types.append(backup)
                }
                return types
            case .espanso:
                var types: [UTType] = [.folder]
                if let yml = UTType(filenameExtension: "yml") { types.append(yml) }
                if let yaml = UTType(filenameExtension: "yaml") { types.append(yaml) }
                return types
            case .csv:
                var types: [UTType] = [.commaSeparatedText, .tabSeparatedText]
                if let csv = UTType(filenameExtension: "csv") { types.append(csv) }
                if let tsv = UTType(filenameExtension: "tsv") { types.append(tsv) }
                return types
            }
        }

        /// Any `.csv` or `.tsv` file enters the interactive column mapper regardless of
        /// whether the user picked the `CSV Spreadsheet` or `TextExpander` tile.
        static func requiresColumnMapping(for url: URL, source: SourceOption) -> Bool {
            let ext = url.pathExtension.lowercased()
            if ext == "csv" || ext == "tsv" {
                return true
            }
            return source == .csv
        }
    }

    var step: Step = .chooseSource
    var selectedSource: SourceOption = .devTypeJSON
    var selectedURL: URL?
    var csvPreview: SnippetImporter.CSVPreviewSample?
    var csvMapping: SnippetImporter.CSVMapping?
    var selectedPreset: SnippetImporter.CSVMapping.Preset = .custom
    var preview: SnippetStore.ImportPreview?
    var usedColumnMapping: Bool = false

    /// True only when both Trigger and Replacement are mapped to distinct, non-negative columns.
    var canContinueFromColumnMapping: Bool {
        csvMapping?.isValid ?? false
    }

    mutating func selectSource(_ source: SourceOption) {
        selectedSource = source
    }

    mutating func enterCSVMapping(
        url: URL,
        sample: SnippetImporter.CSVPreviewSample
    ) {
        selectedURL = url
        csvPreview = sample
        selectedPreset = sample.detectedPreset
        csvMapping = sample.suggestedMapping
        usedColumnMapping = true
        preview = nil
        step = .mapColumns
    }

    mutating func updateCSVSample(
        _ sample: SnippetImporter.CSVPreviewSample,
        keepingDelimiter delimiter: SnippetImporter.CSVMapping.Delimiter,
        hasHeaderRow: Bool
    ) {
        csvPreview = sample
        if var mapping = csvMapping {
            mapping.delimiter = delimiter
            mapping.hasHeaderRow = hasHeaderRow
            // Clamp out-of-range column indices after a delimiter change.
            if mapping.triggerColumn >= sample.columnCount {
                mapping.triggerColumn = sample.suggestedMapping.triggerColumn
            }
            if mapping.replacementColumn >= sample.columnCount {
                mapping.replacementColumn = sample.suggestedMapping.replacementColumn
            }
            if let titleCol = mapping.titleColumn, titleCol >= sample.columnCount {
                mapping.titleColumn = nil
            }
            if let groupCol = mapping.groupColumn, groupCol >= sample.columnCount {
                mapping.groupColumn = nil
            }
            csvMapping = mapping
        } else {
            csvMapping = sample.suggestedMapping
        }
    }

    mutating func applyCSVPreset(_ preset: SnippetImporter.CSVMapping.Preset) {
        selectedPreset = preset
        guard let sample = csvPreview else { return }
        let delimiter = csvMapping?.delimiter ?? sample.detectedDelimiter
        switch preset {
        case .devType:
            let colCount = sample.columnCount
            csvMapping = SnippetImporter.CSVMapping(
                triggerColumn: colCount > 1 ? 1 : 0,
                replacementColumn: colCount > 4 ? 4 : (colCount > 1 ? 1 : -1),
                titleColumn: colCount > 2 ? 2 : nil,
                groupColumn: colCount > 0 ? 0 : nil,
                delimiter: delimiter,
                hasHeaderRow: true,
                stripFormulaApostrophe: true
            )
        case .textExpander:
            let colCount = sample.columnCount
            csvMapping = SnippetImporter.CSVMapping(
                triggerColumn: colCount > 0 ? 0 : -1,
                replacementColumn: colCount > 1 ? 1 : -1,
                titleColumn: colCount > 2 ? 2 : nil,
                groupColumn: nil,
                delimiter: delimiter,
                hasHeaderRow: csvMapping?.hasHeaderRow ?? sample.suggestedMapping.hasHeaderRow,
                stripFormulaApostrophe: false
            )
        case .custom:
            csvMapping = sample.suggestedMapping
        }
    }

    mutating func assignColumn(
        _ columnIndex: Int,
        role: SnippetImporter.CSVMapping.ColumnRole
    ) {
        guard let current = csvMapping else { return }
        csvMapping = current.assigning(role, to: columnIndex)
        selectedPreset = .custom
    }

    mutating func enterPreview(
        url: URL,
        preview: SnippetStore.ImportPreview,
        fromCSVMapping: Bool
    ) {
        selectedURL = url
        self.preview = preview
        usedColumnMapping = fromCSVMapping
        step = .preview
    }

    mutating func goBack() {
        switch step {
        case .chooseSource:
            break
        case .mapColumns:
            step = .chooseSource
            csvPreview = nil
            csvMapping = nil
            usedColumnMapping = false
            preview = nil
        case .preview:
            preview = nil
            if usedColumnMapping, csvPreview != nil {
                step = .mapColumns
            } else {
                step = .chooseSource
                usedColumnMapping = false
            }
        }
    }
}
