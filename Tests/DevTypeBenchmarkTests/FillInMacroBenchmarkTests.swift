import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Headless release benchmarks for fill-in macro document compilation (`MacroRenderer.renderFillInDocument`)
/// with nested optional sections and recursive Mustache resolution, plus `MacroRenderer.containsDynamicDefault`
/// across static, percent-macro, and Mustache default expressions.
final class FillInMacroBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let renderNestedSectionsMustache500Ms: Double = 80
        static let containsDynamicDefault10kMs: Double = 80
    }

    private static let benchmarkSuite = "FillInMacroBenchmarkTests"

    func testRenderFillInDocumentNestedSectionsAndMustache500() throws {
        try BenchmarkGate.requireBenchMode()
        let template = """
        Hello %filltext:name=Recipient:default=Engineering Team%,

        Weekly release summary for {{date:yyyy-MM-dd}} (ref: {{clipboard}}):
        Owner: %filltext:name=Owner:default=Alex%
        Priority: %fillpopup:name=Priority:P0:P1:P2:default=P1%
        Summary: %fillarea:name=Summary:default=All checks passing%

        %fillpart:name=Metrics Block:default=yes%\
        Throughput budget: {{calc:40 * 2 + 12}} ops/sec.
        %fillpart:name=Regression Notes:default=no%\
        Follow-up owner: %filltext:name=FollowUp:default=On-Call% ({{date:HH:mm}})
        Notes: %fillarea:name=Notes:default=No regressions observed%
        %fillpartend%\
        %fillpartend%

        %fillpart:name=Sign Off:default=yes%\
        Approved by %filltext:name=Approver:default=Release Lead% on {{date:yyyy-MM-dd}}.
        %fillpartend%
        """

        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let context = MacroRenderContext(
            clipboardText: "PR-512",
            selectedText: "bench-scope",
            now: fixedDate
        )

        let baselineDoc = MacroRenderer.renderFillInDocument(content: template, context: context)
        XCTAssertEqual(baselineDoc.fields.count, 10)
        XCTAssertFalse(baselineDoc.segments.isEmpty)

        var totalFields = 0
        BenchmarkGate.assertWithin(
            "MacroRenderer.renderFillInDocument nested+Mustache x500",
            metricID: "fill_in_macro.render_nested_sections_mustache_500",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.renderNestedSectionsMustache500Ms
        ) {
            var count = 0
            for _ in 0..<500 {
                let doc = MacroRenderer.renderFillInDocument(content: template, context: context)
                count += doc.fields.count
            }
            totalFields = count
        }

        XCTAssertEqual(totalFields, 5_000)
    }

    func testContainsDynamicDefaultPercentAndMustache10k() throws {
        try BenchmarkGate.requireBenchMode()
        let expressions: [String] = [
            "Plain static default",
            "Release v2.1.0",
            "%clipboard",
            "Prefix %date:yyyy-MM-dd% suffix",
            "%uuid%",
            "{{date:yyyy-MM-dd}}",
            "{{calc:21 + 21}}",
            "{{upper:{{clipboard}}}}",
            "{{ticket}}",
            "{{cursor}}"
        ]
        let captures = ["ticket": "DEV-42"]

        var dynamicCount = 0
        BenchmarkGate.assertWithin(
            "MacroRenderer.containsDynamicDefault x10k",
            metricID: "fill_in_macro.contains_dynamic_default_10k",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.containsDynamicDefault10kMs
        ) {
            var count = 0
            for index in 0..<10_000 where MacroRenderer.containsDynamicDefault(
                expressions[index % expressions.count],
                captures: captures
            ) {
                count += 1
            }
            dynamicCount = count
        }

        XCTAssertEqual(dynamicCount, 7_000)
    }
}
