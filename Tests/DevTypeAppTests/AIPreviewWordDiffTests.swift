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

    func testRenderedDiffMarksTheEditInline() {
        DevTypeAccessibility.differentiateWithoutColorOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let rendered = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        XCTAssertEqual(rendered.string, "alpha beta gamma")
        XCTAssertFalse(rendered.string.contains("\u{2212}"))
        XCTAssertFalse(rendered.string.contains("\n"))

        let full = rendered.string as NSString
        let unchanged = full.range(of: "alpha ")
        let unchangedAttrs = rendered.attributes(at: unchanged.location, effectiveRange: nil)
        XCTAssertEqual((unchangedAttrs[.font] as? NSFont)?.pointSize, 13)
        XCTAssertNotNil(unchangedAttrs[.foregroundColor] as? NSColor)

        let beta = full.range(of: "beta")
        let betaAttrs = rendered.attributes(at: beta.location, effectiveRange: nil)
        XCTAssertEqual((betaAttrs[.font] as? NSFont)?.pointSize, 13)
        XCTAssertEqual(betaAttrs[.strikethroughStyle] as? Int, NSUnderlineStyle.single.rawValue)

        let gamma = full.range(of: "gamma")
        let gammaAttrs = rendered.attributes(at: gamma.location, effectiveRange: nil)
        XCTAssertEqual((gammaAttrs[.font] as? NSFont)?.pointSize, 13)
        XCTAssertNotNil(gammaAttrs[.foregroundColor] as? NSColor)
        XCTAssertEqual(gammaAttrs[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
    }

    func testUnchangedTextUsesAdaptivePrimaryColorInLightAndDarkMode() throws {
        let rendered = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        let color = try XCTUnwrap(rendered.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)

        let light = try resolvedSRGB(color, appearance: .aqua)
        let dark = try resolvedSRGB(color, appearance: .darkAqua)
        XCTAssertNotEqual(light, dark, "Unchanged diff text must adapt between Light Mode and Dark Mode")
        XCTAssertGreaterThan(dark.r, 0.85, "Dark Mode unchanged diff text must remain bright, not black")
        XCTAssertLessThan(light.r, 0.20, "Light Mode unchanged diff text must remain dark")
    }

    /// Side by Side renders each hunk as an original/transformed cell pair (#412). The
    /// segment builders those cells use must keep 13pt text and mark the change with a
    /// non-color cue: strikethrough on removed words, underline on added words.
    func testSideBySideSegmentBuildersHighlightDeletionsAndInsertionsAt13pt() throws {
        DevTypeAccessibility.differentiateWithoutColorOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let hunk = try XCTUnwrap(
            AIPreviewWordDiff.hunks(from: "alpha beta delta", to: "alpha gamma delta").first
        )

        let original = AIPreviewWordDiff.attributedOriginalSegment(for: hunk)
        XCTAssertTrue(original.string.contains("beta"))
        XCTAssertFalse(original.string.contains("gamma"))
        let originalNS = original.string as NSString
        let origContext = original.attributes(at: originalNS.range(of: "alpha").location, effectiveRange: nil)
        XCTAssertEqual((origContext[.font] as? NSFont)?.pointSize, 13)
        XCTAssertNotNil(origContext[.foregroundColor] as? NSColor)
        XCTAssertNil(origContext[.strikethroughStyle])

        let origDeleted = original.attributes(at: originalNS.range(of: "beta").location, effectiveRange: nil)
        XCTAssertEqual((origDeleted[.font] as? NSFont)?.pointSize, 13)
        XCTAssertEqual(origDeleted[.strikethroughStyle] as? Int, NSUnderlineStyle.single.rawValue)

        let transformed = AIPreviewWordDiff.attributedTransformedSegment(for: hunk)
        XCTAssertTrue(transformed.string.contains("gamma"))
        XCTAssertFalse(transformed.string.contains("beta"))
        let transformedNS = transformed.string as NSString
        let updContext = transformed.attributes(at: transformedNS.range(of: "alpha").location, effectiveRange: nil)
        XCTAssertEqual((updContext[.font] as? NSFont)?.pointSize, 13)
        XCTAssertNotNil(updContext[.foregroundColor] as? NSColor)
        XCTAssertNil(updContext[.underlineStyle])

        let updInserted = transformed.attributes(at: transformedNS.range(of: "gamma").location, effectiveRange: nil)
        XCTAssertEqual((updInserted[.font] as? NSFont)?.pointSize, 13)
        XCTAssertEqual(updInserted[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
    }

    func testDisplayPreferenceOverridesStrengthenDiffCues() throws {
        DevTypeAccessibility.differentiateWithoutColorOverride = false
        DevTypeAccessibility.increaseContrastOverride = false
        let standard = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        let standardNS = standard.string as NSString
        let standardDeleteBG = try XCTUnwrap(
            standard.attribute(.backgroundColor, at: standardNS.range(of: "beta").location, effectiveRange: nil) as? NSColor
        )
        let standardInsertBG = try XCTUnwrap(
            standard.attribute(.backgroundColor, at: standardNS.range(of: "gamma").location, effectiveRange: nil) as? NSColor
        )
        // The diff tints are dynamic catalog colors that read the contrast preference when they
        // resolve, so resolve the standard ones now, before the overrides change.
        var standardResolved: [NSAppearance.Name: (delete: CGFloat, insert: CGFloat)] = [:]
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            standardResolved[appearance] = (
                try resolvedSRGB(standardDeleteBG, appearance: appearance).a,
                try resolvedSRGB(standardInsertBG, appearance: appearance).a
            )
        }

        DevTypeAccessibility.differentiateWithoutColorOverride = true
        DevTypeAccessibility.increaseContrastOverride = true
        let accessible = AIPreviewWordDiff.attributed(from: "alpha beta", to: "alpha gamma")
        let accessibleNS = accessible.string as NSString
        let betaAttrs = accessible.attributes(at: accessibleNS.range(of: "beta").location, effectiveRange: nil)
        let gammaAttrs = accessible.attributes(at: accessibleNS.range(of: "gamma").location, effectiveRange: nil)

        XCTAssertEqual(betaAttrs[.strikethroughStyle] as? Int, NSUnderlineStyle.thick.rawValue)
        XCTAssertEqual(gammaAttrs[.underlineStyle] as? Int, NSUnderlineStyle.thick.rawValue)

        let highContrastDeleteBG = try XCTUnwrap(betaAttrs[.backgroundColor] as? NSColor)
        let highContrastInsertBG = try XCTUnwrap(gammaAttrs[.backgroundColor] as? NSColor)
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let std = try XCTUnwrap(standardResolved[appearance])
            let hcDelete = try resolvedSRGB(highContrastDeleteBG, appearance: appearance)
            XCTAssertGreaterThan(hcDelete.a, std.delete, "High-contrast delete tint must be stronger in \(appearance.rawValue)")

            let hcInsert = try resolvedSRGB(highContrastInsertBG, appearance: appearance)
            XCTAssertGreaterThan(hcInsert.a, std.insert, "High-contrast insert tint must be stronger in \(appearance.rawValue)")
        }
    }

    func testDiffColorContrastMeetsWCAGInDefaultAndHighContrastModes() throws {
        defer { MainActor.assumeIsolated { ThemeEngine.shared.resetSimulation() } }

        func linearize(_ channel: CGFloat) -> Double {
            let value = Double(channel)
            return value <= 0.03_928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }

        func relativeLuminance(_ color: SRGBColor) -> Double {
            0.2_126 * linearize(color.r) + 0.7_152 * linearize(color.g) + 0.0_722 * linearize(color.b)
        }

        func composite(_ fg: SRGBColor, over bg: SRGBColor) -> SRGBColor {
            let alpha = fg.a
            return SRGBColor(
                r: fg.r * alpha + bg.r * (1 - alpha),
                g: fg.g * alpha + bg.g * (1 - alpha),
                b: fg.b * alpha + bg.b * (1 - alpha),
                a: 1
            )
        }

        func contrastRatio(_ fg: SRGBColor, against bg: SRGBColor) -> Double {
            let l1 = relativeLuminance(fg)
            let l2 = relativeLuminance(bg)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        let modes: [(increaseContrast: Bool, appearance: NSAppearance.Name, minRatio: Double, label: String)] = [
            (false, .aqua, 4.5, "default Light"),
            (false, .darkAqua, 4.5, "default Dark"),
            (true, .aqua, 7.0, "High Contrast Light"),
            (true, .darkAqua, 7.0, "High Contrast Dark")
        ]

        for mode in modes {
            MainActor.assumeIsolated {
                ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: mode.increaseContrast))
            }
            let surfaces = [
                try resolvedSRGB(DevTypeTheme.windowBackground, appearance: mode.appearance),
                try resolvedSRGB(DevTypeTheme.cardBackgroundSolid, appearance: mode.appearance)
            ]

            for (name, attrs) in [
                ("delete", AIPreviewWordDiff.deletedAttributes()),
                ("insert", AIPreviewWordDiff.insertedAttributes())
            ] {
                let fgColor = try XCTUnwrap(attrs[.foregroundColor] as? NSColor)
                let bgColor = try XCTUnwrap(attrs[.backgroundColor] as? NSColor)
                let fg = try resolvedSRGB(fgColor, appearance: mode.appearance)
                let bg = try resolvedSRGB(bgColor, appearance: mode.appearance)

                for surface in surfaces {
                    let compositedBG = composite(bg, over: surface)
                    let ratio = contrastRatio(fg, against: compositedBG)
                    XCTAssertGreaterThanOrEqual(
                        ratio,
                        mode.minRatio,
                        "\(name) diff text in \(mode.label) must achieve at least \(mode.minRatio):1 (got \(String(format: "%.2f", ratio)):1)"
                    )
                }
            }
        }
    }

    private struct SRGBColor: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat
    }

    private func resolvedSRGB(_ color: NSColor, appearance name: NSAppearance.Name) throws -> SRGBColor {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var resolved: SRGBColor?
        var thrown: Error?
        appearance.performAsCurrentDrawingAppearance {
            do {
                let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
                resolved = SRGBColor(
                    r: srgb.redComponent,
                    g: srgb.greenComponent,
                    b: srgb.blueComponent,
                    a: srgb.alphaComponent
                )
            } catch {
                thrown = error
            }
        }
        if let thrown { throw thrown }
        return try XCTUnwrap(resolved)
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

    func testHunksGroupAdjacentEditsDeterministicallyWithContextAndCounts() {
        XCTAssertTrue(AIPreviewWordDiff.hunks(from: "unchanged text", to: "unchanged text").isEmpty)

        let original = "The quick brown fox jumps over the lazy dog"
        let updated = "The fast red fox leaps over the sleepy dog"
        let hunks = AIPreviewWordDiff.hunks(from: original, to: updated)

        XCTAssertEqual(hunks.count, 3)
        XCTAssertEqual(hunks, AIPreviewWordDiff.hunks(from: original, to: updated))

        XCTAssertEqual(hunks[0].index, 1)
        XCTAssertEqual(hunks[0].totalCount, 3)
        XCTAssertEqual(hunks[0].kind, .replacement)
        XCTAssertEqual(hunks[0].removedText, "quick brown")
        XCTAssertEqual(hunks[0].addedText, "fast red")
        XCTAssertEqual(hunks[0].changeCount, 2)
        XCTAssertEqual(hunks[0].leadingContext, "The")
        XCTAssertEqual(hunks[0].trailingContext, "fox")

        XCTAssertEqual(hunks[1].index, 2)
        XCTAssertEqual(hunks[1].totalCount, 3)
        XCTAssertEqual(hunks[1].kind, .replacement)
        XCTAssertEqual(hunks[1].removedText, "jumps")
        XCTAssertEqual(hunks[1].addedText, "leaps")
        XCTAssertEqual(hunks[1].changeCount, 1)

        XCTAssertEqual(hunks[2].index, 3)
        XCTAssertEqual(hunks[2].totalCount, 3)
        XCTAssertEqual(hunks[2].kind, .replacement)
        XCTAssertEqual(hunks[2].removedText, "lazy")
        XCTAssertEqual(hunks[2].addedText, "sleepy")
        XCTAssertEqual(hunks[2].trailingContext, "dog")
    }

    func testHunkAccessibilityDescriptionsCoverInsertionsDeletionsAndReplacementsAcrossLanguages() {
        let previousLanguage = LocalizationManager.shared.language
        defer { LocalizationManager.shared.language = previousLanguage }

        let insertion = AIPreviewWordDiff.hunks(from: "red fox", to: "red quick fox")
        let deletion = AIPreviewWordDiff.hunks(from: "red quick fox", to: "red fox")
        let replacement = AIPreviewWordDiff.hunks(from: "red fox", to: "blue fox")

        XCTAssertEqual(insertion.count, 1)
        XCTAssertEqual(insertion[0].kind, .insertion)
        XCTAssertEqual(deletion.count, 1)
        XCTAssertEqual(deletion[0].kind, .deletion)
        XCTAssertEqual(replacement.count, 1)
        XCTAssertEqual(replacement[0].kind, .replacement)

        for language in AppLanguage.allCases where language != .system {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared

            let insertDesc = insertion[0].accessibilityDescription(loc: loc)
            XCTAssertTrue(insertDesc.contains("1"))
            XCTAssertTrue(insertDesc.contains("quick"), "\(language.rawValue): \(insertDesc)")

            let deleteDesc = deletion[0].accessibilityDescription(loc: loc)
            XCTAssertTrue(deleteDesc.contains("1"))
            XCTAssertTrue(deleteDesc.contains("quick"), "\(language.rawValue): \(deleteDesc)")

            let replaceDesc = replacement[0].accessibilityDescription(loc: loc)
            XCTAssertTrue(replaceDesc.contains("1"))
            XCTAssertTrue(replaceDesc.contains("red"), "\(language.rawValue): \(replaceDesc)")
            XCTAssertTrue(replaceDesc.contains("blue"), "\(language.rawValue): \(replaceDesc)")
        }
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
}
