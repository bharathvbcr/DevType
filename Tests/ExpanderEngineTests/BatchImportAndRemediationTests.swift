import Foundation
import XCTest
@testable import ExpanderEngine

final class BatchImportAndRemediationTests: XCTestCase {

    private func makeTempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeBatch-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Multi-File Batch Preparation & Broken Reference Validation

    func testBatchImportValidatesNestedSnippetReferencesAcrossFilesAndExistingLibrary() throws {
        let dir = try makeTempDir("batch-refs")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("FileA.json")
        let payloadA = """
        [
          {
            "name": "Signature",
            "text": "Best regards, DevType",
            "keyword": ":sig"
          },
          {
            "name": "Email Template",
            "text": "Hello {argument name=\\"Name\\"}\\n{snippet::sig}\\n{snippet::existing}\\n{snippet::missing}",
            "keyword": ":email"
          }
        ]
        """
        try payloadA.write(to: fileA, atomically: true, encoding: .utf8)

        let fileB = dir.appendingPathComponent("FileB.json")
        let payloadB = """
        [
          {
            "name": "Cross File Ref",
            "text": "Uses sig from file A: {snippet::sig}",
            "keyword": ":cross"
          }
        ]
        """
        try payloadB.write(to: fileB, atomically: true, encoding: .utf8)

        let existingLibrary = [
            SnippetGroup(name: "Existing", snippets: [
                SnippetModel(title: "Existing", triggerKeyword: ":existing", replacementText: "Already here")
            ])
        ]

        let plan = try SnippetImporter.prepareImport(from: [fileA, fileB], existingGroups: existingLibrary)
        // Both files are Raycast JSON, so the batch keeps that single kind; .batch is only
        // reported when the files' kinds differ (prepareImport(from: [URL]) uniqueKinds).
        XCTAssertEqual(plan.kind, .raycastJSON)
        XCTAssertEqual(plan.snippetCount, 3)

        let brokenRefDiagnostics = plan.diagnostics.filter { $0.reason == .brokenSnippetReference }
        XCTAssertEqual(brokenRefDiagnostics.count, 1)
        XCTAssertEqual(brokenRefDiagnostics.first?.trigger, ":email")
        XCTAssertEqual(brokenRefDiagnostics.first?.severity, .downgraded)
        XCTAssertEqual(brokenRefDiagnostics.first?.sourceToken, "{{snippet::missing}}")

        // Valid references (:sig across files, :existing in library) must not be flagged.
        XCTAssertFalse(brokenRefDiagnostics.contains { $0.sourceToken == "{{snippet::sig}}" })
        XCTAssertFalse(brokenRefDiagnostics.contains { $0.sourceToken == "{{snippet::existing}}" })
    }

    func testBatchImportToleratesCorruptedFileWithoutExposingRawFilesystemPaths() throws {
        let dir = try makeTempDir("batch-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }

        let goodFile = dir.appendingPathComponent("Good.json")
        let goodPayload = """
        [
          {
            "name": "Greeting",
            "text": "Hello {clipboard}",
            "keyword": ":hi"
          }
        ]
        """
        try goodPayload.write(to: goodFile, atomically: true, encoding: .utf8)

        let badFile = dir.appendingPathComponent("Broken.json")
        try "{ not valid json !!!".write(to: badFile, atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: [goodFile, badFile])
        XCTAssertEqual(plan.snippetCount, 1)

        let skippedMalformed = plan.diagnostics.filter {
            $0.severity == .skipped && $0.reason == .malformedImportFile
        }
        XCTAssertEqual(skippedMalformed.count, 1)
        XCTAssertEqual(skippedMalformed.first?.groupName, "Broken")

        // Ensure raw filesystem paths never leak in diagnostics or formatted migration reports.
        let report = SnippetImporter.formatMigrationReport(for: plan)
        XCTAssertFalse(report.contains(dir.path), "Migration report must never contain raw filesystem paths")
        for diag in plan.diagnostics {
            XCTAssertFalse(diag.trigger.contains(dir.path))
            XCTAssertFalse(diag.title.contains(dir.path))
            XCTAssertFalse(diag.groupName.contains("/"))
            XCTAssertFalse((diag.beforePreview ?? "").contains(dir.path))
            XCTAssertFalse((diag.afterPreview ?? "").contains(dir.path))
        }
    }

    func testBatchImportEnforcesSharedResourceBudgetAcrossFiles() throws {
        let dir = try makeTempDir("batch-budget")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("A.json")
        let fileB = dir.appendingPathComponent("B.json")
        let payload = """
        [
          { "name": "One", "text": "body one", "keyword": ":one" },
          { "name": "Two", "text": "body two", "keyword": ":two" }
        ]
        """
        try payload.write(to: fileA, atomically: true, encoding: .utf8)
        try payload.write(to: fileB, atomically: true, encoding: .utf8)

        // Tight snippet budget of 3 should fail when combining 2 + 2 = 4 snippets across the batch.
        let tightLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 1_000_000,
            maxSnippetCount: 3
        )

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: [fileA, fileB], limits: tightLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }
    }

    // MARK: - Interactive Plan Remediations

    func testApplyingRemediationsExcludesSnippetsAndRewritesTokens() throws {
        let dir = try makeTempDir("remediate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("Raycast.json")
        let payload = """
        [
          {
            "name": "Keep Me",
            "text": "Selected: {selection}",
            "keyword": ":sel"
          },
          {
            "name": "Exclude Me",
            "text": "Drop this {selection}",
            "keyword": ":drop"
          }
        ]
        """
        try payload.write(to: file, atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: file)
        let snippets = plan.groups.flatMap(\.snippets)
        let keep = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":sel" })
        let drop = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":drop" })

        // 1. Convert unsupported token to %filltext% and exclude the second snippet.
        let converted = plan.applyingRemediations(
            excludedSnippetIDs: [drop.id],
            tokenRemediations: [
                keep.id: ["{selection}": .convertToFillText(fieldName: "selection")]
            ]
        )
        XCTAssertEqual(converted.snippetCount, 1)
        let updatedKeep = try XCTUnwrap(converted.groups.flatMap(\.snippets).first)
        XCTAssertEqual(updatedKeep.id, keep.id)
        XCTAssertEqual(updatedKeep.replacementText, "Selected: \(FillInBuilder.fillText(name: "selection", defaultValue: ""))")
        XCTAssertFalse(converted.diagnostics.contains { $0.snippetID == drop.id })

        // 2. Strip token remediation removes the token cleanly.
        let stripped = plan.applyingRemediations(
            excludedSnippetIDs: [drop.id],
            tokenRemediations: [
                keep.id: ["{selection}": .stripToken]
            ]
        )
        let strippedKeep = try XCTUnwrap(stripped.groups.flatMap(\.snippets).first)
        XCTAssertEqual(strippedKeep.replacementText, "Selected: ")

        // 3. Keep literal leaves the text verbatim.
        let literal = plan.applyingRemediations(
            tokenRemediations: [
                keep.id: ["{selection}": .keepLiteral]
            ]
        )
        let literalKeep = try XCTUnwrap(literal.groups.flatMap(\.snippets).first { $0.id == keep.id })
        XCTAssertEqual(literalKeep.replacementText, "Selected: {selection}")
    }

    func testRemediationsApplyByTokenSpanNotBySubstringReplacement() {
        let body = "A {date} B {date:short} C {{date}} D {date}"
        let fill = FillInBuilder.fillText(name: "d", defaultValue: "")
        typealias Action = SnippetImporter.ImportRemediationAction

        // '{date}' is stripped everywhere it stands as its own token, but never inside
        // '{{date}}', and '{date:short}' (kept literal) is left alone.
        let all: [String: Action] = [
            "{date}": .stripToken,
            "{date:short}": .keepLiteral,
            "{{date}}": .convertToFillText(fieldName: "d")
        ]
        XCTAssertEqual(
            SnippetImporter.ImportPlan.applyingTokenRemediations(all, to: body),
            "A  B {date:short} C \(fill) D "
        )

        // A fill-in produced by one remediation is never re-scanned, and an unflagged
        // '{date:short}' is not touched by the '{date}' rule.
        let onlyShort: [String: Action] = ["{date}": .convertToFillText(fieldName: "d")]
        let shortBody = SnippetImporter.ImportPlan.applyingTokenRemediations(onlyShort, to: body)
        XCTAssertTrue(shortBody.contains("{date:short}"))
        XCTAssertTrue(shortBody.hasPrefix("A \(fill) B "))
        XCTAssertTrue(shortBody.hasSuffix(" D \(fill)"))
    }
}
