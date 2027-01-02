import AppKit
import Foundation
import SQLite3
import XCTest
@testable import ExpanderEngine

final class ATextImporterTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-atext-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    private func writePlist(
        _ object: Any,
        to url: URL,
        format: PropertyListSerialization.PropertyListFormat = .xml
    ) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: format, options: 0)
        try data.write(to: url)
    }

    /// Valid 1x1 PNG pixel for image attachment tests.
    private func makeTinyPNGData() -> Data {
        // 1x1 opaque red PNG
        Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82
        ])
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
            appendUInt32(0x04034B50, to: &archive)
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
            appendUInt32(0x02014B50, to: &centralDirectory)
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
        appendUInt32(0x06054B50, to: &archive)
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

    func testDetectedSourcesFindsATextDataFolders() throws {
        let fakeHome = try makeTempDir("home")
        defer { removeTempDir(fakeHome) }

        let before = SnippetImporter.detectedSources(homeDirectory: fakeHome)
            .filter { $0.kind == .aText }
        XCTAssertTrue(before.isEmpty)

        let appSupportURL = fakeHome.appendingPathComponent(
            "Library/Application Support/com.trankynam.aText",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)

        let after = SnippetImporter.detectedSources(homeDirectory: fakeHome)
            .filter { $0.kind == .aText }
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.url.standardizedFileURL, appSupportURL.standardizedFileURL)
    }

    func testDetectKindRecognizesATextFilesBundlesAndFolders() throws {
        let dir = try makeTempDir("detect")
        defer { removeTempDir(dir) }

        let unrelated = dir.appendingPathComponent("notes.txt")
        try "hello".write(to: unrelated, atomically: true, encoding: .utf8)
        XCTAssertNil(SnippetImporter.detectKind(at: unrelated))

        let atextFile = dir.appendingPathComponent("Library.atext")
        try writePlist(["name": "Library", "items": []], to: atextFile)
        XCTAssertEqual(SnippetImporter.detectKind(at: atextFile), .aText)

        let bundleDir = dir.appendingPathComponent("Archive.atext", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        XCTAssertEqual(SnippetImporter.detectKind(at: bundleDir), .aText)

        XCTAssertEqual(SnippetImporter.detectKind(at: dir), .aText)
    }

    // MARK: - Hierarchy, Metadata, Case Rules, Delimiters, Placeholders

    func testImportATextPreservesHierarchyMetadataCaseDelimiterAndPlaceholders() throws {
        let dir = try makeTempDir("hierarchy")
        defer { removeTempDir(dir) }

        let parentID = UUID().uuidString
        let childID = UUID().uuidString

        let libraryDict: [String: Any] = [
            "groups": [
                [
                    "uuid": parentID,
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
                            "expansion": "Regards, {field:Name=Alex} {|} {clip}",
                            "label": "Email Signature"
                        ],
                        [
                            "abbreviation": "id",
                            "expansion": "ID-{date:yyyy-MM-dd} {unknown_macro}",
                            "caseSensitive": true,
                            "delimiterMode": "immediate"
                        ],
                        [
                            "abbreviation": "",
                            "expansion": "Search only body",
                            "label": "Search Only Item"
                        ],
                        [
                            "abbreviation": "",
                            "expansion": "",
                            "label": "Empty"
                        ]
                    ],
                    "groups": [
                        [
                            "uuid": childID,
                            "name": "On-Call",
                            "items": [
                                [
                                    "abbreviation": "ack",
                                    "expansion": "Acknowledged by {popup:Role|Primary|*Secondary}"
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]

        let url = dir.appendingPathComponent("Engineering.atext")
        try writePlist(libraryDict, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.kind, .aText)
        XCTAssertEqual(plan.groups.count, 2)
        XCTAssertEqual(plan.snippetCount, 4)

        let parentGroup = try XCTUnwrap(plan.groups.first { $0.name == "Engineering" })
        let childGroup = try XCTUnwrap(plan.groups.first { $0.name == "On-Call" })
        XCTAssertNil(parentGroup.parentID)
        XCTAssertEqual(childGroup.parentID, parentGroup.id)
        XCTAssertFalse(parentGroup.enabled)
        XCTAssertEqual(parentGroup.triggerPrefix, ";")
        XCTAssertEqual(parentGroup.triggerSuffix, "!")
        XCTAssertEqual(
            parentGroup.expansionPolicy,
            ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly)
        )

        let sig = try XCTUnwrap(parentGroup.snippets.first { $0.triggerKeyword == "sig" })
        XCTAssertEqual(sig.title, "Email Signature")
        XCTAssertFalse(sig.isCaseSensitive)
        XCTAssertTrue(sig.propagateCase)
        XCTAssertTrue(sig.requireWordBoundary)
        XCTAssertNil(sig.delimiterModeOverride)
        XCTAssertEqual(
            sig.replacementText,
            "Regards, \(FillInBuilder.fillText(name: "Name", defaultValue: "Alex")) {{cursor}} {{clipboard}}"
        )

        let idSnippet = try XCTUnwrap(parentGroup.snippets.first { $0.triggerKeyword == "id" })
        XCTAssertTrue(idSnippet.isCaseSensitive)
        XCTAssertFalse(idSnippet.propagateCase)
        XCTAssertEqual(idSnippet.delimiterModeOverride, .immediate)
        XCTAssertFalse(idSnippet.requireWordBoundary)
        XCTAssertEqual(idSnippet.replacementText, "ID-{{date:yyyy-MM-dd}} {unknown_macro}")

        let searchOnly = try XCTUnwrap(parentGroup.snippets.first { $0.title == "Search Only Item" })
        XCTAssertTrue(searchOnly.triggerKeyword.isEmpty)
        XCTAssertEqual(searchOnly.invocationMode, .searchOnly)

        let ack = try XCTUnwrap(childGroup.snippets.first { $0.triggerKeyword == "ack" })
        XCTAssertEqual(
            ack.replacementText,
            "Acknowledged by \(FillInBuilder.fillPopup(name: "Role", options: ["Primary", "Secondary"], defaultValue: "Secondary"))"
        )

        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .missingTrigger })
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .caseAdaptationPreserved })
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .placeholderTranslated })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.reason == .unsupportedPlaceholder && $0.sourceToken == "{unknown_macro}"
        })
        XCTAssertTrue(plan.notes.contains(.disabledGroupPreserved(1)))
        XCTAssertTrue(plan.notes.contains(.wordBoundaryPreserved(1)))
    }

    // MARK: - Rich Text & Image Attachments Staging and Rollback

    func testRichTextAndImageAttachmentsStageMaterializeAndRollback() throws {
        let dir = try makeTempDir("attachments")
        defer { removeTempDir(dir) }

        let imageDir = dir.appendingPathComponent("images", isDirectory: true)
        let rtfdDir = dir.appendingPathComponent("rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rtfdDir, withIntermediateDirectories: true)

        let imageStore = ImageAttachmentStore(directory: imageDir)
        let richTextStore = RichTextDocumentStore(directory: rtfdDir)

        let attributed = NSAttributedString(
            string: "Bold Heading",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
        )
        let rtfdData = try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
        let pngData = makeTinyPNGData()

        let plist: [String: Any] = [
            "name": "Media",
            "items": [
                [
                    "abbreviation": ";rich",
                    "label": "Rich Doc",
                    "type": "richText",
                    "plainText": "Bold Heading",
                    "rtfdData": rtfdData
                ],
                [
                    "abbreviation": ";logo",
                    "label": "Tiny Logo",
                    "type": "picture",
                    "imageData": pngData
                ]
            ]
        ]

        let sourceURL = dir.appendingPathComponent("Media.atext")
        try writePlist(plist, to: sourceURL)

        let plan = try SnippetImporter.prepareImport(
            from: sourceURL,
            imageStore: imageStore,
            richTextStore: richTextStore
        )

        // Nothing should be written to disk before materialization.
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: imageDir.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: rtfdDir.path).isEmpty)

        let group = try XCTUnwrap(plan.groups.first)
        let richSnippet = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == ";rich" })
        XCTAssertEqual(richSnippet.contentFormat, .rtfd)
        XCTAssertFalse(richSnippet.isPlainText)
        XCTAssertNotNil(richSnippet.rtfdPath)

        let imageSnippet = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == ";logo" })
        XCTAssertNotNil(imageSnippet.imagePath)

        let materialized = try plan.materializeAttachments()
        XCTAssertEqual(materialized.writtenRTFDPaths.count, 1)
        XCTAssertEqual(materialized.writtenPaths.count, 1)
        let writtenRTFD = try XCTUnwrap(materialized.writtenRTFDPaths.first)
        let writtenImage = try XCTUnwrap(materialized.writtenPaths.first)
        XCTAssertTrue(richTextStore.packageExists(path: writtenRTFD))
        XCTAssertTrue(FileManager.default.fileExists(atPath: imageStore.url(forImagePath: writtenImage).path))

        let cleanup = materialized.rollbackAll()
        XCTAssertEqual(cleanup.removed, 2)
        XCTAssertEqual(cleanup.failed, 0)
        XCTAssertFalse(richTextStore.packageExists(path: writtenRTFD))
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageStore.url(forImagePath: writtenImage).path))
    }

    // MARK: - App Rules & Interactive Proposals

    func testAppRulesPopulateBundleIDsAndProposeUnresolvedApps() throws {
        let dir = try makeTempDir("app-rules")
        defer { removeTempDir(dir) }

        let plist: [String: Any] = [
            "name": "Chat",
            "includeApps": ["Slack", "CustomChatApp"],
            "excludeApps": ["com.apple.Terminal", "InternalSecretTool"],
            "items": [
                ["abbreviation": "hi", "expansion": "Hello team!"]
            ]
        ]

        let url = dir.appendingPathComponent("Chat.atext")
        try writePlist(plist, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.includeApps, ["com.tinyspeck.slackmacgap"])
        XCTAssertEqual(group.excludeApps, ["com.apple.Terminal"])

        // Resolved scopes are proposals too, as in the Espanso importer: the preview lists them
        // so the user can rebind or skip them.
        XCTAssertEqual(plan.appRuleProposals.count, 4)
        let resolved = plan.appRuleProposals.filter { $0.status == .resolved }
        XCTAssertEqual(resolved.map(\.disablesExpansion), [false, true])
        XCTAssertEqual(resolved.map(\.resolvedBundleIDs), [["com.tinyspeck.slackmacgap"], ["com.apple.Terminal"]])
        XCTAssertEqual(resolved.map(\.applyGlobalMute), [false, false])
        let unresolved = plan.appRuleProposals.filter { $0.status != .resolved }
        XCTAssertEqual(unresolved.count, 2)
        let includeProposal = try XCTUnwrap(unresolved.first { !$0.disablesExpansion })
        XCTAssertEqual(includeProposal.filterExec, "CustomChatApp")
        XCTAssertEqual(includeProposal.status, .unresolved)
        XCTAssertEqual(includeProposal.affectedGroupNames, ["Chat"])

        let excludeProposal = try XCTUnwrap(unresolved.first { $0.disablesExpansion })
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

    // MARK: - Script Safety

    func testScriptsAndAppleScriptsRequireApprovalWithoutExecuting() throws {
        let dir = try makeTempDir("scripts")
        defer { removeTempDir(dir) }

        let markerFile = dir.appendingPathComponent("should-not-exist.txt")
        let plist: [String: Any] = [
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

        let url = dir.appendingPathComponent("Automation.atext")
        try writePlist(plist, to: url)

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

    func testATextCountersIncludesCaseConditionalsAndInlineScriptsSurfaceApproval() throws {
        let dir = try makeTempDir("atext-macros")
        defer { removeTempDir(dir) }

        let markerFile = dir.appendingPathComponent("atext-inline-must-not-run.txt")
        let plist: [String: Any] = [
            "name": "Macros",
            "items": [
                [
                    "abbreviation": "cnt",
                    "expansion": "Ref {counter:order:+5} {include:sig}"
                ],
                [
                    "abbreviation": "fmt",
                    "expansion": "{case:lower}{clip}{/case} {if urgent}NOW{/if}"
                ],
                [
                    "abbreviation": "inlinesh",
                    "expansion": "Out: {shell:touch \(markerFile.path)} and {applescript:beep}"
                ],
                [
                    "abbreviation": "extsh",
                    "expansion": "Call {/ExternalHelper}"
                ],
                [
                    "abbreviation": "scriptitem",
                    "type": "shell",
                    "expansion": "echo {shell:nested}"
                ],
                [
                    "abbreviation": "bad",
                    "expansion": "Keep {#set v=1} {case:unknown} {if}"
                ],
                [
                    "abbreviation": "condbad",
                    "expansion": "{if vip}{key:Return}{mystery}{else}{clip}{/if}"
                ]
            ]
        ]

        let url = dir.appendingPathComponent("Macros.atext")
        try writePlist(plist, to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerFile.path))

        let group = try XCTUnwrap(plan.groups.first)
        let cnt = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "cnt" })
        XCTAssertEqual(cnt.replacementText, "Ref {{counter:order:+5}} {{snippet:sig}}")

        let fmt = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "fmt" })
        let expectedPart = try FillInBuilder.fillPart(name: "urgent", defaultFlag: "yes", content: "NOW")
        XCTAssertEqual(fmt.replacementText, "%case:lower%{{clipboard}}%caseend% \(expectedPart)")

        let inlineSh = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "inlinesh" })
        XCTAssertEqual(
            inlineSh.replacementText,
            "Out: {{script:touch \(markerFile.path)}} and {{script:applescript:beep}}"
        )

        let extSh = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "extsh" })
        XCTAssertEqual(extSh.replacementText, "Call {{script:ExternalHelper}}")

        let directResult = try ATextImporter.importFrom(url)
        XCTAssertEqual(directResult.scriptCount, 3)
        XCTAssertTrue(plan.notes.contains(.executableSnippetsRequireApproval(3)))
        let approvalDiags = plan.diagnostics.filter { $0.reason == .executableRequiresApproval }
        XCTAssertEqual(approvalDiags.count, 3)
        XCTAssertTrue(approvalDiags.allSatisfy { $0.severity == .needsReview })
        XCTAssertEqual(Set(approvalDiags.map(\.trigger)), ["inlinesh", "extsh", "scriptitem"])

        let badUnsupported = plan.diagnostics
            .filter { $0.trigger == "bad" && $0.reason == .unsupportedPlaceholder }
            .compactMap(\.sourceToken)
        XCTAssertEqual(Set(badUnsupported), ["{#set v=1}", "{case:unknown}", "{if}"])

        // Untranslated tags inside a translated conditional are still named in the review.
        let conditionalUnsupported = plan.diagnostics
            .filter { $0.trigger == "condbad" && $0.reason == .unsupportedPlaceholder }
            .compactMap(\.sourceToken)
        XCTAssertEqual(Set(conditionalUnsupported), ["{key:Return}", "{mystery}"])
    }

    // MARK: - ZIP Archives, Security, Encrypted / Malformed, Resource Limits

    func testZipArchiveImportPathTraversalAndMalformedEncryptedRejection() throws {
        let dir = try makeTempDir("zip-security")
        defer { removeTempDir(dir) }

        let groupData = try PropertyListSerialization.data(
            fromPropertyList: [
                "name": "Archived",
                "items": [["abbreviation": "ar", "expansion": "From {clip}"]]
            ],
            format: .xml,
            options: 0
        )
        let validZip = try InMemoryZipWriter.writeArchive(entries: [
            InMemoryZipWriter.Entry(name: "data/Archived.plist", data: groupData, compress: true)
        ])
        let validURL = dir.appendingPathComponent("Backup.atext")
        try validZip.write(to: validURL)

        let plan = try SnippetImporter.prepareImport(from: validURL)
        XCTAssertEqual(plan.kind, .aText)
        XCTAssertEqual(plan.snippetCount, 1)
        let archivedGroup = try XCTUnwrap(plan.groups.first { $0.name == "Archived" })
        XCTAssertEqual(archivedGroup.snippets.first?.replacementText, "From {{clipboard}}")

        // Path-escaping archive must fail with .unsafeArchiveEntry
        let maliciousZip = buildRawZipArchive(entries: [
            (name: "../escape.plist", data: groupData)
        ])
        let maliciousURL = dir.appendingPathComponent("Malicious.atext")
        try maliciousZip.write(to: maliciousURL)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: maliciousURL)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .unsafeArchiveEntry)
        }

        // Encrypted aText payload must fail with .malformedSource
        let encryptedURL = dir.appendingPathComponent("Encrypted.atext")
        try writePlist(["encrypted": true, "payload": Data([0x01, 0x02, 0x03])], to: encryptedURL)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: encryptedURL)) { error in
            guard case .malformedSource? = error as? SnippetImporter.ImportError else {
                return XCTFail("Expected malformedSource for encrypted backup, got \(error)")
            }
        }

        // Corrupt binary payload must fail with .malformedSource
        let corruptURL = dir.appendingPathComponent("Corrupt.atext")
        try Data([0x00, 0xFF, 0x10, 0x20]).write(to: corruptURL)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: corruptURL)) { error in
            guard case .malformedSource? = error as? SnippetImporter.ImportError else {
                return XCTFail("Expected malformedSource for corrupt payload, got \(error)")
            }
        }
    }

    func testResourceLimitsEnforcedAndReportSanitized() throws {
        let dir = try makeTempDir("limits")
        defer { removeTempDir(dir) }

        let oversizedBody = String(
            repeating: "a",
            count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 10
        )
        let plist: [String: Any] = [
            "name": "Mixed",
            "items": [
                ["abbreviation": "ok", "expansion": "Run {key:tab} on {date:short}"],
                ["abbreviation": "big", "expansion": oversizedBody]
            ]
        ]
        let url = dir.appendingPathComponent("Mixed.atext")
        try writePlist(plist, to: url)

        // Snippet count limit exceeded
        let tightSnippetLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 16,
            maxAggregateBytes: 1_024 * 1_024,
            maxSnippetCount: 1
        )
        XCTAssertThrowsError(try ATextImporter.importFrom(url, limits: tightSnippetLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        // Aggregate bytes limit exceeded
        let tightByteLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 16,
            maxAggregateBytes: 32,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try ATextImporter.importFrom(url, limits: tightByteLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }

        // Oversized snippet is skipped while valid snippet imports cleanly
        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.skippedOversized, 1)
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .oversizedItem })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.reason == .unsupportedPlaceholder && $0.sourceToken == "{key:tab}"
        })

        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )

        let report = SnippetImporter.formatMigrationReport(for: plan, loc: LocalizationManager())
        XCTAssertTrue(report.contains("aText"))
        XCTAssertFalse(report.contains(dir.path), "Private directory path must never leak into migration report")
    }

    // MARK: - Live SQLite3 Reader

    private func execSQLite(_ sql: String, on db: OpaquePointer) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        defer {
            if let errorMessage {
                sqlite3_free(errorMessage)
            }
        }
        if rc != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "SQLite error \(rc)"
            throw NSError(domain: "ATextImporterTests.SQLite", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: message
            ])
        }
    }

    private func createSQLiteDatabase(at url: URL, statements: [String]) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer {
            if let db {
                _ = sqlite3_close(db)
            }
        }
        guard rc == SQLITE_OK, let db else {
            throw NSError(domain: "ATextImporterTests.SQLite", code: Int(rc))
        }
        for sql in statements {
            try execSQLite(sql, on: db)
        }
    }

    func testLiveAText2CoreDataSQLiteFolderDetectsAndImportsHierarchyAndMetadata() throws {
        let fakeHome = try makeTempDir("atext2-sqlite")
        defer { removeTempDir(fakeHome) }

        let liveDir = fakeHome.appendingPathComponent(
            "Library/Application Support/com.trankynam.aText",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)

        let dbURL = liveDir.appendingPathComponent("aText.sqlite")
        try createSQLiteDatabase(at: dbURL, statements: [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR);",
            """
            CREATE TABLE ZGROUP (
                Z_PK INTEGER PRIMARY KEY,
                Z_ENT INTEGER,
                Z_OPT INTEGER,
                ZNAME TEXT,
                ZPARENT INTEGER,
                ZENABLED INTEGER,
                ZPREFIX TEXT,
                ZSUFFIX TEXT,
                ZCASEMODE TEXT,
                ZDELIMITERMODE TEXT
            );
            """,
            """
            CREATE TABLE ZSNIPPET (
                Z_PK INTEGER PRIMARY KEY,
                Z_ENT INTEGER,
                Z_OPT INTEGER,
                ZGROUP INTEGER,
                ZABBREVIATION TEXT,
                ZPHRASE TEXT,
                ZLABEL TEXT,
                ZENABLED INTEGER,
                ZISDELETED INTEGER
            );
            """,
            """
            INSERT INTO ZGROUP (Z_PK, Z_ENT, Z_OPT, ZNAME, ZPARENT, ZENABLED, ZPREFIX, ZSUFFIX, ZCASEMODE, ZDELIMITERMODE)
            VALUES
                (1, 1, 1, 'Work', NULL, 1, ';', '', 'adaptCase', 'keepDelimiter'),
                (2, 1, 1, 'Support', 1, 1, '', '', 'caseInsensitive', 'immediate'),
                (3, 1, 1, 'Archived', NULL, 0, '', '', 'caseInsensitive', 'immediate');
            """,
            """
            INSERT INTO ZSNIPPET (Z_PK, Z_ENT, Z_OPT, ZGROUP, ZABBREVIATION, ZPHRASE, ZLABEL, ZENABLED, ZISDELETED)
            VALUES
                (1, 2, 1, 1, 'sig', 'Best regards, {clip}', 'Signature', 1, 0),
                (2, 2, 1, 2, 'thanks', 'Thank you on {date:yyyy-MM-dd}', 'Thanks Reply', 1, 0),
                (3, 2, 1, 1, 'gone', 'Should be skipped', 'Deleted Row', 1, 1),
                (4, 2, 1, 3, 'old', 'Legacy text', 'Old Snippet', 1, 0);
            """
        ])

        XCTAssertEqual(SnippetImporter.detectKind(at: liveDir), .aText)
        XCTAssertEqual(SnippetImporter.detectKind(at: dbURL), .aText)

        let plan = try SnippetImporter.prepareImport(from: liveDir)
        XCTAssertEqual(plan.kind, .aText)
        XCTAssertEqual(plan.groups.count, 3)
        XCTAssertEqual(plan.snippetCount, 3)

        let workGroup = try XCTUnwrap(plan.groups.first { $0.name == "Work" })
        let supportGroup = try XCTUnwrap(plan.groups.first { $0.name == "Support" })
        let archivedGroup = try XCTUnwrap(plan.groups.first { $0.name == "Archived" })

        XCTAssertNil(workGroup.parentID)
        XCTAssertEqual(supportGroup.parentID, workGroup.id)
        XCTAssertEqual(workGroup.triggerPrefix, ";")
        XCTAssertEqual(workGroup.expansionPolicy.delimiterMode, .keepDelimiter)
        XCTAssertFalse(archivedGroup.enabled)

        let sig = try XCTUnwrap(workGroup.snippets.first { $0.triggerKeyword == "sig" })
        XCTAssertEqual(sig.title, "Signature")
        XCTAssertEqual(sig.replacementText, "Best regards, {{clipboard}}")
        XCTAssertTrue(sig.propagateCase)
        XCTAssertTrue(sig.requireWordBoundary)
        XCTAssertNil(workGroup.snippets.first { $0.triggerKeyword == "gone" })

        let thanks = try XCTUnwrap(supportGroup.snippets.first { $0.triggerKeyword == "thanks" })
        XCTAssertEqual(thanks.replacementText, "Thank you on {{date:yyyy-MM-dd}}")

        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )
    }

    func testLiveAText3SQLiteSchemaAndExtensionlessFileImportWithDiagnostics() throws {
        let dir = try makeTempDir("atext3-sqlite")
        defer { removeTempDir(dir) }

        let dbURL = dir.appendingPathComponent("library.sqlite3")
        try createSQLiteDatabase(at: dbURL, statements: [
            """
            CREATE TABLE groups (
                id INTEGER PRIMARY KEY,
                parent_id INTEGER,
                name TEXT,
                is_enabled INTEGER,
                prefix TEXT
            );
            """,
            """
            CREATE TABLE snippets (
                id INTEGER PRIMARY KEY,
                group_id INTEGER,
                abbreviation TEXT,
                expansion TEXT,
                label TEXT,
                rtf_data BLOB,
                is_encrypted INTEGER,
                custom_cloud_tag TEXT
            );
            """,
            """
            INSERT INTO groups (id, parent_id, name, is_enabled, prefix)
            VALUES (10, NULL, 'General', 1, '!');
            """,
            """
            INSERT INTO snippets (id, group_id, abbreviation, expansion, label, rtf_data, is_encrypted, custom_cloud_tag)
            VALUES
                (1, 10, 'hi', 'Hello {field:Name=Team}', 'Greeting', NULL, 0, 'tag-1'),
                (2, 10, 'secret', 'top-secret-password', 'Encrypted Row', NULL, 1, NULL),
                (3, 10, 'badrtf', 'Fallback plain text', 'Corrupt Rich Text', X'DEADBEEF', 0, NULL);
            """
        ])

        XCTAssertEqual(SnippetImporter.detectKind(at: dir), .aText)
        XCTAssertEqual(SnippetImporter.detectKind(at: dbURL), .aText)

        let plan = try SnippetImporter.prepareImport(from: dir)
        XCTAssertEqual(plan.kind, .aText)
        XCTAssertEqual(plan.snippetCount, 2)

        let general = try XCTUnwrap(plan.groups.first { $0.name == "General" })
        XCTAssertEqual(general.triggerPrefix, "!")
        let greeting = try XCTUnwrap(general.snippets.first { $0.triggerKeyword == "hi" })
        XCTAssertEqual(greeting.replacementText, "Hello \(FillInBuilder.fillText(name: "Name", defaultValue: "Team"))")

        // Encrypted row must be skipped with diagnostic and never imported.
        XCTAssertNil(general.snippets.first { $0.triggerKeyword == "secret" })
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .secretSnippetSkipped && $0.severity == .skipped })

        // Corrupt rich-text blob with plain text fallback must downgrade with diagnostic.
        let downgraded = try XCTUnwrap(general.snippets.first { $0.triggerKeyword == "badrtf" })
        XCTAssertEqual(downgraded.replacementText, "Fallback plain text")
        XCTAssertTrue(plan.diagnostics.contains { $0.reason == .richTextDowngraded })

        // Unrecognized non-housekeeping column emits structured diagnostic.
        XCTAssertTrue(plan.diagnostics.contains { $0.title == "custom_cloud_tag" && $0.reason == .unsupportedMatch })

        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )

        // Extensionless SQLite file with SQLite 3 magic header is also recognized and imported.
        let extensionlessDir = try makeTempDir("atext3-extensionless")
        defer { removeTempDir(extensionlessDir) }
        let extensionlessURL = extensionlessDir.appendingPathComponent("aTextData")
        try FileManager.default.copyItem(at: dbURL, to: extensionlessURL)

        XCTAssertEqual(SnippetImporter.detectKind(at: extensionlessURL), .aText)
        XCTAssertEqual(SnippetImporter.detectKind(at: extensionlessDir), .aText)
        let extPlan = try SnippetImporter.prepareImport(from: extensionlessURL)
        XCTAssertEqual(extPlan.snippetCount, 2)
    }

    func testWALModeSQLiteSnapshotReadsActiveWriterAndCleansUpTempDir() throws {
        let dir = try makeTempDir("atext-wal")
        defer { removeTempDir(dir) }

        let liveDir = dir.appendingPathComponent("com.trankynam.aText", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        let dbURL = liveDir.appendingPathComponent("aText.db")

        var writerDB: OpaquePointer?
        XCTAssertEqual(
            sqlite3_open_v2(dbURL.path, &writerDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil),
            SQLITE_OK
        )
        defer {
            if let writerDB {
                _ = sqlite3_close(writerDB)
            }
        }
        let db = try XCTUnwrap(writerDB)

        try execSQLite("PRAGMA journal_mode=WAL;", on: db)
        try execSQLite("PRAGMA wal_autocheckpoint=0;", on: db)
        try execSQLite("CREATE TABLE groups (id INTEGER PRIMARY KEY, name TEXT);", on: db)
        try execSQLite("CREATE TABLE snippets (id INTEGER PRIMARY KEY, group_id INTEGER, abbreviation TEXT, expansion TEXT);", on: db)
        try execSQLite("INSERT INTO groups (id, name) VALUES (1, 'LiveWAL');", on: db)
        try execSQLite("INSERT INTO snippets (id, group_id, abbreviation, expansion) VALUES (1, 1, 'wal1', 'From WAL frame');", on: db)

        // Confirm WAL sidecar exists while writer stays open.
        XCTAssertTrue(FileManager.default.fileExists(atPath: dbURL.path + "-wal"))

        let tempDir = FileManager.default.temporaryDirectory
        let snapshotsBefore = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path))?
                .filter { $0.hasPrefix("devtype-atext-sqlite-") } ?? []
        )

        // Import while writer connection holds the WAL database open.
        let plan = try SnippetImporter.prepareImport(from: liveDir)
        XCTAssertEqual(plan.kind, .aText)
        XCTAssertEqual(plan.snippetCount, 1)
        let group = try XCTUnwrap(plan.groups.first { $0.name == "LiveWAL" })
        XCTAssertEqual(group.snippets.first?.triggerKeyword, "wal1")
        XCTAssertEqual(group.snippets.first?.replacementText, "From WAL frame")

        // All temporary snapshot directories created during import must be deleted.
        let snapshotsAfter = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path))?
                .filter { $0.hasPrefix("devtype-atext-sqlite-") } ?? []
        )
        XCTAssertEqual(snapshotsAfter.subtracting(snapshotsBefore), [])
    }

    func testUnknownAndEncryptedSQLiteStoresEmitActionableRemediationError() throws {
        let baseDir = try makeTempDir("atext-unsupported-sqlite")
        defer { removeTempDir(baseDir) }

        // 1. Live aText folder with empty SQLite database (no tables)
        let emptyLiveDir = baseDir.appendingPathComponent("empty/com.trankynam.aText", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyLiveDir, withIntermediateDirectories: true)
        let emptyDB = emptyLiveDir.appendingPathComponent("aText.sqlite")
        try createSQLiteDatabase(at: emptyDB, statements: [])

        XCTAssertEqual(SnippetImporter.detectKind(at: emptyLiveDir), .aText)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: emptyLiveDir)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .unsupportedATextSQLiteStore)
            let description = error.localizedDescription
            XCTAssertTrue(description.contains(".atext"))
            XCTAssertFalse(description.contains(emptyLiveDir.path))
        }

        // 2. Live aText folder with unrecognized SQLite schema
        let unknownLiveDir = baseDir.appendingPathComponent("unknown/com.trankynam.aText", isDirectory: true)
        try FileManager.default.createDirectory(at: unknownLiveDir, withIntermediateDirectories: true)
        let unknownDB = unknownLiveDir.appendingPathComponent("aText.db")
        try createSQLiteDatabase(at: unknownDB, statements: [
            "CREATE TABLE encrypted_blobs (id INTEGER PRIMARY KEY, ciphertext BLOB);",
            "INSERT INTO encrypted_blobs (id, ciphertext) VALUES (1, X'01020304');"
        ])

        XCTAssertEqual(SnippetImporter.detectKind(at: unknownLiveDir), .aText)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: unknownLiveDir)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .unsupportedATextSQLiteStore)
        }

        // 3. Live aText folder with encrypted/non-SQLite-header .db file
        let encryptedLiveDir = baseDir.appendingPathComponent("encrypted/com.trankynam.aText", isDirectory: true)
        try FileManager.default.createDirectory(at: encryptedLiveDir, withIntermediateDirectories: true)
        let encryptedDB = encryptedLiveDir.appendingPathComponent("aText.db")
        try Data(repeating: 0xA5, count: 64).write(to: encryptedDB)

        XCTAssertEqual(SnippetImporter.detectKind(at: encryptedLiveDir), .aText)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: encryptedLiveDir)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .unsupportedATextSQLiteStore)
        }

        // 4. Unrelated SQLite file outside known aText folder layout must NOT be claimed as aText
        let unrelatedDir = baseDir.appendingPathComponent("unrelated", isDirectory: true)
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
        let unrelatedDB = unrelatedDir.appendingPathComponent("app.sqlite")
        try createSQLiteDatabase(at: unrelatedDB, statements: [
            "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT);"
        ])
        XCTAssertNil(SnippetImporter.detectKind(at: unrelatedDB))
        XCTAssertNil(SnippetImporter.detectKind(at: unrelatedDir))
    }

    func testSQLiteResourceLimitsEnforcedForOversizedDatabaseAndRows() throws {
        let dir = try makeTempDir("atext-sqlite-limits")
        defer { removeTempDir(dir) }

        let dbURL = dir.appendingPathComponent("large.sqlite3")
        let bigPayload = String(repeating: "x", count: 40_000)
        try createSQLiteDatabase(at: dbURL, statements: [
            "CREATE TABLE groups (id INTEGER PRIMARY KEY, name TEXT);",
            "CREATE TABLE snippets (id INTEGER PRIMARY KEY, group_id INTEGER, abbreviation TEXT, expansion TEXT);",
            "INSERT INTO groups (id, name) VALUES (1, 'Big');",
            "INSERT INTO snippets (id, group_id, abbreviation, expansion) VALUES (1, 1, 's1', '\(bigPayload)');",
            "INSERT INTO snippets (id, group_id, abbreviation, expansion) VALUES (2, 1, 's2', 'small');"
        ])

        // 1. Tight aggregate byte budget smaller than DB file size fails before snapshot copy.
        let tinyByteLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 32,
            maxAggregateBytes: 1_024,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try ATextImporter.importFrom(dbURL, limits: tinyByteLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }

        // 2. Budget large enough for the DB file size on disk, but too small for row text bytes,
        // must trigger sqlite3_column_bytes budget check before allocating the oversized row string.
        let dbSize = try XCTUnwrap(dbURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let rowTightLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 32,
            maxAggregateBytes: dbSize + 4_096,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try ATextImporter.importFrom(dbURL, limits: rowTightLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }

        // 3. Tight snippet count limit triggers .snippetCount.
        let tightSnippetLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 32,
            maxAggregateBytes: 1_024 * 1_024,
            maxSnippetCount: 1
        )
        XCTAssertThrowsError(try ATextImporter.importFrom(dbURL, limits: tightSnippetLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }
    }
}
