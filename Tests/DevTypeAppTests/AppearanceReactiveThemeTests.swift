import XCTest
import AppKit
import ExpanderEngine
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
            self.r = Int((srgb.redComponent * 1_000).rounded())
            self.g = Int((srgb.greenComponent * 1_000).rounded())
            self.b = Int((srgb.blueComponent * 1_000).rounded())
            self.a = Int((srgb.alphaComponent * 1_000).rounded())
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

    /// Resolves `color` the way the app sees Increased Contrast: under the high-contrast appearance
    /// with ThemeEngine's snapshot reporting contrast. AppKit only honours a high-contrast
    /// appearance requested by name while the system setting is on (otherwise it degrades to
    /// Aqua / Dark Aqua), so the snapshot is what makes this independent of the host setting.
    private func resolvedHighContrast(_ color: NSColor, appearance name: NSAppearance.Name) throws -> RGBA {
        MainActor.assumeIsolated {
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: true))
        }
        defer {
            MainActor.assumeIsolated { ThemeEngine.shared.resetSimulation() }
        }
        return try resolved(color, appearance: name)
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

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = [view]
        for subview in view.subviews {
            result.append(contentsOf: descendants(of: subview))
        }
        return result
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
        let bundle = DevTypeTheme.resourceBundle()
        let tokens: [(String, NSColor)] = [
            ("accent", DevTypeTheme.accent),
            ("accentBright", DevTypeTheme.accentBright),
            ("accentDeep", DevTypeTheme.accentDeep),
            ("accentMid", DevTypeTheme.accentMid),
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
            ("focusRingHighContrast", DevTypeTheme.focusRingHighContrast),
            ("rowSeparator", DevTypeTheme.rowSeparator),
            ("textPrimary", DevTypeTheme.textPrimary),
            ("textSecondary", DevTypeTheme.textSecondary),
            ("textTertiary", DevTypeTheme.textTertiary),
            ("statusGreen", DevTypeTheme.statusGreen),
            ("statusOrange", DevTypeTheme.statusOrange),
            ("statusGray", DevTypeTheme.statusGray),
            ("statusBlue", DevTypeTheme.statusBlue),
            ("statusPurple", DevTypeTheme.statusPurple),
            ("starterChipSelectedFill", DevTypeTheme.starterChipSelectedFill),
            ("starterChipBorder", DevTypeTheme.starterChipBorder),
            ("starterChipBorderHover", DevTypeTheme.starterChipBorderHover)
        ]

        for (name, color) in tokens {
            XCTAssertNotNil(
                NSColor(named: NSColor.Name(name), bundle: bundle),
                "DevTypeTheme.\(name) must load from Colors.xcassets in \(DevTypeTheme.resourceBundleName)"
            )
            let light = try resolved(color, appearance: .aqua)
            let dark = try resolved(color, appearance: .darkAqua)
            let highContrastLight = try resolvedHighContrast(color, appearance: .accessibilityHighContrastAqua)
            let highContrastDark = try resolvedHighContrast(color, appearance: .accessibilityHighContrastDarkAqua)
            XCTAssertNotEqual(
                light,
                dark,
                "DevTypeTheme.\(name) must resolve to distinct Light Mode and Dark Mode values"
            )
            XCTAssertNotEqual(
                light,
                highContrastLight,
                "DevTypeTheme.\(name) must resolve to distinct standard and High Contrast Light values"
            )
            XCTAssertNotEqual(
                dark,
                highContrastDark,
                "DevTypeTheme.\(name) must resolve to distinct standard and High Contrast Dark values"
            )
            XCTAssertNotEqual(
                highContrastLight,
                highContrastDark,
                "DevTypeTheme.\(name) must resolve to distinct High Contrast Light and High Contrast Dark values"
            )
        }

        XCTAssertEqual(
            try resolved(DevTypeTheme.cardBorder, appearance: .accessibilityHighContrastDarkAqua),
            try resolved(DevTypeTheme.hairline, appearance: .accessibilityHighContrastDarkAqua),
            "DevTypeTheme.cardBorder must dynamically track DevTypeTheme.hairline"
        )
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
        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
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
        // A new card reads the engine's cached snapshot, which still holds the machine's own
        // settings; hosted CI Macs run with Reduce Transparency on.
        postDisplayOptionsDidChange()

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

    // MARK: - Observer lifecycle (no retain cycles)

    func testDisplayOptionObservingViewsDeallocateCleanly() {
        weak var weakSurface: ThemedSurfaceView?
        weak var weakImageView: ThemedImageView?
        weak var weakButton: ThemedButton?
        weak var weakScrollView: ThemedScrollView?
        weak var weakStarterChip: StarterTriggerChipButton?
        weak var weakHairline: HairlineView?
        weak var weakContainer: GlassContainerView?
        weak var weakCard: GlassCardView?

        autoreleasepool {
            let surface = ThemedSurfaceView(
                background: { DevTypeTheme.editorWellBackground },
                border: { DevTypeTheme.hairline },
                borderWidth: 1
            )
            let imageView = ThemedImageView(
                border: { DevTypeTheme.hairline },
                borderWidth: 1
            )
            let button = ThemedButton(
                background: { DevTypeTheme.subtleControlFill },
                border: { DevTypeTheme.subtleControlBorder },
                borderWidth: 1
            )
            let scrollView = ThemedScrollView(
                border: { DevTypeTheme.hairline },
                borderWidth: 1
            )
            let starterChip = StarterTriggerChipButton(
                snippet: SnippetModel(title: "Signature", triggerKeyword: ";sig", replacementText: "Best"),
                target: nil,
                action: nil
            )
            let hairline = HairlineView()
            let container = GlassContainerView()
            let card = GlassCardView()

            weakSurface = surface
            weakImageView = imageView
            weakButton = button
            weakScrollView = scrollView
            weakStarterChip = starterChip
            weakHairline = hairline
            weakContainer = container
            weakCard = card
        }

        XCTAssertNil(weakSurface, "ThemedSurfaceView must not leak via display options observer")
        XCTAssertNil(weakImageView, "ThemedImageView must not leak via display options observer")
        XCTAssertNil(weakButton, "ThemedButton must not leak via display options observer")
        XCTAssertNil(weakScrollView, "ThemedScrollView must not leak via display options observer")
        XCTAssertNil(weakStarterChip, "StarterTriggerChipButton must not leak via display options observer")
        XCTAssertNil(weakHairline, "HairlineView must not leak via display options observer")
        XCTAssertNil(weakContainer, "GlassContainerView must not leak via display options observer")
        XCTAssertNil(weakCard, "GlassCardView must not leak via display options observer")
    }

    // MARK: - Migrated AppCore surfaces

    @MainActor
    func testFillInPanelPreviewBoxAndVerticalDividerUpdateOnAppearanceAndIncreaseContrast() throws {
        _ = NSApplication.shared
        DevTypeAccessibility.increaseContrastOverride = false

        let template = "Hi %filltext:name=Name:default=Ada%."
        let context = MacroRenderContext(clipboardText: "")
        let probe = MacroRenderer.expand(content: template, context: context)
        let panel = FillInPanel.present(
            title: "Greeting",
            fields: probe.fillFields,
            preview: { values in
                MacroRenderer.preview(content: template, fillValues: values, context: context)
            },
            completion: { _ in }
        )
        defer { panel.close() }

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let previewBox = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("fillin.previewBox") } as? ThemedSurfaceView
        )
        let divider = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("fillin.verticalDivider") } as? HairlineView
        )

        panel.appearance = NSAppearance(named: .aqua)
        let lightBG = try resolved(previewBox.layer?.backgroundColor)
        let lightBorder = try resolved(previewBox.layer?.borderColor)
        let lightDivider = try resolved(divider.layer?.backgroundColor)

        panel.appearance = NSAppearance(named: .darkAqua)
        let darkBG = try resolved(previewBox.layer?.backgroundColor)
        let darkBorder = try resolved(previewBox.layer?.borderColor)
        let darkDivider = try resolved(divider.layer?.backgroundColor)

        XCTAssertNotEqual(lightBG, darkBG, "FillInPanel previewBox background must update on appearance change")
        XCTAssertNotEqual(lightBorder, darkBorder, "FillInPanel previewBox border must update on appearance change")
        XCTAssertNotEqual(lightDivider, darkDivider, "FillInPanel verticalDivider must update on appearance change")
        XCTAssertEqual(lightBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .aqua))
        XCTAssertEqual(darkBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .darkAqua))

        DevTypeAccessibility.increaseContrastOverride = true
        panel.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        postDisplayOptionsDidChange()
        let highContrastBorder = try resolved(previewBox.layer?.borderColor)
        let highContrastDivider = try resolved(divider.layer?.backgroundColor)
        XCTAssertGreaterThan(highContrastBorder.a, darkBorder.a)
        XCTAssertGreaterThan(highContrastDivider.a, darkDivider.a)
    }

    @MainActor
    func testFillInBuilderSheetContainersUpdateOnAppearanceAndIncreaseContrast() throws {
        _ = NSApplication.shared
        DevTypeAccessibility.increaseContrastOverride = false

        let controller = FillInBuilderController(
            initial: FillInSpec(kind: .area, name: "Notes", defaultValue: "Hello"),
            isEditing: false,
            onSave: { _ in },
            onCancel: {}
        )
        let window = hostInWindow(controller.view)
        let views = descendants(of: controller.view)

        let previewBox = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("fillin.builder.previewBox") } as? ThemedSurfaceView
        )
        let areaBox = try XCTUnwrap(controller.defaultAreaView.enclosingScrollView?.superview as? ThemedSurfaceView)

        window.appearance = NSAppearance(named: .aqua)
        let previewLightBG = try resolved(previewBox.layer?.backgroundColor)
        let areaLightBG = try resolved(areaBox.layer?.backgroundColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let previewDarkBG = try resolved(previewBox.layer?.backgroundColor)
        let previewDarkBorder = try resolved(previewBox.layer?.borderColor)
        let areaDarkBG = try resolved(areaBox.layer?.backgroundColor)
        let areaDarkBorder = try resolved(areaBox.layer?.borderColor)

        XCTAssertNotEqual(previewLightBG, previewDarkBG)
        XCTAssertNotEqual(areaLightBG, areaDarkBG)
        XCTAssertEqual(previewLightBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .aqua))
        XCTAssertEqual(areaDarkBG, try resolved(DevTypeTheme.editorWellBackground, appearance: .darkAqua))

        DevTypeAccessibility.increaseContrastOverride = true
        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        postDisplayOptionsDidChange()
        XCTAssertGreaterThan(try resolved(previewBox.layer?.borderColor).a, previewDarkBorder.a)
        XCTAssertGreaterThan(try resolved(areaBox.layer?.borderColor).a, areaDarkBorder.a)
    }

    func testExpansionStageDelimiterChipsUpdateOnAppearanceAndIncreaseContrast() throws {
        DevTypeAccessibility.increaseContrastOverride = false

        let stage = ExpansionStageView(frame: NSRect(x: 0, y: 0, width: 480, height: 60))
        stage.updateTrigger(":sig", delimiterMode: .keepDelimiter, delimiterSet: .allNonWord)
        stage.updatePreview("Best regards", fillInsText: nil)
        let window = hostInWindow(stage)

        let views = descendants(of: stage)
        let delimiterChip = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("editor.stage.delimiterChip") } as? ThemedSurfaceView
        )
        let keptDelimiterChip = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("editor.stage.keptDelimiterChip") } as? ThemedSurfaceView
        )

        window.appearance = NSAppearance(named: .aqua)
        let delimiterLightBG = try resolved(delimiterChip.layer?.backgroundColor)
        let keptLightBG = try resolved(keptDelimiterChip.layer?.backgroundColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let delimiterDarkBG = try resolved(delimiterChip.layer?.backgroundColor)
        let delimiterDarkBorder = try resolved(delimiterChip.layer?.borderColor)
        let keptDarkBG = try resolved(keptDelimiterChip.layer?.backgroundColor)
        let keptDarkBorder = try resolved(keptDelimiterChip.layer?.borderColor)

        XCTAssertNotEqual(delimiterLightBG, delimiterDarkBG)
        XCTAssertNotEqual(keptLightBG, keptDarkBG)
        XCTAssertEqual(delimiterLightBG, try resolved(DevTypeTheme.subtleControlFill, appearance: .aqua))
        XCTAssertEqual(keptDarkBG, try resolved(DevTypeTheme.subtleControlFill, appearance: .darkAqua))

        DevTypeAccessibility.increaseContrastOverride = true
        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        postDisplayOptionsDidChange()
        XCTAssertGreaterThan(try resolved(delimiterChip.layer?.borderColor).a, delimiterDarkBorder.a)
        XCTAssertGreaterThan(try resolved(keptDelimiterChip.layer?.borderColor).a, keptDarkBorder.a)
    }

    func testMarkdownPreviewToggleButtonUsesDynamicHoverFill() throws {
        let button = MarkdownPreviewToggleButton(title: "Preview", symbol: "eye", target: nil, action: nil)
        let window = hostInWindow(button)
        button.frame = NSRect(x: 0, y: 0, width: 96, height: 20)
        button.setHoveringForTesting(true)

        let lightHover = try resolved(DevTypeTheme.subtleControlFillHover, appearance: .aqua)
        let darkHover = try resolved(DevTypeTheme.subtleControlFillHover, appearance: .darkAqua)
        XCTAssertNotEqual(lightHover, darkHover)
        XCTAssertEqual(lightHover.r, 0, "Light Mode hover fill should use dark ink overlay, not white")
        XCTAssertGreaterThan(lightHover.a, 0)

        window.appearance = NSAppearance(named: .aqua)
        let lightRep = try XCTUnwrap(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        button.cacheDisplay(in: button.bounds, to: lightRep)

        window.appearance = NSAppearance(named: .darkAqua)
        let darkRep = try XCTUnwrap(button.bitmapImageRepForCachingDisplay(in: button.bounds))
        button.cacheDisplay(in: button.bounds, to: darkRep)

        XCTAssertNotEqual(
            lightRep.tiffRepresentation,
            darkRep.tiffRepresentation,
            "MarkdownPreviewToggleButton hover rendering must adapt between Light Mode and Dark Mode"
        )
    }

    @MainActor
    func testVoiceHUDControlsUpdateOnAppearanceAndIncreaseContrast() throws {
        _ = NSApplication.shared
        DevTypeAccessibility.increaseContrastOverride = false

        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        let views = descendants(of: try XCTUnwrap(hud.contentView))
        let cancelButton = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("voice.hud.cancel") } as? ThemedButton
        )
        let lockButton = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("voice.hud.lock") } as? ThemedButton
        )
        let escHint = try XCTUnwrap(
            views.first { $0.identifier == NSUserInterfaceItemIdentifier("voice.hud.escHint") } as? ThemedSurfaceView
        )

        hud.appearance = NSAppearance(named: .aqua)
        let cancelLightBG = try resolved(cancelButton.layer?.backgroundColor)
        let lockLightBG = try resolved(lockButton.layer?.backgroundColor)
        let lockLightBorder = try resolved(lockButton.layer?.borderColor)
        let escLightBG = try resolved(escHint.layer?.backgroundColor)
        let escLightBorder = try resolved(escHint.layer?.borderColor)

        hud.appearance = NSAppearance(named: .darkAqua)
        let cancelDarkBG = try resolved(cancelButton.layer?.backgroundColor)
        let lockDarkBG = try resolved(lockButton.layer?.backgroundColor)
        let lockDarkBorder = try resolved(lockButton.layer?.borderColor)
        let escDarkBG = try resolved(escHint.layer?.backgroundColor)
        let escDarkBorder = try resolved(escHint.layer?.borderColor)

        XCTAssertNotEqual(cancelLightBG, cancelDarkBG, "VoiceHUD cancel button fill must update on appearance change")
        XCTAssertNotEqual(lockLightBG, lockDarkBG, "VoiceHUD lock button fill must update on appearance change")
        XCTAssertNotEqual(lockLightBorder, lockDarkBorder, "VoiceHUD lock button border must update on appearance change")
        XCTAssertNotEqual(escLightBG, escDarkBG, "VoiceHUD Esc hint fill must update on appearance change")
        XCTAssertNotEqual(escLightBorder, escDarkBorder, "VoiceHUD Esc hint border must update on appearance change")

        DevTypeAccessibility.increaseContrastOverride = true
        hud.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        postDisplayOptionsDidChange()
        XCTAssertGreaterThan(
            try resolved(escHint.layer?.borderColor).a,
            escDarkBorder.a,
            "VoiceHUD Esc hint border must strengthen live under Increase Contrast"
        )
    }

    func testImportWarningBannerUpdatesOnAppearanceChange() throws {
        let banner = SnippetImportPreviewSheet.makeWarningBanner(notes: [.richTextDowngraded(1)])
        XCTAssertTrue(banner is ThemedSurfaceView)
        let window = hostInWindow(banner)

        window.appearance = NSAppearance(named: .aqua)
        let lightBG = try resolved(banner.layer?.backgroundColor)
        let lightBorder = try resolved(banner.layer?.borderColor)

        window.appearance = NSAppearance(named: .darkAqua)
        let darkBG = try resolved(banner.layer?.backgroundColor)
        let darkBorder = try resolved(banner.layer?.borderColor)

        XCTAssertNotEqual(lightBG, darkBG, "Import warning banner fill must update on appearance change")
        XCTAssertNotEqual(lightBorder, darkBorder, "Import warning banner border must update on appearance change")
        XCTAssertEqual(lightBG, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.14), appearance: .aqua))
        XCTAssertEqual(darkBG, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.14), appearance: .darkAqua))
        XCTAssertEqual(lightBorder, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.32), appearance: .aqua))
        XCTAssertEqual(darkBorder, try resolved(DevTypeTheme.statusOrange.withAlphaComponent(0.32), appearance: .darkAqua))
    }

    @MainActor
    func testThemedWrappersAndStarterChipScaleBordersAndColorsUnderHighContrastByDefault() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: false))

        let surface = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 8
        )
        let borderlessSurface = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            borderWidth: 0
        )
        let imageView = ThemedImageView(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 6
        )
        let button = ThemedButton(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 6
        )
        let scrollView = ThemedScrollView(
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 6
        )
        let starterChip = StarterTriggerChipButton(
            snippet: SnippetModel(title: "Signature", triggerKeyword: ";sig", replacementText: "Best"),
            target: nil,
            action: nil
        )

        let stack = NSStackView(views: [surface, borderlessSurface, imageView, button, scrollView, starterChip])
        let window = hostInWindow(stack)
        window.appearance = NSAppearance(named: .darkAqua)

        XCTAssertEqual(surface.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(borderlessSurface.layer?.borderWidth ?? 0, 0.0, accuracy: 0.001)
        XCTAssertEqual(imageView.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(button.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(scrollView.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(starterChip.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)

        let normalSurfaceBorder = try resolved(surface.layer?.borderColor)
        let normalImageBorder = try resolved(imageView.layer?.borderColor)
        let normalButtonBorder = try resolved(button.layer?.borderColor)
        let normalScrollBorder = try resolved(scrollView.layer?.borderColor)
        let normalChipBorder = try resolved(starterChip.layer?.borderColor)

        window.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: true))

        XCTAssertEqual(surface.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(borderlessSurface.layer?.borderWidth ?? 0, 0.0, accuracy: 0.001)
        XCTAssertEqual(imageView.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(button.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(scrollView.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(starterChip.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)

        XCTAssertNotEqual(try resolved(surface.layer?.borderColor), normalSurfaceBorder)
        XCTAssertNotEqual(try resolved(imageView.layer?.borderColor), normalImageBorder)
        XCTAssertNotEqual(try resolved(button.layer?.borderColor), normalButtonBorder)
        XCTAssertNotEqual(try resolved(scrollView.layer?.borderColor), normalScrollBorder)
        XCTAssertNotEqual(try resolved(starterChip.layer?.borderColor), normalChipBorder)
    }

    @MainActor
    func testPanelSearchFieldsUseNativeFocusRingsAndNewTagFieldRetainsVisibleFocus() throws {
        _ = NSApplication.shared

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-focus-ring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))

        let makePanelWindow: (NSView) -> NSWindow = { view in
            let rect = NSRect(x: 0, y: 0, width: 640, height: 480)
            let window = NSWindow(
                contentRect: rect,
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            view.frame = rect
            window.contentView = view
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }

        let inlineSearch = InlineSearchController(
            store: store,
            loc: .shared,
            mode: .insert,
            context: .none,
            onPick: { _ in },
            onCancel: {}
        )
        let inlineWindow = makePanelWindow(inlineSearch.view)
        _ = inlineWindow
        XCTAssertEqual(inlineSearch.searchField.focusRingType, .exterior)
        let inlineContainer = try XCTUnwrap(inlineSearch.searchField.superview)
        let inlineFrame = inlineSearch.searchField.frame
        XCTAssertGreaterThanOrEqual(inlineFrame.minX, 8, "InlineSearchPanel searchField needs leading clearance for exterior focus ring")
        XCTAssertGreaterThanOrEqual(inlineContainer.bounds.maxX - inlineFrame.maxX, 8, "InlineSearchPanel searchField needs trailing clearance for exterior focus ring")

        let macroPalette = MacroPaletteController(
            loc: .shared,
            onPick: { _ in },
            onCancel: {}
        )
        let macroWindow = makePanelWindow(macroPalette.view)
        _ = macroWindow
        XCTAssertEqual(macroPalette.searchField.focusRingType, .exterior)
        let macroContainer = try XCTUnwrap(macroPalette.searchField.superview)
        let macroFrame = macroPalette.searchField.frame
        XCTAssertGreaterThanOrEqual(macroFrame.minX, 8, "MacroPalettePanel searchField needs leading clearance for exterior focus ring")
        XCTAssertGreaterThanOrEqual(macroContainer.bounds.maxX - macroFrame.maxX, 8, "MacroPalettePanel searchField needs trailing clearance for exterior focus ring")

        let editor = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [],
            currentGroupID: nil,
            loc: .shared,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        let editorWindow = makePanelWindow(editor.view)
        DevTypeFocusRing.keyWindowOverride = true
        defer { DevTypeFocusRing.keyWindowOverride = nil }
        XCTAssertTrue(editorWindow.makeFirstResponder(editor.tagTokenField))
        XCTAssertTrue(editor.tagTokenField.isShowingFocusRing, "SnippetEditorSheet.tagTokenField must retain a visible focus ring when focused")
        XCTAssertTrue(editorWindow.makeFirstResponder(editor.aliasTokenField))
        XCTAssertTrue(editor.aliasTokenField.isShowingFocusRing, "SnippetEditorSheet.aliasTokenField must retain a visible focus ring when focused")
    }
}
