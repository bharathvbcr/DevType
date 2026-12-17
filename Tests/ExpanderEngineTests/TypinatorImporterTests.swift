import Foundation
import XCTest
@testable import ExpanderEngine

final class TypinatorImporterTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-typinator-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    private func writePlist(_ object: Any, to url: URL, format: PropertyListSerialization.PropertyListFormat = .xml) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: format, options: 0)
        try data.write(to: url)
    }

    /// Minimal raw ZIP writer supporting arbitrary entry paths (including `../` traversal for security tests).
    private func buildRawZipArchive(entries: [(name: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        func appendUInt16(_ value: UInt16, to target: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }

        func appendUInt32(_ value: UInt32, to target: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let crc = InMemoryZipReader.crc32(of: entry.data)
            let localOffset = UInt32(archive.count)

            // Local file header (stored, method 0)
            appendUInt32(0x0403_4b50, to: &archive)
            appendUInt16(20, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt32(crc, to: &archive)
            appendUInt32(UInt32(entry.data.count), to: &archive)
            appendUInt32(UInt32(entry.data.count), to: &archive)
            appendUInt16(UInt16(nameData.count), to: &archive)
            appendUInt16(0, to: &archive)
            archive.append(nameData)
            archive.append(entry.data)

            // Central directory header
            appendUInt32(0x0201_4b50, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt32(crc, to: &centralDirectory)
            appendUInt32(UInt32(entry.data.count), to: &centralDirectory)
            appendUInt32(UInt32(entry.data.count), to: &centralDirectory)
            appendUInt16(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt32(0, to: &centralDirectory)
            appendUInt32(localOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        archive.append(centralDirectory)

        // End of central directory record
        appendUInt32(0x0605_4b50, to: &archive)
        appendUInt16(0, to: &archive)
        appendUInt16(0, to: &archive)
        appendUInt16(UInt16(entries.count), to: &archive)
        appendUInt16(UInt16(entries.count), to: &archive)
        appendUInt32(UInt32(centralDirectory.count), to: &archive)
        appendUInt32(cdOffset, to: &archive)
        appendUInt16(0, to: &archive)

        return archive
    }

    // MARK: - Detection

    func testDetectedSourcesFindsTypinatorSetsFolder() throws {
        let fakeHome = try makeTempDir("home")
        defer { removeTempDir(fakeHome) }

        let before = SnippetImporter.detectedSources(homeDirectory: fakeHome)
            .filter { $0.kind == .typinator }
        XCTAssertTrue(before.isEmpty)

        let setsURL = fakeHome.appendingPathComponent(
            "Library/Application Support/Typinator/Sets",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: setsURL, withIntermediateDirectories: true)

        let after = SnippetImporter.detectedSources(homeDirectory: fakeHome)
            .filter { $0.kind == .typinator }
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.url.standardizedFileURL, setsURL.standardizedFileURL)
    }

    func testDetectKindRecognizesTysetTypinatorAndSetsFolder() throws {
        let dir = try makeTempDir("detect")
        defer { removeTempDir(dir) }

        let tysetFile = dir.appendingPathComponent("Work.tyset")
        try writePlist(["name": "Work", "items": []], to: tysetFile)
        XCTAssertEqual(SnippetImporter.detectKind(at: tysetFile), .typinator)

        let typinatorFile = dir.appendingPathComponent("Export.typinator")
        try writePlist(["name": "Export", "items": []], to: typinatorFile)
        XCTAssertEqual(SnippetImporter.detectKind(at: typinatorFile), .typinator)

        let bundleDir = dir.appendingPathComponent("Bundle.tyset", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        XCTAssertEqual(SnippetImporter.detectKind(at: bundleDir), .typinator)

        XCTAssertEqual(SnippetImporter.detectKind(at: dir), .typinator)
    }

    // MARK: - Set Metadata, Case Rules, Delimiter Policy, Hierarchy

    func testImportTysetPreservesMetadataCaseDelimiterAndAffixes() throws {
        let dir = try makeTempDir("metadata")
        defer { removeTempDir(dir) }

        let setDict: [String: Any] = [
            "name": "Engineering",
            "enabled": false,
            "prefix": ";",
            "suffix": "!",
            "caseMode": "adaptCase",
            "delimiterMode": "keepDelimiter",
            "delimiterSet": "whitespaceOnly",
            "items": [
                [
                    "abbreviation": "sig",
                    "expansion": "Regards, {?Name=Alex} {^}",
                    "description": "Email Signature"
                ],
                [
                    "abbreviation": "id",
                    "expansion": "ID-{YYYY}-{MM}-{DD+7}",
                    "caseSensitive": true,
                    "delimiterMode": "immediate"
                ],
                [
                    "abbreviation": "",
                    "expansion": "Search only expansion",
                    "description": "Search Only Item"
                ],
                [
                    "abbreviation": "",
                    "expansion": "",
                    "description": "Missing"
                ]
            ]
        ]

        let tysetURL = dir.appendingPathComponent("Engineering.tyset")
        try writePlist(setDict, to: tysetURL)

        let plan = try SnippetImporter.prepareImport(from: tysetURL)
        XCTAssertEqual(plan.kind, .typinator)
        XCTAssertEqual(plan.snippetCount, 3)
        XCTAssertEqual(plan.groups.count, 1)

        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.name, "Engineering")
        XCTAssertFalse(group.enabled)
        XCTAssertEqual(group.triggerPrefix, ";")
        XCTAssertEqual(group.triggerSuffix, "!")
        XCTAssertEqual(
            group.expansionPolicy,
            ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        )

        let sig = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "sig" })
        XCTAssertEqual(sig.title, "Email Signature")
        XCTAssertFalse(sig.isCaseSensitive)
        XCTAssertTrue(sig.propagateCase)
        XCTAssertTrue(sig.requireWordBoundary)
        XCTAssertNil(sig.delimiterModeOverride)
        XCTAssertEqual(
            sig.replacementText,
            "Regards, \(FillInBuilder.fillText(name: "Name", defaultValue: "Alex")) {{cursor}}"
        )

        let idSnippet = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "id" })
        XCTAssertTrue(idSnippet.isCaseSensitive)
        XCTAssertFalse(idSnippet.propagateCase)
        XCTAssertEqual(idSnippet.delimiterModeOverride, .immediate)
        XCTAssertFalse(idSnippet.requireWordBoundary)
        XCTAssertEqual(idSnippet.replacementText, "ID-{{date:year}}-{{date:MM}}-{{date:day:+7d}}")

        let searchOnly = try XCTUnwrap(group.snippets.first { $0.title == "Search Only Item" })
        XCTAssertTrue(searchOnly.triggerKeyword.isEmpty)
        XCTAssertEqual(searchOnly.invocationMode, .searchOnly)
        XCTAssertEqual(searchOnly.replacementText, "Search only expansion")

        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .missingTrigger })
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .caseAdaptationPreserved })
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .placeholderTranslated })
        XCTAssertTrue(plan.notes.contains(.disabledGroupPreserved(1)))
        XCTAssertTrue(plan.notes.contains(.wordBoundaryPreserved(1)))
    }

    func testImportSetsFolderPreservesNestedHierarchy() throws {
        let setsDir = try makeTempDir("sets-hierarchy")
        defer { removeTempDir(setsDir) }

        let workDir = setsDir.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        try writePlist([
            "name": "General",
            "items": [["abbreviation": "ty", "expansion": "Thank you"]]
        ], to: setsDir.appendingPathComponent("General.tyset"))

        try writePlist([
            "name": "Support",
            "items": [["abbreviation": "ack", "expansion": "Acknowledged"]]
        ], to: workDir.appendingPathComponent("Support.tyset"))

        let result = try SnippetImporter.importFrom(setsDir)
        XCTAssertEqual(result.kind, .typinator)
        XCTAssertEqual(result.snippetCount, 2)

        let workFolder = try XCTUnwrap(result.groups.first { $0.name == "Work" })
        let supportGroup = try XCTUnwrap(result.groups.first { $0.name == "Support" })
        let generalGroup = try XCTUnwrap(result.groups.first { $0.name == "General" })
        XCTAssertNil(generalGroup.parentID)
        XCTAssertNil(workFolder.parentID)
        XCTAssertEqual(supportGroup.parentID, workFolder.id)
    }

    // MARK: - Rich Text & Script Safety

    func testRichTextConvertsToMarkdownAndFallsBackWithDiagnostic() throws {
        let dir = try makeTempDir("rtf")
        defer { removeTempDir(dir) }

        let validRTF = Data(#"{\rtf1\ansi\deff0 {\b Bold} and {\i Italic}}"#.utf8)
        let invalidRTF = Data("not valid rtf bytes".utf8)

        let setDict: [String: Any] = [
            "name": "Formatted",
            "items": [
                [
                    "abbreviation": "fmt",
                    "type": "richText",
                    "plainText": "Bold and Italic",
                    "rtfData": validRTF
                ],
                [
                    "abbreviation": "badfmt",
                    "type": "richText",
                    "plainText": "Plain fallback",
                    "rtfData": invalidRTF
                ]
            ]
        ]

        let url = dir.appendingPathComponent("Formatted.tyset")
        try writePlist(setDict, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        let group = try XCTUnwrap(plan.groups.first)

        let converted = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "fmt" })
        XCTAssertFalse(converted.isPlainText)
        XCTAssertEqual(converted.contentFormat, .markdown)
        XCTAssertTrue(converted.replacementText.contains("**Bold**"))

        let fallback = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "badfmt" })
        XCTAssertTrue(fallback.isPlainText)
        XCTAssertNil(fallback.contentFormat)
        XCTAssertEqual(fallback.replacementText, "Plain fallback")

        let downgradedDiags = plan.diagnostics.filter { $0.reason == .richTextDowngraded }
        XCTAssertEqual(downgradedDiags.count, 1)
        XCTAssertEqual(downgradedDiags.first?.trigger, "badfmt")
    }

    func testScriptsRequireApprovalWithoutExecuting() throws {
        let dir = try makeTempDir("scripts")
        defer { removeTempDir(dir) }

        let markerFile = dir.appendingPathComponent("should-not-exist.txt")
        let setDict: [String: Any] = [
            "name": "Automation",
            "items": [
                [
                    "abbreviation": "shrun",
                    "type": "shell",
                    "expansion": "touch \(markerFile.path)"
                ],
                [
                    "abbreviation": "asrun",
                    "type": "appleScript",
                    "expansion": "return \"hello\""
                ]
            ]
        ]

        let url = dir.appendingPathComponent("Automation.tyset")
        try writePlist(setDict, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerFile.path))

        let group = try XCTUnwrap(plan.groups.first)
        let shellSnippet = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "shrun" })
        XCTAssertEqual(shellSnippet.replacementText, "{{script:touch \(markerFile.path)}}")

        let appleSnippet = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "asrun" })
        XCTAssertEqual(appleSnippet.replacementText, "{{script:applescript:return \"hello\"}}")

        let approvalDiags = plan.diagnostics.filter { $0.reason == .executableRequiresApproval }
        XCTAssertEqual(approvalDiags.count, 2)
        XCTAssertTrue(approvalDiags.allSatisfy { $0.severity == .needsReview })
    }

    // MARK: - App Rules & Interactive Proposals

    func testAppRulesPopulateBundleIDsAndProposeUnresolvedApps() throws {
        let dir = try makeTempDir("app-rules")
        defer { removeTempDir(dir) }

        let setDict: [String: Any] = [
            "name": "Chat",
            "includeApps": ["Slack", "CustomChatApp"],
            "excludeApps": ["com.apple.Terminal", "InternalSecretTool"],
            "items": [
                ["abbreviation": "hi", "expansion": "Hello {?Who|Team|*World}!"]
            ]
        ]

        let url = dir.appendingPathComponent("Chat.tyset")
        try writePlist(setDict, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.includeApps, ["com.tinyspeck.slackmacgap"])
        XCTAssertEqual(group.excludeApps, ["com.apple.Terminal"])

        XCTAssertEqual(plan.appRuleProposals.count, 2)
        let includeProposal = try XCTUnwrap(plan.appRuleProposals.first { !$0.disablesExpansion })
        XCTAssertEqual(includeProposal.filterExec, "CustomChatApp")
        XCTAssertEqual(includeProposal.status, .unresolved)
        XCTAssertEqual(includeProposal.affectedGroupNames, ["Chat"])

        let excludeProposal = try XCTUnwrap(plan.appRuleProposals.first { $0.disablesExpansion })
        XCTAssertEqual(excludeProposal.filterExec, "InternalSecretTool")
        XCTAssertEqual(excludeProposal.status, .unresolved)
        XCTAssertEqual(excludeProposal.affectedGroupNames, ["Chat"])

        let remediated = plan.applyingRemediations(appRuleRemediations: [
            includeProposal.id: SnippetImporter.AppRuleRemediation(boundBundleIDs: ["com.example.CustomChat"]),
            excludeProposal.id: SnippetImporter.AppRuleRemediation(boundBundleIDs: ["com.example.SecretTool"])
        ])
        let updatedGroup = try XCTUnwrap(remediated.groups.first)
        XCTAssertEqual(updatedGroup.includeApps, ["com.tinyspeck.slackmacgap", "com.example.CustomChat"])
        XCTAssertEqual(updatedGroup.excludeApps, ["com.apple.Terminal", "com.example.SecretTool"])
    }

    // MARK: - ZIP Archives, Security, Resource Limits, and Report

    func testZipArchiveImportAndPathTraversalRejection() throws {
        let dir = try makeTempDir("zip")
        defer { removeTempDir(dir) }

        let setData = try PropertyListSerialization.data(
            fromPropertyList: [
                "name": "Archived",
                "items": [["abbreviation": "ar", "expansion": "From {clip}"]]
            ],
            format: .xml,
            options: 0
        )
        let validZip = try InMemoryZipWriter.writeArchive(entries: [
            InMemoryZipWriter.Entry(name: "Sets/Archived.tyset", data: setData, compress: true)
        ])
        let validURL = dir.appendingPathComponent("Export.typinator")
        try validZip.write(to: validURL)

        let plan = try SnippetImporter.prepareImport(from: validURL)
        XCTAssertEqual(plan.kind, .typinator)
        XCTAssertEqual(plan.snippetCount, 1)
        let archivedGroup = try XCTUnwrap(plan.groups.first { $0.name == "Archived" })
        XCTAssertEqual(archivedGroup.snippets.first?.replacementText, "From {{clipboard}}")

        // Path-escaping archive must fail with .unsafeArchiveEntry
        let maliciousZip = buildRawZipArchive(entries: [
            (name: "../escape.tyset", data: setData)
        ])
        let maliciousURL = dir.appendingPathComponent("Malicious.typinator")
        try maliciousZip.write(to: maliciousURL)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: maliciousURL)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .unsafeArchiveEntry)
        }

        // Corrupt payload must fail with .malformedSource
        let corruptURL = dir.appendingPathComponent("Corrupt.tyset")
        try Data([0x00, 0xFF, 0x10, 0x20]).write(to: corruptURL)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: corruptURL)) { error in
            guard case .malformedSource? = error as? SnippetImporter.ImportError else {
                return XCTFail("Expected malformedSource, got \(error)")
            }
        }
    }

    func testResourceLimitsEnforcedAndReportSanitized() throws {
        let dir = try makeTempDir("limits")
        defer { removeTempDir(dir) }

        let oversizedBody = String(repeating: "a", count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 10)
        let setDict: [String: Any] = [
            "name": "Mixed",
            "items": [
                ["abbreviation": "ok", "expansion": "Run {/CustomScript} on {shortdate}"],
                ["abbreviation": "big", "expansion": oversizedBody]
            ]
        ]
        let url = dir.appendingPathComponent("Mixed.tyset")
        try writePlist(setDict, to: url)

        // Snippet count limit exceeded
        let tightLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 16,
            maxAggregateBytes: 1024 * 1024,
            maxSnippetCount: 1
        )
        XCTAssertThrowsError(try TypinatorImporter.importSource(url, limits: tightLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        // Oversized snippet is skipped while valid snippet imports cleanly
        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.skippedOversized, 1)
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .oversizedItem })
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .unsupportedPlaceholder && $0.sourceToken == "{/CustomScript}" })

        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )

        let report = SnippetImporter.formatMigrationReport(for: plan, loc: LocalizationManager())
        XCTAssertTrue(report.contains("Typinator"))
        XCTAssertFalse(report.contains(dir.path), "Private directory path must never leak into migration report")
    }

    func testDeeplyNestedSetsAreCappedAndReportedAndNestedArchivesAreBounded() throws {
        let dir = try makeTempDir("nesting")
        defer { removeTempDir(dir) }

        // 20 levels of sub-sets: the ones past the cap are reported, not silently dropped.
        var set: [String: Any] = ["name": "Leaf", "items": [["abbreviation": "lf", "expansion": "leaf"]]]
        for level in (0..<20).reversed() {
            set = ["name": "L\(level)", "items": [["abbreviation": "l\(level)", "expansion": "x"]], "sets": [set]]
        }
        let deepURL = dir.appendingPathComponent("Deep.tyset")
        try writePlist(set, to: deepURL)
        let plan = try SnippetImporter.prepareImport(from: deepURL)
        XCTAssertEqual(plan.groups.count, TypinatorImporter.maxSetNestingDepth + 1)
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .unsupportedMatch && $0.severity == .skipped })

        // A zip nested past the archive cap is refused instead of recursing.
        let setData = try PropertyListSerialization.data(
            fromPropertyList: ["name": "Z", "items": [["abbreviation": "z", "expansion": "z"]]],
            format: .xml,
            options: 0
        )
        var archive = try InMemoryZipWriter.writeArchive(entries: [
            InMemoryZipWriter.Entry(name: "Z.tyset", data: setData, compress: false)
        ])
        for level in 0..<(TypinatorImporter.maxNestedArchiveDepth + 1) {
            archive = try InMemoryZipWriter.writeArchive(entries: [
                InMemoryZipWriter.Entry(name: "Inner\(level).typinator", data: archive, compress: false)
            ])
        }
        let nestedURL = dir.appendingPathComponent("Nested.typinator")
        try archive.write(to: nestedURL)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: nestedURL))
    }
}

