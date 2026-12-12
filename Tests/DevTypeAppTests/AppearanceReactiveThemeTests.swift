import XCTest
import AppKit
@testable import DevTypeAppCore

/// Verifies that `DevTypeTheme` semantic tokens resolve to distinct Light/Dark values,
/// appearance-reactive primitives update their `CALayer` colors live on appearance changes,
/// glass/hairline surfaces react live to Reduce Transparency and Increase Contrast, and
/// display-options observers do not retain their owning views.
final class AppearanceReactiveThemeTests: XCTestCase {

    override func tearDown() {
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        DevTypeAccessibility.reduceTransparencyOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        DevTypeTheme.preferredBodyPointSizeOverride = nil
        super.tearDown()
    }

    // MARK: - Helpers

    @objc private func dummyAction() {}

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
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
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

    // MARK: - Capped text scale & relaxed heights

    func testThemeFontAndMonoScaleBetweenOneAndOnePointTwoFive() {
        DevTypeTheme.preferredBodyPointSizeOverride = 13.0
        XCTAssertEqual(DevTypeTheme.textScaleFactor, 1.0, accuracy: 0.001)
        XCTAssertEqual(DevTypeTheme.font(10).pointSize, 10.0, accuracy: 0.01)
        XCTAssertEqual(DevTypeTheme.mono(11).pointSize, 11.0, accuracy: 0.01)

        // Floor at 1.0x even if preferred body size is smaller than 13pt.
        DevTypeTheme.preferredBodyPointSizeOverride = 10.0
        XCTAssertEqual(DevTypeTheme.textScaleFactor, 1.0, accuracy: 0.001)
        XCTAssertEqual(DevTypeTheme.font(10).pointSize, 10.0, accuracy: 0.01)

        // Intermediate scaling proportional to preferredBody / 13.0.
        DevTypeTheme.preferredBodyPointSizeOverride = 14.3
        XCTAssertEqual(DevTypeTheme.textScaleFactor, 1.1, accuracy: 0.001)
        XCTAssertEqual(DevTypeTheme.font(10).pointSize, 11.0, accuracy: 0.02)
        XCTAssertEqual(DevTypeTheme.mono(10).pointSize, 11.0, accuracy: 0.02)

        // Cap at 1.25x so fixed-size panels never overflow.
        DevTypeTheme.preferredBodyPointSizeOverride = 24.0
        XCTAssertEqual(DevTypeTheme.textScaleFactor, 1.25, accuracy: 0.001)
        XCTAssertEqual(DevTypeTheme.font(10).pointSize, 12.5, accuracy: 0.01)
        XCTAssertEqual(DevTypeTheme.mono(11).pointSize, 13.75, accuracy: 0.01)
    }

    func testRelaxedControlHeightsAccommodateCappedTextScale() {
        DevTypeTheme.preferredBodyPointSizeOverride = 13.0
        let baseCapsule = CapsuleButton(title: "Add Secret", style: .primary)
        let baseSplit = SplitCapsuleButton(
            title: "New Snippet",
            disclosureTooltip: "Templates",
            target: nil,
            primaryAction: #selector(dummyAction),
            disclosureAction: #selector(dummyAction)
        )
        let baseRecorder = ShortcutRecorderView(shortcut: nil)
        let baseSecrets = SecretManagerViewController(onCopy: { _ in }, onRepair: {})
        baseSecrets.loadView()

        XCTAssertGreaterThanOrEqual(baseCapsule.intrinsicContentSize.height, 26)
        XCTAssertGreaterThanOrEqual(baseSplit.intrinsicContentSize.height, 26)
        XCTAssertGreaterThanOrEqual(baseRecorder.intrinsicContentSize.height, 26)
        XCTAssertEqual(baseSecrets.tableRowHeightForTesting, 44, accuracy: 0.01)

        DevTypeTheme.preferredBodyPointSizeOverride = 20.0
        let scaledCapsule = CapsuleButton(title: "Add Secret", style: .primary)
        let scaledSplit = SplitCapsuleButton(
            title: "New Snippet",
            disclosureTooltip: "Templates",
            target: nil,
            primaryAction: #selector(dummyAction),
            disclosureAction: #selector(dummyAction)
        )
        let scaledRecorder = ShortcutRecorderView(shortcut: nil)
        let scaledSecrets = SecretManagerViewController(onCopy: { _ in }, onRepair: {})
        scaledSecrets.loadView()

        XCTAssertGreaterThan(scaledCapsule.intrinsicContentSize.height, 26)
        XCTAssertGreaterThan(scaledSplit.intrinsicContentSize.height, 26)
        XCTAssertGreaterThan(scaledRecorder.intrinsicContentSize.height, 26)
        XCTAssertEqual(scaledSecrets.tableRowHeightForTesting, 55, accuracy: 0.01)
    }

    // MARK: - Six core controls Increase Contrast live updates

    func testSixCoreThemeControlsReactToIncreaseContrastLive() throws {
        DevTypeAccessibility.increaseContrastOverride = false

        let capsule = CapsuleButton(title: "Save", style: .secondary)
        let iconButton = GlassIconButton(symbol: "gearshape", accessibilityLabel: "Settings", target: nil, action: nil)
        let splitButton = SplitCapsuleButton(
            title: "Add",
            disclosureTooltip: "Templates",
            target: nil,
            primaryAction: #selector(dummyAction),
            disclosureAction: #selector(dummyAction)
        )
        let pill = PillBadgeView(text: "Active", tint: DevTypeTheme.statusGreen, showsDot: true)
        let keyCap = KeyCapView("⌘K")
        let rowView = RoundedSelectionRowView(frame: NSRect(x: 0, y: 0, width: 200, height: 36))

        let stack = NSStackView(views: [capsule, iconButton, splitButton, pill, keyCap, rowView])
        let window = hostInWindow(stack)
        window.appearance = NSAppearance(named: .darkAqua)

        let normalPillBorder = try resolved(pill.layer?.borderColor)
        let normalKeyCapBorder = try resolved(keyCap.layer?.borderColor)
        XCTAssertEqual(capsule.currentBorderWidth, 1)
        XCTAssertEqual(iconButton.currentBorderWidth, 1)
        XCTAssertEqual(splitButton.currentBorderWidth, 1)
        XCTAssertEqual(rowView.currentBorderWidth, 1)
        XCTAssertEqual(pill.layer?.borderWidth, 1)
        XCTAssertEqual(keyCap.layer?.borderWidth, 1)

        capsule.needsDisplay = false
        iconButton.needsDisplay = false
        splitButton.needsDisplay = false
        rowView.needsDisplay = false

        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()

        XCTAssertEqual(capsule.currentBorderWidth, 1.5)
        XCTAssertEqual(iconButton.currentBorderWidth, 1.5)
        XCTAssertEqual(splitButton.currentBorderWidth, 1.5)
        XCTAssertEqual(rowView.currentBorderWidth, 1.5)
        XCTAssertTrue(capsule.needsDisplay, "CapsuleButton must redraw live when Increase Contrast changes")
        XCTAssertTrue(iconButton.needsDisplay, "GlassIconButton must redraw live when Increase Contrast changes")
        XCTAssertTrue(splitButton.needsDisplay, "SplitCapsuleButton must redraw live when Increase Contrast changes")
        XCTAssertTrue(rowView.needsDisplay, "RoundedSelectionRowView must redraw live when Increase Contrast changes")

        XCTAssertEqual(pill.layer?.borderWidth, 1.5)
        XCTAssertEqual(keyCap.layer?.borderWidth, 1.5)
        XCTAssertGreaterThan(try resolved(pill.layer?.borderColor).a, normalPillBorder.a)
        XCTAssertGreaterThan(try resolved(keyCap.layer?.borderColor).a, normalKeyCapBorder.a)
    }

    // MARK: - PillBadgeView Differentiate Without Color

    func testPillBadgeViewDisplaysStatusGlyphWhenDifferentiateWithoutColorIsActive() {
        DevTypeAccessibility.differentiateWithoutColorOverride = false

        let statusPill = PillBadgeView(text: "Active", tint: DevTypeTheme.statusGreen, showsDot: true)
        let triggerPill = PillBadgeView(text: ":pr", tint: DevTypeTheme.accent, showsDot: false)
        XCTAssertFalse(statusPill.isStatusGlyphVisibleForTesting)
        XCTAssertFalse(triggerPill.isStatusGlyphVisibleForTesting)

        DevTypeAccessibility.differentiateWithoutColorOverride = true
        postDisplayOptionsDidChange()

        XCTAssertTrue(
            statusPill.isStatusGlyphVisibleForTesting,
            "Status PillBadgeView must show a non-color glyph when Differentiate Without Color turns on"
        )
        XCTAssertFalse(
            triggerPill.isStatusGlyphVisibleForTesting,
            "Non-dot trigger PillBadgeView should not show a status glyph"
        )

        DevTypeAccessibility.differentiateWithoutColorOverride = false
        postDisplayOptionsDidChange()
        XCTAssertFalse(statusPill.isStatusGlyphVisibleForTesting)

        // Distinct symbols per semantic status tint.
        let symbols = Set([
            PillBadgeView.statusSymbolName(for: DevTypeTheme.statusGreen),
            PillBadgeView.statusSymbolName(for: DevTypeTheme.statusOrange),
            PillBadgeView.statusSymbolName(for: DevTypeTheme.statusBlue),
            PillBadgeView.statusSymbolName(for: DevTypeTheme.statusGray),
            PillBadgeView.statusSymbolName(for: DevTypeTheme.accent)
        ])
        XCTAssertEqual(symbols.count, 5, "Each semantic status tint must map to a distinct non-color symbol")
    }

    // MARK: - Floating panels live display-option & appearance updates

    func testPaletteActionPopoverViewUpdatesLiveForDisplayOptionsAndAppearance() throws {
        DevTypeAccessibility.reduceTransparencyOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let popover = PaletteActionPopoverView { _ in }
        let window = hostInWindow(popover)
        window.appearance = NSAppearance(named: .aqua)

        XCTAssertTrue(popover.hasVisualEffectViewForTesting)
        let normalBorderLight = try resolved(popover.layer?.borderColor)
        let normalBackdropLight = try resolved(popover.backdropColorForTesting)

        DevTypeAccessibility.reduceTransparencyOverride = true
        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()

        XCTAssertFalse(
            popover.hasVisualEffectViewForTesting,
            "PaletteActionPopoverView must remove NSVisualEffectView when Reduce Transparency turns on"
        )
        XCTAssertEqual(popover.layer?.borderWidth, 1.5)
        XCTAssertGreaterThan(try resolved(popover.layer?.borderColor).a, normalBorderLight.a)
        XCTAssertEqual(try resolved(popover.backdropColorForTesting).a, 1000)

        window.appearance = NSAppearance(named: .darkAqua)
        let opaqueBackdropDark = try resolved(popover.backdropColorForTesting)
        XCTAssertNotEqual(normalBackdropLight, opaqueBackdropDark)
        XCTAssertEqual(opaqueBackdropDark, try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .darkAqua))

        DevTypeAccessibility.reduceTransparencyOverride = false
        postDisplayOptionsDidChange()
        XCTAssertTrue(popover.hasVisualEffectViewForTesting)
    }

    func testLiquidGlassBlobHUDViewUpdatesLiveForDisplayOptionsAndAppearance() throws {
        DevTypeAccessibility.reduceTransparencyOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let blob = LiquidGlassBlobHUDView(frame: NSRect(x: 0, y: 0, width: 220, height: 48))
        let child = NSTextField(labelWithString: "Listening")
        blob.contentHost.addSubview(child)
        let window = hostInWindow(blob)
        window.appearance = NSAppearance(named: .aqua)

        XCTAssertFalse(blob.isOpaqueFallbackForTesting)
        let normalRimWidth = blob.rimLineWidthForTesting

        DevTypeAccessibility.reduceTransparencyOverride = true
        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()

        XCTAssertTrue(blob.isOpaqueFallbackForTesting)
        XCTAssertTrue(child.isDescendant(of: blob), "Switching to opaque fallback must preserve contentHost subviews")
        XCTAssertGreaterThan(blob.rimLineWidthForTesting, normalRimWidth)
        XCTAssertEqual(
            try resolved(blob.solidBackgroundColorForTesting),
            try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .aqua)
        )

        window.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(
            try resolved(blob.solidBackgroundColorForTesting),
            try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .darkAqua)
        )

        DevTypeAccessibility.reduceTransparencyOverride = false
        postDisplayOptionsDidChange()
        XCTAssertFalse(blob.isOpaqueFallbackForTesting)
    }

    @MainActor
    func testActivityStatusHUDPanelTracksAppearanceAndDisplayOptionsLive() throws {
        DevTypeAccessibility.reduceTransparencyOverride = false
        DevTypeAccessibility.increaseContrastOverride = false

        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(operationCenter: center)
        let surface = try XCTUnwrap(panel.contentView as? ThemedSurfaceView)

        panel.appearance = NSAppearance(named: .aqua)
        let lightBorder = try resolved(surface.layer?.borderColor)

        panel.appearance = NSAppearance(named: .darkAqua)
        let darkBorder = try resolved(surface.layer?.borderColor)
        XCTAssertNotEqual(lightBorder, darkBorder, "ActivityStatusHUDPanel border must update on Light/Dark switch")

        DevTypeAccessibility.reduceTransparencyOverride = true
        DevTypeAccessibility.increaseContrastOverride = true
        postDisplayOptionsDidChange()

        XCTAssertEqual(surface.layer?.borderWidth, 1.5)
        XCTAssertGreaterThan(try resolved(surface.layer?.borderColor).a, darkBorder.a)
        XCTAssertEqual(
            try resolved(surface.layer?.backgroundColor),
            try resolved(DevTypeTheme.cardBackgroundSolid, appearance: .darkAqua)
        )
        panel.orderOut(nil)
    }

    // MARK: - Observer lifecycle (no retain cycles)

    @MainActor
    func testDisplayOptionObservingViewsDeallocateCleanly() {
        weak var weakSurface: ThemedSurfaceView?
        weak var weakHairline: HairlineView?
        weak var weakContainer: GlassContainerView?
        weak var weakCard: GlassCardView?
        weak var weakCapsule: CapsuleButton?
        weak var weakIconButton: GlassIconButton?
        weak var weakSplitButton: SplitCapsuleButton?
        weak var weakPill: PillBadgeView?
        weak var weakKeyCap: KeyCapView?
        weak var weakRowView: RoundedSelectionRowView?
        weak var weakPopover: PaletteActionPopoverView?
        weak var weakBlob: LiquidGlassBlobHUDView?
        weak var weakHUD: ActivityStatusHUDPanel?

        autoreleasepool {
            let surface = ThemedSurfaceView(
                background: { DevTypeTheme.editorWellBackground },
                observesDisplayOptions: true
            )
            let hairline = HairlineView()
            let container = GlassContainerView()
            let card = GlassCardView()
            let capsule = CapsuleButton(title: "Save", style: .primary)
            let iconButton = GlassIconButton(symbol: "gearshape", accessibilityLabel: "Settings", target: nil, action: nil)
            let splitButton = SplitCapsuleButton(
                title: "Add",
                disclosureTooltip: "Templates",
                target: nil,
                primaryAction: #selector(dummyAction),
                disclosureAction: #selector(dummyAction)
            )
            let pill = PillBadgeView(text: "Active", tint: DevTypeTheme.statusGreen, showsDot: true)
            let keyCap = KeyCapView("⌘K")
            let rowView = RoundedSelectionRowView()
            let popover = PaletteActionPopoverView { _ in }
            let blob = LiquidGlassBlobHUDView()
            let hud = ActivityStatusHUDPanel(operationCenter: AsyncOperationCenter())

            weakSurface = surface
            weakHairline = hairline
            weakContainer = container
            weakCard = card
            weakCapsule = capsule
            weakIconButton = iconButton
            weakSplitButton = splitButton
            weakPill = pill
            weakKeyCap = keyCap
            weakRowView = rowView
            weakPopover = popover
            weakBlob = blob
            weakHUD = hud
        }

        XCTAssertNil(weakSurface, "ThemedSurfaceView must not leak via display options observer")
        XCTAssertNil(weakHairline, "HairlineView must not leak via display options observer")
        XCTAssertNil(weakContainer, "GlassContainerView must not leak via display options observer")
        XCTAssertNil(weakCard, "GlassCardView must not leak via display options observer")
        XCTAssertNil(weakCapsule, "CapsuleButton must not leak via display options observer")
        XCTAssertNil(weakIconButton, "GlassIconButton must not leak via display options observer")
        XCTAssertNil(weakSplitButton, "SplitCapsuleButton must not leak via display options observer")
        XCTAssertNil(weakPill, "PillBadgeView must not leak via display options observer")
        XCTAssertNil(weakKeyCap, "KeyCapView must not leak via display options observer")
        XCTAssertNil(weakRowView, "RoundedSelectionRowView must not leak via display options observer")
        XCTAssertNil(weakPopover, "PaletteActionPopoverView must not leak via display options observer")
        XCTAssertNil(weakBlob, "LiquidGlassBlobHUDView must not leak via display options observer")
        XCTAssertNil(weakHUD, "ActivityStatusHUDPanel must not leak via display options observer")
    }
}
