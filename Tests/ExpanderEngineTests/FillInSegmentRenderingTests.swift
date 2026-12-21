import XCTest
@testable import ExpanderEngine

final class FillInSegmentRenderingTests: XCTestCase {

    func testRendersOrderedInlineTextFieldsAndOptionalSections() {
        let template = "Hi %filltext:name=Recipient:default=Sarah%,\nThanks for discussing %fillarea:name=Topic:default=Q4 rollout% (Priority: %fillpopup:name=Priority:High:Medium:Low:default=High%).\n%fillpart:name=Next Steps:default=yes%Next steps: follow up by %filltext:name=Day:default=Friday%.%fillpartend%"
        let context = MacroRenderContext(clipboardText: "CLIP")
        let firstPass = MacroRenderer.expand(content: template, fillValues: [:], context: context)

        XCTAssertTrue(firstPass.needsFillIn)
        guard let doc = firstPass.fillInDocument else {
            return XCTFail("Expected fillInDocument when needsFillIn is true")
        }
        XCTAssertEqual(doc.fields.count, 5)
        XCTAssertEqual(doc.fields.map(\.id), [0, 1, 2, 3, 4])

        // Top-level segments should interleave prose, inline fields, and the optional section block.
        guard doc.segments.count == 8 else {
            return XCTFail("Unexpected segment count: \(doc.segments)")
        }
        XCTAssertEqual(doc.segments[0], .text("Hi "))
        XCTAssertEqual(doc.segments[1], .field(FillField(id: 0, name: "Recipient", kind: .text, defaultValue: "Sarah")))
        XCTAssertEqual(doc.segments[2], .text(",\nThanks for discussing "))
        XCTAssertEqual(doc.segments[3], .field(FillField(id: 1, name: "Topic", kind: .area, defaultValue: "Q4 rollout")))
        XCTAssertEqual(doc.segments[4], .text(" (Priority: "))
        XCTAssertEqual(doc.segments[5], .field(FillField(id: 2, name: "Priority", kind: .popup(options: ["High", "Medium", "Low"]), defaultValue: "High")))
        XCTAssertEqual(doc.segments[6], .text(").\n"))
        XCTAssertEqual(
            doc.segments[7],
            .optionalSection(
                field: FillField(id: 3, name: "Next Steps", kind: .part, defaultValue: "yes"),
                children: [
                    .text("Next steps: follow up by "),
                    .field(FillField(id: 4, name: "Day", kind: .text, defaultValue: "Friday")),
                    .text(".")
                ]
            )
        )
    }

    func testSegmentRenderingDoesNotAdvanceCounters() {
        let suite = "devtype.fillin.counter.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return XCTFail("could not create UserDefaults suite \(suite)")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let counters = MacroCounterStore(defaults: defaults)
        counters.set("invoice", to: 41)
        let env = MacroEnvironment(counters: counters)
        let context = MacroRenderContext(clipboardText: "ref", environment: env)

        let template = "Invoice #%counter:invoice% for %filltext:name=Client:default=Acme% (%clipboard)"
        let doc = MacroRenderer.renderFillInDocument(content: template, context: context)

        // Counter store must NOT have been advanced by rendering the fill-in document.
        XCTAssertEqual(counters.value(for: "invoice"), 41)
        XCTAssertEqual(doc.segments, [
            .text("Invoice #42 for "),
            .field(FillField(id: 0, name: "Client", kind: .text, defaultValue: "Acme")),
            .text(" (ref)")
        ])

        // Final expansion using the same context advances the counter once to 42.
        let final = MacroRenderer.expand(
            content: template,
            fillValues: [0: "Globex"],
            context: context
        )
        XCTAssertEqual(final.text, "Invoice #42 for Globex (ref)")
        XCTAssertEqual(counters.value(for: "invoice"), 42)
    }

    func testNestedOptionalSectionsAndUnbalancedFillPartPreserveAllFieldIDs() {
        let template = "%fillpart:name=Outer:default=yes%A %fillpart:name=Inner:default=no%%filltext:name=Note%%fillpartend%%fillpartend%"
        let doc = MacroRenderer.renderFillInDocument(content: template, clipboardText: "")
        XCTAssertEqual(doc.fields.map(\.id), [0, 1, 2])
        XCTAssertEqual(doc.segments, [
            .optionalSection(
                field: FillField(id: 0, name: "Outer", kind: .part, defaultValue: "yes"),
                children: [
                    .text("A "),
                    .optionalSection(
                        field: FillField(id: 1, name: "Inner", kind: .part, defaultValue: "no"),
                        children: [
                            .field(FillField(id: 2, name: "Note", kind: .text, defaultValue: ""))
                        ]
                    )
                ]
            )
        ])

        let unbalanced = "Start %fillpart:name=Unclosed:default=yes%tail %filltext:name=End%"
        let unbalancedDoc = MacroRenderer.renderFillInDocument(content: unbalanced, clipboardText: "")
        XCTAssertEqual(unbalancedDoc.fields.map(\.id), [0, 1])
        XCTAssertEqual(unbalancedDoc.segments.count, 2)
    }

    func testLinkedFieldsShareOneCanonicalIDAcrossCanvasSegments() {
        let template = "%filltext:name=Client% and %filltext:name=Client% (%filltext:name=Role%)"
        let doc = MacroRenderer.renderFillInDocument(content: template, clipboardText: "")
        let segmentIDs = doc.segments.compactMap { segment -> Int? in
            if case .field(let field) = segment { return field.id }
            return nil
        }
        XCTAssertEqual(doc.fields.map(\.id), [0, 1])
        XCTAssertEqual(segmentIDs, [0, 0, 1], "every segment must name a field the document declares")
    }

    func testRenderingTheCanvasNeverRunsAScript() {
        var runs = 0
        var environment = MacroEnvironment()
        environment.scriptResolver = { _, _ in
            runs += 1
            return .success("RAN")
        }
        let doc = MacroRenderer.renderFillInDocument(
            content: "{{shell:echo hi}} %shell:echo hi% %filltext:name=Client%",
            environment: environment
        )
        XCTAssertEqual(runs, 0)
        XCTAssertEqual(doc.fields.map(\.name), ["Client"])
        XCTAssertFalse(doc.segments.contains { segment in
            if case .text(let text) = segment { return text.contains("RAN") }
            return false
        })
    }
}
