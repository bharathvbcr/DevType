import AppKit
import Foundation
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
}
