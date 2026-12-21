import AppKit
import Foundation
import XCTest
@testable import DevTypeAppCore

/// `DevTypeTheme.palette` carries the colorset values `catalogColor` needs for high contrast that
/// AppKit will not resolve from the compiled catalog while the system setting is off. These tests
/// keep it equal to `Resources/Colors.xcassets`, and check the catalog colours stay dynamic.
final class ThemePaletteCatalogParityTests: XCTestCase {
    private struct Components: Equatable, CustomStringConvertible {
        let r: Int, g: Int, b: Int, a: Int
        init(r: Double, g: Double, b: Double, a: Double) {
            self.r = Int((r * 1_000).rounded())
            self.g = Int((g * 1_000).rounded())
            self.b = Int((b * 1_000).rounded())
            self.a = Int((a * 1_000).rounded())
        }

        init(_ color: NSColor) throws {
            let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
            self.init(
                r: Double(srgb.redComponent),
                g: Double(srgb.greenComponent),
                b: Double(srgb.blueComponent),
                a: Double(srgb.alphaComponent)
            )
        }

        var description: String { "(\(r), \(g), \(b), \(a))" }
    }

    private var catalogURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/DevTypeAppCore/Resources/Colors.xcassets")
    }

    private func component(_ value: Any?) throws -> Double {
        let text = try XCTUnwrap(value as? String)
        if text.lowercased().hasPrefix("0x") {
            return Double(try XCTUnwrap(Int(text.dropFirst(2), radix: 16))) / 255
        }
        let number = try XCTUnwrap(Double(text))
        return number > 1 ? number / 255 : number
    }

    /// Reads every colorset into variant key ("light", "dark", "highContrastLight",
    /// "highContrastDark") -> components.
    private func catalogColorsets() throws -> [String: [String: Components]] {
        let names = try FileManager.default.contentsOfDirectory(atPath: catalogURL.path)
            .filter { $0.hasSuffix(".colorset") }
        var result: [String: [String: Components]] = [:]
        for directory in names {
            let data = try Data(contentsOf: catalogURL.appendingPathComponent(directory).appendingPathComponent("Contents.json"))
            let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let colors = try XCTUnwrap(root["colors"] as? [[String: Any]])
            var variants: [String: Components] = [:]
            for entry in colors {
                let appearances = entry["appearances"] as? [[String: String]] ?? []
                let dark = appearances.contains { $0["appearance"] == "luminosity" && $0["value"] == "dark" }
                let high = appearances.contains { $0["appearance"] == "contrast" && $0["value"] == "high" }
                let color = try XCTUnwrap(entry["color"] as? [String: Any])
                XCTAssertEqual(color["color-space"] as? String, "srgb", "\(directory) must use sRGB components")
                let parts = try XCTUnwrap(color["components"] as? [String: Any])
                let key = high ? (dark ? "highContrastDark" : "highContrastLight") : (dark ? "dark" : "light")
                variants[key] = Components(
                    r: try component(parts["red"]),
                    g: try component(parts["green"]),
                    b: try component(parts["blue"]),
                    a: try component(parts["alpha"])
                )
            }
            result[String(directory.dropLast(".colorset".count))] = variants
        }
        return result
    }

    func testPaletteMatchesEveryColorsetVariant() throws {
        let catalog = try catalogColorsets()
        XCTAssertFalse(catalog.isEmpty, "Colors.xcassets must be readable at \(catalogURL.path)")
        XCTAssertEqual(Set(catalog.keys), Set(DevTypeTheme.palette.keys))
        for (name, variants) in DevTypeTheme.palette {
            let colorset = try XCTUnwrap(catalog[name], "\(name) has no colorset")
            XCTAssertEqual(colorset["light"], try Components(variants.light), "\(name) light")
            XCTAssertEqual(colorset["dark"], try Components(variants.dark), "\(name) dark")
            XCTAssertEqual(colorset["highContrastLight"], try Components(variants.highContrastLight), "\(name) high contrast light")
            XCTAssertEqual(colorset["highContrastDark"], try Components(variants.highContrastDark), "\(name) high contrast dark")
        }
    }

    private func resolve(_ color: NSColor, under name: NSAppearance.Name) throws -> Components {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var result: Components?
        var failure: Error?
        appearance.performAsCurrentDrawingAppearance {
            do { result = try Components(color) } catch { failure = error }
        }
        if let failure { throw failure }
        return try XCTUnwrap(result)
    }

    /// Contrast from ThemeEngine's snapshot (simulated, or the override) reaches catalog colours
    /// even though AppKit will not resolve a high-contrast appearance while the system setting is
    /// off, and alpha variants derived with withAlphaComponent keep following it.
    func testCatalogColorsFollowThemeEngineContrastSnapshotAndKeepAlphaDynamic() throws {
        defer { MainActor.assumeIsolated { ThemeEngine.shared.resetSimulation() } }
        let tinted = DevTypeTheme.statusOrange.withAlphaComponent(0.14)
        let variants = try XCTUnwrap(DevTypeTheme.palette["statusOrange"])

        MainActor.assumeIsolated { ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: false)) }
        XCTAssertEqual(try resolve(DevTypeTheme.statusOrange, under: .aqua), try Components(variants.light))
        XCTAssertEqual(try resolve(DevTypeTheme.statusOrange, under: .darkAqua), try Components(variants.dark))
        XCTAssertEqual(try resolve(tinted, under: .aqua), try Components(variants.light.withAlphaComponent(0.14)))
        XCTAssertEqual(try resolve(tinted, under: .darkAqua), try Components(variants.dark.withAlphaComponent(0.14)))

        MainActor.assumeIsolated { ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: true)) }
        XCTAssertEqual(try resolve(DevTypeTheme.statusOrange, under: .aqua), try Components(variants.highContrastLight))
        XCTAssertEqual(try resolve(DevTypeTheme.statusOrange, under: .darkAqua), try Components(variants.highContrastDark))
        XCTAssertEqual(
            try resolve(tinted, under: .darkAqua),
            try Components(variants.highContrastDark.withAlphaComponent(0.14))
        )
    }
}
