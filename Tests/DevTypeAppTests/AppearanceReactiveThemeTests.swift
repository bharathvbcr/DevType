import XCTest
import AppKit
@testable import DevTypeAppCore

/// Verifies that `DevTypeTheme` semantic tokens resolve to distinct Light/Dark values,
/// appearance-reactive primitives update their `CALayer` colors live on appearance changes,
/// glass/hairline surfaces react live to Reduce Transparency and Increase Contrast, and
/// display-options observers do not retain their owning views.
final class AppearanceReactiveThemeTests: XCTestCase {

    override func tearDown() {
        DevTypeAccessibility.reduceTransparencyOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        DevTypeAccessibility.reduceMotionOverride = nil
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        DevTypeAccessibility.textScaleOverride = nil
        MainActor.assumeIsolated {
            ThemeEngine.shared.resetSimulation()
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private struct RGBA: Equatable {
        let r: Int
        let g: Int
        let b: Int
        let a: Int

        init(_ color: NSColor) throws {
            let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
            self.r = Int((srgb.redComponent * 1000).rounded())
            self.g = Int((srgb.greenComponent * 1000).rounded())
            self.b = Int((srgb.blueComponent * 1000).rounded())
            self.a = Int((srgb.alphaComponent * 1000).rounded())
        }
    }

    private func resolved(_ color: NSColor, appearance name: NSAppearance.Name) throws -> RGBA {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var captured: RGBA?
        var thrown: Error?
        appearance.performAsCurrentDrawingAppearance {
            do {
                captured = try RGBA(color)
            } catch {
                thrown = error
            }
        }
        if let thrown { throw thrown }
        return try XCTUnwrap(captured)
    }

    private func resolved(_ cgColor: CGColor?) throws -> RGBA {
        let unwrapped = try XCTUnwrap(cgColor)
        let nsColor = try XCTUnwrap(NSColor(cgColor: unwrapped))
        return try RGBA(nsColor)
    }

    private func hostInWindow(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        window.contentView = view
        return window
    }

    private func postDisplayOptionsDidChange() {
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared
        )
        // Spin until the coalesced refresh has run rather than for a fixed 20ms: one spin of the
        // run loop can be spent on a source a previous test left behind, and under load the
        // refresh then lands after the assertions (bounded, so a lost refresh still fails).
        let deadline = Date(timeIntervalSinceNow: 5)
        repeat {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        } while MainActor.assumeIsolated({ ThemeEngine.shared.isRefreshPending }) && Date() < deadline
    }

    // MARK: - Semantic tokens

    func testSemanticTokensResolveDistinctlyInLightAndDarkMode() throws {
        DevTypeAccessibility.increaseContrastOverride = false
        let tokens: [(String, NSColor)] = [
            ("windowBackground", DevTypeTheme.windowBackground),
            ("cardBackground", DevTypeTheme.cardBackground),
            ("cardBackgroundSolid", DevTypeTheme.cardBackgroundSolid),
            ("hairline", DevTypeTheme.hairline),
            ("editorWellBackground", DevTypeTheme.editorWellBackground),
            ("editorWellBackgroundStrong", DevTypeTheme.editorWellBackgroundStrong),
            ("subtleControlFill", DevTypeTheme.subtleControlFill),
            ("subtleControlFillHover", DevTypeTheme.subtleControlFillHover),
            ("subtleControlBorder", DevTypeTheme.subtleControlBorder),
            ("subtleControlBorderHover", DevTypeTheme.subtleControlBorderHover),
            ("swatchSelectionRing", DevTypeTheme.swatchSelectionRing),
            ("rowSeparator", DevTypeTheme.rowSeparator)
        ]

        for (name, color) in tokens {
            let light = try resolved(color, appearance: .aqua)
            let dark = try resolved(color, appearance: .darkAqua)
            XCTAssertNotEqual(
                light,
                dark,
                "DevTypeTheme.\(name) must resolve to distinct Light Mode and Dark Mode values"
            )
        }
    }

    // MARK: - ThemedSurfaceView

    func testThemedSurfaceViewUpdatesLayerColorsWhenEffectiveAppearanceChanges() throws {
        let surface = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 10
        )
        let window = hostInWindow(surface)

        window.appearance = NSAppearance(named: .aqua)
        let lightBG = try resolved(surface.layer?.backgroundColor)
        let lightBorder = try resolved(surface.layer?.borderColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let darkBG = try resolved(surface.layer?.backgroundColor)
        let darkBorder = try resolved(surface.layer?.borderColor)

        XCTAssertNotEqual(lightBG, darkBG, "ThemedSurfaceView background must update on appearance change")
        XCTAssertNotEqual(lightBorder, darkBorder, "ThemedSurfaceView border must update on appearance change")
        XCTAssertEqual(lightBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .aqua))
        XCTAssertEqual(darkBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .darkAqua))
    }

    // MARK: - HairlineView & Increase Contrast

    func testHairlineViewUpdatesOnAppearanceAndIncreaseContrastChanges() throws {
        DevTypeAccessibility.increaseContrastOverride = false
        let hairline = DevTypeTheme.makeHairline()
        let window = hostInWindow(hairline)

        window.appearance = NSAppearance(named: .aqua)
        let normalLight = try resolved(hairline.layer?.backgroundColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let normalDark = try resolved(hairline.layer?.backgroundColor)
        XCTAssertNotEqual(normalLight, normalDark, "HairlineView must update on Light/Dark switch")

        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()
        let highContrastDark = try resolved(hairline.layer?.backgroundColor)
        XCTAssertGreaterThan(
            highContrastDark.a,
            normalDark.a,
            "HairlineView opacity must increase live when Increase Contrast turns on"
        )
    }

    // MARK: - GlassContainerView & GlassCardView live accessibility transitions

    func testGlassCardViewSwitchesBetweenGlassAndOpaqueCardOnReduceTransparency() throws {
        DevTypeAccessibility.reduceTransparencyOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let card = GlassCardView()
        let window = hostInWindow(card)
        window.appearance = NSAppearance(named: .aqua)

        XCTAssertTrue(
            card.subviews.contains { $0 is NSVisualEffectView },
            "GlassCardView should use NSVisualEffectView when Reduce Transparency is off"
        )
        let glassLightBG = try resolved(card.layer?.backgroundColor)
        let glassBorderWidth = card.layer?.borderWidth

        DevTypeAccessibility.reduceTransparencyOverride = true
        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()

        XCTAssertFalse(
            card.subviews.contains { $0 is NSVisualEffectView },
            "GlassCardView should remove NSVisualEffectView when Reduce Transparency turns on"
        )
        let opaqueLightBG = try resolved(card.layer?.backgroundColor)
        XCTAssertEqual(
            opaqueLightBG,
            try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .aqua),
            "GlassCardView must use cardBackgroundSolid when Reduce Transparency is on"
        )
        XCTAssertNotEqual(glassLightBG, opaqueLightBG)
        XCTAssertGreaterThan(card.layer?.borderWidth ?? 0, glassBorderWidth ?? 0)

        window.appearance = NSAppearance(named: .darkAqua)
        let opaqueDarkBG = try resolved(card.layer?.backgroundColor)
        XCTAssertEqual(
            opaqueDarkBG,
            try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .darkAqua),
            "GlassCardView opaque fill must track Dark Mode live"
        )

        DevTypeAccessibility.reduceTransparencyOverride = false
        postDisplayOptionsDidChange()
        XCTAssertTrue(
            card.subviews.contains { $0 is NSVisualEffectView },
            "GlassCardView should restore NSVisualEffectView when Reduce Transparency turns back off"
        )
    }

    func testGlassContainerViewSwitchesBetweenGlassAndOpaqueFallbackLive() throws {
        DevTypeAccessibility.reduceTransparencyOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let container = GlassContainerView()
        let child = NSTextField(labelWithString: "Preserved")
        container.contentView.addSubview(child)
        let window = hostInWindow(container)
        window.appearance = NSAppearance(named: .aqua)

        DevTypeAccessibility.reduceTransparencyOverride = true
        postDisplayOptionsDidChange()

        XCTAssertEqual(
            try resolved(container.layer?.backgroundColor),
            try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .aqua),
            "GlassContainerView must switch to opaque cardBackgroundSolid on Reduce Transparency"
        )
        XCTAssertTrue(
            child.isDescendant(of: container),
            "Switching GlassContainerView to opaque mode must preserve contentView subviews"
        )

        window.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(
            try resolved(container.layer?.backgroundColor),
            try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .darkAqua),
            "GlassContainerView opaque fallback must update on Dark Mode switch"
        )
    }

    // MARK: - Badges and KeyCaps

    func testKeyCapPillAndIconBadgeUpdateOnAppearanceChange() throws {
        let keyCap = KeyCapView("⌘F")
        let pill = PillBadgeView(text: ":pr", tint: DevTypeTheme.accent, showsDot: true)
        let icon = IconBadgeView(symbol: "bolt.fill", tint: DevTypeTheme.accent)

        let stack = NSStackView(views: [keyCap, pill, icon])
        let window = hostInWindow(stack)

        window.appearance = NSAppearance(named: .aqua)
        let keyCapLight = try resolved(keyCap.layer?.backgroundColor)
        let pillLight = try resolved(pill.layer?.backgroundColor)
        let iconLight = try resolved(icon.layer?.backgroundColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let keyCapDark = try resolved(keyCap.layer?.backgroundColor)
        let pillDark = try resolved(pill.layer?.backgroundColor)
        let iconDark = try resolved(icon.layer?.backgroundColor)

        XCTAssertNotEqual(keyCapLight, keyCapDark, "KeyCapView must update on appearance change")
        XCTAssertNotEqual(pillLight, pillDark, "PillBadgeView must update on appearance change")
        XCTAssertNotEqual(iconLight, iconDark, "IconBadgeView must update on appearance change")
    }

    // MARK: - Semantic surface & button builders

    func testMakeEditorWellUpdatesOnAppearanceAndIncreaseContrastChanges() throws {
        DevTypeAccessibility.increaseContrastOverride = false
        let well = DevTypeTheme.makeEditorWell(cornerRadius: 8)
        let window = hostInWindow(well)

        XCTAssertFalse(well.translatesAutoresizingMaskIntoConstraints)
        XCTAssertEqual(well.layer?.cornerRadius, 8)
        XCTAssertEqual(well.layer?.borderWidth, 1)

        window.appearance = NSAppearance(named: .aqua)
        let lightBG = try resolved(well.layer?.backgroundColor)
        let lightBorder = try resolved(well.layer?.borderColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let darkBG = try resolved(well.layer?.backgroundColor)
        let darkBorder = try resolved(well.layer?.borderColor)

        XCTAssertNotEqual(lightBG, darkBG, "makeEditorWell background must update on appearance change")
        XCTAssertNotEqual(lightBorder, darkBorder, "makeEditorWell border must update on appearance change")
        XCTAssertEqual(lightBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .aqua))
        XCTAssertEqual(darkBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .darkAqua))

        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()
        let highContrastBorder = try resolved(well.layer?.borderColor)
        XCTAssertGreaterThan(
            highContrastBorder.a,
            darkBorder.a,
            "makeEditorWell hairline border opacity must increase live when Increase Contrast turns on"
        )
    }

    func testMakeSubtleChipUpdatesOnAppearanceAndIncreaseContrastChanges() throws {
        DevTypeAccessibility.increaseContrastOverride = false
        let chip = DevTypeTheme.makeSubtleChip(cornerRadius: 4, borderWidth: 0.75)
        let window = hostInWindow(chip)

        XCTAssertFalse(chip.translatesAutoresizingMaskIntoConstraints)
        XCTAssertEqual(chip.layer?.cornerRadius, 4)
        XCTAssertEqual(chip.layer?.borderWidth, 0.75)

        window.appearance = NSAppearance(named: .aqua)
        let lightBG = try resolved(chip.layer?.backgroundColor)
        let lightBorder = try resolved(chip.layer?.borderColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let darkBG = try resolved(chip.layer?.backgroundColor)
        let darkBorder = try resolved(chip.layer?.borderColor)

        XCTAssertNotEqual(lightBG, darkBG, "makeSubtleChip background must update on appearance change")
        XCTAssertNotEqual(lightBorder, darkBorder, "makeSubtleChip border must update on appearance change")
        XCTAssertEqual(lightBG, try resolved(DevTypeTheme.subtleControlFill, appearance: .aqua))
        XCTAssertEqual(darkBG, try resolved(DevTypeTheme.subtleControlFill, appearance: .darkAqua))

        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()
        let highContrastBorder = try resolved(chip.layer?.borderColor)
        XCTAssertGreaterThan(
            highContrastBorder.a,
            darkBorder.a,
            "makeSubtleChip hairline border opacity must increase live when Increase Contrast turns on"
        )
    }

    func testMakeStatusBannerUpdatesOnAppearanceChanges() throws {
        let banner = DevTypeTheme.makeStatusBanner(tint: { DevTypeTheme.statusOrange })
        let window = hostInWindow(banner)

        XCTAssertFalse(banner.translatesAutoresizingMaskIntoConstraints)
        XCTAssertEqual(banner.layer?.cornerRadius, DevTypeTheme.Radius.control)
        XCTAssertEqual(banner.layer?.borderWidth, 1)

        window.appearance = NSAppearance(named: .aqua)
        let lightBG = try resolved(banner.layer?.backgroundColor)
        let lightBorder = try resolved(banner.layer?.borderColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let darkBG = try resolved(banner.layer?.backgroundColor)
        let darkBorder = try resolved(banner.layer?.borderColor)

        XCTAssertNotEqual(lightBG, darkBG, "makeStatusBanner background must update on appearance change")
        XCTAssertNotEqual(lightBorder, darkBorder, "makeStatusBanner border must update on appearance change")
        XCTAssertEqual(lightBG, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.14), appearance: .aqua))
        XCTAssertEqual(darkBG, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.14), appearance: .darkAqua))
        XCTAssertEqual(lightBorder, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.32), appearance: .aqua))
        XCTAssertEqual(darkBorder, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.32), appearance: .darkAqua))
    }

    func testMakeCircleIconButtonAndTintedPillButtonUpdateOnAppearanceChanges() throws {
        let circleButton = DevTypeTheme.makeCircleIconButton(symbol: "xmark", size: 22)
        let bareButton = DevTypeTheme.makeCircleIconButton(symbol: "pin", size: 16, background: nil)
        let pillButton = DevTypeTheme.makeTintedPillButton(title: "Lock", symbol: "lock.open")

        XCTAssertTrue(circleButton.title.isEmpty)
        XCTAssertEqual(circleButton.layer?.cornerRadius, 11)
        XCTAssertEqual(bareButton.layer?.cornerRadius, 0)
        XCTAssertNil(bareButton.layer?.backgroundColor)
        XCTAssertEqual(pillButton.layer?.cornerRadius, 9)
        XCTAssertEqual(pillButton.layer?.borderWidth, 0.75)

        let stack = NSStackView(views: [circleButton, bareButton, pillButton])
        let window = hostInWindow(stack)

        window.appearance = NSAppearance(named: .aqua)
        let circleLightBG = try resolved(circleButton.layer?.backgroundColor)
        let pillLightBG = try resolved(pillButton.layer?.backgroundColor)
        let pillLightBorder = try resolved(pillButton.layer?.borderColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let circleDarkBG = try resolved(circleButton.layer?.backgroundColor)
        let pillDarkBG = try resolved(pillButton.layer?.backgroundColor)
        let pillDarkBorder = try resolved(pillButton.layer?.borderColor)

        XCTAssertNotEqual(circleLightBG, circleDarkBG, "makeCircleIconButton background must update on appearance change")
        XCTAssertEqual(circleLightBG, try resolved(DevTypeTheme.contrastOverlay(0.06), appearance: .aqua))
        XCTAssertEqual(circleDarkBG, try resolved(DevTypeTheme.contrastOverlay(0.06), appearance: .darkAqua))
        XCTAssertNil(bareButton.layer?.backgroundColor)

        XCTAssertNotEqual(pillLightBG, pillDarkBG, "makeTintedPillButton background must update on appearance change")
        XCTAssertNotEqual(pillLightBorder, pillDarkBorder, "makeTintedPillButton border must update on appearance change")
        XCTAssertEqual(pillLightBG, try resolved(DevTypeTheme.accent.withAlphaComponent(0.14), appearance: .aqua))
        XCTAssertEqual(pillDarkBG, try resolved(DevTypeTheme.accent.withAlphaComponent(0.14), appearance: .darkAqua))
        XCTAssertEqual(pillLightBorder, try resolved(DevTypeTheme.accent.withAlphaComponent(0.32), appearance: .aqua))
        XCTAssertEqual(pillDarkBorder, try resolved(DevTypeTheme.accent.withAlphaComponent(0.32), appearance: .darkAqua))
    }

    func testSemanticBuildersDeallocateCleanly() {
        weak var weakWell: ThemedSurfaceView?
        weak var weakChip: ThemedSurfaceView?
        weak var weakBanner: ThemedSurfaceView?
        weak var weakCircleButton: ThemedButton?
        weak var weakPillButton: ThemedButton?

        autoreleasepool {
            let well = DevTypeTheme.makeEditorWell()
            let chip = DevTypeTheme.makeSubtleChip()
            let banner = DevTypeTheme.makeStatusBanner(tint: { DevTypeTheme.statusOrange })
            let circleButton = DevTypeTheme.makeCircleIconButton(symbol: "xmark")
            let pillButton = DevTypeTheme.makeTintedPillButton(title: "Lock", symbol: "lock.open")

            weakWell = well
            weakChip = chip
            weakBanner = banner
            weakCircleButton = circleButton
            weakPillButton = pillButton
        }

        XCTAssertNil(weakWell, "makeEditorWell must not leak via display options observer")
        XCTAssertNil(weakChip, "makeSubtleChip must not leak via display options observer")
        XCTAssertNil(weakBanner, "makeStatusBanner must deallocate cleanly")
        XCTAssertNil(weakCircleButton, "makeCircleIconButton must deallocate cleanly")
        XCTAssertNil(weakPillButton, "makeTintedPillButton must deallocate cleanly")
    }

    // MARK: - Observer lifecycle (no retain cycles)

    func testDisplayOptionObservingViewsDeallocateCleanly() {
        weak var weakSurface: ThemedSurfaceView?
        weak var weakHairline: HairlineView?
        weak var weakContainer: GlassContainerView?
        weak var weakCard: GlassCardView?

        autoreleasepool {
            let surface = ThemedSurfaceView(
                background: { DevTypeTheme.editorWellBackground },
                observesDisplayOptions: true
            )
            let hairline = HairlineView()
            let container = GlassContainerView()
            let card = GlassCardView()

            weakSurface = surface
            weakHairline = hairline
            weakContainer = container
            weakCard = card
        }

        XCTAssertNil(weakSurface, "ThemedSurfaceView must not leak via display options observer")
        XCTAssertNil(weakHairline, "HairlineView must not leak via display options observer")
        XCTAssertNil(weakContainer, "GlassContainerView must not leak via display options observer")
        XCTAssertNil(weakCard, "GlassCardView must not leak via display options observer")
    }
}
