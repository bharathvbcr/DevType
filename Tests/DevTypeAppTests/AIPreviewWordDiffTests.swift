import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Word-level preview diff. The panel's button calls this type; the controller is private.
final class AIPreviewWordDiffTests: XCTestCase {

    override func tearDown() {
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        super.tearDown()
    }

    func testInsertKeepsTheSurroundingWords() {
        let changes = AIPreviewWordDiff.changes(from: "red fox", to: "red quick fox")
        XCTAssertTrue(changes.contains(.insert("quick")))
        assertRoundTrip("red fox", "red quick fox", changes)
    }

    func testDeleteDropsOnlyTheRemovedWord() {
        let changes = AIPreviewWordDiff.changes(from: "red quick fox", to: "red fox")
        XCTAssertTrue(changes.contains(.delete("quick")))
        assertRoundTrip("red quick fox", "red fox", changes)
    }

    func testReplacePairsTheRemovedWordWithTheInsertedWord() {
        let changes = AIPreviewWordDiff.changes(from: "red fox", to: "blue fox")
        XCTAssertTrue(changes.contains(.replace(old: "red", new: "blue")))
        assertRoundTrip("red fox", "blue fox", changes)
    }

    func testAstralGraphemesStayInsideOneToken() {
        let ideograph = "\u{2000B}"
        let flag = "\u{1F1FA}\u{1F1F8}"
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        XCTAssertEqual(ideograph.count, 1)
        XCTAssertGreaterThan(ideograph.utf16.count, 1)
        XCTAssertEqual(flag.count, 1)
        XCTAssertGreaterThan(flag.utf16.count, 1)
        XCTAssertEqual(family.count, 1)
        XCTAssertGreaterThan(family.utf16.count, 1)

        XCTAssertEqual(AIPreviewWordDiff.tokens(in: "x\(flag)y"), ["x\(flag)y"])
        XCTAssertEqual(AIPreviewWordDiff.tokens(in: "x\(flag)y").first?.count, 3)
        XCTAssertEqual(AIPreviewWordDiff.tokens(in: ideograph), [ideograph])

        let original = "see \(ideograph) and \(flag) \(family) now"
        let updated = "saw \(ideograph) and \(flag) \(family) then"
        let changes = AIPreviewWordDiff.changes(from: original, to: updated)
        assertRoundTrip(original, updated, changes)
        for mark in [ideograph, flag, family] {
            let holders = changes.filter { change in
                if case .equal(let text) = change { return text.contains(mark) }
                return false
            }
            XCTAssertEqual(holders.count, 1, mark)
        }
    }

    func testANewlineIsItsOwnWhitespaceToken() {
        XCTAssertEqual(AIPreviewWordDiff.tokens(in: "a\nb"), ["a", "\n", "b"])
    }

    func testRenderedDiffMarksTheEditInline() throws {
        DevTypeAccessibility.differentiateWithoutColorOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let rendered = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        XCTAssertEqual(rendered.string, "alpha beta gamma")
        XCTAssertFalse(rendered.string.contains("\u{2212}"))
        XCTAssertFalse(rendered.string.contains("\n"))

        let full = rendered.string as NSString

        let alpha = full.range(of: "alpha ")
        let alphaAttrs = rendered.attributes(at: alpha.location, effectiveRange: nil)
        XCTAssertEqual(alphaAttrs[.font] as? NSFont, DevTypeTheme.font(13))
        XCTAssertEqual(alphaAttrs[.foregroundColor] as? NSColor, DevTypeTheme.textPrimary)
        XCTAssertNil(alphaAttrs[.strikethroughStyle])
        XCTAssertNil(alphaAttrs[.underlineStyle])

        let beta = full.range(of: "beta")
        var struck = false
        rendered.enumerateAttribute(.strikethroughStyle, in: beta) { value, _, _ in
            if let style = value as? Int, style == NSUnderlineStyle.single.rawValue {
                struck = true
            }
        }
        XCTAssertTrue(struck)
        let betaAttrs = rendered.attributes(at: beta.location, effectiveRange: nil)
        XCTAssertEqual(betaAttrs[.font] as? NSFont, DevTypeTheme.font(13))
        XCTAssertEqual(betaAttrs[.foregroundColor] as? NSColor, NSColor.systemRed)

        let separatorRange = NSRange(location: beta.upperBound, length: 1)
        XCTAssertEqual(full.substring(with: separatorRange), " ")
        let separatorAttrs = rendered.attributes(at: separatorRange.location, effectiveRange: nil)
        XCTAssertEqual(separatorAttrs[.font] as? NSFont, DevTypeTheme.font(13))
        XCTAssertEqual(separatorAttrs[.foregroundColor] as? NSColor, DevTypeTheme.textPrimary)
        XCTAssertNil(separatorAttrs[.strikethroughStyle])
        XCTAssertNil(separatorAttrs[.underlineStyle])

        let gamma = full.range(of: "gamma")
        var underlined = false
        rendered.enumerateAttribute(.underlineStyle, in: gamma) { value, _, _ in
            if let style = value as? Int, style == NSUnderlineStyle.single.rawValue {
                underlined = true
            }
        }
        XCTAssertTrue(underlined)
        let gammaAttrs = rendered.attributes(at: gamma.location, effectiveRange: nil)
        XCTAssertEqual(gammaAttrs[.font] as? NSFont, DevTypeTheme.font(13))
        XCTAssertEqual(gammaAttrs[.foregroundColor] as? NSColor, DevTypeTheme.statusGreen)
    }

    func testUnchangedDiffTextResolvesToTextPrimaryInLightAndDarkMode() throws {
        DevTypeAccessibility.differentiateWithoutColorOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let rendered = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        let fg = try XCTUnwrap(rendered.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)

        let lightFG = try resolvedRGBA(fg, appearance: .aqua)
        let darkFG = try resolvedRGBA(fg, appearance: .darkAqua)
        let expectedLight = try resolvedRGBA(DevTypeTheme.textPrimary, appearance: .aqua)
        let expectedDark = try resolvedRGBA(DevTypeTheme.textPrimary, appearance: .darkAqua)

        XCTAssertEqual(lightFG, expectedLight)
        XCTAssertEqual(darkFG, expectedDark)
        XCTAssertNotEqual(lightFG, darkFG)
    }

    func testIncreaseContrastRaisesHighlightBackgroundAlpha() throws {
        DevTypeAccessibility.differentiateWithoutColorOverride = false

        DevTypeAccessibility.increaseContrastOverride = false
        let normal = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        let normalFull = normal.string as NSString
        let normalDeletedBG = try XCTUnwrap(
            normal.attribute(.backgroundColor, at: normalFull.range(of: "beta").location, effectiveRange: nil) as? NSColor
        )
        let normalInsertedBG = try XCTUnwrap(
            normal.attribute(.backgroundColor, at: normalFull.range(of: "gamma").location, effectiveRange: nil) as? NSColor
        )

        DevTypeAccessibility.increaseContrastOverride = true
        let highContrast = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        let highFull = highContrast.string as NSString
        let highDeletedBG = try XCTUnwrap(
            highContrast.attribute(.backgroundColor, at: highFull.range(of: "beta").location, effectiveRange: nil) as? NSColor
        )
        let highInsertedBG = try XCTUnwrap(
            highContrast.attribute(.backgroundColor, at: highFull.range(of: "gamma").location, effectiveRange: nil) as? NSColor
        )

        for appearance in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
            XCTAssertGreaterThan(
                try resolvedAlpha(highDeletedBG, appearance: appearance),
                try resolvedAlpha(normalDeletedBG, appearance: appearance)
            )
            XCTAssertGreaterThan(
                try resolvedAlpha(highInsertedBG, appearance: appearance),
                try resolvedAlpha(normalInsertedBG, appearance: appearance)
            )
        }
    }

    func testDifferentiateWithoutColorAddsExplicitTextMarkers() {
        DevTypeAccessibility.increaseContrastOverride = false
        DevTypeAccessibility.differentiateWithoutColorOverride = true

        let replaced = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        XCTAssertEqual(replaced.string, "alpha [-beta] [+gamma]")

        let deleted = AIPreviewWordDiff.attributed(from: "red quick fox", to: "red fox")
        XCTAssertTrue(deleted.string.contains("[-quick]"), deleted.string)

        let inserted = AIPreviewWordDiff.attributed(from: "red fox", to: "red quick fox")
        XCTAssertTrue(inserted.string.contains("[+quick]"), inserted.string)
    }

    func testEveryKindIsOfferedTheDiffWhenTheTextChanges() {
        let rewrite = AITransformKind.allCases.filter(\.isRewriteStyle)
        XCTAssertFalse(rewrite.isEmpty)
        for kind in AITransformKind.allCases {
            XCTAssertTrue(
                AIPreviewWordDiff.offersDiff(kind: kind, input: "alpha beta", result: "alpha gamma"),
                kind.rawValue
            )
            XCTAssertFalse(AIPreviewWordDiff.offersDiff(kind: kind, input: "same", result: "same"))
            XCTAssertFalse(AIPreviewWordDiff.offersDiff(kind: kind, input: "alpha", result: ""))
        }
        for kind in rewrite {
            XCTAssertTrue(
                AIPreviewWordDiff.offersDiff(kind: kind, input: "one two", result: "one three"),
                "rewrite-style \(kind.rawValue)"
            )
        }
        XCTAssertTrue(AIPreviewWordDiff.offersDiff(kind: .proofread, input: "teh", result: "the"))
        XCTAssertTrue(AIPreviewWordDiff.offersDiff(kind: .toTable, input: "a, b", result: "| a | b |"))
    }

    private func assertRoundTrip(
        _ original: String,
        _ updated: String,
        _ changes: [AIPreviewWordDiff.Change],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(AIPreviewWordDiff.originalText(of: changes), original, file: file, line: line)
        XCTAssertEqual(AIPreviewWordDiff.updatedText(of: changes), updated, file: file, line: line)
    }

    private func resolvedRGBA(_ color: NSColor, appearance name: NSAppearance.Name) throws -> [Int] {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var result: [Int]?
        var failure: Error?
        appearance.performAsCurrentDrawingAppearance {
            do {
                let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
                result = [
                    Int((srgb.redComponent * 1000).rounded()),
                    Int((srgb.greenComponent * 1000).rounded()),
                    Int((srgb.blueComponent * 1000).rounded()),
                    Int((srgb.alphaComponent * 1000).rounded())
                ]
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return try XCTUnwrap(result)
    }

    private func resolvedAlpha(_ color: NSColor, appearance name: NSAppearance.Name) throws -> CGFloat {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var alpha: CGFloat?
        var failure: Error?
        appearance.performAsCurrentDrawingAppearance {
            do {
                let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
                alpha = srgb.alphaComponent
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return try XCTUnwrap(alpha)
    }
}
