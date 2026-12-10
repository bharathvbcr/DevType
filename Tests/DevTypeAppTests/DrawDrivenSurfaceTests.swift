import AppKit
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

/// Guards against regressions where dynamic `DevTypeTheme` colors are frozen by
/// caching `.cgColor` on `CALayer` properties, or where hardcoded translucent
/// black/white overlays break Light Mode contrast.
final class DrawDrivenSurfaceTests: XCTestCase {

    // MARK: - Source-contract guards

    /// Standard UI views in `Sources/DevTypeAppCore/` must paint fills and borders
    /// via `NSColor` in `draw(_:)` (or `SurfaceView` / `BorderedImageView` /
    /// `TintedSurfaceButton`) instead of caching `.cgColor` on `CALayer`.
    /// Only animated/vector layers (`VoiceHUDPanel` and the blinking caret in
    /// `SnippetEditorSheet+ExpansionStageView`) are allowlisted.
    func testNoLayerColorCachingOutsideAnimatedLayers() throws {
        let appCoreRoot = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore")
        guard let enumerator = FileManager.default.enumerator(
            at: appCoreRoot,
            includingPropertiesForKeys: nil
        ) else {
            return XCTFail("Could not enumerate \(appCoreRoot.path)")
        }

        var violations: [String] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let relative = fileURL.path.replacingOccurrences(of: SourceTree.root.path + "/", with: "")
            // VoiceHUDPanel uses CAShapeLayer / CADisplayLink and explicitly refreshes
            // layer colors in viewDidChangeEffectiveAppearance().
            if relative == "Sources/DevTypeAppCore/VoiceHUDPanel.swift" {
                continue
            }

            let content = try String(contentsOf: fileURL, encoding: .utf8)
            var inBlockComment = false
            for (index, rawLine) in content.components(separatedBy: .newlines).enumerated() {
                let code = stripComments(from: rawLine, inBlockComment: &inBlockComment)
                if code.isEmpty { continue }

                // Allow the animated blinking caret layer in ExpansionStageView, which
                // refreshes its color in viewDidChangeEffectiveAppearance().
                if relative == "Sources/DevTypeAppCore/SnippetEditorSheet+ExpansionStageView.swift",
                   code.contains("caret.layer?.backgroundColor") {
                    continue
                }

                if code.contains("layer?.backgroundColor")
                    || code.contains("layer?.borderColor")
                    || code.contains("layer.backgroundColor")
                    || code.contains("layer.borderColor")
                    || code.contains(".cgColor") {
                    violations.append("\(relative):\(index + 1): \(code.trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        XCTAssertTrue(
            violations.isEmpty,
            "Found forbidden CALayer color caching or .cgColor usage outside animated layers:\n"
                + violations.joined(separator: "\n")
        )
    }

    /// UI files outside `DevTypeTheme.swift` must use semantic `DevTypeTheme` tokens
    /// rather than hardcoded translucent `NSColor.black` / `NSColor.white` overlays.
    func testNoHardcodedBlackOrWhiteOverlaysOutsideTheme() throws {
        let appCoreRoot = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore")
        guard let enumerator = FileManager.default.enumerator(
            at: appCoreRoot,
            includingPropertiesForKeys: nil
        ) else {
            return XCTFail("Could not enumerate \(appCoreRoot.path)")
        }

        var violations: [String] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let relative = fileURL.path.replacingOccurrences(of: SourceTree.root.path + "/", with: "")
            if relative == "Sources/DevTypeAppCore/DevTypeTheme.swift" {
                continue
            }

            let content = try String(contentsOf: fileURL, encoding: .utf8)
            var inBlockComment = false
            for (index, rawLine) in content.components(separatedBy: .newlines).enumerated() {
                let code = stripComments(from: rawLine, inBlockComment: &inBlockComment)
                if code.isEmpty { continue }

                if code.contains("NSColor.black.withAlphaComponent(")
                    || code.contains("NSColor.white.withAlphaComponent(") {
                    violations.append("\(relative):\(index + 1): \(code.trimmingCharacters(in: .whitespaces))")
                }
            }
        }

        XCTAssertTrue(
            violations.isEmpty,
            "Found hardcoded NSColor.black/NSColor.white overlays outside DevTypeTheme.swift:\n"
                + violations.joined(separator: "\n")
        )
    }

    // MARK: - Dynamic token resolution

    func testDynamicThemeTokensResolveForLightDarkAndHighContrast() throws {
        let light = try XCTUnwrap(NSAppearance(named: .aqua))
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let lightHC = try XCTUnwrap(NSAppearance(named: .accessibilityHighContrastAqua))

        let lightWell = try resolveRGB(DevTypeTheme.recessedWellBackground, appearance: light)
        let darkWell = try resolveRGB(DevTypeTheme.recessedWellBackground, appearance: dark)
        XCTAssertGreaterThan(
            lightWell.redComponent, 0.85,
            "recessedWellBackground must stay light and legible in Light Mode"
        )
        XCTAssertLessThan(
            darkWell.redComponent, 0.2,
            "recessedWellBackground must stay dark in Dark Mode"
        )

        let lightRing = try resolveRGB(DevTypeTheme.swatchSelectionRing, appearance: light)
        let darkRing = try resolveRGB(DevTypeTheme.swatchSelectionRing, appearance: dark)
        XCTAssertLessThan(
            lightRing.redComponent, 0.25,
            "swatchSelectionRing must be dark charcoal in Light Mode"
        )
        XCTAssertGreaterThan(
            darkRing.redComponent, 0.85,
            "swatchSelectionRing must be bright white in Dark Mode"
        )

        let normalHairline = try resolveRGB(DevTypeTheme.hairline, appearance: light)
        let hcHairline = try resolveRGB(DevTypeTheme.hairline, appearance: lightHC)
        XCTAssertGreaterThanOrEqual(
            hcHairline.alphaComponent, normalHairline.alphaComponent,
            "hairline must strengthen under High Contrast"
        )

        let normalBorder = try resolveRGB(DevTypeTheme.subtleControlBorder, appearance: light)
        let hcBorder = try resolveRGB(DevTypeTheme.subtleControlBorder, appearance: lightHC)
        XCTAssertGreaterThanOrEqual(
            hcBorder.alphaComponent, normalBorder.alphaComponent,
            "subtleControlBorder must strengthen under High Contrast"
        )
    }

    // MARK: - Display-option coordinator

    func testDisplayOptionCoordinatorTogglesVisualEffectVisibilityLive() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = GlassContainerView()
        let card = GlassCardView()
        container.contentView.addSubview(card)
        window.contentView = container

        let effects = visualEffectDescendants(of: container)
        XCTAssertFalse(effects.isEmpty, "Expected NSVisualEffectView inside GlassCardView")

        DevTypeAccessibility.refreshDisplayOptions(in: [window], reduceTransparency: true)
        for effect in effects {
            XCTAssertTrue(effect.isHidden, "NSVisualEffectView should hide when Reduce Transparency is enabled")
        }
        XCTAssertFalse(container.contentView.isHidden)
        XCTAssertFalse(card.contentView.isHidden)

        DevTypeAccessibility.refreshDisplayOptions(in: [window], reduceTransparency: false)
        for effect in effects {
            XCTAssertFalse(effect.isHidden, "NSVisualEffectView should reappear when Reduce Transparency is disabled")
        }
        XCTAssertFalse(container.contentView.isHidden)
        XCTAssertFalse(card.contentView.isHidden)
    }

    // MARK: - Helpers

    private func resolveRGB(_ color: NSColor, appearance: NSAppearance) throws -> NSColor {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.genericRGB)
        }
        return try XCTUnwrap(resolved)
    }

    private func visualEffectDescendants(of view: NSView) -> [NSVisualEffectView] {
        var results: [NSVisualEffectView] = []
        if let effect = view as? NSVisualEffectView {
            results.append(effect)
        }
        for subview in view.subviews {
            results.append(contentsOf: visualEffectDescendants(of: subview))
        }
        return results
    }

    private func stripComments(from line: String, inBlockComment: inout Bool) -> String {
        var result = ""
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            if inBlockComment {
                if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "/" {
                    inBlockComment = false
                    i += 2
                } else {
                    i += 1
                }
            } else if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                break
            } else if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                inBlockComment = true
                i += 2
            } else {
                result.append(chars[i])
                i += 1
            }
        }
        return result
    }
}
