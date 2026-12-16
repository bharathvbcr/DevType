import XCTest
@testable import ExpanderEngine

final class SelectionVariableTests: XCTestCase {

    // MARK: - Raycast JSON Import

    func testRaycastJSONImporterTranslatesSelectionAndModifiersWithZeroUnsupportedDiagnostics() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeSelectionImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = """
        [
          {
            "name": "Code Fence",
            "text": "```\\n{selection}\\n```",
            "keyword": ";code"
          },
          {
            "name": "Shout Selection",
            "text": "{selection | uppercase}",
            "keyword": ";upper"
          },
          {
            "name": "Markdown Link",
            "text": "[{selection}]({clipboard})",
            "keyword": ";link"
          }
        ]
        """
        let url = dir.appendingPathComponent("RaycastSelection.json")
        try payload.write(to: url, atomically: true, encoding: .utf8)

        let result = try RaycastJSONImporter.importFile(url)
        XCTAssertEqual(result.snippetCount, 3)
        XCTAssertEqual(result.dynamicPlaceholderCount, 0)
        XCTAssertFalse(result.diagnostics.contains { $0.reason == .unsupportedPlaceholder })
        XCTAssertFalse(result.diagnostics.contains { $0.severity == .downgraded })

        let translatedTriggers = Set(
            result.diagnostics
                .filter { $0.severity == .translated && $0.reason == .placeholderTranslated }
                .map(\.trigger)
        )
        XCTAssertEqual(translatedTriggers, [";code", ";upper", ";link"])

        let snippets = result.groups.flatMap(\.snippets)
        XCTAssertEqual(snippets.first { $0.triggerKeyword == ";code" }?.replacementText, "```\n{{selection}}\n```")
        XCTAssertEqual(snippets.first { $0.triggerKeyword == ";upper" }?.replacementText, "{{upper:{{selection}}}}")
        XCTAssertEqual(snippets.first { $0.triggerKeyword == ";link" }?.replacementText, "[{{selection}}]({{clipboard}})")
    }

    // MARK: - Parsers

    func testMustacheTagParserClassifiesSelectionAndRespectsSpecAndCaptures() {
        XCTAssertEqual(MustacheTagParser.parse(body: "selection"), .selection)
        XCTAssertEqual(MustacheTagParser.parse(body: "selection:upper"), .unknown(name: "selection", spec: "upper"))
        XCTAssertEqual(
            MustacheTagParser.parse(body: "selection", captureNames: ["selection"]),
            .capture(name: "selection")
        )
    }

    func testMacroParserParsesSelectionWithNonGreedyWordBoundary() {
        XCTAssertEqual(
            MacroParser.parse("Wrap %selection!"),
            [.text("Wrap "), .selection, .text("!")]
        )
        XCTAssertEqual(
            MacroParser.parse("%selectionless %selection_1 %selection2"),
            [.text("%selectionless %selection_1 %selection2")]
        )
        XCTAssertEqual(MacroParser.literal(of: .selection), "%selection")
        XCTAssertTrue(MacroParser.placesContentAfterKey(.selection))
    }

    // MARK: - Template Engine & MacroRenderer

    func testSelectionSubstitutesWithLiteralProvenanceAndNeverReparsesTemplateSyntax() {
        let hostileSelection = "Use {{clipboard}} and %date:yyyy% and %clipboard"
        let fixedDate = Date(timeIntervalSince1970: 1_755_300_000)

        let mustacheResult = DynamicTemplateEngine.shared.resolve(
            "[{{selection}}]({{clipboard}})",
            currentDate: fixedDate,
            clipboardText: "https://example.com",
            selectedText: hostileSelection
        )
        XCTAssertEqual(mustacheResult.text, "[\(hostileSelection)](https://example.com)")

        let expandedMustache = MacroRenderer.expand(
            content: "[{{selection}}]({{clipboard}})",
            clipboardText: "https://example.com",
            selectedText: hostileSelection,
            now: fixedDate
        )
        XCTAssertEqual(expandedMustache.text, "[\(hostileSelection)](https://example.com)")

        let expandedPercent = MacroRenderer.expand(
            content: "Before %selection after %clipboard",
            clipboardText: "CLIP",
            selectedText: hostileSelection,
            now: fixedDate
        )
        XCTAssertEqual(expandedPercent.text, "Before \(hostileSelection) after CLIP")
    }

    func testSelectionNestedTransformDoesNotAlterClipboard() {
        let result = DynamicTemplateEngine.shared.resolve(
            "{{upper:{{selection}}}} / {{clipboard}}",
            clipboardText: "keep-me",
            selectedText: "hello world"
        )
        XCTAssertEqual(result.text, "HELLO WORLD / keep-me")

        let expanded = MacroRenderer.expand(
            content: "%case:upper%%selection%caseend% / %clipboard",
            clipboardText: "keep-me",
            selectedText: "hello world"
        )
        XCTAssertEqual(expanded.text, "HELLO WORLD / keep-me")
    }

    /// A bare token right after a fixed-body macro is the next macro, not an escaped percent;
    /// an escaped percent inside a body that is followed by anything else still escapes.
    func testBareTokensDirectlyAfterACaseMarkerStillParse() {
        let clipboard = MacroRenderer.expand(
            content: "%case:upper%%clipboard%caseend%!",
            clipboardText: "keep-me",
            selectedText: ""
        )
        XCTAssertEqual(clipboard.text, "KEEP-ME!")

        XCTAssertEqual(
            MacroParser.parse("%case:upper%%selection%caseend%"),
            [.caseStart(.upper), .selection, .caseEnd]
        )
        XCTAssertEqual(
            MacroParser.parse("%snippet:50%%off%"),
            [.snippet(abbreviation: "50%off")]
        )
    }

    func testFillInPreviewRendersLiveSelectionFromRenderContext() {
        let context = MacroRenderContext(clipboardText: "https://devtype.app", selectedText: "DevType")
        let preview = MacroRenderer.preview(
            content: "[{{selection}}](%filltext:name=URL:default=https://example.com%)",
            fillValues: [0: "https://devtype.app/docs"],
            context: context
        )
        XCTAssertEqual(preview.text, "[DevType](https://devtype.app/docs)")
        XCTAssertNil(preview.failure)
    }

    func testReferencesSelectionDetectsMustachePercentNestedAndIgnoresNonMatches() {
        XCTAssertTrue(MacroRenderer.referencesSelection("```{{selection}}```"))
        XCTAssertTrue(MacroRenderer.referencesSelection("{{upper:{{selection}}}}"))
        XCTAssertTrue(MacroRenderer.referencesSelection("Wrap %selection!"))
        XCTAssertTrue(
            MacroRenderer.referencesSelection(
                "Outer {{snippet:inner}}",
                lookup: { $0 == "inner" ? "{{selection}}" : nil }
            )
        )
        XCTAssertFalse(MacroRenderer.referencesSelection("Plain {{clipboard}} text"))
        XCTAssertFalse(MacroRenderer.referencesSelection("%selectionless text"))
        XCTAssertFalse(
            MacroRenderer.referencesSelection(
                "{{selection}}",
                captures: ["selection": "captured-group"]
            )
        )
    }

    // MARK: - MacroPreview & SpeechMacroRenderer

    func testMacroPreviewAndSpeechMacroRendererHandleSelectionWithoutSideEffects() {
        XCTAssertEqual(MacroPreview.render("Wrap %selection here"), "Wrap [selection] here")

        let renderer = SpeechMacroRenderer(
            labels: SpeechMacroRenderer.Labels(
                clipboard: "clipboard text",
                uuid: "unique identifier",
                random: "random number",
                selection: "selected text"
            )
        )
        XCTAssertEqual(renderer.render("Percent %selection and mustache {{selection}}"), "Percent selected text and mustache selected text")

        let localized = SpeechMacroRenderer.Labels.localized()
        XCTAssertFalse(localized.selection.isEmpty)
    }
}
