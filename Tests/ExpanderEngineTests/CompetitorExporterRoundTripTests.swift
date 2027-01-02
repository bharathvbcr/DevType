@testable import ExpanderEngine
import XCTest

final class CompetitorExporterRoundTripTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-competitor-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testEspansoYAMLRoundTripsNativeVarsAndOmitsSecrets() throws {
        let sentinelURL = root.appendingPathComponent("must-not-exist")
        let groups = [
            SnippetGroup(name: "Work", snippets: [
                SnippetModel(
                    title: "Daily Note",
                    triggerKeyword: ";daily",
                    replacementText: "Date: {{date:yyyy-MM-dd:+1d}} Clip: {{clipboard}} Pick: {{random:a|b}} {{cursor}}"
                ),
                SnippetModel(
                    title: "Shell Template",
                    triggerKeyword: ";sh",
                    replacementText: "{{shell:touch \(sentinelURL.path)}}"
                ),
                SnippetModel(
                    title: "API Key",
                    triggerKeyword: ";secret",
                    replacementText: "super-secret-value",
                    isSecret: true
                )
            ])
        ]

        let payload = try SnippetExporter.export(from: groups, format: .espansoYAML)
        XCTAssertEqual(payload.diagnostics.uniqueUntranslatableMacros, ["{{shell}}"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinelURL.path))

        let yamlText = try XCTUnwrap(String(data: payload.data, encoding: .utf8))
        XCTAssertTrue(yamlText.contains("vars:"))
        XCTAssertTrue(yamlText.contains("type: date"))
        XCTAssertTrue(yamlText.contains("type: clipboard"))
        XCTAssertTrue(yamlText.contains("type: random"))
        XCTAssertFalse(yamlText.contains("type: shell"))
        XCTAssertTrue(yamlText.contains("{{shell:touch"))
        XCTAssertFalse(yamlText.contains("super-secret-value"))

        let fileURL = root.appendingPathComponent("devtype-espanso.yml")
        try payload.data.write(to: fileURL)
        let imported = try EspansoImporter.importFrom(fileURL)
        XCTAssertEqual(imported.snippetCount, 2)
        let triggers = Set(imported.groups.flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(triggers, [";daily", ";sh"])
    }

    func testTextExpanderRoundTripsThroughTEImporterAndOmitsSecrets() throws {
        let groups = [
            SnippetGroup(
                name: "Team",
                expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .allNonWord),
                snippets: [
                    SnippetModel(
                        title: "Meeting",
                        label: "Meeting Note",
                        triggerKeyword: ";meet",
                        replacementText: "Date: {{date:yyyy-MM-dd}} {{clipboard}} {{cursor}}",
                        propagateCase: true
                    ),
                    SnippetModel(
                        title: "Secret",
                        triggerKeyword: ";sec",
                        replacementText: "secret-body",
                        isSecret: true
                    )
                ]
            )
        ]

        let payload = try SnippetExporter.export(from: groups, format: .textExpander)
        XCTAssertFalse(payload.diagnostics.hasMacroLosses)

        let fileURL = root.appendingPathComponent("team.textexpander")
        try payload.data.write(to: fileURL)
        let xml = try XCTUnwrap(String(data: payload.data, encoding: .utf8))
        XCTAssertTrue(xml.contains("%Y-%m-%d"))
        XCTAssertTrue(xml.contains("%|"))
        XCTAssertFalse(xml.contains("secret-body"))

        let imported = try TEImporter.importFrom(fileURL)
        XCTAssertEqual(imported.snippetCount, 1)
        let snippet = try XCTUnwrap(imported.groups.first?.snippets.first)
        XCTAssertEqual(snippet.triggerKeyword, ";meet")
        XCTAssertEqual(snippet.label, "Meeting Note")
        XCTAssertTrue(snippet.propagateCase)
    }

    func testRaycastJSONRoundTripsThroughRaycastJSONImporterAndOmitsSecrets() throws {
        let groups = [
            SnippetGroup(name: "Raycast", snippets: [
                SnippetModel(
                    title: "Greeting",
                    triggerKeyword: ";hi",
                    replacementText: "Hi %filltext:name=Name%, {{clipboard}} {{cursor}}"
                ),
                SnippetModel(
                    title: "Secret",
                    triggerKeyword: ";sec",
                    replacementText: "top-secret",
                    isSecret: true
                )
            ])
        ]

        let payload = try SnippetExporter.export(from: groups, format: .raycastJSON)
        XCTAssertFalse(payload.diagnostics.hasMacroLosses)
        let jsonText = try XCTUnwrap(String(data: payload.data, encoding: .utf8))
        XCTAssertTrue(jsonText.contains("{cursor}"))
        XCTAssertTrue(jsonText.contains("{clipboard}"))
        XCTAssertFalse(jsonText.contains("top-secret"))

        let fileURL = root.appendingPathComponent("devtype-raycast.json")
        try payload.data.write(to: fileURL)
        let imported = try RaycastJSONImporter.importFile(fileURL)
        XCTAssertEqual(imported.snippetCount, 1)
        let snippet = try XCTUnwrap(imported.groups.first?.snippets.first)
        XCTAssertEqual(snippet.triggerKeyword, ";hi")
        XCTAssertEqual(snippet.title, "Greeting")
    }

    func testAlfredArchiveRoundTripsThroughAlfredImporterAndOmitsSecrets() throws {
        let groups = [
            SnippetGroup(name: "Alfred", snippets: [
                SnippetModel(
                    title: "UUID Stamp",
                    triggerKeyword: ";id",
                    replacementText: "{{uuid}} {{date:yyyy-MM-dd}} {{cursor}}"
                ),
                SnippetModel(
                    title: "Secret",
                    triggerKeyword: ";sec",
                    replacementText: "hidden-secret",
                    isSecret: true
                )
            ])
        ]

        let payload = try SnippetExporter.export(from: groups, format: .alfred)
        XCTAssertFalse(payload.diagnostics.hasMacroLosses)

        let fileURL = root.appendingPathComponent("devtype-alfred.alfredsnippets")
        try payload.data.write(to: fileURL)
        let imported = try AlfredImporter.importArchive(fileURL)
        XCTAssertEqual(imported.snippetCount, 1)
        let snippet = try XCTUnwrap(imported.groups.first?.snippets.first)
        XCTAssertEqual(snippet.triggerKeyword, ";id")
        XCTAssertEqual(snippet.title, "UUID Stamp")
    }

    func testTSVRoundTripsWithTabsQuotesFormulasAndOmitsSecrets() throws {
        let groups = [
            SnippetGroup(name: "Spreadsheet", snippets: [
                SnippetModel(
                    title: "=cmd|' /C calc'!A0",
                    label: "Tab\tLabel",
                    triggerKeyword: ";tsv",
                    replacementText: "Line 1\t\"Quoted\"\nLine 2"
                ),
                SnippetModel(
                    title: "Secret",
                    triggerKeyword: ";sec",
                    replacementText: "secret-tsv",
                    isSecret: true
                )
            ])
        ]

        let payload = try SnippetExporter.export(from: groups, format: .tsv)
        XCTAssertFalse(payload.diagnostics.hasMacroLosses)
        let tsvText = try XCTUnwrap(String(data: payload.data, encoding: .utf8))
        XCTAssertTrue(tsvText.contains("\t"))
        XCTAssertFalse(tsvText.contains("secret-tsv"))

        let fileURL = root.appendingPathComponent("devtype-snippets.tsv")
        try payload.data.write(to: fileURL)
        let imported = try CSVImporter.importFile(fileURL)
        XCTAssertEqual(imported.snippetCount, 1)
        let snippet = try XCTUnwrap(imported.groups.first?.snippets.first)
        XCTAssertEqual(snippet.triggerKeyword, ";tsv")
        XCTAssertEqual(snippet.title, "=cmd|' /C calc'!A0")
        XCTAssertEqual(snippet.label, "Tab\tLabel")
        XCTAssertEqual(snippet.replacementText, "Line 1\t\"Quoted\"\nLine 2")

        let plan = try SnippetImporter.prepareImport(from: fileURL)
        XCTAssertEqual(plan.kind, .csv)
        XCTAssertEqual(plan.snippetCount, 1)
    }

    func testDevTypeCSVAndTSVRoundTripPreservesLiteralCompetitorLikeTokensVerbatim() throws {
        let literalBody = "Keep {clip} {dd} {?Field} {^} %Y-%m-%d %@+1D% %V verbatim"
        let groups = [
            SnippetGroup(name: "Verbatim", snippets: [
                SnippetModel(
                    title: "Literal Macro Examples",
                    triggerKeyword: ";lit",
                    replacementText: literalBody
                )
            ])
        ]

        for (format, fileName) in [(SnippetExporter.Format.csv, "devtype-literal.csv"), (.tsv, "devtype-literal.tsv")] {
            let payload = try SnippetExporter.export(from: groups, format: format)
            let fileURL = root.appendingPathComponent(fileName)
            try payload.data.write(to: fileURL)

            let imported = try CSVImporter.importFile(fileURL)
            XCTAssertEqual(imported.snippetCount, 1)
            let snippet = try XCTUnwrap(imported.groups.first?.snippets.first)
            XCTAssertEqual(snippet.replacementText, literalBody)
            XCTAssertTrue(
                imported.diagnostics.isEmpty,
                "Native DevType \(fileName) must not emit placeholder diagnostics"
            )

            let plan = try SnippetImporter.prepareImport(from: fileURL)
            XCTAssertEqual(plan.kind, .csv)
            XCTAssertEqual(plan.groups.first?.snippets.first?.replacementText, literalBody)
            XCTAssertTrue(plan.diagnostics.isEmpty)
        }
    }
}
