import AppKit
import XCTest
@testable import ExpanderEngine

final class RTFDBulkReplacerTests: XCTestCase {
    private func makePNGData(width: Int = 8, height: Int = 8, color: NSColor = .systemBlue) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "RTFDBulkReplacerTests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            color.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeImageAttachment(pngData: Data, filename: String = "logo.png") -> NSTextAttachment {
        let wrapper = FileWrapper(regularFileWithContents: pngData)
        wrapper.preferredFilename = filename
        return NSTextAttachment(fileWrapper: wrapper)
    }

    private func countAttachments(in attributed: NSAttributedString) -> Int {
        var count = 0
        let range = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.attachment, in: range, options: []) { value, _, _ in
            if value is NSTextAttachment { count += 1 }
        }
        return count
    }

    func testSingleRunReplacementPreservesFontColorUnderlineAndLinkAttributes() throws {
        let boldFont = NSFont.boldSystemFont(ofSize: 15)
        let linkURL = try XCTUnwrap(URL(string: "https://oldcorp.com/contact"))
        let doc = NSAttributedString(
            string: "Visit oldcorp.com today",
            attributes: [
                .font: boldFont,
                .foregroundColor: NSColor.systemRed,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .link: linkURL
            ]
        )

        let query = RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.io")
        let result = try RTFDBulkReplacer.replace(in: doc, query: query)

        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.matchCount, 1)
        XCTAssertEqual(result.attributedString.string, "Visit newcorp.io today")
        XCTAssertEqual(result.plainTextFallback, "Visit newcorp.io today")

        let replacedIndex = ("Visit " as NSString).length
        let attrs = result.attributedString.attributes(at: replacedIndex, effectiveRange: nil)
        XCTAssertEqual(attrs[.font] as? NSFont, boldFont)
        XCTAssertEqual(attrs[.foregroundColor] as? NSColor, NSColor.systemRed)
        XCTAssertEqual(attrs[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(attrs[.link] as? URL, linkURL)
    }

    func testMultiRunReplacementInheritsMatchedRunAttributesAndPreservesNeighbors() throws {
        let boldFont = NSFont.boldSystemFont(ofSize: 14)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
        let doc = NSMutableAttributedString()
        doc.append(NSAttributedString(
            string: "old",
            attributes: [.font: boldFont, .foregroundColor: NSColor.systemBlue]
        ))
        doc.append(NSAttributedString(
            string: "corp.com",
            attributes: [.font: italicFont, .foregroundColor: NSColor.systemGreen]
        ))
        doc.append(NSAttributedString(
            string: " support",
            attributes: [.font: italicFont, .foregroundColor: NSColor.systemPurple]
        ))

        let query = RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.com")
        let result = try RTFDBulkReplacer.replace(in: doc, query: query)

        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.matchCount, 1)
        XCTAssertEqual(result.attributedString.string, "newcorp.com support")

        // Replacement inherits the attributes at the start of the matched run ("old").
        let startAttrs = result.attributedString.attributes(at: 0, effectiveRange: nil)
        XCTAssertEqual(startAttrs[.font] as? NSFont, boldFont)
        XCTAssertEqual(startAttrs[.foregroundColor] as? NSColor, NSColor.systemBlue)

        // Trailing untouched run preserves its own attributes.
        let tailIndex = ("newcorp.com " as NSString).length
        let tailAttrs = result.attributedString.attributes(at: tailIndex, effectiveRange: nil)
        XCTAssertEqual(tailAttrs[.font] as? NSFont, italicFont)
        XCTAssertEqual(tailAttrs[.foregroundColor] as? NSColor, NSColor.systemPurple)
    }

    func testRegexReplacementSupportsCaptureGroupsAndCaseSensitivity() throws {
        let font = NSFont.systemFont(ofSize: 13)
        let doc = NSAttributedString(
            string: "Contact alice@oldcorp.com or BOB@OLDCORP.COM",
            attributes: [.font: font]
        )

        let caseInsensitive = RTFDBulkReplacer.Query(
            find: #"([a-zA-Z]+)@oldcorp\.com"#,
            replace: "$1@newcorp.com",
            caseSensitive: false,
            useRegex: true
        )
        let insensitiveResult = try RTFDBulkReplacer.replace(in: doc, query: caseInsensitive)
        XCTAssertTrue(insensitiveResult.changed)
        XCTAssertEqual(insensitiveResult.matchCount, 2)
        XCTAssertEqual(
            insensitiveResult.attributedString.string,
            "Contact alice@newcorp.com or BOB@newcorp.com"
        )

        let caseSensitive = RTFDBulkReplacer.Query(
            find: #"([a-zA-Z]+)@oldcorp\.com"#,
            replace: "$1@newcorp.com",
            caseSensitive: true,
            useRegex: true
        )
        let sensitiveResult = try RTFDBulkReplacer.replace(in: doc, query: caseSensitive)
        XCTAssertTrue(sensitiveResult.changed)
        XCTAssertEqual(sensitiveResult.matchCount, 1)
        XCTAssertEqual(
            sensitiveResult.attributedString.string,
            "Contact alice@newcorp.com or BOB@OLDCORP.COM"
        )
    }

    func testInvalidRegexThrowsInvalidRegexError() {
        let doc = NSAttributedString(string: "Hello world")
        let query = RTFDBulkReplacer.Query(find: "[unclosed", replace: "x", useRegex: true)

        XCTAssertThrowsError(try RTFDBulkReplacer.replace(in: doc, query: query)) { error in
            guard case RTFDBulkReplacer.ReplaceError.invalidRegex = error else {
                XCTFail("Expected invalidRegex error, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try RTFDBulkReplacer.replace(in: "Hello world", query: query)) { error in
            guard case RTFDBulkReplacer.ReplaceError.invalidRegex = error else {
                XCTFail("Expected invalidRegex error, got \(error)")
                return
            }
        }
    }

    func testInlineAttachmentPreservedAcrossLiteralAndRegexReplacements() throws {
        let pngData = try makePNGData()
        let boldFont = NSFont.boldSystemFont(ofSize: 14)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .italicFontMask)

        let doc = NSMutableAttributedString()
        doc.append(NSAttributedString(
            string: "oldcorp.com ",
            attributes: [.font: boldFont, .foregroundColor: NSColor.systemRed]
        ))
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: pngData, filename: "logo.png")))
        doc.append(NSAttributedString(
            string: " team@oldcorp.com",
            attributes: [.font: italicFont, .foregroundColor: NSColor.systemBlue]
        ))

        // Literal replacement updates both sides and keeps the attachment intact.
        let literalQuery = RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.com")
        let literalResult = try RTFDBulkReplacer.replace(in: doc, query: literalQuery)

        XCTAssertTrue(literalResult.changed)
        XCTAssertEqual(literalResult.matchCount, 2)
        XCTAssertEqual(countAttachments(in: literalResult.attributedString), 1)
        XCTAssertEqual(
            literalResult.plainTextFallback,
            RTFDRichTextCompiler.plainTextFallback(from: literalResult.attributedString)
        )
        XCTAssertEqual(literalResult.plainTextFallback, "newcorp.com  team@newcorp.com")

        // Verify surrounding styles remain intact after replacement.
        let beforeAttrs = literalResult.attributedString.attributes(at: 0, effectiveRange: nil)
        XCTAssertEqual(beforeAttrs[.font] as? NSFont, boldFont)
        XCTAssertEqual(beforeAttrs[.foregroundColor] as? NSColor, NSColor.systemRed)

        let afterStart = ("newcorp.com " as NSString).length + 1 // skip attachment U+FFFC
        let afterAttrs = literalResult.attributedString.attributes(at: afterStart, effectiveRange: nil)
        XCTAssertEqual(afterAttrs[.font] as? NSFont, italicFont)
        XCTAssertEqual(afterAttrs[.foregroundColor] as? NSColor, NSColor.systemBlue)

        // Greedy regex must never span across or delete the NSTextAttachment boundary.
        let greedyRegex = RTFDBulkReplacer.Query(find: "oldcorp\\.com.*team", replace: "WIPED", useRegex: true)
        let greedyResult = try RTFDBulkReplacer.replace(in: doc, query: greedyRegex)
        XCTAssertFalse(greedyResult.changed)
        XCTAssertEqual(greedyResult.matchCount, 0)
        XCTAssertEqual(countAttachments(in: greedyResult.attributedString), 1)

        // Wildcard regex `.*` replaces each text segment separately while preserving the attachment.
        let wildcardRegex = RTFDBulkReplacer.Query(find: ".+", replace: "SEG", useRegex: true)
        let wildcardResult = try RTFDBulkReplacer.replace(in: doc, query: wildcardRegex)
        XCTAssertTrue(wildcardResult.changed)
        XCTAssertEqual(wildcardResult.matchCount, 2)
        XCTAssertEqual(countAttachments(in: wildcardResult.attributedString), 1)
        XCTAssertEqual(wildcardResult.plainTextFallback, "SEGSEG")
    }

    func testNoOpReplacementReportsUnchanged() throws {
        let doc = NSAttributedString(string: "Keep oldcorp.com as is")
        let query = RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "oldcorp.com")
        let result = try RTFDBulkReplacer.replace(in: doc, query: query)
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.matchCount, 1)
        XCTAssertNil(result.firstChangeBeforeRange)
        XCTAssertNil(result.firstChangeAfterRange)

        let plainResult = try RTFDBulkReplacer.replace(in: "Keep oldcorp.com as is", query: query)
        XCTAssertFalse(plainResult.changed)
        XCTAssertEqual(plainResult.matchCount, 1)
        XCTAssertNil(plainResult.firstChangeBeforeRange)
        XCTAssertNil(plainResult.firstChangeAfterRange)
    }

    func testPlainTextResultExposesFirstChangedMatchRangesIncludingDeletions() throws {
        // First match is a no-op ("newcorp"), second match changes ("NEWCORP" -> "newcorp").
        let text = "Prefix newcorp then later NEWCORP suffix"
        let caseInsensitiveQuery = RTFDBulkReplacer.Query(
            find: "newcorp",
            replace: "newcorp",
            caseSensitive: false
        )
        let result = try RTFDBulkReplacer.replace(in: text, query: caseInsensitiveQuery)

        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.matchCount, 2)
        let beforeRange = try XCTUnwrap(result.firstChangeBeforeRange)
        let afterRange = try XCTUnwrap(result.firstChangeAfterRange)
        XCTAssertEqual((text as NSString).substring(with: beforeRange), "NEWCORP")
        XCTAssertEqual((result.text as NSString).substring(with: afterRange), "newcorp")
        XCTAssertEqual(beforeRange.location, ("Prefix newcorp then later " as NSString).length)
        XCTAssertEqual(afterRange.location, beforeRange.location)

        // Deletion produces a zero-length after range at the deletion point.
        let deleteSource = "Keep this remove-me and keep that"
        let deleteQuery = RTFDBulkReplacer.Query(find: "remove-me ", replace: "")
        let deleteResult = try RTFDBulkReplacer.replace(in: deleteSource, query: deleteQuery)
        XCTAssertTrue(deleteResult.changed)
        let deleteBefore = try XCTUnwrap(deleteResult.firstChangeBeforeRange)
        let deleteAfter = try XCTUnwrap(deleteResult.firstChangeAfterRange)
        XCTAssertEqual((deleteSource as NSString).substring(with: deleteBefore), "remove-me ")
        XCTAssertEqual(deleteAfter, NSRange(location: deleteBefore.location, length: 0))
    }

    func testAttributedResultExposesFallbackAlignedRangesWithPrecedingAttachments() throws {
        let pngData = try makePNGData()
        let doc = NSMutableAttributedString()
        doc.append(NSAttributedString(string: "Header "))
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: pngData, filename: "first.png")))
        doc.append(NSAttributedString(string: " middle "))
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: pngData, filename: "second.png")))
        doc.append(NSAttributedString(string: " visit oldcorp.com soon"))

        let beforeFallback = RTFDRichTextCompiler.plainTextFallback(from: doc)
        let query = RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.io")
        let result = try RTFDBulkReplacer.replace(in: doc, query: query)

        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.matchCount, 1)
        let beforeRange = try XCTUnwrap(result.firstChangeBeforeRange)
        let afterRange = try XCTUnwrap(result.firstChangeAfterRange)

        XCTAssertEqual((beforeFallback as NSString).substring(with: beforeRange), "oldcorp.com")
        XCTAssertEqual((result.plainTextFallback as NSString).substring(with: afterRange), "newcorp.io")
        XCTAssertEqual(beforeRange.location, afterRange.location)
    }
}
